##############################################################################################################################
# VHDX Dev Test Refresh
#
# Scenario:
#    A production SQL Server VM (the source) keeps its database files on VHDX disks.  The VHDX files live on a Cluster Shared Volume
#    (CSV), and the CSV is one FlashArray volume.  A non-production SQL Server VM (the target) needs a fresh copy of those databases on a
#    schedule, for example every night.  This script can be run again and again.  Each run removes the copy the previous run made and
#    makes a new one.
#
#    A run takes one crash-consistent snapshot of the source volume, clones it as a new volume, gives it a new disk identity through a
#    helper VM, adds it to the cluster as a new CSV, attaches the copied VHDX files to the target VM and attaches the databases there.
#    The source stays online.  SQL Server write IO is NOT frozen, so each database on the target performs crash recovery when it is attached.
#
#    The copy is easy to find next time because it has stable names: the clone volume is called <source volume>-devtest, the copied CSV
#    is called by $CloneCsvName, the databases are called <database><suffix>, and the snapshots have a "devtest-" suffix.  The previous
#    copy is removed first, in an order that leaves no stale disk, CSV, path, volume or snapshot behind.
#
#    A snapshot covers the whole CSV volume, so the copy holds every VHDX that is on it, not only the ones that hold the databases.
#    Only the VHDX files the databases use are attached to the target VM.
#
#    The clone has the same GPT disk GUID as the original CSV, and the cluster treats it as the original.  The Hyper-V hosts cannot change
#    that GUID.  A helper VM that is NOT a cluster node can.  The script attaches the clone to the helper as a physical disk, changes
#    the GUID with diskpart, and detaches it.
#
#    You name the VMs, the databases, the Hyper-V hosts and the FlashArray.  The script works out the rest by lookup:
#    database files -> Windows drive -> guest disk SCSI LUN -> VHDX file on the host -> CSV -> host disk serial number
#    (it is the FlashArray volume's serial number) -> FlashArray volume -> FlashArray host group.
#    A VHDX disk has no serial number inside the guest, so the SCSI controller and LUN are the link to the VHDX file.
#
# Prerequisites:
#    1. PowerShell modules: dbatools and PureStoragePowerShellSDK2.  The Hyper-V and cluster cmdlets run on the Hyper-V hosts.
#    2. PowerShell remoting (WinRM) to the Hyper-V hosts and to all three VMs, and a SQL Server login that can attach and drop databases on the target.
#    3. Every VHDX that holds the listed databases is on a CSV that is a FlashArray volume.
#    4. The target VM must be a different VM from the source VM, with free SCSI slots, and run on one of the listed hosts.
#    5. A helper VM that is not a node of the cluster, with free SCSI slots, running on one of the listed hosts.
#    6. Multipath I/O in the VMs must not claim pass-through disks, because the helper sees the clone as a physical disk.  A pass-through
#       disk has one path on a virtual bus, and an MPIO claim for 'PURE FlashArray' hides it (event 47 from mpio).  Remove that claim
#       with Remove-MSDSMSupportedHw if it is there.
#    7. Database files must be on drive letters (this script is written for drive letters and does not handle mount points).
#
# To remove the copy without making a new one, run only the section "Remove the previous copy".
#
# Disclaimer:
#    This example script is provided AS-IS and meant to be a building block to be adapted to fit an individual
#    organization's infrastructure.
#
#    _PLEASE_ do not save your passwords in cleartext here.
#    Use NTFS secured, encrypted files or whatever else -- never cleartext!
#
##############################################################################################################################

# Stop at the first error.  Several steps below remove or overwrite things, so never carry on after a failure.
$ErrorActionPreference = 'Stop'



# Import powershell modules
Import-Module PureStoragePowerShellSDK2
Import-Module dbatools



# Declare all variables
$HyperVHosts       = @('hv_node1.example.com', 'hv_node2.example.com')   # Every host that can see the volumes
$ArrayName         = 'flasharray1.example.com'        # FlashArray FQDN

$SourceVM          = 'source_vm'                      # Not FQDN
$TargetVM          = 'target_vm'                      # Not FQDN
$HelperVM          = 'helper_vm'                      # Not FQDN, not a cluster node
$SourceSQLServer   = 'source_vm.example.com'
$TargetSQLServer   = 'target_vm.example.com'
$Databases         = @('AdventureWorks', 'WideWorldImporters')
$ProtectionGroupName = 'sql-devtest-pg'              # Made by this script the first run and reused, see "Protection group"
$NewNameSuffix     = '_dev'                           # Databases are attached on the target as AdventureWorks_dev, ...
$CloneCsvName      = 'sql-devtest-csv'                # The cluster name of the copied CSV



# Get Credentials - this example assumes the same credential for the Hyper-V hosts, the FlashArray and the VMs
$Credential = Get-Credential -UserName "$env:USERNAME" -Message 'Enter your credential information...'



# Connect to everything
$FlashArray    = Connect-Pfa2Array -Endpoint $ArrayName -Credential $Credential -IgnoreCertificateError
$SourceSql     = Connect-DbaInstance -SqlInstance $SourceSQLServer -TrustServerCertificate
$TargetSql     = Connect-DbaInstance -SqlInstance $TargetSQLServer -TrustServerCertificate

# The host that runs a VM is the one its disks are attached through
function Get-VmHost($Name) {
    $found = $HyperVHosts | Where-Object {
        Invoke-Command -ComputerName $_ -Credential $Credential -ArgumentList $Name -ScriptBlock { param($n) [bool](Get-VM -Name $n -ErrorAction SilentlyContinue) }
    } | Select-Object -First 1
    if (-not $found) { throw "VM $Name was not found on any of the listed Hyper-V hosts." }
    $found
}
$SourceHost = Get-VmHost $SourceVM
$TargetHost = Get-VmHost $TargetVM
$HelperHost = Get-VmHost $HelperVM
"Source VM on $SourceHost, target VM on $TargetHost, helper VM on $HelperHost"



###
# Look up where the database files live

# Every data and log file of the databases, as SQL Server sees them
$DbFiles = Get-DbaDbFile -SqlInstance $SourceSql -Database $Databases
$DbFiles | Select-Object Database, TypeDescription, PhysicalName



# For each drive letter in use, ask Windows on the source VM which disk it is on.  A VHDX disk has no serial number in the guest,
# so take its SCSI port and LUN.  The SCSI ports, in order, are the VM's SCSI controllers 0, 1, 2 ...
$DriveLetters = $DbFiles.PhysicalName | ForEach-Object { $_.Substring(0, 1).ToUpper() } | Select-Object -Unique

$ScsiByDrive = Invoke-Command -ComputerName $SourceVM -Credential $Credential -ArgumentList (, $DriveLetters) -ScriptBlock {
    param($letters)
    $ports = @(Get-CimInstance Win32_DiskDrive | ForEach-Object SCSIPort | Sort-Object -Unique)
    $map = @{}
    foreach ($letter in $letters) {
        $disk  = Get-Partition -DriveLetter $letter | Get-Disk
        $drive = Get-CimInstance Win32_DiskDrive | Where-Object { $_.Index -eq $disk.Number }
        $map[$letter] = "$([array]::IndexOf($ports, $drive.SCSIPort)):$($drive.SCSILogicalUnit)"      # controller:LUN
    }
    $map
}
$ScsiByDrive



# On the host that runs the source VM, find the VHDX file at each controller and LUN, the CSV it is on, and the host disk that is the CSV.
# Every VHDX on the CSVs involved is looked up too, because the whole CSV is copied.
$HostInfo = Invoke-Command -ComputerName $SourceHost -Credential $Credential -ArgumentList $SourceVM, $ScsiByDrive -ScriptBlock {
    param($vmName, $scsi)
    $drives = Get-VMHardDiskDrive -VMName $vmName
    $csvs   = Get-ClusterSharedVolume
    $out    = @{ Vhdx = @{}; Csv = @{} }
    foreach ($letter in $scsi.Keys) {
        $c, $l = $scsi[$letter] -split ':'
        $drive = $drives | Where-Object { $_.ControllerNumber -eq [int]$c -and $_.ControllerLocation -eq [int]$l }
        if (-not $drive.Path) { throw "Drive ${letter}: is not a VHDX disk.  This script is for VHDX disks." }
        $csv = $csvs | Where-Object { $drive.Path -like ($_.SharedVolumeInfo.FriendlyVolumeName + '\*') }
        if (-not $csv) { throw "VHDX $($drive.Path) is not on a CSV." }
        $guid = ($csv | Get-ClusterParameter -Name DiskIdGuid).Value -replace '[{}]'
        $disk = Get-Disk | Where-Object { $null -ne $_.Number -and ($_.Guid -replace '[{}]') -eq $guid }
        $out.Vhdx[$letter] = @{ Path = $drive.Path; CsvName = $csv.Name; CsvRoot = $csv.SharedVolumeInfo.FriendlyVolumeName }
        $out.Csv[$csv.Name] = @{ Root = $csv.SharedVolumeInfo.FriendlyVolumeName; Serial = $disk.SerialNumber.ToUpper() }
    }
    $out
}
$HostInfo.Vhdx.GetEnumerator() | ForEach-Object { "$($_.Key): $($_.Value.Path)" }



# Look up the FlashArray volume of each CSV, and the host group it is connected to
$CsvSerials    = @($HostInfo.Csv.Values | ForEach-Object { $_.Serial } | Select-Object -Unique)
$SourceVolumes = @(Get-Pfa2Volume -Array $FlashArray | Where-Object { $CsvSerials -contains $_.Serial })
if ($SourceVolumes.Count -ne $CsvSerials.Count) { throw 'A CSV is not a FlashArray volume.' }
if ($SourceVolumes.Count -ne 1) { throw 'The databases are on more than one CSV.  This script copies one CSV.  Take the snapshot with a protection group and repeat the clone steps for each CSV.' }

# NOTE: do not pipe FlashArray cmdlets into Select-Object -First.  In Windows PowerShell 5.1 it can end the whole script silently.
$Connections   = @(Get-Pfa2Connection -Array $FlashArray -VolumeNames $SourceVolumes[0].Name | Where-Object { $_.HostGroup.Name })
$FAHostGroup   = $Connections[0].HostGroup.Name
"Source volume: $($SourceVolumes[0].Name), connected to host group $FAHostGroup"



###
# Remove the previous copy
# The copy from the previous run is the volume called <source volume>-devtest and the CSV called $CloneCsvName.  If they are there, they are
# removed in the reverse order of how they were made.  On the first run there is nothing to remove.

$PreviousVolume = @(Get-Pfa2Volume -Array $FlashArray | Where-Object { $_.Name -eq "$($SourceVolumes[0].Name)-devtest" -and -not $_.Destroyed })

if ($PreviousVolume.Count -gt 0) {
    # Drop the dev databases on the target.  Remove-DbaDatabase closes any open sessions first.
    Get-DbaDatabase -SqlInstance $TargetSql -Database ($Databases | ForEach-Object { "$_$NewNameSuffix" }) | Remove-DbaDatabase -Confirm:$false -EnableException

    # The copied VHDX files attached to the target VM are the ones on the old CSV.  Find their controllers and LUNs.
    $OldScsi = @(Invoke-Command -ComputerName $TargetHost -Credential $Credential -ArgumentList $TargetVM, $CloneCsvName -ScriptBlock {
        param($vmName, $csvName)
        $csv = Get-ClusterSharedVolume -Name $csvName -ErrorAction SilentlyContinue
        if ($csv) {
            $root = $csv.SharedVolumeInfo.FriendlyVolumeName
            Get-VMHardDiskDrive -VMName $vmName | Where-Object { $_.Path -like "$root\*" } | ForEach-Object { "$($_.ControllerNumber):$($_.ControllerLocation)" }
        }
    })

    # Offline those disks in Windows.
    if ($OldScsi.Count -gt 0) {
        Invoke-Command -ComputerName $TargetVM -Credential $Credential -ArgumentList (, $OldScsi) -ScriptBlock {
            param($scsi)
            $ports = @(Get-CimInstance Win32_DiskDrive | ForEach-Object SCSIPort | Sort-Object -Unique)
            foreach ($position in $scsi) {
                $c, $l = $position -split ':'
                $drive = Get-CimInstance Win32_DiskDrive | Where-Object { $_.SCSIPort -eq $ports[[int]$c] -and $_.SCSILogicalUnit -eq [int]$l }
                Set-Disk -Number $drive.Index -IsOffline $true
            }
        }
    }

    # Detach the old copy's VHDX files from the target VM, then remove the old CSV and its cluster disk
    Invoke-Command -ComputerName $TargetHost -Credential $Credential -ArgumentList $TargetVM, $CloneCsvName -ScriptBlock {
        param($vmName, $csvName)
        $csv = Get-ClusterSharedVolume -Name $csvName -ErrorAction SilentlyContinue
        if ($csv) {
            $root = $csv.SharedVolumeInfo.FriendlyVolumeName
            Get-VMHardDiskDrive -VMName $vmName | Where-Object { $_.Path -like "$root\*" } | Remove-VMHardDiskDrive
            Remove-ClusterSharedVolume -Name $csvName | Out-Null
            Remove-ClusterResource -Name $csvName -Force | Out-Null
        }
    }

    # On the FlashArray, disconnect and destroy the old clone.  It is eradicated at once, because a refresh that left every
    # old copy for the eradication period would keep a lot of space in use.
    foreach ($Old in $PreviousVolume) {
        Remove-Pfa2Connection -Array $FlashArray -HostGroupNames $FAHostGroup -VolumeNames $Old.Name
        Remove-Pfa2Volume -Array $FlashArray -Name $Old.Name
        Remove-Pfa2Volume -Array $FlashArray -Name $Old.Name -Eradicate -Confirm:$false
    }

    # The previous run's protection group snapshots.  The protection group itself stays, the next run reuses it.
    foreach ($OldSnapshot in @(Get-Pfa2ProtectionGroupSnapshot -Array $FlashArray -SourceName $ProtectionGroupName | Where-Object { $_.Suffix -like 'devtest-*' -and -not $_.Destroyed })) {
        Remove-Pfa2ProtectionGroupSnapshot -Array $FlashArray -Name $OldSnapshot.Name
        Remove-Pfa2ProtectionGroupSnapshot -Array $FlashArray -Name $OldSnapshot.Name -Eradicate -Confirm:$false
    }

    # Rescan so the hosts forget the removed volume
    foreach ($HyperVHost in $HyperVHosts) {
        Invoke-Command -ComputerName $HyperVHost -Credential $Credential -ScriptBlock { Update-HostStorageCache }
    }
}



###
# Protection group
# A protection group snapshot snapshots every volume in the group at the same moment.  This section makes the group the first time and
# leaves it in place for the runs after.  If you already have a protection group that holds this volume, comment out this section and set
# $ProtectionGroupName to that group.  Every volume in the group is snapshotted, not only the source volume.

if (-not @(Get-Pfa2ProtectionGroup -Array $FlashArray -Filter "name='$ProtectionGroupName'")) {
    New-Pfa2ProtectionGroup -Array $FlashArray -Name $ProtectionGroupName
    New-Pfa2ProtectionGroupVolume -Array $FlashArray -GroupName $ProtectionGroupName -MemberName $SourceVolumes.Name
}



###
# Snapshot and clone

# Take a crash-consistent snapshot of the protection group.  The source database stays online.
$Stamp      = (Get-Date).ToString('yyyyMMdd-HHmmss')
$PgSnapshot = New-Pfa2ProtectionGroupSnapshot -Array $FlashArray -SourceName $ProtectionGroupName -Suffix "devtest-$Stamp"

# The protection group snapshot holds one snapshot per volume, named <group>.<suffix>.<volume>.
$Snapshot   = Get-Pfa2VolumeSnapshot -Array $FlashArray -Name "$($PgSnapshot.Name).$($SourceVolumes[0].Name)"
$Snapshot | Select-Object Name, Created



# Create a new volume from the snapshot and present it to the Hyper-V hosts
$CloneName   = "$($SourceVolumes[0].Name)-devtest"
$Clone       = New-Pfa2Volume -Array $FlashArray -Name $CloneName -SourceName $Snapshot.Name
New-Pfa2Connection -Array $FlashArray -HostGroupNames $FAHostGroup -VolumeNames $CloneName
$CloneSerial = $Clone.Serial.ToUpper()

# Every Hyper-V host must see the new volume, so a rescan is needed on each.
# The new disk can take a while to appear on each host.  Wait until it is listed on every host, running this until it is, then continue.
foreach ($HyperVHost in $HyperVHosts) {
    Invoke-Command -ComputerName $HyperVHost -Credential $Credential -ScriptBlock { Update-HostStorageCache; Get-Disk | Where-Object { $null -ne $_.Number } | Select-Object Number, SerialNumber, IsOffline, Size }
}



###
# Give the clone a new disk identity, using the helper VM

# The clone has the same GPT disk GUID as the original CSV, and the cluster treats it as the original.  The hosts cannot change the GUID.
# Attach the clone to the helper VM as a physical disk (it has to be offline on the host first), change the GUID there, and detach it.
Invoke-Command -ComputerName $HelperHost -Credential $Credential -ArgumentList $HelperVM, $CloneSerial -ScriptBlock {
    param($vmName, $serial)
    $disk = Get-Disk | Where-Object { $null -ne $_.Number -and "$($_.SerialNumber)".ToUpper() -eq $serial }
    Set-Disk -Number $disk.Number -IsOffline $true
    Add-VMHardDiskDrive -VMName $vmName -ControllerType SCSI -DiskNumber $disk.Number
}

# The clone can take a while to appear in the helper VM.  Wait until it is listed, running this until it is, then continue.
Invoke-Command -ComputerName $HelperVM -Credential $Credential -ScriptBlock { Update-HostStorageCache; Get-Disk | Select-Object Number, SerialNumber, IsOffline, Size }

Invoke-Command -ComputerName $HelperVM -Credential $Credential -ArgumentList $CloneSerial -ScriptBlock {
    param($serial)
    Update-HostStorageCache
    $disk = Get-Disk | Where-Object { "$($_.SerialNumber)".ToUpper() -eq $serial }
    # Online and writable with Set-Disk.  diskpart changes the GUID, which Set-Disk cannot.  Then the disk goes back offline.
    Set-Disk -Number $disk.Number -IsOffline $false
    Set-Disk -Number $disk.Number -IsReadOnly $false
    Set-Content -Path "$env:TEMP\newguid.txt" -Value "select disk $($disk.Number)`r`nuniqueid disk id=$([guid]::NewGuid())"
    diskpart /s "$env:TEMP\newguid.txt" | Out-Null
    Set-Disk -Number $disk.Number -IsOffline $true
}

Invoke-Command -ComputerName $HelperHost -Credential $Credential -ArgumentList $HelperVM, $CloneSerial -ScriptBlock {
    param($vmName, $serial)
    $disk = Get-Disk | Where-Object { $null -ne $_.Number -and "$($_.SerialNumber)".ToUpper() -eq $serial }
    Get-VMHardDiskDrive -VMName $vmName | Where-Object { $_.DiskNumber -eq $disk.Number } | Remove-VMHardDiskDrive
}



###
# Add the clone to the cluster as a new CSV

# The host that attached the clone to the helper VM has seen the new GUID, so add the disk from that host.  Refresh its view of the disk first.
$CloneCsv = Invoke-Command -ComputerName $HelperHost -Credential $Credential -ArgumentList $CloneSerial, $CloneCsvName -ScriptBlock {
    param($serial, $csvName)
    Update-HostStorageCache
    $disk = Get-Disk | Where-Object { $null -ne $_.Number -and "$($_.SerialNumber)".ToUpper() -eq $serial }
    $disk | Update-Disk
    $clusterDisk = $disk | Add-ClusterDisk
    $clusterDisk.Name = $csvName
    $csv = Add-ClusterSharedVolume -Name $csvName
    @{ Name = $csv.Name; Root = $csv.SharedVolumeInfo.FriendlyVolumeName }
}
"Copied CSV $($CloneCsv.Name) is at $($CloneCsv.Root)"



###
# Attach the copied VHDX files to the target VM

# Each copy has the same path as its original, relative to the CSV.  Add each to the target VM and note its SCSI controller and LUN.
$TargetScsi = Invoke-Command -ComputerName $TargetHost -Credential $Credential -ArgumentList $TargetVM, $HostInfo.Vhdx, $CloneCsv.Root -ScriptBlock {
    param($vmName, $vhdx, $cloneRoot)
    $out = @{}
    foreach ($letter in $vhdx.Keys) {
        $relative = $vhdx[$letter].Path.Substring($vhdx[$letter].CsvRoot.Length)
        Add-VMHardDiskDrive -VMName $vmName -ControllerType SCSI -Path ($cloneRoot + $relative)
        $added = Get-VMHardDiskDrive -VMName $vmName | Where-Object { $_.Path -eq ($cloneRoot + $relative) }
        $out[$letter] = "$($added.ControllerNumber):$($added.ControllerLocation)"
    }
    $out
}
$TargetScsi



# The copies arrive in Windows with the drive letters of the originals if those letters are free.  Find each one by its SCSI controller and LUN,
# online it and make it writable, and read back the drive letter.
# The copies can take a while to appear in Windows.  Wait until every new disk is listed, running this until it is, then continue.
Invoke-Command -ComputerName $TargetVM -Credential $Credential -ScriptBlock { Update-HostStorageCache; Get-Disk | Select-Object Number, SerialNumber, IsOffline, Size }

$TargetDriveByDrive = Invoke-Command -ComputerName $TargetVM -Credential $Credential -ArgumentList $TargetScsi -ScriptBlock {
    param($scsi)
    Update-HostStorageCache
    $ports = @(Get-CimInstance Win32_DiskDrive | ForEach-Object SCSIPort | Sort-Object -Unique)
    $result = @{}
    foreach ($letter in $scsi.Keys) {
        $c, $l = $scsi[$letter] -split ':'
        $drive = Get-CimInstance Win32_DiskDrive | Where-Object { $_.SCSIPort -eq $ports[[int]$c] -and $_.SCSILogicalUnit -eq [int]$l }
        Set-Disk -Number $drive.Index -IsOffline $false
        Set-Disk -Number $drive.Index -IsReadOnly $false
        $partition = Get-Partition -DiskNumber $drive.Index | Where-Object Type -eq 'Basic' | Select-Object -First 1
        if (-not $partition.DriveLetter) {
            Add-PartitionAccessPath -DiskNumber $drive.Index -PartitionNumber $partition.PartitionNumber -AssignDriveLetter
            $partition = Get-Partition -DiskNumber $drive.Index -PartitionNumber $partition.PartitionNumber
        }
        $result[$letter] = "$($partition.DriveLetter)"
    }
    $result
}
$TargetDriveByDrive



###
# Attach the databases on the target SQL Server

# Each file keeps its path, with the drive letter swapped for the letter the copy got on the target VM
foreach ($Database in $Databases) {
    $Files = $DbFiles | Where-Object { $_.Database -eq $Database } | ForEach-Object {
        $OldLetter = $_.PhysicalName.Substring(0, 1).ToUpper()
        "(FILENAME = N'$($TargetDriveByDrive[$OldLetter])$($_.PhysicalName.Substring(1))')"
    }
    $Query = "CREATE DATABASE [$Database$NewNameSuffix] ON $($Files -join ', ') FOR ATTACH"
    Invoke-DbaQuery -EnableException -SqlInstance $TargetSql -Database master -Query $Query
}



###
# The databases are online on the target after crash recovery.  Check them.
Get-DbaDbState -SqlInstance $TargetSql -Database ($Databases | ForEach-Object { "$_$NewNameSuffix" })



Disconnect-Pfa2Array -Array $FlashArray
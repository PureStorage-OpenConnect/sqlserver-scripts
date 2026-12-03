##############################################################################################################################
# VHDX Availability Group Seeding
#
# Scenario:
#    Two SQL Server VMs (primary and secondary replica) keep their database files on VHDX disks.  On the primary the VHDX files live on a
#    Cluster Shared Volume (CSV), and the CSV is one FlashArray volume.  You want to add a large database to an existing availability
#    group without streaming it over the network.
#
#    This script seeds the secondary from a FlashArray snapshot.  On the primary it freezes the databases using SQL Server's T-SQL
#    snapshot backup feature, takes one snapshot of the FlashArray volume that holds the VHDX files and releases the freeze with a
#    metadata-only backup.  The snapshot is cloned as a new volume and added to the cluster as a temporary CSV.  The VHDX files the
#    databases use are copied from the temporary CSV onto the secondary's own storage, and the temporary CSV and volume are removed, so the
#    secondary does not depend on the clone.  Each copied VHDX gets a new GPT disk GUID before the secondary sees it (the replicas are
#    nodes of one failover cluster, and a cluster node does not mount a disk whose identity matches a disk on another node), and is
#    attached to the secondary VM with the same drive letter the primary uses.  The databases are restored on the secondary WITH
#    METADATA_ONLY and NORECOVERY, one log backup bridges the gap between the snapshot and now, and the databases are added to the group.
#
#    The clone has the same GPT disk GUID as the primary's CSV, and the cluster treats it as the original.  The Hyper-V hosts cannot change
#    that GUID.  A helper VM that is NOT a cluster node can.  The script uses the helper twice: it attaches the clone to the helper as a
#    physical disk to change the GUID of the CSV, and it attaches each copied VHDX to the helper to change the GUID of the disk inside it.
#
#    A snapshot covers the whole CSV volume, so the clone holds every VHDX that is on it, not only the ones that hold the databases.
#    Only the VHDX files the databases use are copied and attached to the secondary VM.
#
#    You name the VMs, the availability group, the databases, the Hyper-V hosts and the FlashArray.  The script works out the rest by lookup:
#    database files -> Windows drive -> guest disk SCSI LUN -> VHDX file on the host -> CSV -> host disk serial number
#    (it is the FlashArray volume's serial number) -> FlashArray volume -> FlashArray host group.
#    A VHDX disk has no serial number inside the guest, so the SCSI controller and LUN are the link to the VHDX file.
#
# Prerequisites:
#    1. PowerShell modules: dbatools and PureStoragePowerShellSDK2.  The Hyper-V and cluster cmdlets run on the Hyper-V hosts.
#    2. SQL Server 2022 or later on both replicas.  The availability group exists and both instances are replicas.
#    3. The databases are online on the primary in FULL recovery and their files are on VHDX disks on a CSV that is a FlashArray volume.
#       The databases are not yet in the availability group and do not exist on the secondary.
#    4. A share both SQL Servers can reach, for the metadata backup files and one small log backup per database.
#    5. PowerShell remoting (WinRM) to the Hyper-V hosts and to all three VMs.  All three VMs run on the listed hosts.
#    6. A helper VM that is not a node of the cluster, with free SCSI slots.
#    7. Multipath I/O in the VMs must not claim pass-through disks, because the helper sees the clone as a physical disk.  A pass-through
#       disk has one path on a virtual bus, and an MPIO claim for 'PURE FlashArray' hides it (event 47 from mpio).  Remove that claim
#       with Remove-MSDSMSupportedHw if it is there.
#    8. The secondary VM has free SCSI slots, and it can use the same drive letters as the primary.  A folder on storage the secondary
#       uses ($SecondaryVhdxFolder) receives the seeded VHDX files, and has room for every VHDX the databases use.
#    9. Database files are on drive letters (this script is written for drive letters and does not handle mount points).
#
# Usage Notes:
#    SUSPEND_FOR_SNAPSHOT_BACKUP is tied to the SQL Server session.  The freeze and the metadata backup must run in the SAME session, so
#    the primary uses a persistent, non-pooled dbatools connection.
#
#    The snapshot must be application-consistent.  A crash-consistent snapshot (no freeze, so no metadata backup) cannot seed a group:
#    there is nothing to restore WITH METADATA_ONLY, and attaching the copied files with FOR ATTACH runs crash recovery and brings the
#    database online, so it cannot take a log restore or join the group, which both need it to be in the RESTORING state.
#    A copy-only snapshot (SUSPEND_FOR_SNAPSHOT_BACKUP = ON (MODE = COPY_ONLY)) seeds the group the same way and leaves the differential
#    base alone.  Start the log chain with a regular full backup first.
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
$HyperVHosts          = @('hv_node1.example.com', 'hv_node2.example.com')   # Every host that can see the volumes
$ArrayName            = 'flasharray1.example.com'      # FlashArray FQDN

$PrimaryVM            = 'primary_vm'                   # Not FQDN
$SecondaryVM          = 'secondary_vm'                 # Not FQDN
$HelperVM             = 'helper_vm'                    # Not FQDN, not a cluster node
$PrimarySQLServer     = 'primary_vm.example.com'
$SecondarySQLServer   = 'secondary_vm.example.com'
$AgName               = 'ag1'                          # The availability group
$Databases            = @('AdventureWorks', 'WideWorldImporters')
$ProtectionGroupName  = 'sql-seed-pg'                   # Made by this script the first run and reused, see "Protection group"
$BackupShare          = '\\fileserver\share\ag-seeding'   # Metadata backups and the log backups
$CloneCsvName         = 'sql-seed-csv'                 # The cluster name of the temporary CSV
$SecondaryVhdxFolder  = 'C:\ClusterStorage\Volume2\secondary_vm-seed'   # Where the seeded VHDX files end up, on storage the secondary uses



# Get Credentials - this example assumes the same credential for the Hyper-V hosts, the FlashArray and the VMs
$Credential = Get-Credential -UserName "$env:USERNAME" -Message 'Enter your credential information...'



# Connect to everything
$FlashArray        = Connect-Pfa2Array -Endpoint $ArrayName -Credential $Credential -IgnoreCertificateError
$PrimarySql        = Connect-DbaInstance -SqlInstance $PrimarySQLServer -TrustServerCertificate -NonPooledConnection   # persistent, for the freeze
$SecondarySql      = Connect-DbaInstance -SqlInstance $SecondarySQLServer -TrustServerCertificate

# The host that runs a VM is the one its disks are attached through
function Get-VmHost($Name) {
    $found = $HyperVHosts | Where-Object {
        Invoke-Command -ComputerName $_ -Credential $Credential -ArgumentList $Name -ScriptBlock { param($n) [bool](Get-VM -Name $n -ErrorAction SilentlyContinue) }
    } | Select-Object -First 1
    if (-not $found) { throw "VM $Name was not found on any of the listed Hyper-V hosts." }
    $found
}
$PrimaryHost   = Get-VmHost $PrimaryVM
$SecondaryHost = Get-VmHost $SecondaryVM
$HelperHost    = Get-VmHost $HelperVM
"Primary VM on $PrimaryHost, secondary VM on $SecondaryHost, helper VM on $HelperHost"

# Two lookups.  A VHDX disk has no serial number in the guest, so take its SCSI port and LUN.  The SCSI ports, in order,
# are the VM's SCSI controllers 0, 1, 2 ...  WMI is asked, not Get-Partition: on a failover cluster node Get-Partition -DriveLetter can return
# the OTHER node's partition when both nodes use the same letter, and the WMI classes only see this machine's own disks.
$ScsiLookup = {
    param($letters)
    $ports = @(Get-CimInstance Win32_DiskDrive | ForEach-Object SCSIPort | Sort-Object -Unique)
    $map = @{}
    foreach ($letter in $letters) {
        $drive = Get-CimInstance -Query "ASSOCIATORS OF {Win32_LogicalDisk.DeviceID='${letter}:'} WHERE AssocClass=Win32_LogicalDiskToPartition" | ForEach-Object { Get-CimInstance -Query "ASSOCIATORS OF {Win32_DiskPartition.DeviceID='$($_.DeviceID)'} WHERE AssocClass=Win32_DiskDriveToDiskPartition" }
        if ($drive) { $map[$letter] = "$([array]::IndexOf($ports, $drive.SCSIPort)):$($drive.SCSILogicalUnit)" }      # controller:LUN
    }
    $map
}
$VhdxLookup = {
    param($vmName, $scsi)
    $drives = Get-VMHardDiskDrive -VMName $vmName
    $csvs   = Get-ClusterSharedVolume
    $out    = @{}
    foreach ($letter in $scsi.Keys) {
        $c, $l = $scsi[$letter] -split ':'
        $drive = $drives | Where-Object { $_.ControllerNumber -eq [int]$c -and $_.ControllerLocation -eq [int]$l }
        if (-not $drive.Path) { throw "Drive ${letter}: is not a VHDX disk.  This script is for VHDX disks." }
        $csv = $csvs | Where-Object { $drive.Path -like ($_.SharedVolumeInfo.FriendlyVolumeName + '\*') }
        $info = @{ Path = $drive.Path; Controller = [int]$c; Lun = [int]$l }
        if ($csv) {
            $guid = ($csv | Get-ClusterParameter -Name DiskIdGuid).Value -replace '[{}]'
            $disk = Get-Disk | Where-Object { $null -ne $_.Number -and ($_.Guid -replace '[{}]') -eq $guid }
            $info.CsvRoot = $csv.SharedVolumeInfo.FriendlyVolumeName
            $info.Serial  = $disk.SerialNumber.ToUpper()
        }
        $out[$letter] = $info
    }
    $out
}



###
# Look up where the database files live on the primary

$DbFiles = Get-DbaDbFile -SqlInstance $PrimarySql -Database $Databases
$DbFiles | Select-Object Database, TypeDescription, PhysicalName

$DriveLetters = $DbFiles.PhysicalName | ForEach-Object { $_.Substring(0, 1).ToUpper() } | Select-Object -Unique
$ScsiByDrive  = Invoke-Command -ComputerName $PrimaryVM -Credential $Credential -ArgumentList (, $DriveLetters) -ScriptBlock $ScsiLookup
$ScsiByDrive

# The VHDX file at each controller and LUN on the host that runs the primary, the CSV it is on, and the host disk that is the CSV
$PrimaryVhdx = Invoke-Command -ComputerName $PrimaryHost -Credential $Credential -ArgumentList $PrimaryVM, $ScsiByDrive -ScriptBlock $VhdxLookup
$PrimaryVhdx.GetEnumerator() | ForEach-Object { "$($_.Key): $($_.Value.Path)" }
foreach ($Entry in $PrimaryVhdx.Values) { if (-not $Entry.CsvRoot) { throw "VHDX $($Entry.Path) is not on a CSV." } }

# Look up the FlashArray volume of the CSV, and the host group it is connected to
$CsvSerials   = @($PrimaryVhdx.Values | ForEach-Object { $_.Serial } | Select-Object -Unique)
$SourceVolumes = @(Get-Pfa2Volume -Array $FlashArray | Where-Object { $CsvSerials -contains $_.Serial -and -not $_.Destroyed })
if ($SourceVolumes.Count -ne $CsvSerials.Count) { throw 'A CSV is not a FlashArray volume.' }
if ($SourceVolumes.Count -ne 1) { throw 'The databases are on more than one CSV.  This script copies one CSV.' }

# NOTE: do not pipe FlashArray cmdlets into Select-Object -First.  In Windows PowerShell 5.1 it can end the whole script silently.
$Connections = @(Get-Pfa2Connection -Array $FlashArray -VolumeNames $SourceVolumes[0].Name | Where-Object { $_.HostGroup.Name })
$FAHostGroup = $Connections[0].HostGroup.Name
"Source volume: $($SourceVolumes[0].Name), connected to host group $FAHostGroup"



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
# Take the application-consistent snapshot on the primary

# A manual checkpoint just before the freeze leaves little for the freeze to flush, so the databases stay suspended for less time.
foreach ($Database in $Databases) {
    Invoke-DbaQuery -EnableException -SqlInstance $PrimarySql -Database $Database -Query 'CHECKPOINT'
}

# Freeze every database for write IO.  Each stays frozen until its metadata backup below.
foreach ($Database in $Databases) {
    Invoke-DbaQuery -EnableException -SqlInstance $PrimarySql -Database master -Query "ALTER DATABASE [$Database] SET SUSPEND_FOR_SNAPSHOT_BACKUP = ON"
}



# Take a snapshot of the protection group while the databases are frozen
$Stamp      = (Get-Date).ToString('yyyyMMdd-HHmmss')
$PgSnapshot = New-Pfa2ProtectionGroupSnapshot -Array $FlashArray -SourceName $ProtectionGroupName -Suffix "seed-$Stamp"

# The protection group snapshot holds one snapshot per volume, named <group>.<suffix>.<volume>.
$Snapshot   = Get-Pfa2VolumeSnapshot -Array $FlashArray -Name "$($PgSnapshot.Name).$($SourceVolumes[0].Name)"
$Snapshot | Select-Object Name, Created



# Write a metadata-only backup of each database.  This releases the freeze.
# MEDIADESCRIPTION records the snapshot name and array.  Keep the file names, the secondary restores from them below.
$BackupFiles = @{}
foreach ($Database in $Databases) {
    $BackupFiles[$Database] = "$BackupShare\${Database}_$(Get-Date -Format FileDateTime).bkm"
    $Query = "BACKUP DATABASE [$Database] TO DISK = '$($BackupFiles[$Database])' WITH METADATA_ONLY, MEDIADESCRIPTION = '$($Snapshot.Name)|$($FlashArray.ArrayName)'"
    Invoke-DbaQuery -EnableException -SqlInstance $PrimarySql -Database master -Query $Query
}



###
# Clone the snapshot, give the clone a new disk identity through the helper VM, and add it to the cluster as a temporary CSV

$CloneName   = "$($SourceVolumes[0].Name)-seed"
$Clone       = New-Pfa2Volume -Array $FlashArray -Name $CloneName -SourceName $Snapshot.Name
New-Pfa2Connection -Array $FlashArray -HostGroupNames $FAHostGroup -VolumeNames $CloneName
$CloneSerial = $Clone.Serial.ToUpper()

# Every Hyper-V host must see the new volume, so a rescan is needed on each.
# The new disk can take a while to appear on each host.  Wait until it is listed on every host, running this until it is, then continue.
foreach ($HyperVHost in $HyperVHosts) {
    Invoke-Command -ComputerName $HyperVHost -Credential $Credential -ScriptBlock { Update-HostStorageCache; Get-Disk | Where-Object { $null -ne $_.Number } | Select-Object Number, SerialNumber, IsOffline, Size }
}

# The clone has the same GPT disk GUID as the primary's CSV.  Attach it to the helper VM as a physical disk (it has to be offline on the
# host first), change the GUID there, and detach it.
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
"Temporary CSV $($CloneCsv.Name) is at $($CloneCsv.Root)"



###
# Copy the VHDX files onto the secondary's own storage, then remove the temporary CSV and volume
# These are plain file copies from the temporary CSV into a folder on storage the secondary uses.  Afterwards the secondary does not depend
# on the clone, so the temporary CSV and volume are removed at once.

$CopiesOnSecondaryStorage = Invoke-Command -ComputerName $SecondaryHost -Credential $Credential -ArgumentList $PrimaryVhdx, $CloneCsv.Root, $SecondaryVhdxFolder -ScriptBlock {
    param($vhdx, $cloneRoot, $folder)
    New-Item -ItemType Directory -Force $folder | Out-Null
    $out = @{}
    foreach ($letter in $vhdx.Keys) {
        $source = $cloneRoot + $vhdx[$letter].Path.Substring($vhdx[$letter].CsvRoot.Length)
        $target = Join-Path $folder (Split-Path $source -Leaf)
        Copy-Item -Path $source -Destination $target
        $out[$letter] = $target
    }
    $out
}
$CopiesOnSecondaryStorage.GetEnumerator() | ForEach-Object { "$($_.Key): $($_.Value)" }

Invoke-Command -ComputerName $HelperHost -Credential $Credential -ArgumentList $CloneCsvName -ScriptBlock {
    param($csvName)
    Remove-ClusterSharedVolume -Name $csvName | Out-Null
    Remove-ClusterResource -Name $csvName -Force | Out-Null
}

# On the FlashArray, disconnect and destroy the clone.  It is eradicated at once, so the same clone name can be used again.
Remove-Pfa2Connection -Array $FlashArray -HostGroupNames $FAHostGroup -VolumeNames $CloneName
Remove-Pfa2Volume -Array $FlashArray -Name $CloneName
Remove-Pfa2Volume -Array $FlashArray -Name $CloneName -Eradicate -Confirm:$false



###
# Give each copied VHDX a new disk GUID, using the helper VM
# The replicas are nodes of one failover cluster, and a cluster node does not mount a disk whose identity matches a disk on another node.
# So the GUID of the disk inside each copy is changed before the secondary sees it.  The helper is not a cluster node.

$Copies = $CopiesOnSecondaryStorage

$HelperBefore = @(Invoke-Command -ComputerName $HelperVM -Credential $Credential -ScriptBlock { (Get-Disk).Number })
Invoke-Command -ComputerName $HelperHost -Credential $Credential -ArgumentList $HelperVM, @($Copies.Values) -ScriptBlock {
    param($vmName, $paths)
    foreach ($path in $paths) { Add-VMHardDiskDrive -VMName $vmName -ControllerType SCSI -Path $path }
}

# The copied disks can take a while to appear in the helper VM.  Wait until every new disk is listed, running this until it is, then continue.
Invoke-Command -ComputerName $HelperVM -Credential $Credential -ScriptBlock { Update-HostStorageCache; Get-Disk | Select-Object Number, SerialNumber, IsOffline, Size }

Invoke-Command -ComputerName $HelperVM -Credential $Credential -ArgumentList (, $HelperBefore) -ScriptBlock {
    param($before)
    Update-HostStorageCache
    foreach ($disk in @(Get-Disk | Where-Object { $before -notcontains $_.Number })) {
        # Online and writable with Set-Disk.  diskpart changes the GUID, which Set-Disk cannot.  Then the disk goes back offline.
        Set-Disk -Number $disk.Number -IsOffline $false
        Set-Disk -Number $disk.Number -IsReadOnly $false
        Set-Content -Path "$env:TEMP\newguid.txt" -Value "select disk $($disk.Number)`r`nuniqueid disk id=$([guid]::NewGuid())"
        diskpart /s "$env:TEMP\newguid.txt" | Out-Null
        Set-Disk -Number $disk.Number -IsOffline $true
    }
}
Invoke-Command -ComputerName $HelperHost -Credential $Credential -ArgumentList $HelperVM, $SecondaryVhdxFolder -ScriptBlock {
    param($vmName, $root)
    Get-VMHardDiskDrive -VMName $vmName | Where-Object { $_.Path -like "$root\*" } | Remove-VMHardDiskDrive
}



###
# Attach the copies to the secondary VM, online them, and give each the SAME drive letter its original has on the primary
# The partition must get the original's drive letter, because the metadata restore below looks for the files at their original paths.

$SecondaryScsi = Invoke-Command -ComputerName $SecondaryHost -Credential $Credential -ArgumentList $SecondaryVM, $Copies -ScriptBlock {
    param($vmName, $copies)
    $out = @{}
    foreach ($letter in $copies.Keys) {
        Add-VMHardDiskDrive -VMName $vmName -ControllerType SCSI -Path $copies[$letter]
        $added = Get-VMHardDiskDrive -VMName $vmName | Where-Object { $_.Path -eq $copies[$letter] }
        $out[$letter] = "$($added.ControllerNumber):$($added.ControllerLocation)"
    }
    $out
}
$SecondaryScsi

# The copies can take a while to appear in Windows.  Wait until every new disk is listed, running this until it is, then continue.
Invoke-Command -ComputerName $SecondaryVM -Credential $Credential -ScriptBlock { Update-HostStorageCache; Get-Disk | Where-Object { $null -ne $_.Number } | Select-Object Number, SerialNumber, IsOffline, Size }

Invoke-Command -ComputerName $SecondaryVM -Credential $Credential -ArgumentList $SecondaryScsi -ScriptBlock {
    param($scsi)
    Update-HostStorageCache
    $ports = @(Get-CimInstance Win32_DiskDrive | ForEach-Object SCSIPort | Sort-Object -Unique)
    foreach ($letter in $scsi.Keys) {
        $c, $l = $scsi[$letter] -split ':'
        $drive = Get-CimInstance Win32_DiskDrive | Where-Object { $_.SCSIPort -eq $ports[[int]$c] -and $_.SCSILogicalUnit -eq [int]$l }
        # diskpart only touches this machine's own disks.  Set-Disk goes through the clustered storage subsystem on a failover cluster node,
        # and a copy of a disk has the same ID as the original on the other node, so Set-Disk can take the OTHER node's disk offline.
        Set-Content -Path "$env:TEMP\online.txt" -Value "select disk $($drive.Index)`r`nattributes disk clear readonly`r`nonline disk"
        diskpart /s "$env:TEMP\online.txt" | Out-Null
        $partition = Get-Partition -DiskNumber $drive.Index | Where-Object Type -eq 'Basic' | Select-Object -First 1
        if ("$($partition.DriveLetter)" -ne $letter) { Set-Partition -DiskNumber $drive.Index -PartitionNumber $partition.PartitionNumber -NewDriveLetter $letter }
    }
}



###
# Seed the secondary

# Restore each database with METADATA_ONLY: the files are already in place from the snapshot.  NORECOVERY leaves it RESTORING.
foreach ($Database in $Databases) {
    $Query = "RESTORE DATABASE [$Database] FROM DISK = '$($BackupFiles[$Database])' WITH METADATA_ONLY, REPLACE, NORECOVERY"
    Invoke-DbaQuery -EnableException -SqlInstance $SecondarySql -Database master -Query $Query
}



# Take a log backup on the primary and restore it on the secondary.  This bridges the time since the snapshot.
foreach ($Database in $Databases) {
    $LogFile = "$BackupShare\$Database-seed-$(Get-Date -Format FileDateTime).trn"
    Invoke-DbaQuery -EnableException -SqlInstance $PrimarySql -Database master -Query "BACKUP LOG [$Database] TO DISK = '$LogFile' WITH FORMAT, INIT"
    Invoke-DbaQuery -EnableException -SqlInstance $SecondarySql -Database master -Query "RESTORE LOG [$Database] FROM DISK = '$LogFile' WITH NORECOVERY"
}



# Add the databases to the availability group on the primary, then join them on the secondary
foreach ($Database in $Databases) {
    Invoke-DbaQuery -EnableException -SqlInstance $PrimarySql -Database master -Query "ALTER AVAILABILITY GROUP [$AgName] ADD DATABASE [$Database]"
    Invoke-DbaQuery -EnableException -SqlInstance $SecondarySql -Database master -Query "ALTER DATABASE [$Database] SET HADR AVAILABILITY GROUP = [$AgName]"
}



# Check the group: the SynchronizationState should become Synchronized
# It can take a few seconds to show Synchronized.  Run this until every database does.
Get-DbaAgDatabase -SqlInstance $PrimarySql -AvailabilityGroup $AgName | Select-Object Name, SynchronizationState, IsSuspended



Disconnect-Pfa2Array -Array $FlashArray

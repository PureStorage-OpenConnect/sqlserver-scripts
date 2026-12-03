##############################################################################################################################
# Pass-through Dev Test Refresh
#
# Scenario:
#    A production SQL Server VM (the source) keeps its database files on pass-through (physical) disks, each of which is a FlashArray
#    volume.  A non-production SQL Server VM (the target) needs a fresh copy of those databases on a schedule, for example every
#    night.  This script can be run again and again.  Each run removes the copy the previous run made and makes a new one.
#
#    A run takes one crash-consistent snapshot of every source volume, clones each as a new volume, presents the clones to the Hyper-V
#    hosts, attaches them to the target VM as physical disks and attaches the databases there.  The source stays online.  SQL Server write IO is
#    NOT frozen, so each database on the target performs crash recovery when it is attached.
#
#    The copy is easy to find next time because it has stable names: each clone volume is called <source volume>-devtest, the
#    databases are called <database><suffix>, and the snapshots have a "devtest-" suffix.  The previous copy is removed first, in an
#    order that leaves no stale disk, path, volume or snapshot behind.
#
#    You only name the VMs, the databases, the Hyper-V hosts and the FlashArray.  The script works out the rest by lookup:
#    database files -> Windows drive -> Windows disk serial number (it is the FlashArray volume's serial number)
#    -> FlashArray volume -> FlashArray host group.
#
# Prerequisites:
#    1. PowerShell modules: dbatools and PureStoragePowerShellSDK2.  The Hyper-V cmdlets run on the Hyper-V hosts.
#    2. PowerShell remoting (WinRM) to the Hyper-V hosts and to both VMs, and a SQL Server login that can attach and drop databases on the target.
#    3. Every disk that holds the listed databases is a FlashArray volume attached to the source VM as a physical disk.
#    4. The target VM is a different VM from the source VM, with free SCSI slots, and it runs on one of the listed hosts.
#    5. Multipath I/O in the VMs must not claim the pass-through disks.  A pass-through disk has one path on a virtual bus, and an MPIO
#       claim for 'PURE FlashArray' hides it from Windows (event 47 from mpio).  Remove that claim with Remove-MSDSMSupportedHw if it is there.
#    6. Database files must be on drive letters (this script is written for drive letters and does not handle mount points).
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
$SourceSQLServer   = 'source_vm.example.com'
$TargetSQLServer   = 'target_vm.example.com'
$Databases         = @('AdventureWorks', 'WideWorldImporters')
$ProtectionGroupName = 'sql-devtest-pg'              # Made by this script the first run and reused, see "Protection group"
$NewNameSuffix     = '_dev'                           # Databases are attached on the target as AdventureWorks_dev, ...



# Get Credentials - this example assumes the same credential for the Hyper-V hosts, the FlashArray and both VMs
$Credential = Get-Credential -UserName "$env:USERNAME" -Message 'Enter your credential information...'



# Connect to everything
$FlashArray    = Connect-Pfa2Array -Endpoint $ArrayName -Credential $Credential -IgnoreCertificateError
$SourceSql     = Connect-DbaInstance -SqlInstance $SourceSQLServer -TrustServerCertificate
$TargetSql     = Connect-DbaInstance -SqlInstance $TargetSQLServer -TrustServerCertificate

# The host that runs the target VM is the one the disks are attached through
$TargetHost = $HyperVHosts | Where-Object {
    Invoke-Command -ComputerName $_ -Credential $Credential -ArgumentList $TargetVM -ScriptBlock { param($name) [bool](Get-VM -Name $name -ErrorAction SilentlyContinue) }
} | Select-Object -First 1
if (-not $TargetHost) { throw "VM $TargetVM was not found on any of the listed Hyper-V hosts." }
"Target VM $TargetVM runs on $TargetHost"



###
# Look up where the database files live

# Every data and log file of the databases, as SQL Server sees them
$DbFiles = Get-DbaDbFile -SqlInstance $SourceSql -Database $Databases
$DbFiles | Select-Object Database, TypeDescription, PhysicalName



# For each drive letter in use, ask Windows on the source VM which disk it is on.
# For a pass-through disk the disk serial number is the FlashArray volume's serial number.
$DriveLetters = $DbFiles.PhysicalName | ForEach-Object { $_.Substring(0, 1).ToUpper() } | Select-Object -Unique

$SerialByDrive = Invoke-Command -ComputerName $SourceVM -Credential $Credential -ArgumentList (, $DriveLetters) -ScriptBlock {
    param($letters)
    $map = @{}
    foreach ($letter in $letters) {
        $map[$letter] = (Get-Partition -DriveLetter $letter | Get-Disk).SerialNumber.ToUpper()
    }
    $map
}
$SerialByDrive



# Look up the FlashArray volumes, and the host group they are connected to
$SourceVolumes = @(Get-Pfa2Volume -Array $FlashArray | Where-Object { $SerialByDrive.Values -contains $_.Serial })
if ($SourceVolumes.Count -ne @($SerialByDrive.Values | Select-Object -Unique).Count) { throw 'A database disk is not a FlashArray volume.  This script is for pass-through disks.' }

# NOTE: do not pipe FlashArray cmdlets into Select-Object -First.  In Windows PowerShell 5.1 it can end the whole script silently.
$Connections   = @(Get-Pfa2Connection -Array $FlashArray -VolumeNames $SourceVolumes[0].Name | Where-Object { $_.HostGroup.Name })
$FAHostGroup   = $Connections[0].HostGroup.Name
"Source volumes: $($SourceVolumes.Name -join ', '), connected to host group $FAHostGroup"



###
# Remove the previous copy
# The copy from the previous run is the volumes called <source volume>-devtest.  If they are there, they are removed in the reverse order
# of how they were made.  On the first run there is nothing to remove.

$Previous = @(Get-Pfa2Volume -Array $FlashArray | Where-Object { $_.Name -in ($SourceVolumes.Name | ForEach-Object { "$_-devtest" }) -and -not $_.Destroyed })

if ($Previous.Count -gt 0) {
    # Drop the databases on the target.  Remove-DbaDatabase closes any open sessions first.
    Get-DbaDatabase -SqlInstance $TargetSql -Database ($Databases | ForEach-Object { "$_$NewNameSuffix" }) | Remove-DbaDatabase -Confirm:$false -EnableException

    # Offline the copied disks in Windows.
    Invoke-Command -ComputerName $TargetVM -Credential $Credential -ArgumentList (, @($Previous.Serial)) -ScriptBlock {
        param($serials)
        foreach ($disk in (Get-Disk | Where-Object { $serials -contains "$($_.SerialNumber)".ToUpper() })) {
            Set-Disk -Number $disk.Number -IsOffline $true
        }
    }

    # Remove the old clones' physical disks from the target VM.  This only detaches them, it does not touch the data on the volume.
    # On the Hyper-V host, which is a failover cluster node, Get-Disk also lists the other nodes' disks, which have no disk number.  Keep the local ones.
    Invoke-Command -ComputerName $TargetHost -Credential $Credential -ArgumentList $TargetVM, @($Previous.Serial) -ScriptBlock {
        param($vmName, $serials)
        foreach ($disk in (Get-Disk | Where-Object { $null -ne $_.Number -and $serials -contains "$($_.SerialNumber)".ToUpper() })) {
            Get-VMHardDiskDrive -VMName $vmName | Where-Object { $_.DiskNumber -eq $disk.Number } | Remove-VMHardDiskDrive
        }
    }

    foreach ($Old in $Previous) {
        # On the FlashArray, disconnect and destroy the old clone.  It is eradicated at once, because a refresh that left every
        # old copy for the eradication period would keep a lot of space in use.
        Remove-Pfa2Connection -Array $FlashArray -HostGroupNames $FAHostGroup -VolumeNames $Old.Name
        Remove-Pfa2Volume -Array $FlashArray -Name $Old.Name
        Remove-Pfa2Volume -Array $FlashArray -Name $Old.Name -Eradicate -Confirm:$false
    }

    # The previous run's protection group snapshots.  The protection group itself stays, the next run reuses it.
    foreach ($OldSnapshot in @(Get-Pfa2ProtectionGroupSnapshot -Array $FlashArray -SourceName $ProtectionGroupName | Where-Object { $_.Suffix -like 'devtest-*' -and -not $_.Destroyed })) {
        Remove-Pfa2ProtectionGroupSnapshot -Array $FlashArray -Name $OldSnapshot.Name
        Remove-Pfa2ProtectionGroupSnapshot -Array $FlashArray -Name $OldSnapshot.Name -Eradicate -Confirm:$false
    }

    # Rescan so the hosts forget the removed volumes
    foreach ($HyperVHost in $HyperVHosts) {
        Invoke-Command -ComputerName $HyperVHost -Credential $Credential -ScriptBlock { Update-HostStorageCache }
    }
}



###
# Protection group
# A protection group snapshot snapshots every volume in the group at the same moment.  That is how the database disks, one volume
# each, get one shared point in time.  This section makes the group the first time and leaves it in place for the runs after.
# If you already have a protection group that holds these volumes, comment out this section and set $ProtectionGroupName to that group.
# Every volume in the group is snapshotted, not only the source volumes.

if (-not @(Get-Pfa2ProtectionGroup -Array $FlashArray -Filter "name='$ProtectionGroupName'")) {
    New-Pfa2ProtectionGroup -Array $FlashArray -Name $ProtectionGroupName
    New-Pfa2ProtectionGroupVolume -Array $FlashArray -GroupName $ProtectionGroupName -MemberName $SourceVolumes.Name
}



###
# Snapshot and clone

# Take a crash-consistent snapshot of the protection group, so every source volume shares the same point in time.
# The source database stays online.
$Stamp      = (Get-Date).ToString('yyyyMMdd-HHmmss')
$PgSnapshot = New-Pfa2ProtectionGroupSnapshot -Array $FlashArray -SourceName $ProtectionGroupName -Suffix "devtest-$Stamp"

# The protection group snapshot holds one snapshot per volume, named <group>.<suffix>.<volume>.  Pick out the source volumes' snapshots.
# This stops with an error if the group does not hold one of the source volumes.
$Snapshots  = @(foreach ($Volume in $SourceVolumes) { Get-Pfa2VolumeSnapshot -Array $FlashArray -Name "$($PgSnapshot.Name).$($Volume.Name)" })
$Snapshots | Select-Object Name, Created



# Create a new volume from each snapshot and present them to the Hyper-V hosts
$Clones = @()
foreach ($Snapshot in $Snapshots) {
    $CloneName = ($Snapshot.Name -split '\.')[-1] + '-devtest'
    $Clones   += New-Pfa2Volume -Array $FlashArray -Name $CloneName -SourceName $Snapshot.Name
    New-Pfa2Connection -Array $FlashArray -HostGroupNames $FAHostGroup -VolumeNames $CloneName
}
$CloneSerials = @($Clones.Serial)



###
# Attach the clones to the target VM as physical disks

# Every Hyper-V host must see the new volumes, so a rescan is needed on each.
# The hosts are failover cluster nodes, and Get-Disk on a cluster node also lists the other nodes' disks, which have no disk number.  Keep the local ones.
# The new disks can take a while to appear.  Wait until every new disk is listed on every host, running this until it is, then continue.
foreach ($HyperVHost in $HyperVHosts) {
    Invoke-Command -ComputerName $HyperVHost -Credential $Credential -ScriptBlock { Update-HostStorageCache; Get-Disk | Where-Object { $null -ne $_.Number } | Select-Object Number, SerialNumber, IsOffline, Size }
}



# A pass-through disk has to be offline on the host that attaches it.
# Then attach each one to the target VM.  This works while the VM is running.
Invoke-Command -ComputerName $TargetHost -Credential $Credential -ArgumentList $TargetVM, $CloneSerials -ScriptBlock {
    param($vmName, $serials)
    foreach ($disk in (Get-Disk | Where-Object { $null -ne $_.Number -and $serials -contains "$($_.SerialNumber)".ToUpper() })) {
        Set-Disk -Number $disk.Number -IsOffline $true
        Add-VMHardDiskDrive -VMName $vmName -ControllerType SCSI -DiskNumber $disk.Number
    }
}



# The copies arrive in Windows offline.  Find them by serial number (the clones' serials, not the originals'),
# online them and make them writable.  They keep the drive letters of the originals if those letters are free.

# The new disks can take a while to appear in Windows.  Wait until every new disk is listed, running this until it is, then continue.
Invoke-Command -ComputerName $TargetVM -Credential $Credential -ScriptBlock { Update-HostStorageCache; Get-Disk | Select-Object Number, SerialNumber, IsOffline, Size }

$TargetDriveBySerial = Invoke-Command -ComputerName $TargetVM -Credential $Credential -ArgumentList (, $CloneSerials) -ScriptBlock {
    param($serials)
    Update-HostStorageCache
    $found = @(Get-Disk | Where-Object { $serials -contains "$($_.SerialNumber)".ToUpper() })
    $result = @{}
    foreach ($disk in $found) {
        Set-Disk -Number $disk.Number -IsOffline $false
        Set-Disk -Number $disk.Number -IsReadOnly $false
        $partition = Get-Partition -DiskNumber $disk.Number | Where-Object Type -eq 'Basic' | Select-Object -First 1
        if (-not $partition.DriveLetter) {
            Add-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $partition.PartitionNumber -AssignDriveLetter
            $partition = Get-Partition -DiskNumber $disk.Number -PartitionNumber $partition.PartitionNumber
        }
        $result[$disk.SerialNumber.ToUpper()] = "$($partition.DriveLetter)"
    }
    $result
}
$TargetDriveBySerial



###
# Attach the databases on the target SQL Server

# Each source volume has a clone.  Match them up by name: the clone's name starts with the source volume's name.
$CloneSerialBySourceSerial = @{}
foreach ($Source in $SourceVolumes) { $CloneSerialBySourceSerial[$Source.Serial] = ($Clones | Where-Object { $_.Name -eq "$($Source.Name)-devtest" }).Serial }

# Each file keeps its path, with the drive letter swapped for the letter the copy got on the target VM
foreach ($Database in $Databases) {
    $Files = $DbFiles | Where-Object { $_.Database -eq $Database } | ForEach-Object {
        $OldLetter = $_.PhysicalName.Substring(0, 1).ToUpper()
        $NewLetter = $TargetDriveBySerial[$CloneSerialBySourceSerial[$SerialByDrive[$OldLetter]]]
        "(FILENAME = N'$NewLetter$($_.PhysicalName.Substring(1))')"
    }
    $Query = "CREATE DATABASE [$Database$NewNameSuffix] ON $($Files -join ', ') FOR ATTACH"
    Invoke-DbaQuery -EnableException -SqlInstance $TargetSql -Database master -Query $Query
}



###
# The databases are online on the target after crash recovery.  Check them.
Get-DbaDbState -SqlInstance $TargetSql -Database ($Databases | ForEach-Object { "$_$NewNameSuffix" })



Disconnect-Pfa2Array -Array $FlashArray

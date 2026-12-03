##############################################################################################################################
# VHDX In-Place Restore
#
# Scenario:
#    A SQL Server VM keeps its database files on VHDX disks.  The VHDX files live on a Cluster Shared Volume (CSV), and the CSV is one
#    FlashArray volume.  A snapshot of the protection group that holds that volume was taken earlier (a restore point).  The databases
#    have since been damaged or changed, and you want them back as they were at the restore point, on the same VM, under the same names.
#
#    This script clones the restore point as a temporary volume, gives it a new disk identity, and adds it to the cluster as a
#    temporary CSV.  It takes the databases and their disks offline, detaches the current database VHDX files from the VM and deletes
#    them, and attaches the copies from the temporary CSV at the same SCSI positions.  The copies have the same disk GUIDs as the files
#    they replace, so Windows sees the same disks return and the volumes keep their drive letters.  The databases are brought back
#    online.  Then each VHDX is moved with Move-VMStorage back to its original path on the original CSV, while the databases are online,
#    and the temporary CSV and volume are removed.  The original CSV, its name and its FlashArray volume are unchanged, and other VHDX
#    files on it are untouched.
#
#    The databases are offline from the start of the swap until the restored copies are online.  That is the clone, the new disk identity
#    and the attach, not the move back.  Everything after the restore point is lost.
#
#    The clone has the same GPT disk GUID as the original CSV, and the cluster treats it as the original.  The Hyper-V hosts cannot change
#    that GUID.  A helper VM that is NOT a cluster node can.  The script attaches the clone to the helper as a physical disk, changes
#    the GUID with diskpart, and detaches it.
#
#    You name the VM, the helper VM, the databases, the Hyper-V hosts and the FlashArray.  The script works out the rest by lookup:
#    database files -> Windows drive -> guest disk SCSI LUN -> VHDX file on the host -> CSV -> host disk serial number
#    (it is the FlashArray volume's serial number) -> FlashArray volume -> protection group snapshot.
#    A VHDX disk has no serial number inside the guest, so the SCSI controller and LUN are the link to the VHDX file.
#
# Prerequisites:
#    1. PowerShell modules: dbatools and PureStoragePowerShellSDK2.  The Hyper-V and cluster cmdlets run on the Hyper-V hosts.
#    2. PowerShell remoting (WinRM) to the Hyper-V hosts and to both VMs, and a SQL Server login that can take the databases offline.
#    3. Every VHDX that holds the listed databases is on a CSV that is a FlashArray volume, and that volume is in a protection group.
#       A restore point is a snapshot of that group (for example New-Pfa2ProtectionGroupSnapshot -SourceName <group> -Suffix before-upgrade).
#       The snapshot covers the whole CSV volume.
#    4. Nothing else uses those VHDX files.  Every database with files on those disks must be listed below, or the restore fails.
#    5. A helper VM that is not a node of the cluster, with free SCSI slots, running on one of the listed hosts.
#    6. Multipath I/O in the VMs must not claim pass-through disks, because the helper sees the clone as a physical disk.  A pass-through
#       disk has one path on a virtual bus, and an MPIO claim for 'PURE FlashArray' hides it (event 47 from mpio).  Remove that claim
#       with Remove-MSDSMSupportedHw if it is there.
#    7. Database files must be on drive letters (this script is written for drive letters and does not handle mount points).
#
# Disclaimer:
#    This example script is provided AS-IS and meant to be a building block to be adapted to fit an individual
#    organization's infrastructure.
#
#    _PLEASE_ do not save your passwords in cleartext here.
#    Use NTFS secured, encrypted files or whatever else -- never cleartext!
#
##############################################################################################################################

# Stop at the first error.  This script deletes the current database files, so never carry on after a failure.
$ErrorActionPreference = 'Stop'



# Import powershell modules
Import-Module PureStoragePowerShellSDK2
Import-Module dbatools



# Declare all variables
$HyperVHosts       = @('hv_node1.example.com', 'hv_node2.example.com')   # Every host that can see the volumes
$ArrayName         = 'flasharray1.example.com'        # FlashArray FQDN

$SqlVM             = 'sql_vm'                         # Not FQDN
$HelperVM          = 'helper_vm'                      # Not FQDN, not a cluster node
$SqlServer         = 'sql_vm.example.com'
$Databases         = @('AdventureWorks', 'WideWorldImporters')
$ProtectionGroupName = 'sql-restore-pg'               # The protection group whose snapshots are the restore points
$SnapshotSuffix    = ''                               # The restore point, for example 'before-upgrade'.  Empty means the newest one.
$RestoreCsvName    = 'sql-restore-csv'                # The cluster name of the temporary CSV



# Get Credentials - this example assumes the same credential for the Hyper-V hosts, the FlashArray and the VMs
$Credential = Get-Credential -UserName "$env:USERNAME" -Message 'Enter your credential information...'



# Connect to everything
$FlashArray    = Connect-Pfa2Array -Endpoint $ArrayName -Credential $Credential -IgnoreCertificateError
$Sql           = Connect-DbaInstance -SqlInstance $SqlServer -TrustServerCertificate

# The host that runs a VM is the one its disks are attached through
function Get-VmHost($Name) {
    $found = $HyperVHosts | Where-Object {
        Invoke-Command -ComputerName $_ -Credential $Credential -ArgumentList $Name -ScriptBlock { param($n) [bool](Get-VM -Name $n -ErrorAction SilentlyContinue) }
    } | Select-Object -First 1
    if (-not $found) { throw "VM $Name was not found on any of the listed Hyper-V hosts." }
    $found
}
$VmHost     = Get-VmHost $SqlVM
$HelperHost = Get-VmHost $HelperVM
"VM on $VmHost, helper VM on $HelperHost"



###
# Look up the VHDX files, the CSV, the volume and the restore point

# Every data and log file of the databases, as SQL Server sees them
$DbFiles = Get-DbaDbFile -SqlInstance $Sql -Database $Databases
$DbFiles | Select-Object Database, TypeDescription, PhysicalName



# For each drive letter in use, ask Windows which disk it is on.  A VHDX disk has no serial number in the guest,
# so take its SCSI port and LUN.  The SCSI ports, in order, are the VM's SCSI controllers 0, 1, 2 ...
$DriveLetters = $DbFiles.PhysicalName | ForEach-Object { $_.Substring(0, 1).ToUpper() } | Select-Object -Unique

$ScsiByDrive = Invoke-Command -ComputerName $SqlVM -Credential $Credential -ArgumentList (, $DriveLetters) -ScriptBlock {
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



# On the host that runs the VM, find the VHDX file at each controller and LUN, the CSV it is on, and the host disk that is the CSV.
$HostInfo = Invoke-Command -ComputerName $VmHost -Credential $Credential -ArgumentList $SqlVM, $ScsiByDrive -ScriptBlock {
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
        $out.Vhdx[$letter] = @{ Path = $drive.Path; Controller = [int]$c; Lun = [int]$l; CsvName = $csv.Name; CsvRoot = $csv.SharedVolumeInfo.FriendlyVolumeName }
        $out.Csv[$csv.Name] = @{ Root = $csv.SharedVolumeInfo.FriendlyVolumeName; Serial = $disk.SerialNumber.ToUpper() }
    }
    $out
}
$HostInfo.Vhdx.GetEnumerator() | ForEach-Object { "$($_.Key): $($_.Value.Path)" }



# Look up the FlashArray volume of the CSV, and the host group it is connected to
$CsvSerials = @($HostInfo.Csv.Values | ForEach-Object { $_.Serial } | Select-Object -Unique)
$Volumes    = @(Get-Pfa2Volume -Array $FlashArray | Where-Object { $CsvSerials -contains $_.Serial -and -not $_.Destroyed })
if ($Volumes.Count -ne $CsvSerials.Count) { throw 'A CSV is not a FlashArray volume.' }
if ($Volumes.Count -ne 1) { throw 'The databases are on more than one CSV.  This script restores one CSV.' }
$Volume      = $Volumes[0]
$Connections = @(Get-Pfa2Connection -Array $FlashArray -VolumeNames $Volume.Name | Where-Object { $_.HostGroup.Name })
$FAHostGroup = $Connections[0].HostGroup.Name
"Volume: $($Volume.Name), connected to host group $FAHostGroup"



# Pick the restore point.  A protection group snapshot is named "<group>.<suffix>" and holds one snapshot per volume, named "<group>.<suffix>.<volume>".
# Without a suffix the newest snapshot of the group is used.
$PgSnapshots = @(Get-Pfa2ProtectionGroupSnapshot -Array $FlashArray -SourceName $ProtectionGroupName | Where-Object { -not $_.Destroyed } | Sort-Object Created -Descending)
if ($PgSnapshots.Count -eq 0) { throw "Protection group $ProtectionGroupName has no snapshot to restore from." }
if ($SnapshotSuffix -eq '') { $SnapshotSuffix = $PgSnapshots[0].Suffix }
if (-not (Get-Pfa2VolumeSnapshot -Array $FlashArray -Name "$ProtectionGroupName.$SnapshotSuffix.$($Volume.Name)")) { throw "Volume $($Volume.Name) has no snapshot in protection group snapshot $ProtectionGroupName.$SnapshotSuffix" }
"Restoring to protection group snapshot $ProtectionGroupName.$SnapshotSuffix"



###
# Clone the restore point as a temporary volume and give it a new disk identity

$CloneName   = "$($Volume.Name)-restore"
$Clone       = New-Pfa2Volume -Array $FlashArray -Name $CloneName -SourceName "$ProtectionGroupName.$SnapshotSuffix.$($Volume.Name)"
New-Pfa2Connection -Array $FlashArray -HostGroupNames $FAHostGroup -VolumeNames $CloneName
$CloneSerial = $Clone.Serial.ToUpper()

# Every Hyper-V host must see the new volume, so a rescan is needed on each.
# The new disk can take a while to appear on each host.  Wait until it is listed on every host, running this until it is, then continue.
foreach ($HyperVHost in $HyperVHosts) {
    Invoke-Command -ComputerName $HyperVHost -Credential $Credential -ScriptBlock { Update-HostStorageCache; Get-Disk | Where-Object { $null -ne $_.Number } | Select-Object Number, SerialNumber, IsOffline, Size }
}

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
# Add the clone to the cluster as a temporary CSV

# The host that attached the clone to the helper VM has seen the new GUID, so add the disk from that host.  Refresh its view of the disk first.
$RestoreCsv = Invoke-Command -ComputerName $HelperHost -Credential $Credential -ArgumentList $CloneSerial, $RestoreCsvName -ScriptBlock {
    param($serial, $csvName)
    Update-HostStorageCache
    $disk = Get-Disk | Where-Object { $null -ne $_.Number -and "$($_.SerialNumber)".ToUpper() -eq $serial }
    $disk | Update-Disk
    $clusterDisk = $disk | Add-ClusterDisk
    $clusterDisk.Name = $csvName
    $csv = Add-ClusterSharedVolume -Name $csvName
    @{ Name = $csv.Name; Root = $csv.SharedVolumeInfo.FriendlyVolumeName }
}
"Temporary CSV $($RestoreCsv.Name) is at $($RestoreCsv.Root)"



###
# Take the databases and disks offline, and swap the VHDX files

foreach ($Database in $Databases) {
    Invoke-DbaQuery -EnableException -SqlInstance $Sql -Database master -Query "ALTER DATABASE [$Database] SET OFFLINE WITH ROLLBACK IMMEDIATE"
}

Invoke-Command -ComputerName $SqlVM -Credential $Credential -ArgumentList $ScsiByDrive -ScriptBlock {
    param($scsi)
    $ports = @(Get-CimInstance Win32_DiskDrive | ForEach-Object SCSIPort | Sort-Object -Unique)
    foreach ($letter in $scsi.Keys) {
        $c, $l = $scsi[$letter] -split ':'
        $drive = Get-CimInstance Win32_DiskDrive | Where-Object { $_.SCSIPort -eq $ports[[int]$c] -and $_.SCSILogicalUnit -eq [int]$l }
        Set-Disk -Number $drive.Index -IsOffline $true
    }
}

# Detach the current database VHDX files and delete them, then attach the copies from the temporary CSV at the same controller and LUN.
# THE CURRENT DATABASE VHDX FILES ARE DELETED.  If you might want today's data back, take a FlashArray snapshot of the volume first.
Invoke-Command -ComputerName $VmHost -Credential $Credential -ArgumentList $SqlVM, $HostInfo.Vhdx, $RestoreCsv.Root -ScriptBlock {
    param($vmName, $vhdx, $restoreRoot)
    foreach ($letter in $vhdx.Keys) {
        $v = $vhdx[$letter]
        Get-VMHardDiskDrive -VMName $vmName | Where-Object { $_.Path -eq $v.Path } | Remove-VMHardDiskDrive
        Remove-Item -Path $v.Path -Force
        $copy = $restoreRoot + $v.Path.Substring($v.CsvRoot.Length)
        Add-VMHardDiskDrive -VMName $vmName -ControllerType SCSI -ControllerNumber $v.Controller -ControllerLocation $v.Lun -Path $copy
    }
}



###
# Bring the disks and the databases back online

# The restored disks can take a while to appear in Windows.  Wait until every restored disk is listed, running this until it is, then continue.
Invoke-Command -ComputerName $SqlVM -Credential $Credential -ScriptBlock { Update-HostStorageCache; Get-Disk | Select-Object Number, SerialNumber, IsOffline, Size }

Invoke-Command -ComputerName $SqlVM -Credential $Credential -ArgumentList $ScsiByDrive -ScriptBlock {
    param($scsi)
    Update-HostStorageCache
    $ports = @(Get-CimInstance Win32_DiskDrive | ForEach-Object SCSIPort | Sort-Object -Unique)
    foreach ($letter in $scsi.Keys) {
        $c, $l = $scsi[$letter] -split ':'
        $drive = Get-CimInstance Win32_DiskDrive | Where-Object { $_.SCSIPort -eq $ports[[int]$c] -and $_.SCSILogicalUnit -eq [int]$l }
        Set-Disk -Number $drive.Index -IsOffline $false
        Set-Disk -Number $drive.Index -IsReadOnly $false
    }
}

foreach ($Database in $Databases) {
    Invoke-DbaQuery -EnableException -SqlInstance $Sql -Database master -Query "ALTER DATABASE [$Database] SET ONLINE"
}



###
# Move the VHDX files back onto the original CSV, with the databases online, then remove the temporary CSV and volume

Invoke-Command -ComputerName $VmHost -Credential $Credential -ArgumentList $SqlVM, $HostInfo.Vhdx, $RestoreCsv.Root -ScriptBlock {
    param($vmName, $vhdx, $restoreRoot)
    $moves = @(foreach ($letter in $vhdx.Keys) {
        $v = $vhdx[$letter]
        @{ SourceFilePath = ($restoreRoot + $v.Path.Substring($v.CsvRoot.Length)); DestinationFilePath = $v.Path }
    })
    Move-VMStorage -VMName $vmName -VHDs $moves
}

Invoke-Command -ComputerName $HelperHost -Credential $Credential -ArgumentList $RestoreCsvName -ScriptBlock {
    param($csvName)
    Remove-ClusterSharedVolume -Name $csvName | Out-Null
    Remove-ClusterResource -Name $csvName -Force | Out-Null
}

Remove-Pfa2Connection -Array $FlashArray -HostGroupNames $FAHostGroup -VolumeNames $CloneName
Remove-Pfa2Volume -Array $FlashArray -Name $CloneName
Remove-Pfa2Volume -Array $FlashArray -Name $CloneName -Eradicate -Confirm:$false



###
# The databases are back at the restore point.  Check them.
Get-DbaDbState -SqlInstance $Sql -Database $Databases



Disconnect-Pfa2Array -Array $FlashArray

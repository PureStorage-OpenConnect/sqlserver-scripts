# Pass-through Same-VM Clone

This folder holds an example script that attaches a copy of SQL Server databases beside the live ones on the SAME Hyper-V VM, when the database files are on pass-through (physical) disks.

**Files:**
- `Pass-through Same-VM Clone.ps1` - crash-consistent snapshot, clone, present to the Hyper-V hosts, attach to the VM as physical disks, new disk GUID, attach as <name>_copy on the same instance

---

## Pass-through Same-VM Clone.ps1

**Scenario:**

A SQL Server VM keeps its database files on pass-through disks, each its own FlashArray volume. You want a copy on the same SQL Server instance, for example to test a change or recover a deleted table. The script snapshots the volumes together, clones them, presents the clones to the Hyper-V hosts, attaches them to the same VM as new physical disks, gives each copy a new disk GUID while it is still offline, onlines it, and attaches the databases as `<name>_copy`. The originals stay online throughout.

**What you type in, and what the script looks up:**

You name the FlashArray, the Hyper-V hosts, the VM, the SQL Server and the databases. Everything else is looked up: database files, to Windows drive, to Windows disk serial number, to FlashArray volume, to host group. For a pass-through disk the Windows disk serial number inside the guest is the FlashArray volume's serial number. The host that runs the VM is found by asking each listed host.

**Prerequisites:**

1. PowerShell modules: `dbatools` and `PureStoragePowerShellSDK2`. The Hyper-V cmdlets run on the Hyper-V hosts.
2. PowerShell remoting (WinRM) to the Hyper-V hosts and to the VM, and a SQL Server login that can attach databases.
3. Every database disk is a FlashArray volume attached to the VM as a physical disk.
4. The VM has free SCSI slots and free drive letters for the copies, and runs on one of the listed hosts.
5. Multipath I/O in the VM does not claim the pass-through disks.
6. Database files on drive letters, and the copies must not exist yet.

**What a DBA needs to know:**

- **The copy has the same disk GUID as the original, and Windows will not treat it as a normal disk.** It stays offline and write-protected (SAN policy), and at the next reboot Windows can take the production disk offline instead. The script runs `diskpart` with `uniqueid disk id=<new GUID>` while the copy is offline, then clears read-only and onlines it.
- That is the only change needed, because the copy is a new FlashArray volume with its own serial number.
- `Set-Disk -Guid` is rejected with "Invalid Parameter". Use `diskpart`.
- Three people usually own the steps: the storage admin (snapshot, clone, host group connection), the Hyper-V admin (host rescan, attaching the disk to the VM) and the DBA or Windows admin (disks online, attach). The script does all three.
- **A pass-through disk has to be offline on the host** that attaches it. The script sets each clone offline on the VM's host, then attaches it with `Add-VMHardDiskDrive -DiskNumber`. It works while the VM is running.
- **Multipath I/O inside the VM must not claim a pass-through disk.** The guest sees the array's real device identity, so an MPIO claim for `PURE FlashArray` matches it. A pass-through disk has one path on a virtual bus, the claim fails (event 47 from `mpio`), and Windows hides the disk. If your VM image has that claim, remove it with `Remove-MSDSMSupportedHw -VendorId PURE -ProductId FlashArray` and restart the VM once.
- The copies get the next free drive letters, because the originals keep theirs. The script reads the letters back and uses them.
- Each copy performs crash recovery when it is attached.

**Things learned the hard way, in every script in this repository:**

- **On a Hyper-V host that is a failover cluster node, `Get-Disk` also lists the other nodes' disks.** Those have no disk number. The script keeps only the local disks when it works on the Hyper-V hosts.
- **dbatools reports SQL errors as warnings.** `Invoke-DbaQuery` does not throw unless `-EnableException` is given, so every query here has it. Without it, "stop at the first error" does not cover SQL statements.
- **Do not pipe FlashArray cmdlets into `Select-Object -First`.** In Windows PowerShell 5.1 it can end a script silently. The scripts take the first item from an array instead.
- **New disks can take a while to appear.** The script says where to wait and gives a command to check. Run it until every new disk is listed, then continue.
- The snapshot is a protection group snapshot, so the database disks (one FlashArray volume each) share one point in time. The script makes the protection group the first time it runs and keeps it for the runs after. If you already have a group that holds these volumes, comment out the creation and set `$ProtectionGroupName`. Every volume in a group is snapshotted, not only the source volumes.

**Important Usage Notes:**

The script stops at the first error, because later steps remove and overwrite things. It is meant to be read and adapted, and the sections can be run one after the other. Do not run it unchanged against production.

---

**Disclaimer:**

This example script is provided AS-IS and is meant to be a building block to be adapted to fit an individual organization's infrastructure.

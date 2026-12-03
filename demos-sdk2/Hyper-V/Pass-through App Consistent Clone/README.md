# Pass-through App Consistent Clone

This folder holds an example script that copies SQL Server databases to a second Hyper-V VM from an application-consistent FlashArray snapshot, when the database files are on pass-through (physical) disks.

**Files:**
- `Pass-through App Consistent Clone.ps1` - freeze with T-SQL snapshot backup, snapshot, release with a metadata-only backup, clone, present to the Hyper-V hosts, attach to the target VM as physical disks, online, attach under new names

---

## Pass-through App Consistent Clone.ps1

**Scenario:**

A source SQL Server VM keeps its database files on pass-through disks. Each disk is its own FlashArray volume, presented to the Hyper-V hosts and attached to the VM as a physical disk. A second SQL Server VM needs a copy, for example for dev/test. The script freezes every database with `ALTER DATABASE ... SET SUSPEND_FOR_SNAPSHOT_BACKUP = ON`, takes one snapshot of the volumes, and releases each database with `BACKUP DATABASE ... WITH METADATA_ONLY`, which also records the snapshot names. The clones are presented to the Hyper-V hosts, attached to the target VM as physical disks, brought online in the guest, and the databases are attached under new names. The copies need no crash recovery.

**What you type in, and what the script looks up:**

You name the FlashArray, the Hyper-V hosts, the VMs, the SQL Servers, the databases and a share. Everything else is looked up: database files, to Windows drive, to Windows disk serial number, to FlashArray volume, to host group. For a pass-through disk the Windows disk serial number inside the guest is the FlashArray volume's serial number. The host that runs the target VM is found by asking each listed host.

**Prerequisites:**

1. PowerShell modules: `dbatools` and `PureStoragePowerShellSDK2`. The Hyper-V cmdlets run on the Hyper-V hosts.
2. SQL Server 2022 or later on the source (T-SQL snapshot backup).
3. PowerShell remoting (WinRM) to the Hyper-V hosts and to both VMs, and a SQL Server login that can attach databases on the target.
4. A share the source SQL Server can write to, for the small metadata backup files.
5. Every database disk is a FlashArray volume attached to the VM as a physical disk.
6. The target VM is a different VM from the source, has free SCSI slots, and runs on one of the listed hosts.
7. Multipath I/O in the VMs does not claim the pass-through disks.
8. Database files on drive letters, the databases not yet on the target, and the source's drive letters free on the target.

**What a DBA needs to know:**

- **The freeze is tied to the SQL Server session.** The script uses one persistent, non-pooled connection for the freeze and the metadata backup. A pooled connection would thaw the databases before the snapshot.
- **Keep the freeze short.** All databases are frozen first, then one snapshot, then all metadata backups. The script prints how long writes were frozen. Measure it under your own write load.
- **Run a manual `CHECKPOINT` on each database just before the freeze.** The freeze begins with a checkpoint that flushes dirty pages, and on a busy system that flush can be most of the time the databases are suspended.
- The metadata file records which snapshots belong to it in `MEDIADESCRIPTION`, which is how you find them later.
- Three people usually own the steps: the storage admin (snapshot, clone, host group connection), the Hyper-V admin (host rescan, attaching the disk to the VM) and the DBA or Windows admin (freeze, disks online, attach). The script does all three.
- **A pass-through disk has to be offline on the host** that attaches it. The script sets each clone offline on the target VM's host, then attaches it with `Add-VMHardDiskDrive -DiskNumber`. It works while the VM is running.
- **Multipath I/O inside the VM must not claim a pass-through disk.** The guest sees the array's real device identity, so an MPIO claim for `PURE FlashArray` matches it. A pass-through disk has one path on a virtual bus, the claim fails (event 47 from `mpio`), and Windows hides the disk. If your VM image has that claim, remove it with `Remove-MSDSMSupportedHw -VendorId PURE -ProductId FlashArray` and restart the VM once.
- **Copied disks arrive offline and read-only** in the guest. The script sets them online and writable.
- A copy on another VM keeps the original's drive letter if it is free, otherwise Windows gives the next free one. The script reads the letter back and uses it.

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

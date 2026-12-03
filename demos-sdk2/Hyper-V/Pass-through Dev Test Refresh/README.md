# Pass-through Dev Test Refresh

This folder holds an example script that refreshes a non-production copy of SQL Server databases on a schedule, when the database files are on pass-through (physical) disks.

**Files:**
- `Pass-through Dev Test Refresh.ps1` - remove the previous copy, crash-consistent snapshot, clone, present to the Hyper-V hosts, attach to the target VM as physical disks, online, attach under stable names

---

## Pass-through Dev Test Refresh.ps1

**Scenario:**

A production SQL Server VM keeps its database files on pass-through disks, each its own FlashArray volume. A non-production VM needs a fresh copy on a schedule. Each run finds the copy the previous run made, removes it completely (databases, physical disks, clone volumes and snapshots), takes a new crash-consistent snapshot, clones it, presents the clones to the Hyper-V hosts, attaches them to the target VM as physical disks and attaches the databases.

**What you type in, and what the script looks up:**

You name the FlashArray, the Hyper-V hosts, the VMs, the SQL Servers and the databases. Everything else is looked up: database files, to Windows drive, to Windows disk serial number, to FlashArray volume, to host group. For a pass-through disk the Windows disk serial number inside the guest is the FlashArray volume's serial number. The host that runs the target VM is found by asking each listed host.

**Prerequisites:**

1. PowerShell modules: `dbatools` and `PureStoragePowerShellSDK2`. The Hyper-V cmdlets run on the Hyper-V hosts.
2. PowerShell remoting (WinRM) to the Hyper-V hosts and to both VMs, and a SQL Server login that can attach and drop databases on the target.
3. Every database disk is a FlashArray volume attached to the source VM as a physical disk.
4. The target VM is a different VM from the source, has free SCSI slots, and runs on one of the listed hosts.
5. Multipath I/O in the VMs does not claim the pass-through disks.
6. Database files on drive letters.

**What a DBA needs to know:**

- **Stable names make it repeatable.** Each clone volume is `<source volume>-devtest`, the databases are `<database>_dev`, and the snapshots carry a `devtest-` suffix.
- **Removal order.** Drop the dev databases, take the disks offline in Windows, detach them from the target VM on its Hyper-V host, then disconnect and destroy the clone volumes and their snapshots, then rescan the hosts.
- **Old copies are eradicated at once.** A nightly refresh that waited for the eradication period would keep several old copies on the array.
- The first run has nothing to remove. A run that fails halfway leaves some of a copy behind, and the next run removes whatever it finds by the stable names.
- The target databases are dropped and recreated on every run, so anything changed in them is lost. Keep other databases on the target on different disks.
- To retire the copy without making a new one, run only the "Remove the previous copy" section.
- **A pass-through disk has to be offline on the host** that attaches it. The script sets each clone offline on the target VM's host, then attaches it with `Add-VMHardDiskDrive -DiskNumber`. It works while the VM is running.
- **Multipath I/O inside the VM must not claim a pass-through disk.** The guest sees the array's real device identity, so an MPIO claim for `PURE FlashArray` matches it. A pass-through disk has one path on a virtual bus, the claim fails (event 47 from `mpio`), and Windows hides the disk. If your VM image has that claim, remove it with `Remove-MSDSMSupportedHw -VendorId PURE -ProductId FlashArray` and restart the VM once.
- Each target database performs crash recovery when it is attached, because writes were not frozen.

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

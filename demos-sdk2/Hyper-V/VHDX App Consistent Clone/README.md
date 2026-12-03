# VHDX App Consistent Clone

This folder holds an example script that copies SQL Server databases from one Hyper-V VM to another with an application-consistent FlashArray snapshot, when the database files are on VHDX disks that live on a Cluster Shared Volume (CSV), and the CSV is one FlashArray volume.

**Files:**
- `VHDX App Consistent Clone.ps1` - freeze with T-SQL snapshot backup, snapshot of the CSV volume, release with a metadata-only backup, clone, new disk identity through a helper VM, new CSV, copied VHDX files attached to a second VM, databases attached under new names

---

## VHDX App Consistent Clone.ps1

**Scenario:**

A source SQL Server VM keeps its database files on VHDX disks. The VHDX files live on a CSV, and the CSV is one FlashArray volume. A second SQL Server VM needs a copy of those databases, for example for dev/test. The script freezes every database with `ALTER DATABASE ... SET SUSPEND_FOR_SNAPSHOT_BACKUP = ON`, takes one snapshot of the volume that holds the VHDX files, and releases each database with `BACKUP DATABASE ... WITH METADATA_ONLY`, which also records the snapshot name. It then clones the snapshot as a new volume, presents the clone to the Hyper-V cluster, gives it a new disk identity, adds it to the cluster as a new CSV, and attaches the copied VHDX files to the target VM. It then onlines the disks in the guest and attaches the databases under new names. The source stays online except for the short write freeze. The databases were frozen cleanly, so the copies need no crash recovery.

**What you type in, and what the script looks up:**

You name the FlashArray, the Hyper-V hosts, the source, target and helper VMs, the SQL Servers and the databases. Everything else is looked up. Database files lead to a Windows drive, then to the guest disk's SCSI controller and LUN, then to the VHDX file on the host, then to the CSV, then to the host disk and its serial number, which is the FlashArray volume's serial number. A VHDX disk has no serial number inside the guest, so the SCSI controller and LUN are the link to the VHDX file.

**Prerequisites:**

1. PowerShell modules `dbatools` and `PureStoragePowerShellSDK2`. The Hyper-V and cluster cmdlets run on the Hyper-V hosts.
2. SQL Server 2022 or later on the source (the T-SQL snapshot backup feature).
3. PowerShell remoting (WinRM) to the Hyper-V hosts and to all three VMs, and a SQL Server login that can attach databases on the target.
4. A share that the source SQL Server can write to, for the small metadata backup files.
5. Every VHDX that holds the listed databases is on a CSV that is a FlashArray volume. Every VHDX on that CSV is copied, because the CSV is snapshotted as a whole.
6. The target VM is a different VM from the source, has free SCSI slots, and runs on one of the listed hosts.
7. A helper VM that is not a node of the cluster, with free SCSI slots, running on one of the listed hosts.
8. Multipath I/O in the VMs does not claim pass-through disks, because the helper sees the clone as a physical disk. A pass-through disk has one path on a virtual bus, and an MPIO claim for 'PURE FlashArray' hides it (event 47 from mpio). Remove the claim with `Remove-MSDSMSupportedHw` if it is there.
9. Database files on drive letters, the databases not yet on the target, and the source's drive letters free on the target.

**What a DBA needs to know:**

- Four people usually own the steps here. The storage admin owns the snapshot, the clone volume and the host connection. The Hyper-V admin owns the host rescan, the cluster disk and attaching the VHDX files. The Windows admin owns the helper VM and the disk IDs. The DBA owns the databases. The script does all of it.
- **The freeze is tied to the SQL Server session.** The freeze and the metadata backup must run in the same session, so the script uses a persistent, non-pooled `Connect-DbaInstance` connection. A normal cmdlet disconnects at once and would release the freeze before the snapshot exists.
- **Keep the freeze short.** All databases are frozen first, then one snapshot, then all metadata backups, so the window is about as long as the snapshot. The script prints how long writes were frozen. It also runs a manual `CHECKPOINT` on each database just before the freeze, which leaves little for the freeze to flush.
- **One CSV, one snapshot.** A snapshot covers the whole CSV volume, so the copy holds every VHDX that is on it, including other VMs' disks. Keep the databases you want to copy together on their own CSV, apart from operating system disks and tempdb.
- **A new disk identity is needed first.** The clone has the same GPT disk GUID as the original CSV, and the cluster treats it as the original. The Hyper-V hosts cannot change that GUID. A helper VM that is not a cluster node can: the script attaches the clone to it as a physical disk, changes the GUID with `diskpart`, and detaches it. The cluster then lists the clone as a new disk and can add it as its own CSV.
- The script adds the copy as a new CSV and attaches the copied VHDX files from it.
- If the databases are spread over more than one CSV, take the snapshot with a protection group so the volumes share one point in time, and repeat the clone steps for each CSV. The script stops if it finds more than one.
- A copy on another VM keeps the original's drive letter if it is free, otherwise Windows gives the next free one. The script reads the letter back and uses it.
- **Copied disks arrive offline and read-only.** The script sets them online and writable.

**Things learned the hard way, in every script in this repository:**

- **dbatools reports SQL errors as warnings.** `Invoke-DbaQuery` does not throw unless `-EnableException` is given, so every query here has it. Without it, "stop at the first error" does not cover SQL statements.
- **Do not pipe FlashArray cmdlets into `Select-Object -First`.** In Windows PowerShell 5.1 it can end a script silently. The scripts take the first item from an array instead.
- **New disks can take a while to appear.** The scripts say where to wait and give a command to check. Run it until every new disk is listed, then continue.
- The snapshot is a protection group snapshot. The script makes the protection group the first time it runs and keeps it for the runs after. If you already have a group that holds this volume, comment out the creation and set `$ProtectionGroupName`. Every volume in a group is snapshotted, not only the source volume. For VHDX the snapshot covers the whole CSV.

**Important Usage Notes:**

The script stops at the first error, because later steps remove and overwrite things. It is meant to be read and adapted, and the sections can be run one after the other. Do not run it unchanged against production.

---

**Disclaimer:**

This example script is provided AS-IS and is meant to be a building block to be adapted to fit an individual organization's infrastructure.

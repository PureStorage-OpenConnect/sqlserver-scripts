# VHDX Same-VM Clone

This folder holds an example script that attaches a copy of SQL Server databases beside the live databases on the same Hyper-V VM, using a crash-consistent FlashArray snapshot, when the database files are on VHDX disks that live on a Cluster Shared Volume (CSV), and the CSV is one FlashArray volume.

**Files:**
- `VHDX Same-VM Clone.ps1` - crash-consistent snapshot of the CSV volume, clone, new disk identity through a helper VM, new CSV, copied VHDX files attached to the same VM, new disk GUID in the guest, databases attached under new names

---

## VHDX Same-VM Clone.ps1

**Scenario:**

A SQL Server VM keeps its database files on VHDX disks. The VHDX files live on a CSV, and the CSV is one FlashArray volume. You want a copy of those databases on the same SQL Server instance, for example to test a change or to pull back a table that was deleted by mistake. The script takes one crash-consistent snapshot of the volume that holds the VHDX files, clones it as a new volume, presents the clone to the Hyper-V cluster, gives it a new disk identity, adds it to the cluster as a new CSV, and attaches the copied VHDX files to the same VM. It then gives each copy a new disk GUID while it is offline, onlines it and attaches the databases as `<name>_copy`. The originals stay online throughout. Write IO is not frozen, so each database performs crash recovery when it is attached.

**What you type in, and what the script looks up:**

You name the FlashArray, the Hyper-V hosts, the VM, the helper VM, the SQL Server and the databases. Everything else is looked up. Database files lead to a Windows drive, then to the guest disk's SCSI controller and LUN, then to the VHDX file on the host, then to the CSV, then to the host disk and its serial number, which is the FlashArray volume's serial number. A VHDX disk has no serial number inside the guest, so the SCSI controller and LUN are the link to the VHDX file.

**Prerequisites:**

1. PowerShell modules `dbatools` and `PureStoragePowerShellSDK2`. The Hyper-V and cluster cmdlets run on the Hyper-V hosts.
2. PowerShell remoting (WinRM) to the Hyper-V hosts and to both VMs, and a SQL Server login that can attach databases.
3. Every VHDX that holds the listed databases is on a CSV that is a FlashArray volume. Every VHDX on that CSV is copied, because the CSV is snapshotted as a whole.
4. The VM has free SCSI slots, free drive letters for the copies, and runs on one of the listed hosts.
5. A helper VM that is not a node of the cluster, with free SCSI slots, running on one of the listed hosts.
6. Multipath I/O in the VMs does not claim pass-through disks, because the helper sees the clone as a physical disk. A pass-through disk has one path on a virtual bus, and an MPIO claim for 'PURE FlashArray' hides it (event 47 from mpio). Remove the claim with `Remove-MSDSMSupportedHw` if it is there.
7. Database files on drive letters, and the copies must not exist yet.

**What a DBA needs to know:**

- Four people usually own the steps here. The storage admin owns the snapshot, the clone volume and the host connection. The Hyper-V admin owns the host rescan, the cluster disk and attaching the VHDX files. The Windows admin owns the helper VM and the disk IDs. The DBA owns the databases. The script does all of it.
- **One CSV, one snapshot.** A snapshot covers the whole CSV volume, so the copy holds every VHDX that is on it, including other VMs' disks. Keep the databases you want to copy together on their own CSV, apart from operating system disks and tempdb.
- **Two disk identities are fixed.** The clone has the same GPT disk GUID as the original CSV, so the helper VM changes it before the cluster sees the clone. The Hyper-V hosts cannot change that GUID, and a helper VM that is not a cluster node can: the script attaches the clone to it as a physical disk, changes the GUID with `diskpart`, and detaches it. Each copied VHDX also holds a disk with the same GPT GUID as the original VHDX. Windows hides a copy like that, keeps it offline and write-protected, and at the next reboot it can take the production disk offline instead. The script gives each copy a new GUID with `diskpart` (`uniqueid disk id=<new GUID>`) inside the VM before it is onlined.
- The copies get the next free drive letters, because the originals keep theirs. The script reads the letters back and uses them.
- The script adds the copy as a new CSV and attaches the copied VHDX files from it.
- If the databases are spread over more than one CSV, take the snapshot with a protection group so the volumes share one point in time, and repeat the clone steps for each CSV. The script stops if it finds more than one.
- Each copy performs crash recovery when it is attached, because writes were not frozen.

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

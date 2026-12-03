# VHDX In-Place Restore

This folder holds an example script that rolls SQL Server databases back to an earlier FlashArray snapshot on the same Hyper-V VM, when the database files are on VHDX disks that live on a Cluster Shared Volume (CSV), and the CSV is one FlashArray volume.

**Files:**
- `VHDX In-Place Restore.ps1` - clone the protection group snapshot as a temporary CSV, swap the database VHDX files for the copies, bring the databases online, move the VHDX files back onto the original CSV

---

## VHDX In-Place Restore.ps1

**Scenario:**

A SQL Server VM keeps its database files on VHDX disks on a CSV. A snapshot of the protection group that holds that CSV volume was taken earlier (a restore point). The databases have since been damaged or changed, and you want them back as they were at the restore point, on the same VM, under the same names. Everything after the restore point is lost.

The script clones its member of the restore point as a temporary volume, gives it a new disk identity, and adds it to the cluster as a temporary CSV. It takes the databases and their disks offline, detaches the current database VHDX files and deletes them, and attaches the copies from the temporary CSV at the same SCSI positions. The copies have the same disk GUIDs as the files they replace, so Windows sees the same disks return and the volumes keep their drive letters. The databases are brought online. Then each VHDX is moved with `Move-VMStorage` back to its original path on the original CSV, while the databases are online, and the temporary CSV and volume are removed. The original CSV, its name and its FlashArray volume are unchanged, and other VHDX files on it are untouched.

**What you type in, and what the script looks up:**

You name the FlashArray, the Hyper-V hosts, the VM, the helper VM, the SQL Server, the databases and the protection group, and optionally a snapshot suffix (empty means the newest). Everything else is looked up. Database files lead to a Windows drive, then to the guest disk's SCSI controller and LUN, then to the VHDX file on the host, then to the CSV, then to the host disk and its serial number, which is the FlashArray volume's serial number, then to its member of the protection group snapshot. A VHDX disk has no serial number inside the guest, so the SCSI controller and LUN are the link to the VHDX file.

**Prerequisites:**

1. PowerShell modules `dbatools` and `PureStoragePowerShellSDK2`. The Hyper-V and cluster cmdlets run on the Hyper-V hosts.
2. PowerShell remoting (WinRM) to the Hyper-V hosts and to both VMs, and a SQL Server login that can take the databases offline.
3. Every VHDX that holds the listed databases is on a CSV that is a FlashArray volume, and that volume is in a protection group. A restore point is a snapshot of that group (for example `New-Pfa2ProtectionGroupSnapshot -SourceName <group> -Suffix before-upgrade`). The snapshot covers the whole CSV volume.
4. Nothing else uses those VHDX files. Every database with files on those disks must be listed in the script, or the restore fails.
5. A helper VM that is not a node of the cluster, with free SCSI slots, running on one of the listed hosts.
6. Multipath I/O in the VMs does not claim pass-through disks, because the helper sees the clone as a physical disk. A pass-through disk has one path on a virtual bus, and an MPIO claim for 'PURE FlashArray' hides it (event 47 from mpio). Remove the claim with `Remove-MSDSMSupportedHw` if it is there.
7. Database files on drive letters.

**What a DBA needs to know:**

- **The current database VHDX files are deleted.** If you might want today's data back, take a FlashArray snapshot of the volume first.
- **A new disk identity is needed for the temporary CSV.** The clone has the same GPT disk GUID as the original CSV, and the cluster treats it as the original. The helper VM changes it with `diskpart` before the cluster sees the clone.
- **The restore point is a protection group snapshot,** named `<group>.<suffix>`, and the script uses its member `<group>.<suffix>.<volume>`. By default the script restores the newest snapshot of the group. Set `$SnapshotSuffix` to choose another, and check the restore point the script prints.
- The databases are offline from the start of the swap until the restored copies are online. That downtime is the clone, the new disk identity and the attach, not the move back. The move runs with the databases online.
- The snapshot you restored from stays on the array, and any later snapshot still works.

**Things learned the hard way, in every script in this repository:**

- **dbatools reports SQL errors as warnings.** `Invoke-DbaQuery` does not throw unless `-EnableException` is given, so every query here has it. Without it, "stop at the first error" does not cover SQL statements.
- **Do not pipe FlashArray cmdlets into `Select-Object -First`.** In Windows PowerShell 5.1 it can end a script silently. The scripts take the first item from an array instead.
- **New disks can take a while to appear.** The scripts say where to wait and give a command to check. Run it until every new disk is listed, then continue.

**Important Usage Notes:**

The script stops at the first error, because later steps remove and overwrite things. It is meant to be read and adapted, and the sections can be run one after the other. Do not run it unchanged against production.

---

**Disclaimer:**

This example script is provided AS-IS and is meant to be a building block to be adapted to fit an individual organization's infrastructure.

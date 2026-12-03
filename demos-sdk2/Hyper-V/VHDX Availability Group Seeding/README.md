# VHDX Availability Group Seeding

This folder holds an example script that adds large databases to an availability group without streaming them across the network, using an application-consistent FlashArray snapshot, when the database files on the primary are on VHDX disks that live on a Cluster Shared Volume (CSV), and the CSV is one FlashArray volume.

**Files:**
- `VHDX Availability Group Seeding.ps1` - freeze the databases on the primary, snapshot the CSV volume, clone it, copy the VHDX files onto the secondary's own storage, new disk GUIDs through a helper VM, attach to the secondary VM, restore with `METADATA_ONLY, NORECOVERY`, bridge with one log backup, add to the group

---

## VHDX Availability Group Seeding.ps1

**Scenario:**

Two SQL Server VMs (primary and secondary replica) keep their database files on VHDX disks. You want to add a large database to an existing availability group without streaming it over the network. The script seeds the secondary from a FlashArray snapshot. On the primary it freezes the databases using the T-SQL snapshot backup feature, takes one snapshot of the FlashArray volume that holds the VHDX files and releases the freeze with a metadata-only backup. The snapshot is cloned as a new volume and added to the cluster as a temporary CSV. The VHDX files the databases use are copied from the temporary CSV into a folder on storage the secondary uses, and the temporary CSV and volume are removed, so the secondary does not depend on the clone. Each copied VHDX gets a new GPT disk GUID before the secondary sees it, and is attached to the secondary VM with the same drive letter the primary uses. On the secondary the databases are restored with `METADATA_ONLY` and `NORECOVERY`, one log backup bridges the time since the snapshot, and the databases are added to the group.

**What you type in, and what the script looks up:**

You name the FlashArray, the Hyper-V hosts, the primary, secondary and helper VMs, the availability group, the databases, a share, and the folder on the secondary's storage that receives the seeded files. The folder needs room for the VHDX files the databases use. Everything else is looked up. Database files lead to a Windows drive, then to the guest disk's SCSI controller and LUN, then to the VHDX file on the host, then to the CSV, then to the host disk and its serial number, which is the FlashArray volume's serial number. A VHDX disk has no serial number inside the guest, so the SCSI controller and LUN are the link to the VHDX file.

**Prerequisites:**

1. PowerShell modules `dbatools` and `PureStoragePowerShellSDK2`. The Hyper-V and cluster cmdlets run on the Hyper-V hosts.
2. SQL Server 2022 or later on both replicas. The availability group exists and both instances are replicas. Each replica's login for the other's computer account has CONNECT on the Always On endpoint (without it the secondary stays Disconnected).
3. The databases are online on the primary in full recovery, not yet in the group and not on the secondary, and their files are on VHDX disks on a CSV that is a FlashArray volume.
4. A share both SQL Servers can reach, for the metadata backup files and one small log backup per database.
5. PowerShell remoting (WinRM) to the Hyper-V hosts and to all three VMs, and all three VMs run on the listed hosts.
6. A helper VM that is not a node of the cluster, with free SCSI slots.
7. Multipath I/O in the VMs does not claim pass-through disks, because the helper sees the clone as a physical disk. A pass-through disk has one path on a virtual bus, and an MPIO claim for 'PURE FlashArray' hides it (event 47 from mpio). Remove the claim with `Remove-MSDSMSupportedHw` if it is there.
8. The secondary VM has free SCSI slots, and it can use the same drive letters as the primary. The metadata restore looks for files at their original paths.
9. Database files on drive letters.

**What a DBA needs to know:**

- **The snapshot has to be application-consistent.** A crash-consistent snapshot has no metadata backup to restore with `METADATA_ONLY`, and attaching the copied files (`FOR ATTACH`) runs crash recovery and brings the database online. A database that is online cannot take a log restore or join the group, which both need it in the RESTORING state. A copy-only snapshot (`SUSPEND_FOR_SNAPSHOT_BACKUP = ON (MODE = COPY_ONLY)`) seeds the group the same way and leaves the differential base alone. Start the log chain with a regular full backup first.
- **The freeze is tied to the SQL Server session.** The freeze and the metadata backup must run in the same session, so the primary uses a persistent, non-pooled connection.
- **Two disk identities are changed, both through the helper VM.** The clone has the same GPT disk GUID as the primary's CSV, and the cluster treats it as the original, so the helper changes it before the cluster sees the clone. Each copied VHDX also holds a disk with the same GPT GUID as the primary's disk. The replicas are nodes of one failover cluster, and a cluster node does not mount a disk whose identity matches a disk on another node, so the helper changes that GUID too before the secondary sees the copy.
- **One CSV, one snapshot.** A snapshot covers the whole CSV volume, so the copy holds every VHDX that is on it. Keep the databases you want to seed on their own CSV, apart from operating system disks and tempdb.
- **The log chain.** Switching from simple to full recovery does not start a log chain until the first full backup. The metadata-only backup counts as that backup. The log backup after it lets the secondary catch up, so a snapshot seed still needs one log backup file per database even though no data is backed up.
- **The seeded files live on the secondary's own storage.** The script copies them into the folder named in `$SecondaryVhdxFolder` before the secondary uses them, so that folder needs room for every VHDX the databases use. The temporary CSV and the clone volume are removed as soon as the copy is done.
- The metadata restore looks for the files at their original paths, so the script sets the copy's drive letters to the primary's.
- **Windows disk changes in the secondary use `diskpart`, not `Set-Disk`, because the replicas are cluster nodes.** The storage cmdlets work through the cluster's view of storage, and a copy has the same ID as the original on the other node, so `Set-Disk -IsOffline` on the copy can take the original's disk offline on the other node. The script also looks drives up through WMI, which only sees the machine's own disks.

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

# Migrate, back up and recover VMs on VME on IBM Cloud VPC

VME on IBM Cloud VPC bare metal can migrate VMs from VMware, back them up with Veeam and recover them with Zerto. Each has gaps against VMware.

HPE Morpheus VM Essentials is abbreviated VME in this page. This page describes what each of the three tools does, what each cannot do compared with its VMware equivalent, and who supports what. It assumes the cluster from [Architecture of VME on IBM Cloud VPC bare metal](architecture.md) and the build in [Build HPE Morpheus VM Essentials on IBM Cloud VPC bare metal](build.md) is in place, with NFS storage from IBM Cloud File Storage for VPC. The end-to-end migration recipe is in [migrate.md](migrate.md).

**Migration is blocked on the default licence tier.** The built-in VMware to HVM migration needs `features.migrations: true` and `features.discovery: true` in the response of `GET /api/license`. Both are `false` on the Morpheus `core` tier that ships as the default VME Essentials inclusion. Under `core`, vCenter VMs are never added to the inventory and the migration UI is empty. This was checked on Manager 8.1.2. Parts 2 and 3 (backup and DR) are not affected. Part 1 assumes the Enterprise tier or a temporary upgrade. The operational detail and the licence check built into `scripts/migrate-vm.sh` are in [migrate.md](migrate.md).

![Migration, backup and recovery paths for VME. Flow: vCenter and VMs to VME Manager (VMDK to qcow2); VME Manager to HVM hosts; HVM hosts to Veeam server (backup); Veeam server to Backup repository; HVM hosts to Zerto ZVM and VRA (replication). Numbered items: 1, Source VMs (needs license feature migrations); 2, Built-in migration; 3, Target hosts; 4, Backup; 5, Disaster recovery.](../images/migration-dr-backup.drawio.svg)

[Download the diagram](../images/migration-dr-backup.drawio.svg) to open and edit it in draw.io. Bold labels are the parts this page describes; grey labels are existing context. Layout file: [migration-dr-backup.json](../diagrams/pages/migration-dr-backup.json).

- 1: Source VMs (needs license feature migrations)
- 2: Built-in migration
- 3: Target hosts
- 4: Backup
- 5: Disaster recovery

## Terms used in this page

- **VME:** HPE Morpheus VM Essentials. The product that bundles the HVM hypervisor and a Morpheus-derived management plane.
- **HVM:** the hypervisor runtime of VME. It is KVM, QEMU and libvirt with a cluster agent on each host.
- **VME Manager:** the management appliance that runs the web UI, the API and the provisioning workflows.
- **Cold migration:** a migration in which the source VM is powered off while its disks are copied.
- **qcow2 and VMDK:** the KVM and VMware virtual disk formats.
- **QEMU Guest Agent (QGA):** an agent inside the VM that lets the hypervisor quiesce the guest and read or set its network settings.
- **CBT (Changed Block Tracking):** a method that lets an incremental backup read only the blocks changed since the last backup.
- **NBD (network block device) transport:** a backup data path that runs over IP through the hypervisor. It is the only transport mode available for VME.
- **CDP (Continuous Data Protection):** replication of every write in near real time, which gives a recovery point objective (RPO) of seconds. RPO is how much recent data a recovery can lose. RTO (recovery time objective) is how long a recovery takes.
- **ZVM, VRA and VPG:** the Zerto Virtual Manager (one per site), the Virtual Replication Appliance (one per host, which intercepts writes) and the Virtual Protection Group (the VMs that replicate and recover together).
- **LTR (Long-Term Retention):** the Zerto offload of daily checkpoints to S3-compatible storage.
- **HCX:** VMware's cross-platform migration product. Tables 2 to 4 use it, Veeam for vSphere and Zerto for VMware as the VMware reference points.
- **HCL:** the HPE Compatibility List. IBM Cloud VPC bare metal is not on it, so this is not an HPE-supported configuration. That is the author's lab finding, not HPE policy.

## Status of the ecosystem

Table 1 lists the tools and when each became generally available (GA).

| Capability | Status | First GA | Notes |
|---|---|---|---|
| Morpheus built-in VMware to HVM migration | Generally available, licence-gated | Aug 2025 (v8.0.8) | Disabled on the default `core` tier. |
| Veeam Backup & Replication for VME | Generally available | 9 Mar 2026 | |
| Zerto for HPE VME (CDP and DR) | Generally available | Early 2026 | |
| Veeam Plug-in for HPE VME v13 (RTM) | Generally available | Mar 2026 | |
| Commvault for VME | In development | Not announced | |
| Cohesity for VME | In development | Not announced | |

Table 1. Status of the data protection and migration tools for VME.

Available does not mean feature parity with VMware. Parts 1 to 3 list the gaps.

## What the three tools depend on

Migration, Veeam and Zerto all run on top of the VME hypervisor. They talk to the VME Manager API, the HVM host agents and the QEMU and libvirt stack. They do not detect that the hosts are IBM Cloud VPC bare metal instead of HPE ProLiant. As a result:

- The features work if the VME cluster works.
- Issues are debugged as VME issues, not VPC issues, unless they involve the network or storage path.
- Each vendor's support for software issues stays valid in principle. If a vendor asks for HPE-validated hardware before it engages, the VPC bare metal hosts fail that condition.
- Each vendor supports the combined stack for its own product. No vendor supports it jointly on this platform.

The responsibility split is in [Responsibilities and support model](#responsibilities-and-support-model).

## Part 1: Migrate VMs from VMware to VME

![Migration data flow: VMware vSphere to VME (cold migration). Flow: vCenter Server to Migration Plan; Migration Plan to Pre-flight checks; Pre-flight checks to VMDK to qcow2; Migration Plan to Network mapping (uses); ESXi cluster, VM on to VMDK to qcow2 (disks); ESXi cluster, VM on to Source VMs kept (kept); VMDK to qcow2 to vme-datastore; HVM cluster to vme-datastore (mounts); vme-datastore to qcow2 VM; qcow2 VM to Post-migration.](../images/migration-flow.drawio.svg)

[Download the diagram](../images/migration-flow.drawio.svg) to open and edit it in draw.io. Bold labels are the parts this section describes; grey labels are existing context. Layout file: [migration-flow.json](../diagrams/pages/migration-flow.json).

- 1: Migration Plan with source and target Clouds and the network and storage mapping
- 2: Pre-flight checks on guest OS, BIOS or UEFI and disk format
- 3: VMDK to qcow2 conversion and driver substitution
- 4: Disks copied to vme-datastore (NFS share)
- 5: qcow2 VM registered in HVM, attached to an OVS network and booted
- 6: Post-migration validation with a per-VM result
- Grey: vCenter Server, the ESXi cluster and the source VMs, kept powered off for rollback

### What the Morpheus migration tool provides

VME includes a migration tool in the Manager that moves VMs from VMware vSphere clusters to HVM clusters. At first GA the tool worked per VM. Release v8.0.8 (August 2025) added bulk migration, which takes up to 20 VMs per plan. The feature is licensed at the Morpheus tier (`features.migrations`) and depends on VM discovery (`features.discovery`). Under `core`, the API endpoints and UI controllers exist, but no source VMs are ever listed.

How a migration runs:

1. The VME Manager connects to vCenter as a managed Cloud. The HVM cluster is already a Cloud, added during cluster setup.
2. A Migration Plan names the source VMs, the destination HVM cluster, the network mapping (source vSphere port group to destination OVS network) and the storage mapping (source VMware datastore to destination HVM datastore, which is the NFS share in this build).
3. When the plan runs, it powers off each source VM in vSphere, converts and copies the disks from VMDK to qcow2, transfers them to the HVM datastore, registers the VM in HVM, substitutes guest drivers where it can and powers on the target.
4. The source VMs stay in vSphere, powered off. The migration does not delete them, so they serve as the rollback.

Guest operating systems with automated driver substitution:

- Ubuntu 22.04 or later
- RHEL 8.x or later
- Windows Server 2022 or later

Other guests migrate too. For them, the in-guest driver work is manual: remove VMware Tools and the VMXNET3 and PVSCSI drivers, then install virtio drivers.

### What the migration tool can do

- **Cold migration** with automated VMDK to qcow2 conversion.
- **Bulk migration** of up to 20 VMs per plan, with parallel transfer and conversion.
- **Network and storage remapping.** VMs land on the destination's network and storage layout.
- **Automated driver substitution** for the supported guests: VMware Tools are removed, virtio drivers injected, balloon and serial drivers configured.
- **Pre-flight checks** of BIOS or UEFI, disk format and guest OS before the transfer starts.
- **Post-migration validation** with a per-VM success or failure report, including boot failures.
- **Rollback.** If the migrated copy fails, the original is powered back on.
- **One inventory.** Both the source vSphere Cloud and the destination HVM Cloud show in the same Morpheus UI with their VMs.

## What the migration tool cannot do

- **No live migration.** The tool is a cold migration. ESXi and KVM share no protocol that moves running VM state. Downtime equals transfer time plus conversion time plus boot time. A 100 GB VM over gigabit takes at least tens of minutes.
- **One direction only.** VMware to HVM is built in. HVM to VMware is manual: shut down, export the disks as qcow2, convert to VMDK with `qemu-img convert -O vmdk`, build the VMX file, register the VM in vSphere and check that the drivers work.
- **No replication-based migration.** Each VM transfers its whole disk in the migration window. HCX bulk migration pre-stages deltas so the final cutover is short, and this tool has no equivalent. Zerto for VME (Part 3) and third-party tools (RackWare RMM, Wanclouds VPC+) cover minimal-downtime cutover.
- **No IP retention.** A migrated VM needs new IP settings if the source and destination subnets differ. Static IPs are re-applied through user data, or the destination network uses the same CIDR with ARP and MAC handling that works across the move.
- **No template migration.** A VMware template (VMTX) is deployed to a VM in vSphere first, migrated, and made a template again on HVM.
- **No vApp migration as a unit.** The VMs in a vApp migrate one by one. vApp startup order, IP allocation policy and resource pools do not come across.
- **Limited guest coverage for automated driver work.** Older Windows (2016, 2019), older RHEL and CentOS, Oracle Linux before 8, BSD variants and niche distributions need hands-on driver work after migration.
- **No RDM migration.** KVM and libvirt have no Raw Device Mapping, and VPC bare metal offers only NFS. VMs that use RDMs are reconfigured to file-backed disks in vSphere before migration.
- **No NPIV preservation.** VPC bare metal has no Fibre Channel.
- **No vGPU migration.** VME has no vGPU equivalent. GPU passthrough on VME is on the HPE roadmap and not GA.
- **No SR-IOV passthrough migration.** The VM is reconfigured to standard virtio networking before migration.
- **Maximum of 20 VMs per plan.** Larger batches use several plans. Plans against the same source cluster run in sequence, because concurrent plans compete for bandwidth.

## Migration on VPC bare metal

- **Bandwidth.** If the source vSphere is on premises, the link between the sites (Direct Link or IPsec VPN) limits the transfer rate. Multi-terabyte migrations are staged over several windows.
- **NFS performance.** The IOPS tier of the destination File Storage for VPC share sets the write speed. A 2 TB share at 10 IOPS/GB gives 20,000 IOPS, which is adequate for a few parallel transfers and may limit a 20-VM bulk plan.
- **VME Manager placement.** The migration runs through the VME Manager. With the Manager on `vme-bm-01`, all migration traffic uses that host's network plane. CPU and disk on `vme-bm-01` are the values to watch during large migrations.

## Feature comparison: Morpheus migration tool and VMware

Table 2 condenses the lists of what the tool can and cannot do. Parity values: Yes is functionally equivalent, Partial is present with caveats or narrower scope, No is not available, n/a means neither side has an equivalent.

| Capability | VMware equivalent | Morpheus migration tool for VME | Parity |
|---|---|---|---|
| Cold cross-hypervisor migration | HCX cold migration | Built in (VMDK to qcow2 automated) | Yes |
| Bulk migration plans | HCX Bulk Migration (hundreds of VMs) | Yes, capped at 20 VMs per plan | Partial |
| Delta-sync minimal-downtime cutover | HCX Replication Assisted vMotion | No, full-disk transfer per VM | No |
| Live cross-hypervisor migration | None (vMotion is intra-vSphere only) | None | n/a |
| Bidirectional (VMware and HVM) | HCX bidirectional between vSphere instances | One way only (VMware to HVM) | No |
| Automated guest driver substitution | VMware Tools install and repair (broad OS matrix) | virtio injection on Ubuntu 22.04+, RHEL 8+, Windows 2022+ | Partial |
| Pre-flight compatibility checks | HCX pre-flight | Yes | Yes |
| Nondestructive rollback | HCX preserves source | Source left powered off in vSphere | Yes |
| Per-VM network mapping at cutover | HCX network mapping | Yes | Yes |
| Per-VM storage mapping at cutover | HCX storage mapping | Yes | Yes |
| L2 network extension across sites | HCX Network Extension | No, manual IP planning at destination | No |
| IP retention through cutover | HCX Network Extension preserves L2 | No, re-IP or match the destination CIDR | No |
| vApp migration as a unit | HCX preserves vApp where supported | No, individual VMs only | No |
| Template (VMTX) migration | n/a within vSphere | Not migratable: deploy to a VM, migrate, make a template again | No |
| RDM-attached VM migration | Native within vSphere | Not supported: convert to file-backed first | No |
| NPIV preservation | Yes within vSphere | Not supported (also n/a on VPC bare metal) | No |
| vGPU profile migration | Yes within vSphere clusters | Not supported in VME yet | No |
| SR-IOV passthrough preservation | Yes within vSphere | Not supported: reconfigure to virtio first | No |
| Unified source and target inventory | HCX surfaces both in vCenter | Both Clouds visible in the Morpheus UI | Yes |

Table 2. Parity of the Morpheus migration tool with VMware HCX.

## Part 2: Back up VMs with Veeam

![Backup data flow: Veeam Backup and Replication with the VME plug-in. Flow: VME Manager to Veeam Backup and; vme-bm-01 and vme-bm-02: to Backup job: scope,; CBT: incremental to Backup job: scope, (changed blocks); Veeam Backup and to Backup job: scope, (runs); Backup job: scope, to Repository: IBM Cloud; Repository: IBM Cloud to Backup Copy Job; Repository: IBM Cloud to Cross-hypervisor Instant (recovers from).](../images/backup-flow.drawio.svg)

[Download the diagram](../images/backup-flow.drawio.svg) to open and edit it in draw.io. Bold labels are the parts this section describes; grey labels are existing context. Layout file: [backup-flow.json](../diagrams/pages/backup-flow.json).

- 1: Veeam Backup and Replication server with the Plug-in for HPE VME
- 2: Backup job: scope, schedule and retention; image-level and agentless
- 3: Repository on IBM Cloud Object Storage with object lock immutability
- 4: Backup Copy Job for a secondary copy (optional)
- Cross-hypervisor Instant VM Recovery restores to vSphere, Hyper-V or AHV
- Grey: the VME Manager API, the HVM hosts with QEMU guest agent, and Changed Block Tracking

### What Veeam provides

Veeam Backup & Replication v13.0.1 or later, with the Veeam Plug-in for HPE Morpheus VM Essentials (v13 RTM at the March GA), gives agentless, image-based backup of VMs on HVM clusters. The plug-in is a separate download from My Veeam, installed on the Veeam Backup & Replication server. The V&R installer does not include it.

How it works:

- A Veeam Backup & Replication server (Windows or Linux) has network reachability to the VME Manager and the HVM hosts.
- The plug-in adds VME as a hypervisor source. After installation, the Veeam server discovers the VME Manager, the HVM cluster and its VMs.
- Veeam takes a snapshot through the VME control plane, reads the changed blocks with CBT and streams them to a backup repository.
- The QEMU Guest Agent inside each VM quiesces the guest for application-consistent backups where it is supported.
- Repositories can be local Veeam repository volumes, scale-out repositories or S3-compatible object storage, including IBM Cloud Object Storage.

All three versions are required:

- Veeam Backup & Replication v13.0.1 or later
- Veeam Plug-in for HPE VME v13 (RTM) or later
- HPE Morpheus VM Essentials v8.0.11 or later

### What Veeam can do for VME

- **Agentless image-level backup.** No in-guest agent. Backups use hypervisor snapshots and CBT.
- **Incremental backup with CBT.** Later runs read only changed blocks, which reduces backup time and source I/O.
- **Application-consistent backup** through the QEMU guest agent: VSS quiescing on Windows, fsfreeze and pre and post scripts on Linux.
- **Full VM restore** to the original or an alternate HVM cluster.
- **Disk export** as VMDK, VHD or VHDX. This is the cross-hypervisor restore path.
- **Disk publishing.** A backup disk is mounted as a virtual disk on a Windows or Linux server for selective recovery.
- **Guest OS file-level restore**, with or without a dedicated mount server appliance.
- **Cross-hypervisor Instant VM Recovery.** A VME VM backup is restored as a VMware vSphere, Microsoft Hyper-V or Nutanix AHV VM.
- **Secure Restore.** Veeam Threat Hunter or YARA rules scan the backup before the restore.
- **Object storage repositories** on IBM Cloud Object Storage through its S3 compatibility, with immutability when it is configured.
- **Veeam Explorers** for SQL Server, Exchange, SharePoint, Active Directory and Oracle, where the plug-in identifies the application from the backup data.
- **Backup Copy Jobs** to alternate repositories or remote sites for the 3-2-1 rule (three copies, two media types, one off site).

## What Veeam cannot do for VME

- **CBT with the performance of vSphere CBT.** VMware CBT is mature and built into ESXi. The VME equivalent works, but large or busy VMs can show longer initial scans and incremental cycles, mostly on first protection.
- **Direct SAN or Direct NFS transport.** Veeam for VMware reads data straight from SAN or NFS datastores through the proxy and bypasses the ESXi host. The VME plug-in uses network mode through the HVM hypervisor only. This limits throughput on large estates.
- **Hot-Add transport.** There is no equivalent of the vSphere Hot-Add proxy mode. All backups use network transport.
- **vSphere Tags integration.** Veeam policies for VMware select VMs by vSphere Tag. VME has Labels in Morpheus, and the plug-in's integration with Labels for dynamic job scope is less mature.
- **Replication.** Veeam Replication, a separate product, copies VMs between vSphere clusters. The VME plug-in provides backup only. Zerto for VME (Part 3) provides replication.
- **CDP.** Veeam CDP for VMware reaches a sub-minute RPO through the VAIO filter framework. KVM and HVM have no VAIO equivalent, and the VME plug-in has no CDP. CDP on VME needs Zerto.
- **SureBackup (On-Demand Sandbox).** SureBackup boots backups in an isolated environment and runs application tests. The plug-in did not include it at initial GA, so recoverability checks are manual.
- **Guest indexing for some workloads.** File-level recovery needs guest indexing during the backup. The plug-in supports common guest OSes. Application indexing for complex multi-volume database layouts can have gaps compared with the VMware integration.
- **Storage snapshot integration.** Veeam for VMware takes backups from array snapshots on HPE Alletra, Nimble, Primera, Pure Storage, NetApp, Dell and others, which offloads I/O from production. The VME plug-in has no storage-snapshot offload, even on Alletra-backed VME. Backups always use the hypervisor read path.
- **Backup from a replica.** VME has no native VM-level replication, so there are no replica VMs to back up.
- **vSphere Distributed Switch awareness.** Restore workflows on VME map to OVS bridges through the Morpheus network abstraction, which is less rich than vDS port group mapping.
- **A shared update cadence.** The plug-in is released independently of Veeam Backup & Replication. Updates can lag V&R releases, and the plug-in is updated explicitly.

## Veeam on VPC bare metal

- **Server placement.** A Veeam server that runs on the VME cluster it protects depends on that cluster. If VME fails, the backup server may be unrecoverable. A VPC virtual server instance in the same VPC, on a separate subnet, with reachability to the management and storage planes avoids this. A peered VPC isolates the server further.
- **Repository on IBM Cloud Object Storage.** COS is S3-compatible and works as a Veeam repository. Object lock on the bucket gives immutability against ransomware.
- **Bandwidth.** The read path during backup is HVM host, VME control, Veeam server, repository. Network mode is limited by bandwidth, so the backup window depends on it.
- **Repository size.** Capacity is the full backup size plus change rate times retention period. Forever-forward-incremental chains need less capacity and make restores more complex.
- **Licence.** Veeam licenses by VM pack or per socket. The plug-in adds no licence cost and is included with V&R v13.0.1 or later. Protected VMs count against the Veeam Universal License (VUL) entitlement.

## Feature comparison: Veeam for VME and Veeam for vSphere

Table 3 condenses the lists of what Veeam can and cannot do. Parity values are as in Table 2.

| Capability | Veeam for vSphere | Veeam for VME (plug-in) | Parity |
|---|---|---|---|
| Agentless image-level backup | Yes | Yes | Yes |
| Changed Block Tracking | Yes (mature ESXi CBT) | Yes (libvirt and QEMU CBT, longer scans) | Partial |
| Application-consistent quiescing | Yes (VMware Tools: VSS, fsfreeze) | Yes (QEMU Guest Agent: VSS, fsfreeze) | Yes |
| Direct SAN transport | Yes | No | No |
| Direct NFS transport | Yes | No | No |
| Hot-Add (SCSI hot-add) transport | Yes | No | No |
| Network (NBD) transport | Yes | Yes, the only mode | Yes |
| Storage-array snapshot offload | Yes | No | No |
| Full VM restore (original or alternate target) | Yes | Yes | Yes |
| Disk export (VMDK, VHD, VHDX) | Yes | Yes | Yes |
| Disk publishing for selective recovery | Yes | Yes | Yes |
| Guest OS file-level restore | Yes | Yes | Yes |
| Cross-hypervisor Instant VM Recovery | Yes | Yes (VME to vSphere, Hyper-V or AHV) | Yes |
| Veeam Explorers | Yes | Yes (heuristic identification from backup data) | Partial |
| Secure Restore | Yes | Yes | Yes |
| Repository on object storage with immutability | Yes (S3 object lock) | Yes (IBM COS object lock) | Yes |
| Backup Copy Jobs (3-2-1) | Yes | Yes | Yes |
| Continuous VM replication (Veeam Replication) | Yes | No, backup-only plug-in | No |
| CDP (sub-minute RPO through VAIO) | Yes | No (no VAIO in KVM) | No |
| SureBackup (automated recovery testing) | Yes | No (not at initial GA) | No |
| Dynamic protection scope through tags | Yes (vSphere Tags) | Partial (Morpheus Labels, less mature) | Partial |
| Backup from replica VMs | Yes | No (no native replication on VME) | No |
| Distributed switch awareness in restore | Yes (vDS) | OVS through the Morpheus abstraction, less rich | Partial |
| Plug-in and core update cadence | One product | Plug-in releases independently of V&R core | No (operational overhead) |

Table 3. Parity of Veeam for VME with Veeam for vSphere.

## Part 3: Recover VMs with Zerto

![Disaster recovery data flow: Zerto for HPE VME (CDP). Flow: Zerto Virtual Manager to vme-bm-01 + VRA; Virtual Protection Group to vme-bm-02 + VRA; Virtual Protection Group to Protected production VMs: (protects); vme-bm-01 + VRA to HVM host A + VRA (CDP stream); vme-bm-02 + VRA to HVM host B + VRA; Peer ZVM to HVM host A + VRA; HVM host B + VRA to Journal: rolling; Recovery VMs to Isolated test network (failover drills); Journal: rolling to IBM Cloud Object Storage (daily LTR).](../images/dr-flow.drawio.svg)

[Download the diagram](../images/dr-flow.drawio.svg) to open and edit it in draw.io. Bold labels are the parts this section describes; grey labels are existing context. Layout file: [dr-flow.json](../diagrams/pages/dr-flow.json).

- 1: Zerto Virtual Manager (ZVM) at each site
- 2: Virtual Protection Group (VPG) of VMs protected together
- 3: Virtual Replication Appliance (VRA) on each protected HVM host
- 4: VRAs on the recovery HVM hosts
- 5: Journal of writes per VM, 24 hours to 7 days
- 6: Long-term retention on IBM Cloud Object Storage, daily and immutable
- Isolated test network for failover drills; recovery VMs stay latent until failover

### What Zerto provides

Zerto, part of HPE, provides Continuous Data Protection for VME. It is generally available (Table 1). Zerto for VME replicates HVM to HVM with an RPO of seconds, journal-based rollback and orchestrated failover. These are the disaster recovery and cyber recovery patterns Zerto established on VMware.

How it works:

- A **ZVM** runs at each site: one protected site and one or more recovery sites.
- A **VRA** runs on each HVM host. It intercepts writes at the libvirt and QEMU layer and replicates them to the recovery site.
- **VPGs** define which VMs protect together, typically a multi-tier application or a related workload set.
- **Journals** at the recovery site hold every write of each protected VM for the configured history window, typically 24 hours to 7 days.
- **Checkpoints** are written every few seconds. A checkpoint can be tagged as a known good state, for example before a change or a patch.
- **LTR** offloads checkpoints daily to S3-compatible storage, NAS or deduplication appliances. IBM Cloud Object Storage is a supported LTR target.

### What Zerto can do for VME

- **Continuous Data Protection.** Writes replicate in near real time with an RPO of seconds, a much shorter interval than the minutes to hours of snapshot-based backup.
- **Journal-based rollback** to any point within the journal window. For ransomware recovery this is a recovery to a point 30 seconds before the encryption.
- **Virtual Protection Groups.** All VMs in a VPG replicate consistently and recover together.
- **Boot order and dependencies** within a VPG, for example database, then app server, then web tier.
- **Failover testing.** A VPG starts in an isolated test network at the recovery site and is removed after validation. Production replication is not affected, so drills can run as often as needed.
- **Live failover.** The recovery site becomes active in a real disaster.
- **Reverse protection.** After a failover, replication runs from the recovery site back to the original site.
- **Failback** to the original site, with the changes accumulated at the recovery site.
- **Separate test and failover networks.** Tests run in isolation, and a real failover lands on production VLANs.
- **Long-Term Retention.** Daily checkpoints go to S3 object storage for compliance retention of months to years. On VPC this maps to IBM Cloud Object Storage with immutability.
- **Re-IP on recovery** when the QEMU Guest Agent is installed inside the VM.
- **Site pairing** of several recovery sites for multi-target replication.
- **HVM-to-HVM replication**, the supported pattern: two VME clusters, for example from `eu-de` to `eu-gb`.

## What Zerto cannot do for VME

Items marked "per Zerto's known issues" come from Zerto's documentation.

- **VMware-to-HVM replication.** Zerto replicates VMware to VMware and HVM to HVM. Cross-platform paths are not supported at GA. The Morpheus migration tool (Part 1) migrates VMware to HVM.
- **VAIO write interception.** Zerto on VMware uses the VAIO framework in the ESXi kernel. VME uses interception at the libvirt and QEMU layer. The function is similar and the host CPU and memory overhead is more visible.
- **Live storage migration of a protected VM.** Per Zerto's known issues, a Storage Live Migration of a VM protected by HPE Zerto needs the VM powered off, migrated and powered on. On VMware, Zerto-protected VMs are Storage vMotioned while running.
- **Re-IP without the QEMU Guest Agent.** Per Zerto's known issues, Re-IP needs the QEMU Guest Agent on all protected VMs. When a protected VM is powered off, Zerto cannot tell whether the agent is installed. During recovery it tries Re-IP anyway, and Re-IP fails if the agent is absent. VMware Tools provide the equivalent on VMware with broader integration. In practice, the agent must be installed and running on every protected VM, otherwise recovered VMs boot with their original IPs.
- **SELinux policies.** Per Zerto's known issues, stricter SELinux policies on distributions such as CentOS and Rocky Linux block the guest agent command `guest-exec`, which Zerto uses for several operations. These guests need SELinux policy exceptions or have limited functionality.
- **Changing the recovery host or datastore after the failover commit.** Per Zerto's known issues, a Host or Data Store that was set cannot change after the failover is committed.
- **Editing a VPG during failover.** Per Zerto's known issues, editing the VPG after a test or live failover can trigger Reverse Protection that was not configured in the recovery operation. Leaving the VPG unchanged until the failover state is resolved avoids it.
- **Migrating a recovered VM during a failover test.** Per Zerto's known issues, migrating the recovered VM to another host during a Failover Test harms data consistency. The documented workaround is to wait until the failover completes for that VM, then migrate it.
- **vSphere Distributed Switch integration.** Zerto for VME maps networks to OVS bridges through the VME network abstraction.
- **Automatic recovery folder creation.** Per Zerto's known issues, a Clone or Move operation is likely to fail if the VM's default recovery folder does not exist. DR runbooks pre-create the folders or verify that they exist.
- **vRA and vRO orchestration plug-ins.** There is no Morpheus equivalent at GA. DR automation uses the Zerto API or REST.
- **vSAN optimizations.** With NFS-only storage on VPC bare metal, none apply, and VME has no storage-specific equivalent.
- **Per-VM bandwidth shaping at VMware granularity.** Per-VM replication bandwidth controls exist and are reportedly less granular than on VMware. Tuning happens mostly at the VPG level.

## Ransomware and cyber recovery with Zerto

Zerto's CDP is the only seconds-RPO replication available for the VME-on-VPC pattern. RackWare RMM and Wanclouds VPC+ are sync-based migration tools, and Veeam is snapshot-based backup.

- Seconds-RPO replication keeps the recovery site within a few seconds of production.
- Journal-based rollback recovers to a point before the encryption began, not only to the last backup.
- Failover testing validates recovery procedures regularly, in isolation.
- Immutable LTR to IBM Cloud Object Storage gives compliance-grade retention.
- Combined with Cloud Object Storage cyber vault controls (context-based restrictions, WORM and account isolation), this forms a layered cyber recovery posture stronger than backup alone.

## Zerto on VPC bare metal

- **Two clusters.** Zerto needs a source and a target. HVM to HVM means two VME clusters, on VPC typically one per region (for example `eu-de` and `eu-gb`), connected by transit gateway or VPC peering.
- **Latency.** Replication latency affects RPO. London to Frankfurt is about 10 to 15 ms round trip on IBM Cloud, which suits Zerto's asynchronous replication. London to Washington is 70 to 80 ms, which works with a higher RPO floor.
- **Bandwidth.** Cross-region traffic on IBM Cloud is billed and rate-limited by gateway type. Continuous replication of several VMs sets a sustained throughput requirement and egress cost.
- **VRA overhead.** The ZVM deploys one VRA per HVM host. A VRA typically uses 8 GB RAM and 2 vCPUs, so the cluster is sized with that overhead.
- **LTR target.** IBM Cloud Object Storage with immutability is the LTR target for VME on VPC. One bucket serves as Veeam repository and Zerto LTR target, with a different prefix for each.
- **Licence.** Zerto is licensed per VM, not per socket. The count is the number of protected VMs across all VPGs.

## Feature comparison: Zerto for VME and Zerto for VMware

Table 4 condenses the lists of what Zerto can and cannot do. Parity values are as in Table 2.

| Capability | Zerto for VMware | Zerto for VME | Parity |
|---|---|---|---|
| Continuous Data Protection (seconds RPO) | Yes | Yes | Yes |
| Journal-based rollback to any point in the window | Yes | Yes | Yes |
| Virtual Protection Groups | Yes | Yes | Yes |
| Boot order and dependencies in a VPG | Yes | Yes | Yes |
| Isolated failover testing | Yes | Yes | Yes |
| Live failover to the recovery site | Yes | Yes | Yes |
| Reverse protection after failover | Yes | Yes | Yes |
| Failback to the original site | Yes | Yes | Yes |
| Long-Term Retention to object storage | Yes (S3, Azure, NAS) | Yes (S3, including IBM Cloud Object Storage) | Yes |
| Multi-target site pairing | Yes | Yes | Yes |
| Replication within a platform | VMware to VMware | HVM to HVM | Yes (each within its platform) |
| Cross-platform replication (VMware and HVM) | n/a | Not supported at GA | No |
| Write-interception mechanism | VAIO filter (in-kernel ESXi) | libvirt and QEMU layer | Partial (more host CPU and RAM overhead) |
| Re-IP of recovered VMs | Yes (broad, through VMware Tools) | Yes, needs the QEMU Guest Agent installed and verified before failover | Partial (narrower preconditions) |
| Storage live migration of a protected VM without power-off | Yes (Storage vMotion) | No, power off, migrate, power on | No |
| Edit a VPG during failover state | Generally safe | Can trigger unintended Reverse Protection | Partial |
| Migrate a recovered VM during a failover test | Allowed (DRS-aware) | Harms data consistency, wait for failover completion | No |
| Recovery host or datastore change after commit | Flexible | Locked once committed | No |
| Automatic recovery folder creation | Yes | No, pre-create or the operation fails | No |
| Network mapping at recovery | Yes (vDS integration) | Yes (OVS through the Morpheus abstraction) | Partial |
| vRA and vRO orchestration plug-ins | Yes | No | No |
| vSAN-specific optimizations | Yes | n/a (NFS-only on VPC bare metal) | n/a |
| Per-VM bandwidth shaping | Granular per VM | Less granular, apply at VPG level | Partial |
| SELinux compatibility on guests | Generally clean | `guest-exec` blocked by default SELinux on CentOS and Rocky, policy work needed | Partial |

Table 4. Parity of Zerto for VME with Zerto for VMware.

## Which tool covers which need

| Need | Tool | Notes |
|---|---|---|
| One-shot migration, VMware to HVM | Morpheus built-in | Cold, up to 20 VMs per plan, no extra licence |
| Minimal-downtime migration, VMware to HVM | Zerto for VME (when cross-platform is supported) or third-party (RackWare, Wanclouds) | Zerto cross-platform is not GA for VME |
| Snapshot backup of HVM VMs | Veeam with the VME plug-in | Agentless, image-level, CBT |
| Backup to immutable object storage | Veeam with IBM Cloud Object Storage | COS object lock |
| Continuous replication, HVM to HVM | Zerto for VME | Seconds RPO, journal-based |
| Cyber recovery and ransomware rollback | Zerto for VME with COS for LTR | Journal rollback and immutable retention |
| Cross-hypervisor restore from an HVM backup | Veeam Instant VM Recovery | Restore as a VMware, Hyper-V or AHV VM |
| Long-term backup retention | Veeam (through SOBR) or Zerto LTR | Both target IBM Cloud Object Storage |
| Failover testing | Zerto failover test | Isolated test network, no production impact |

Table 5. Tool for each need.

## Responsibilities and support model

Two software vendors join the VME-on-VPC base build for this workstream: HPE, which owns VME, the built-in migration tool and Zerto (acquired in 2021), and Veeam, which owns Veeam Backup & Replication and the VME plug-in. With IBM as cloud provider and the customer as integrator, four parties are accountable. As in [architecture.md](architecture.md), no joint support agreement covers the combined stack. Each vendor supports its own product against its own published configurations. This section adds to the responsibility model in [architecture.md](architecture.md), which covers the IBM Cloud, VME and HPE EULA basics.

### IBM Cloud surface added by backup and DR

- **IBM Cloud Object Storage** is the Veeam repository and Zerto LTR target. IBM operates the service. The customer owns bucket creation, IAM policies, object-lock retention values, the encryption choice (platform-managed or a Key Protect root key), the region and cross-region replication policy, and the compliance attestations that protected data classes need.
- **Cross-region or cross-VPC connectivity** carries Zerto HVM-to-HVM replication. Transit Gateway and inter-region transit are IBM services. The customer designs the topology, sizes bandwidth and pays the cross-region egress charges.

### HPE

HPE owns VME, the Morpheus migration tool and Zerto, and applies the same support position to all three.

- **VME and the migration tool** have the same HCL boundary as in [architecture.md](architecture.md). The hardware is not on HPE's Compatibility List, so this is not an HPE-supported configuration. That is the author's lab finding, not a statement of HPE policy. Defects that reproduce only on IBM Cloud bare metal are outside support scope.
- **Zerto for HVM** is an HPE company product. Support, licensing and the Interoperability Matrix go through HPE and Zerto. Zerto for HVM lists HPE Morpheus VM Essentials as a supported source and target hypervisor. It does not attest to IBM Cloud VPC bare metal as the compute. A Zerto case that depends on host-level hypervisor behaviour can pass to VME support, which meets the same unvalidated-platform limit.
- **Zerto licences** are perpetual or subscription, per protected VM. Perpetual licences need maintenance and support, and lapsed maintenance ends support eligibility. Zerto migration licences last 6 months from order fulfilment, so they do not suit steady-state DR.

### Veeam

Veeam Software owns Veeam Backup & Replication and the VME plug-in. Veeam distributes and supports the plug-in and coordinates with HPE on the VME integration surface.

- **Supported configurations** are tied to specific VME appliance, host-agent and `morpheus-ws-node` package versions. At the time of writing these are VME 8.0.13 or 8.1, host agent 3.1.3 or later and `morpheus-ws-node` 3.3.19-1 or later. A configuration outside those versions has narrower support or none. Veeam's current matrix is the authority, and the customer checks it before every upgrade.
- **The Veeam EULA** allows internal business use only, forbids transfer or export to embargoed destinations and makes the customer reimburse Veeam for support effort that traces to customer fault.
- **Evaluation licences** receive no support under the EULA. Production protection on a trial is contractually unsupported.
- **Subscription customers** have support during the active term. Perpetual customers keep annual Support and Maintenance current, and lapsed maintenance ends support eligibility.
- **The plug-in lifecycle** is independent of V&R. The customer tracks three compatible versions: V&R, plug-in and VME.

### Customer

Table 6 lists the customer responsibilities this workstream adds to those in [architecture.md](architecture.md).

| Area | Customer responsibility |
|---|---|
| Veeam B&R server | Procurement, OS lifecycle, patching, network reachability to the VME control and storage planes, secrets and credentials, and the placement decision (separate VPC or peer, to avoid depending on the cluster it protects). |
| Veeam plug-in lifecycle | Tracking V&R, plug-in and VME compatibility and scheduling upgrades. The plug-in does not update with V&R. |
| Zerto ZVM and VRAs | Deployment and operation of the ZVM appliances and per-host VRAs. CPU and memory headroom on HVM hosts is the customer's sizing decision. |
| Backup repositories and LTR targets | COS bucket creation, IAM, object-lock retention values, encryption choice, capacity sizing and reconciling the immutability policy with legal retention obligations. |
| DR runbooks and drills | Writing, exercising and maintaining failover and failback runbooks. No vendor runs a drill for the customer. RTO commitments belong to the customer. |
| Cross-region data flows | Which regions hold replicas, data-residency effects (for example GDPR for EU customer data replicated outside the EU), encryption in transit and any data-processor contracts that follow. |
| Licensing tracking | Veeam VUL entitlements against protected VM count, Zerto per-VM count against VPGs, and HPE VME socket count against cluster size, each against its own EULA. |
| Combined-system support | Deciding which vendor owns a symptom and coordinating multi-vendor cases. Neither Veeam, HPE nor IBM coordinates the others. |

Table 6. Customer responsibilities added by migration, backup and DR.

## Which vendor owns a symptom

Many production issues have no clean owner. The order of questions:

1. A symptom in the application or VM guest is the customer's workload, not a vendor case.
2. A symptom in the Veeam UI or job result goes to Veeam, which may involve HPE.
3. A symptom in the Zerto UI or VPG state goes to HPE and Zerto support.
4. A symptom on a VME host (libvirt error, OVS fault, NFS stall) goes to HPE VME support. The HCL question comes early.
5. A symptom in IBM Cloud (VPC SDN, bare metal, File Storage, COS, TGW) goes to IBM Cloud support.
6. A symptom that spans layers, for example a backup that fails because a snapshot races with a host-level NFS stall, is coordinated by the customer. Each vendor scopes only its own part.

This is why Veeam, Zerto and HPE each support their own product and none supports the combination on this hardware. A customer that takes this stack carries integrator-of-record accountability across three vendors.

## What the stack can and cannot do

Migration, backup and DR all work on a VME cluster on IBM Cloud VPC bare metal. All three tools are GA, run on top of the hypervisor layer without regard to the hardware, and integrate with IBM Cloud Object Storage for repository or LTR targets.

The stack does not match VMware feature parity:

- Migration is cold, one way and capped at 20 VMs per plan.
- Backup has no Direct SAN or NFS transport, no CDP and no storage snapshot integration.
- DR has more caveats around VPG editing, storage migration of protected VMs, QEMU Guest Agent dependencies and SELinux.

It suits workloads whose recovery need is low-RPO backup with cyber recovery rollback. It does not suit zero-RPO synchronous replication with vSphere-grade operational maturity. Workloads that depend on RDMs, vGPU, SR-IOV, vDS-specific features or specific regulatory RPO and RTO values need VMware parity, and VME on VPC bare metal does not provide it. Workloads that need KVM-based virtualization with backup and DR, which covers most enterprise workloads, fit.

## What to validate before committing to this stack

1. **Source guest OS inventory.** Which fraction is in the migration tool's supported matrix? Anything outside needs a manual migration plan.
2. **Source storage features.** RDMs, NPIV and vSAN-specific features each block migration until the VM is redesigned.
3. **Backup window and RTO.** Does network-mode-only backup meet the window, and is the bandwidth sized?
4. **RPO.** Does the seconds-level RPO of Zerto meet the requirement? Neither Zerto nor any other tool provides synchronous replication on VPC bare metal.
5. **Cyber recovery.** Is journal-based rollback the main need, and is COS immutability enough for LTR?
6. **Operational maturity.** Does the customer accept adapting VMware-equivalent runbooks on a stack whose known-issues lists are still growing?
7. **Support position.** Does the customer accept support by Veeam, Zerto and HPE individually on hardware that is not on the HPE HCL, with integrator-of-record accountability across three vendors, as in [Responsibilities and support model](#responsibilities-and-support-model)? This answer decides whether the stack is a proof of concept or a production answer.

## Next steps

- [Migrate a VMware VM to HPE Morpheus VM Essentials](migrate.md)
- [Operate a VME cluster on IBM Cloud VPC bare metal](operations.md)

## Where these come from

- Veeam, End User License Agreement: [https://www.veeam.com/legal/eula.html](https://www.veeam.com/legal/eula.html)
- Veeam, Licensing Policy: [https://www.veeam.com/legal/licensing-policy.html](https://www.veeam.com/legal/licensing-policy.html)
- Veeam, HPE Morpheus VM Essentials platform support (User Guide): [https://helpcenter.veeam.com/docs/vbr/userguide/platform_support_hpe_vme.html](https://helpcenter.veeam.com/docs/vbr/userguide/platform_support_hpe_vme.html)
- Veeam, Plug-in for HPE Morpheus VM Essentials, product page: [https://www.veeam.com/products/virtual/hpe-morpheus-backup.html](https://www.veeam.com/products/virtual/hpe-morpheus-backup.html)
- Zerto and HPE, Interoperability Matrix (all versions): [https://help.zerto.com/bundle/Operability.Matrix.HTML/page/Interoperability_Matrix_for_All_Zerto_Versions.htm](https://help.zerto.com/bundle/Operability.Matrix.HTML/page/Interoperability_Matrix_for_All_Zerto_Versions.htm)
- Zerto for HVM, Supported Features and Configurations: [https://help.zerto.com/bundle/Deploy.HVM.HTML.10.8/page/Supported_Features_and_Configurations.htm](https://help.zerto.com/bundle/Deploy.HVM.HTML.10.8/page/Supported_Features_and_Configurations.htm)
- HPE Zerto Software, product page: [https://www.hpe.com/us/en/zerto-software.html](https://www.hpe.com/us/en/zerto-software.html)
- HPE Zerto QuickSpecs: [https://www.hpe.com/us/en/collaterals/collateral.a00006013enw.html](https://www.hpe.com/us/en/collaterals/collateral.a00006013enw.html)

IBM Cloud and HPE or Morpheus EULA references are in [architecture.md](architecture.md).

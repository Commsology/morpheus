# HPE Morpheus VM Essentials architecture on IBM Cloud VPC

This reference architecture runs HPE Morpheus VM Essentials on IBM Cloud VPC bare metal with shared NFS storage. It is a lab design, not an HPE-supported one.

The design places a VME cluster in region `eu-de`, zone `eu-de-2`. The cluster uses IBM Cloud File Storage for VPC as its datastore. It joins the account's existing Frankfurt transit gateway `tgw-de`, so it reaches the classic infrastructure, the NSX-T edges and the sibling VPCs. The cluster supports live migration, best-effort high availability (HA) and basic VM lifecycle operations under the VME management plane.

![Five host interfaces, five subnets, the Manager and the region services. Flow: Bare metal hosts to vme-subnet-mgmt 10.10.0.0/24; Bare metal hosts to subnet-migration 10.10.10.0/24; Bare metal hosts to subnet-workload 10.10.20.0/24; Bare metal hosts to subnet-storage 10.10.30.0/24; Bare metal hosts to vme-subnet-overlay 10.10.70.0/24; VME Manager VM vme-mgr-01 to vme-subnet-mgmt 10.10.0.0/24; subnet-storage 10.10.30.0/24 to File share; vme-subnet-mgmt 10.10.0.0/24 to Public gateway; subnet-workload 10.10.20.0/24 to Public gateway; vme-subnet-mgmt 10.10.0.0/24 to Transit gateway. Numbered items: 1, Hosts, five PCI interfaces, one role each; 2-6, One subnet and security group per interface; 7, NFS datastore on the storage subnet; 8, Public gateway on mgmt and workload only; 9, Manager VM on the mgmt subnet; 10, VPC default ACL, route table, SG; 11-15, Region services.](../images/architecture.drawio.svg)

[Download the diagram](../images/architecture.drawio.svg) to open and edit it in draw.io. Bold labels are the parts this page describes; grey labels are existing context. Layout file: [architecture.json](../diagrams/pages/architecture.json).

- 1: Hosts, five PCI interfaces, one role each
- 2-6: One subnet and security group per interface
- 7: NFS datastore reached over the storage subnet
- 8: Public gateway attached to mgmt and workload only
- 9: VME Manager VM on the mgmt subnet
- 10: VPC default ACL, routing table and security group, renamed
- 11-15: Region services: DNS Services, Key Protect, IBM Cloud Logs with Activity Tracker, IBM Cloud Monitoring, Security and Compliance Center
- Dashed arrow: operator path over the existing transit gateway tgw-de to the mgmt subnet

## Status

This is a lab and proof-of-concept deployment. The bare metal hardware is not on HPE's certified compatibility list, so the combination is not an HPE-supported configuration. The author built and tested it in a lab. That is the author's own finding, not a statement of HPE policy. The design serves demonstration, evaluation and internal validation of the VME hypervisor and management capabilities.

Out of scope: HPE-supported production deployment, Alletra storage integration, Ceph hyperconverged (HCI) mode, multi-zone clustering and Zerto disaster-recovery replication. Each is possible as a follow-on, and each adds complexity that hides the core design.

## Terms used in this page

- **HVM (HPE Virtualization Manager):** the hypervisor runtime. It is KVM, QEMU, libvirt, Open vSwitch (OVS) integration and an HPE cluster agent, installed on each host from a `.deb` package. The HVM cluster is the set of hosts that speak the HVM protocol for live migration, HA and scheduling.
- **VME (HPE Morpheus VM Essentials):** the product. It bundles HVM as the hypervisor under a Morpheus-derived management plane.
- **VME Manager:** a qcow2 appliance VM that runs the web UI, role-based access control (RBAC), the provisioning catalog and lifecycle orchestration. It sends commands to HVM on each host.
- **VME cluster and HVM cluster:** the same set of nodes, seen from the management plane and from the hypervisor plane. In this design `vme-bm-01` runs the VME Manager VM and the HVM hypervisor. Hosts `vme-bm-02` onward run HVM only.
- **PCI interface:** a network interface that IBM Cloud VPC presents to the bare metal operating system as a separate PCI device. Each has its own MAC address, allowed VLAN list and IP spoofing setting.
- **VNI (virtual network interface):** the VPC object behind a PCI interface.
- **OVS (Open vSwitch):** the software switch that connects VMs to a host network interface and tags VLANs.
- **Public gateway (PGW):** a zonal service that gives a subnet outbound NAT to the internet. It does not allow inbound connections.
- **Transit gateway (TGW):** the IBM Cloud router that connects VPCs, classic infrastructure and other networks at Layer 3.
- **BYOK (bring your own key):** encryption where the customer holds the root key in its own key management service. Here that service is IBM Cloud Key Protect.
- **SCC (Security and Compliance Center):** the IBM Cloud service that scans a scope against a profile and reports findings.
- **HCL (hardware compatibility list):** HPE's *VM Essentials Software Compatibility Matrix*, the list of hardware that HPE has tested with VME.
- **HCI (hyperconverged infrastructure):** a layout where the hosts' local disks provide shared storage. Here that would be Ceph.

## Parameters

Table 1 lists the values that size the cluster. `HVM_NODES` is the single source of truth for cluster size. Every number derived from it, such as the HA survivor count and license socket use, assumes the value in the table.

| Parameter | Value | Notes |
|---|---|---|
| `HVM_NODES` | 2 | Equals `VME_BM_COUNT` in the build guide. Non-HCI Layout 1.2 needs at least 2 nodes. Ceph HCI needs at least 3 for storage quorum. Adding nodes later needs no rebuild. |
| Bare metal profile | `mx2-metal-96x768` | 48 cores, 768 GB RAM, no local NVMe. |
| Sockets per node | 2 | Used to size against the 6-socket trial license. |
| Cluster mode | HVM Layout 1.2, non-HCI | Shared NFS, not Ceph. |

Table 1. Cluster parameters.

## Topology

The VPC `vme-vpc` has five subnets. Table 2 maps each of the five PCI interfaces to its subnet. The workload bridge is named `cmpt`, the name Morpheus gives it. The host `vme-bm-01` runs the VME Manager VM and an HVM host. The hosts `vme-bm-02` onward run HVM only. The File Storage share is mounted from `subnet-storage`. The public gateway `vme-pgw` in `eu-de-2` is attached to `subnet-mgmt` and `subnet-workload`. It is not attached to `subnet-migration`, `subnet-storage` or `subnet-overlay`.

Table 2 maps each PCI interface to its subnet and host role.

| PCI interface | Subnet | Linux role | Used for |
|---|---|---|---|
| `pci1-mgmt` | `subnet-mgmt` (10.10.0.0/24) | `mgmt0` | Host management IP |
| `pci2-migration` | `subnet-migration` (10.10.10.0/24) | `mig0` | Live migration |
| `pci3-workload` | `subnet-workload` (10.10.20.0/24) | `cmpt` (OVS, spoofing on) | Tenant VM traffic |
| `pci4-storage` | `subnet-storage` (10.10.30.0/24) | `stor0` | NFS, MTU 9000 |
| `pci5-overlay` | `vme-subnet-overlay` (10.10.70.0/24) | `vxln` (OVS, VXLAN VTEP) | Overlay underlay |

Table 2. Network planes of each bare metal host.

## Components

| Component | Where it runs | Purpose |
|---|---|---|
| Bare metal hosts `vme-bm-01` to `vme-bm-NN` | `eu-de-2` | Ubuntu 24.04 plus HVM. `NN` equals `HVM_NODES`. |
| VME Manager `vme-mgr-01` (10.10.0.20) | VM on `vme-bm-01` | Web UI, RBAC, catalog, orchestration |
| File Storage for VPC share `share-vme-datastore` | `eu-de-2` | Shared datastore |
| Public gateway `vme-pgw` | `eu-de-2` | Outbound NAT for `subnet-mgmt` and `subnet-workload` |
| Transit gateway `tgw-de` | Existing, Frankfurt | Connects the VPC to the account fabric |
| Key Protect `vme-kp`, DNS Services `vme-dns`, Cloud Logs `vme-logs`, Cloud Monitoring `vme-monitoring`, SCC `vme-scc` | `eu-de` | Encryption keys, names, logs, metrics, compliance |

Table 3. Components of the design.

## Design requirements

Each decision is a row with a stable ID. The Justification column lists the facts that make the requirement necessary. The Implication column states what the requirement costs or rules out.

### Base design

| Requirement ID | Design requirement | Justification | Implication |
|---|---|---|---|
| VME-BASE-REQD-001 | Use the stock IBM Cloud `ibm-ubuntu-24-04-*` image as the host operating system. Install VME on top from the HPE-provided Debian package. | <ul><li>HPE publishes a bootable HVM installer ISO, but IBM Cloud VPC bare metal does not accept custom-boot ISOs without the Generic OS and iPXE workaround.</li><li>Layout 1.2 requires Ubuntu 24.04.</li></ul> | No custom images. The customer owns OS patching after first boot. |
| VME-BASE-REQD-002 | Use NFS as the only datastore. | <ul><li>IBM Cloud VPC bare metal does not support block storage attachment.</li></ul> | Array-offloaded snapshots, the Alletra storage plugin and array-replication DR are unavailable. Live migration, file-level snapshots and HA work normally on NFS. |
| VME-BASE-REQD-003 | Use five PCI interfaces per host, one role each: management, live migration, VM workloads, NFS storage and the VXLAN overlay underlay. | <ul><li>Each PCI interface is a separate trunked uplink into the VPC fabric, on its own subnet and security group.</li><li>VXLAN tenant networks need their own underlay NIC, and the other four planes have other roles.</li></ul> | Five subnets and five security groups to maintain. The profile allows up to 128 network attachments and up to 8 PCI primary attachments. |

Table 4. Base design requirements.

## Network plane design

The next sections describe each plane. The management plane runs at MTU 1500. The planes are logical separation over the same 2x100GbE physical NICs. VPC presents them as distinct PCI devices with independent MAC addresses, allowed VLAN lists and IP spoofing settings. There is no LACP bond in the operating system, because VPC handles physical NIC redundancy.

For VM-networking capabilities and constraints, see [VM networking on HVM and IBM Cloud VPC](network.md).

### Network design requirements

| Requirement ID | Design requirement | Justification | Implication |
|---|---|---|---|
| VME-NET-REQD-001 | Let Morpheus create and own the `cmpt` (workload) and `vxln` (overlay) OVS bridges. | <ul><li>The agent builds them from `computeInterfaceName` and `overlayInterfaceName` in the cluster-create body and persists them in `/etc/netplan/61-mvm-compute.yaml` and `/etc/netplan/61-mvm-overlay.yaml`.</li><li>A bridge created ahead of host-add blocks `netplan-ovs-cmpt.service` from claiming the uplink. The error reads `"--may-exist add-port cmpt enp180s0np0" but enp180s0np0 is actually attached to bridge br-vm`.</li></ul> | The operator does not create these bridges. |
| VME-NET-REQD-002 | Create the `mgmt` OVS bridge before host-add. | <ul><li>The Manager VM attaches to it before Morpheus runs.</li></ul> | The `mgmt` bridge is the one OVS bridge the operator builds. |
| VME-NET-REQD-003 | Use plain Linux NICs for the migration, storage and overlay-underlay planes outside the Morpheus-built bridges. | <ul><li>Only the workload plane and the overlay plane need OVS.</li></ul> | None. |
| VME-NET-REQD-004 | Turn IP spoofing on for `pci3-workload` only. | <ul><li>VMs have MAC addresses and IPs distinct from the host's PCI interface. Without spoofing allowed, the VPC SDN drops frames from VMs.</li><li>VTEPs, the Manager parent interface and the other planes source only their own addresses.</li></ul> | VPC no longer filters source addresses on `pci3`. Security groups apply at the VNI edge, not per VM. |
| VME-NET-REQD-005 | Run jumbo frames (MTU 9000) on `pci2-migration`, `pci4-storage` and `pci5-overlay`. Keep `pci3-workload` at MTU 1500. | <ul><li>Migration, storage and overlay traffic never leaves the VPC through a public gateway or the TGW.</li><li>The overlay carries 1500-byte inner frames plus about 50 bytes of VXLAN, IP and Ethernet overhead.</li><li>Workload traffic leaves through the public gateway or the TGW, which do not carry jumbo frames end to end.</li></ul> | MTU must match on every element of the path, so a host with the wrong MTU stalls traffic. |
| VME-NET-REQD-006 | Attach the public gateway `vme-pgw` to `subnet-mgmt` and `subnet-workload` only. | <ul><li>Hosts need outbound access for `apt` updates and operator tools. Tenant VMs need it for cloud-init, package mirrors and external services.</li><li>The migration, storage and overlay planes are east-west only.</li><li>A public gateway gives outbound NAT only. Inbound access stays governed by floating IPs and security groups.</li></ul> | Outbound destinations are not restricted until per-tier security groups exist. |
| VME-NET-REQD-007 | Create the VPC address prefix manually as `10.10.0.0/16`. Do not use automatic allocation. | <ul><li>Automatic allocation gives `10.243.64.0/18` in `eu-de-2`. That range collides with other VPCs that are already attached to `tgw-de`.</li><li>A check against the live TGW route report found no longer-match conflict for `10.10.0.0/16`.</li></ul> | CIDR planning stays with the customer. |

Table 5. Network design requirements.

## Network planes

### pci1 management plane

- **Purpose:** communication between the VME Manager and the hosts, SSH, OS package updates and the cluster control plane.
- **Subnet:** `subnet-mgmt` (10.10.0.0/24).
- **Linux interface:** the `enp*` device whose address is in 10.10.0.0/24. It is `enp177s0np0` on both current hosts. VPC does not guarantee slot assignment.
- **OVS:** none on the parent. The host management IP is on the untagged PCI interface. A separate OVS bridge `mgmt` carries only VM traffic, with a tagged Linux sub-interface (`enp177s0np0.10` or equivalent) as uplink. The bridge and the parent interface share the physical NIC and are separated by VLAN tag.
- **MTU:** 1500, the default.
- **IP spoofing:** off. IBM Cloud creates primary VNIs with `allow_ip_spoofing=true` by default when you use `--pnac-vni-*`, so set it to false after creation.
- **Allowed VLANs:** `[10]` on the parent. This admits the Manager VM's child attachment. Add VLANs to admit more VMs with a management-subnet identity.
- **Security group:** `sg-mgmt` allows SSH (22) from the operator CIDR, HTTPS (443) to and from the VME Manager, and ICMP within the subnet.
- **Floating IP:** attached to `vme-bm-01` only, for first access to the VME Manager UI. Release it once a bastion or VPN is in place.
- **Public gateway:** `vme-pgw` is attached.

#### Manager VM connectivity

The VME Manager VM (`vme-mgr-01`, 10.10.0.20) is a first-class VPC endpoint, not a passenger behind the host's management VNI.

- A `bare-metal-server-network-attachment` of `interface-type=vlan` is created on `pci1-mgmt` with `--vlan 10` and `--allow-to-float true`. It owns its own VNI, its own MAC and the reserved IP `vme-mgr-mgmt-rip` (10.10.0.20). `--allow-to-float` lets the attachment move between hosts if the Manager VM live-migrates.
- Inside the host, the Manager VM is a libvirt domain whose virtio NIC plugs into the OVS bridge `mgmt`. The bridge uplink is `enp177s0np0.10`, so frames leave the bridge tagged with VLAN 10.
- The VM has a libvirt-generated MAC (`52:54:00:...`) that differs from the child VNI's MAC. VPC delivers on tag and IP, with apparent MAC learning, rather than strict MAC equality. Traffic works in both directions with `allow_ip_spoofing=false` on the parent and the child. This is more lenient than the documented model. If a later VPC release tightens it, set the VM's domain-XML MAC to the child VNI's MAC before power-on. No infrastructure change is needed.
- The alternative of leaving spoofing on for the management parent and moving the host IP onto a flat OVS bridge also works. It conflicts with the rule that `pci1` has spoofing off, and the VM would have no VPC-known identity, no security group of its own and no migration path. The VLAN child gives the Manager VM all three without weakening the parent.

### pci2 migration plane

- **Purpose:** libvirt-to-libvirt RAM transfer when VMs move between hosts.
- **Subnet:** `subnet-migration` (10.10.10.0/24).
- **Linux interface:** the `enp*` device whose address is in 10.10.10.0/24.
- **OVS:** none. **IP spoofing:** off. **Public gateway:** none.
- **Security group:** `sg-migration` allows libvirt migration ports 49152-49215 between hosts in the subnet, and SSH for the migration tunnel.
- **MTU:** 9000. The traffic stays inside one VPC subnet, so jumbo frames are safe and speed up RAM-heavy migrations. This matches `pci4`, so both east-west planes carry the same MTU. This is the design target. The netplan in [part 2b of the build guide](build-2b-hosts-and-host-setup.md), step 17, leaves the interface at 1500 until you add `mtu: 9000` to its entry.

## Workload, storage and overlay planes

### pci3 workload plane

- **Purpose:** VM traffic. Tenant VMs attach to the OVS bridge `cmpt` through tap devices, with a VLAN tag per access port.
- **Subnet:** `subnet-workload` (10.10.20.0/24).
- **Linux interface:** an OVS uplink with no host IP.
- **OVS:** created and owned by the Morpheus host-add agent. The bridge `cmpt` has the PCI interface as its uplink and persists in `/etc/netplan/61-mvm-compute.yaml`. VMs get access ports with their VLAN tag through the `Compute VLAN N` port-group network records that Morpheus creates on the cluster's zone pool.
- **IP spoofing:** on.
- **Security group:** `sg-workload`, permissive within the subnet in the lab.
- **Allowed VLANs:** set per workload need. The lab uses VLAN 100 (prod-style), 200 (dev-style) and 300 (dmz-style).
- **Public gateway:** `vme-pgw` is attached. Tenant VMs reach the internet through NAT for cloud-init, package mirrors and external services.

### pci4 storage plane

- **Purpose:** NFS between the host and the File Storage for VPC share.
- **Subnet:** `subnet-storage` (10.10.30.0/24).
- **Linux interface:** the `enp*` device whose address is in 10.10.30.0/24.
- **OVS:** none. Only the host mounts NFS, so VMs do not see this network.
- **IP spoofing:** off. **Public gateway:** none.
- **Security group:** `sg-storage` allows NFS (TCP and UDP 2049) and related ports to the mount targets in the subnet.
- **MTU:** 9000, aligned end to end. The PCI interface, the Linux interface, the File Storage share and the NFS mount options all use jumbo frames. This is the design target. The netplan in [part 2b of the build guide](build-2b-hosts-and-host-setup.md), step 17, leaves the interface at 1500 until you add `mtu: 9000` to its entry.

### pci5 overlay plane

- **Purpose:** VXLAN underlay for OVS overlay traffic. Tenant networks that are not VLAN-backed, or that exceed what the `pci3-workload` VLAN list admits, use VXLAN tunnels with each host as a VTEP. This is the NIC the tunnels source from.
- **Subnet:** `vme-subnet-overlay` (10.10.70.0/24).
- **Linux interface:** the `enp*` device whose address is in 10.10.70.0/24. It is `enp181s0np0` on both current hosts.
- **OVS:** an empty bridge. When `server.config.overlayInterfaceName` is set at cluster-create, Morpheus creates an OVS bridge named `vxln` with the pci5 interface as uplink. `ovs-vsctl show` lists `Bridge vxln` and `Port enp181s0np0` on both hosts. The bridge has no VXLAN ports, no remote peers and no anti-spoofing flows. A working cross-host overlay needs `scripts/setup-overlay-tunnels.sh` to allocate a VPC reserved IP on the bridge, add VXLAN ports for each peer host and install OVS flows. See [VM networking on HVM and IBM Cloud VPC](network.md) and [Run two VMs on the HVM native overlay](tutorial-overlay-vms.md).
- **IP spoofing:** off. VTEPs source only the host's own overlay IP.
- **Security group:** `vme-sg-overlay` admits UDP 4789 (VXLAN) and ICMP from the security group itself. Outbound is permissive.
- **Public gateway:** none.
- **MTU:** 9000, so full-size tenant frames fit with the VXLAN, IP and Ethernet overhead of about 50 bytes. The PCI, Linux and OVS bridge MTUs are all 9000. A `ping -M do -s 8972` between hosts succeeded in both directions before Morpheus configured the NIC.
- **Adding the fifth NIC to an existing host:** one VPC subnet, security group, reserved IP, VNI and `bare-metal-server-network-attachment-create` per host, then a stop and start of each host, because IBM Cloud bare metal does not hot-add primary PCI attachments. Do host 2 first while the Manager VM stays up on host 1. Then do host 1, which takes the Manager VM down for the restart.

The Morpheus `openVSwitch` router in `isOverlay=true` mode does not work on HVM 8.1.2. The API accepts the router, but the per-host agent never installs VXLAN ports or flows. That is separate from the empty `vxln` bridge, which the cluster-create form does produce. See [Morpheus and VME glossary](glossary.md).

### Linux interface naming

VPC binds VNIs to PCI slots in non-deterministic order across hosts. The same role can be `enp179` on one host and `enp180` on another. The original design wrote systemd `.link` files from cloud-init user data to rename the NICs to `mgmt0`, `mig0`, `wkld0`, `stor0` and `ovl0`. That rename was not validated on this image's systemd-networkd state, so hosts use the raw `enp*` names. Each host's mapping is found at run time by matching `ip -br addr` against the five subnet CIDRs. Scripts and documents that act per role derive the `enp*` name from subnet membership. The role names `mgmt0`, `mig0`, `wkld0`, `stor0` and `ovl0` in this documentation are role labels. The rename is a future hardening task.

## Cluster-create behaviour

### How Morpheus models these NICs

VPC deploys five named attachments per host. The Morpheus HVM cluster-create form does not enforce or fully model that separation. Table 6 comes from the cluster-layout metadata of the Manager (version 8.x).

| Plane | Cluster-create field | Layout 250 (standard, NFS) | Layout 249 (HCI Ceph) |
|---|---|---|---|
| Management | `server.network.name` | Required | Required |
| Compute | `server.config.computeInterfaceName` and `computeVlans` | Present | Present |
| Storage | `server.config.storageInterfaceName` | Not in the API option types | Present |
| Overlay | `server.config.overlayInterfaceName` | Present | Present |
| Live migration | None | No field on any HVM layout | No field on any HVM layout |

Table 6. Cluster-create fields by plane.

Three consequences follow.

1. The cluster-create form for HVM always shows the four interface fields (management, storage, compute, overlay), whatever layout is chosen. On the NFS layout `storageInterfaceName` is decorative. `create-hvm-cluster.sh` sends it empty and the cluster is healthy. NFS reaches the File Storage mount target through the host route table, because that address in 10.10.30.0/24 is reachable only through the NIC that has an address in that subnet. On the HCI Ceph layouts (247 and 249) the field sets the Ceph cluster network.
2. The live migration NIC is a libvirt setting on each host. `migration_host` and `migration_address` in `/etc/libvirt/qemu.conf` pin the source IP of the RAM transfer. The `pci2-migration` role is applied by setting them to the host's address on `subnet-migration` through cloud-init or a post-create task, not through the add-cluster call.
3. The `enp*` shuffle is harmless for storage and migration, which are picked by IP and route. Compute and overlay are addressed by NIC name, so those names must resolve to the same role on every host. Here the workload NIC is `enp180s0np0` and the overlay NIC is `enp181s0np0` on both hosts. If a host lands them differently, the rename becomes required.

### Cluster-create recipe

`scripts/create-hvm-cluster.sh` uses two phases. The single-call `POST /api/clusters` example in the API documentation does not work.

- **Phase 1, `POST /api/clusters`:** send `cluster.type`, `name`, `cloud`, `layout`, `group`, `autoRecoverPowerState=false`, and `cluster.server` with `plan`, `visibility`, `sshKeyPair`, `network.name`, `domain.*`, `config.*` and `serverGroup.*`. This Manager drops `cluster.server.sshHosts` and top-level `cluster.sshHosts` on save. Reading back `/api/clusters/{id}` after several POSTs confirmed it.
- **Phase 2, `POST /api/clusters/{id}/servers` once per host:** use `server.serverType.id=18` with code `mvmHost` for non-HCI NFS, or `id=17` with code `mvm` for HCI Ceph. Send `server.name`, `hostname`, `plan`, `sshUsername`, `sshKeyPair`, `sshHost` (a single IP), `network.name`, `domain.*`, `config.*` and `serverGroup.*`. This call queues the `serverProvision` process. POSTs within a few seconds of each other race and silently drop one host record, so call sequentially with a short pause.

### Netplan keys

Morpheus runs `/opt/morpheus-node/bin/build-ovs.py` during `provisionFinalize`. It reads `/etc/netplan/*.yaml` and looks up the value of `config.computeInterfaceName` (for example `enp180s0np0`) as a key under `network.ethernets`. If the key is a logical alias such as `wkld-link` or `mig-link` with no matching `set-name`, the lookup fails with `KeyError`. Netplan keys must therefore equal the actual OS device names. The deployed `01-base.yaml` on both hosts uses `enp177s0np0`, `enp178s0np0`, `enp179s0np0`, `enp180s0np0` and `enp181s0np0` as keys, with `match.macaddress` preserving per-host MAC identity.

## Storage design

IBM Cloud File Storage for VPC provides one zonal NFS share that all hosts mount as the shared VME datastore. VM disk images live there, so any host can run any VM. That enables live migration and HA.

### Storage design requirements

| Requirement ID | Design requirement | Justification | Implication |
|---|---|---|---|
| VME-STG-REQD-001 | Create one share `share-vme-datastore` of 2 TB at the 10 IOPS/GB tier, in the hosts' zone, with mount targets in `subnet-storage` only, at MTU 9000. | <ul><li>2 TB suits about 20 lab VMs at 100 GB each, with overhead.</li><li>10 IOPS/GB is the highest tier available.</li></ul> | A single zonal share has no cross-zone replication. |
| VME-STG-REQD-002 | Store VM disks as qcow2 files on the share. | <ul><li>VME takes snapshots at the qcow2 level, not in the storage array.</li></ul> | Thin provisioning is at the qcow2 layer. |
| VME-STG-REQD-003 | Encrypt the share at rest with a customer-managed root key `vme-share-rootkey` in Key Protect instance `vme-kp`. | <ul><li>The key is a 256-bit AES root key generated by Key Protect. It never leaves the HSM and wraps the File Storage data-encryption key.</li><li>An IAM service-to-service grant lets `is.share` read keys in `vme-kp`. Without it, share creation fails when given a key CRN.</li><li>The share is created with `--encryption-key <vme-share-rootkey CRN>`.</li><li>Key rotation, disable and revoke become operator-controlled.</li><li>Audit posture is a property of the design, and the wrong default carries into production builds derived from it.</li></ul> | If the key is disabled, or rotated and the re-wrap fails, the share becomes inaccessible. That is a deliberate safety property. The wire between host and mount target is encrypted by the VPC SDN independently. `vme-kp` uses the Standard (`tiered-pricing`) plan, because Lite is positioned as a trial tier. |

Table 7. Storage design requirements.

Not provided by this storage design:

- Boot disk encryption with customer keys. The boot disks use the platform-managed default. VPC bare metal does not expose per-server BYOK, and it would need Hyper Protect Crypto Services and a bring-your-own-image path.
- Per-VM disk encryption. VM disks inherit the encrypted share. Per-VM keys would need LUKS inside each guest.
- Alletra storage plugin functions: array-offloaded snapshots, array-side capacity visibility and integrated alerts.
- Fibre Channel or iSCSI block storage, which VPC bare metal does not offer.
- Array-based replication for DR. Replication must be at the VM level, with Veeam, Zerto for VME or similar.
- NFSv4.1 pNFS or RDMA. File Storage for VPC is plain NFSv4 over the VPC fabric.

## Compute design

### Host profile

The cluster uses `HVM_NODES` hosts of profile `mx2-metal-96x768`: 48 physical cores, 768 GB RAM and no local NVMe. It is a memory-optimised profile for a multi-VM lab. Storage is NFS, so the NVMe variant `mx2d-metal-*` would add unused capacity unless a move to Ceph HCI is planned. Ceph HCI also needs `HVM_NODES` of at least 3. The design does not depend on this profile. Substitute another if regional capacity in `eu-de-2` requires it.

### Software topology

- `vme-bm-01` runs the VME Manager appliance as a VM, deployed from a qcow2 image during install with its own IP on the management subnet, and also joins the cluster as an HVM host.
- `vme-bm-02` is an HVM host only.
- The cluster uses HVM Cluster Layout 1.2, the current default, which requires Ubuntu 24.04. It runs non-HCI with shared NFS, and supports a minimum of 2 nodes.

### HPE software artifacts

HPE publishes three artifacts on My HPE Software Center under product number `HPE_VME_EVAL` ("HPE Morpheus VM Ess SW 60-Day / 6 Sockets Evaluation"). None contains guest operating-system templates. They ship host and Manager software only.

| File | Size | Contents | Used here |
|---|---|---|---|
| `HPE_VM_Essentials_SW_image_v8.1.2_S5Q83-11069.iso` | 6.73 GB | The `hpe-vm` host `.deb` and the VME Manager appliance qcow2, mounted on `vme-bm-01` to install both planes | Yes, see [Build VME on IBM Cloud VPC bare metal](build.md) |
| `HVM_Install_24.04_S5Q83-11056.iso` | 4.31 GB | A bootable Ubuntu 24.04 installer with HVM bundled, for on-premises bare metal that boots a custom ISO | No. VPC bare metal does not accept custom-boot ISOs without the Generic OS and iPXE workaround. The design uses the stock IBM Cloud image and `apt install` of the `.deb`. |
| `HPE_HVM_Upgrade_Bundle_S5Q83-11073.zip` | 1.98 GB | In-place HVM upgrade payload: newer `.deb` files and Manager update artifacts | Not at install time. Fetching it with the main ISO saves a return trip for the first point-release upgrade. |

Table 8. HPE software artifacts.

## Guest image sourcing

There are two paths.

1. **Morpheus stock image catalogue.** VME 8.1.2 ships about 45 virtual-image records with `systemImage: true`. They cover AlmaLinux 9 and 10, CentOS Stream 7 to 10, Debian 9 to 13, openSUSE 15.1, Oracle Linux 7 to 9, Rocky 8 to 10 and Ubuntu 14.04 to 24.04, plus Digital Ocean Marketplace variants of the main distributions. On the public API these records look empty (`storageProvider: null`, `remoteUri: null`, `locations: []`). The KVM provision flow fetches the qcow2 from an internal Morpheus catalogue source on first use. Watching `/var/morpheus/kvm/images/` during a CentOS 9 Stream stock-image provision showed a `.tmp` file appear and finish downloading, then the VM booted and cloud-init injected the SSH key from the operator user's `linuxKeyPairId`. Pass the stock entry's name to `scripts/provision-vm.sh --image "<stock catalogue name>"`. No operator-side download, no `register-image.sh` call and no COS bucket are needed.
2. **Upstream cloud-init qcow2.** For an OS the catalogue lacks, use URL ingest through `scripts/register-image.sh`. The images come from each distribution's release team, are signed and tested against KVM, and carry the cloud-init machinery that Morpheus uses for first-boot SSH key, hostname and network injection.

Upstream sources:

- Ubuntu: `cloud-images.ubuntu.com/<release>/current/`. `noble` (24.04) is the lab default.
- Rocky Linux: `download.rockylinux.org/pub/rocky/<release>/images/x86_64/`.
- Debian: `cloud.debian.org/images/cloud/<release>/`.
- RHEL: the Red Hat Customer Portal, which needs a login. Use the KVM Guest Image variant.

With URL ingest the Manager pulls each image from the publisher into the `vme-cos-images` COS bucket. No operator staging or NFS traffic is involved. For environments where the Manager has no outbound internet, the datastore-source fallback is to download the image, verify its SHA on the workstation, copy it with `scp` to `/mnt/vme-datastore/images/` and register the file pointer. Either way the Virtual Image record needs **Cloud-Init Enabled**. Without it Morpheus cannot inject the operator's SSH key and the VM is unreachable. The build guide covers the procedure.

The design does not include:

- A golden-image build pipeline (Packer, `virt-builder`). It becomes worth adding past two or three baselines.
- The in-guest Morpheus agent at image registration. The agent gives the Manager a privileged execution channel into every VM. The design leaves it off the base image and enables it per provisioning workflow where in-guest scripting is needed.
- Pre-built application-stack images. Compose them on the base image with cloud-init user data, Morpheus Library scripts or configuration management.

## High availability

- A single host failure leaves `HVM_NODES - 1` hosts able to run VMs. VME HA restarts the failed host's VMs on the survivors on a best-effort basis.
- With fewer than 3 `HVM_NODES` there is no quorum and no witness. VME HA relies on the management-plane heartbeat to decide that a peer is dead. On a physical L2 network that risks split-brain. On IBM Cloud VPC the management subnet either works for all hosts or for none, so the two-node lab runs without a witness. A production cluster with 2 hosts needs a third node or external fencing.
- Storage availability depends on File Storage for VPC: one zonal share with no cross-zone replication.
- The VME Manager runs on `vme-bm-01`. If that host fails, the Manager is unavailable until the host recovers or the Manager VM is restored. Cluster VMs keep running, and management operations pause.

## Security boundaries

| Requirement ID | Design requirement | Justification | Implication |
|---|---|---|---|
| VME-SEC-REQD-001 | Give each network plane its own security group, and allow no cross-plane traffic. | <ul><li>For example, the storage security group accepts no management or workload traffic.</li></ul> | Four per-plane groups plus `vme-sg-overlay` to maintain. |
| VME-SEC-REQD-002 | Allow inbound public access by one path: a floating IP on the bootstrap host's `subnet-mgmt` interface, and only if VPN or TGW reachability is unavailable. | <ul><li>`subnet-migration` and `subnet-storage` have no floating IPs and no inbound rules from `0.0.0.0/0`.</li><li>The public gateway gives outbound NAT only.</li></ul> | Release the floating IP once the VPN path works. |
| VME-SEC-REQD-003 | Allow outbound public egress on `subnet-mgmt` and `subnet-workload` through the shared `vme-pgw`. | <ul><li>Hosts need OS package updates and tenant VMs need internet access.</li></ul> | Egress destinations are not restricted. |
| VME-SEC-REQD-004 | Grant arbitrary source MAC and IP transmission to `pci3` interfaces only. | <ul><li>All other PCI interfaces enforce strict source-address filtering.</li></ul> | See VME-NET-REQD-004. |
| VME-SEC-REQD-005 | Restrict VME Manager access to the operator CIDR through the management security group. | <ul><li>RBAC inside the Manager then governs per-user authorization after sign-in.</li></ul> | None. |

Table 9. Security design requirements.

## Observability

VME's built-in metrics and logs cover the Manager and the HVM agent and stop at the OS boundary. Nothing in the product sees IBM Cloud platform events, host kernel telemetry or VPC network behaviour. Two managed IBM Cloud services cover that from the first VM provisioned, so a longer-lived environment inherits working telemetry.

| Requirement ID | Design requirement | Justification | Implication |
|---|---|---|---|
| VME-OBS-REQD-001 | Send both agents to IBM Cloud's private ingest endpoints. | <ul><li>Logs: `<guid>.ingress.private.<region>.logs.cloud.ibm.com`. Monitoring: `ingest.private.<region>.monitoring.cloud.ibm.com`.</li><li>Traffic crosses the IBM Cloud private backbone (`166.8.0.0/14`), avoids the public gateway, has lower latency and adds no public gateway egress charges.</li><li>It removes one path that a faulty egress rule could break.</li></ul> | None. |
| VME-OBS-REQD-002 | Use IBM Cloud Logs instance `vme-logs` (Standard plan, `eu-de`), not IBM Log Analysis. | <ul><li>IBM Cloud Logs is the active offering, built on the Coralogix engine. Log Analysis (LogDNA-based) is closed to new instances and on a published end-of-life path.</li><li>The instance is regional and co-located with the cluster, so log shipping does not cross regions.</li></ul> | Retention is 30 days of frequent-search data, the value that step 9 of part 2 sets. Frequent-search retention drives the cost. |
| VME-OBS-REQD-003 | Use IBM Cloud Monitoring instance `vme-monitoring` (Graduated Tier, `eu-de`). | <ul><li>It is built on Sysdig and supports Prometheus-compatible scrape and dashboards.</li></ul> | None. |

Table 10. Observability design requirements.

### IBM Cloud Logs

- **Sources:** host syslog and journal from each host (sshd, kernel, systemd-resolved, netplan, OVS, NFS client); VME Manager application logs (`/var/log/morpheus/*`, `/var/log/hpe-vm/*`) from `vme-mgr-01`; and Activity Tracker events. Activity Tracker is the IBM Cloud control-plane audit trail for Key Protect, File Storage, TGW, IAM and the VPC. The same Logs instance ingests it, so one query surface covers what the OS did and what someone did to the account.
- **Agent:** the IBM Cloud Logs Agent (Fluent Bit-based) on each host. An ingestion key held outside the repository authenticates it and is rotated on a schedule.
- **Retention:** 30 days frequent-search spans a typical investigation window without paying for cold data twice.

### IBM Cloud Monitoring

- **Host metrics:** CPU, memory, disk and network counters per interface. Per-interface counters matter because a healthy host can hide a saturated storage plane.
- **KVM and libvirt:** per-VM CPU, memory, vCPU steal, disk I/O and network I/O through the Sysdig libvirt connector.
- **Processes:** `qemu-system-x86_64`, `libvirtd`, `morpheus-runsv` and `ovs-vswitchd`.
- **IBM Cloud platform metrics:** File Storage for VPC IOPS and throughput, TGW connection throughput and VPC NIC counters. They reach the same instance once the metrics router is wired up.
- **Agent:** the Sysdig agent on each host with the tags `vme-cluster=lab`, `vme-host=vme-bm-NN` and `vme-zone=eu-de-2`.
- **Day-one alerts:** host unreachable for more than 2 minutes (the HA trigger); non-zero NFS mount I/O error rate; a libvirt live migration in progress for more than 10 minutes; root filesystem over 80 percent used; a KVM guest killed for out-of-memory.

The design does not include:

- OpsRamp integration, which adds ITSM-grade incident handling and multi-cloud aggregation. It is a follow-on.
- APM or distributed tracing for VME, which is not instrumented for OpenTelemetry.
- VM-internal observability. Guests are the customer's responsibility, and the Sysdig agent does not run inside them by default.
- VPC Flow Logs. Shipping them to COS is a separately priced feature, held back to keep day-one cost predictable.

## Compliance posture

The per-plane security groups, the BYOK share and the TGW prefix design are preventive controls. SCC is the detective control that catches later drift, such as a security group rule added in haste, a key with no rotation policy or a new public-gateway exposure.

- **Service:** SCC instance `vme-scc` (Standard plan, `eu-de`). SCC is regional, and its report view is account-wide.
- **Profile:** CIS IBM Cloud Foundations Benchmark, current version at build time. It covers IAM, VPC, Key Protect, COS and Activity Tracker controls, which are the services this design uses. The IBM Cloud Framework for Financial Services profile is a superset and applies if the workload moves into a regulated setting.
- **Scope:** an SCC attachment targets the resource group `vme-lab-rg`. An attachment pins one profile to one scope and produces an evaluation, so there is one attachment per profile and scope pair.
- **Cadence:** an initial scan after the build gives a baseline, then scans run on demand or daily.
- **Trust:** a service-to-service authorization gives the SCC instance `Reader` on the resource group. It is created at build time.

### Expected day-one findings

A lab build does not pass a production-grade benchmark cleanly. Table 11 lists accepted findings. Each accepted finding gets an SCC exemption with a justification and a review date.

| Finding | Why the lab accepts it | What clears it in production |
|---|---|---|
| `vme-sg-mgmt` allows SSH and 443 from `0.0.0.0/0` | Build-time convenience while the operator IP is confirmed | Set `VME_OPERATOR_CIDR` to the operator's CIDR or VPN egress |
| `vme-sg-workload` is permissive within the subnet | Lab traffic patterns are not known yet | Per-VM tier security groups (`sg-prod`, `sg-dev`, `sg-dmz`) with allowlists |
| `vme-share-rootkey` has no rotation policy | Trial-grade key, cadence undecided | A 90-day auto-rotation policy in Key Protect |
| No Context-Based Restrictions (CBR) on Key Protect or File Storage | They would add friction during the interactive build | CBRs that limit calls to the `vme-vpc` network zone |
| No VPC Flow Logs to COS | Held back to keep cost predictable | Per-subnet flow log collectors that target a COS bucket |
| Public gateway on `subnet-mgmt` and `subnet-workload` | Needed for host package updates and tenant VM internet access. A documented design choice. | An explicit egress proxy or NAT instance, with outbound destinations restricted at the security group |
| Public floating IP on `vme-bm-01`, if the build reserved one | Optional bootstrap path while VPN or TGW reachability is verified | Release it once the VPN path works |

Table 11. Accepted day-one SCC findings.

The design does not include SCC Workload Protection (the lab runs raw VMs and VME exposes no container telemetry), custom controls or profiles (CIS is sufficient until the organisation has internal standards beyond it), or drift-to-ITSM integration such as ServiceNow.

## Name resolution

A private DNS zone gives every host and the Manager a stable name. Without it, scripts and the VME UI hard-code IPs or rely on per-host `/etc/hosts` files that drift as the cluster grows.

- **Service:** IBM Cloud DNS Services instance `vme-dns` (Standard plan, global). Lite caps at 1 zone and 250k queries and is positioned as a trial tier.
- **Zone:** `vme.lab`, private, in `vme-dns`.
- **Permitted network:** `vme-vpc` is a permitted network on the zone. The VPC's built-in private resolver then serves the zone, with no custom resolver and no `vpc-update --dns-resolver-type`.
- **Resolver:** the VPC `system` private resolver exposes `161.26.0.7` and `161.26.0.8`. `systemd-resolved` on each host picks them up from DHCP on the management interface. IBM Cloud public services and the `vme.lab` zone both resolve through this resolver.

| Name | Address | Purpose |
|---|---|---|
| `vme-bm-01.vme.lab` | Management IP of host 1 | HVM host 1 |
| `vme-bm-02.vme.lab` | Management IP of host 2 | HVM host 2 |
| `vme-mgr-01.vme.lab` | 10.10.0.20 | VME Manager appliance |

Table 12. DNS records in `vme.lab`.

The TTL is 300 seconds. It allows record edits without long cache delays and keeps the query rate inside the Standard plan.

The design does not include custom resolvers (needed only to reach private zones of other VPCs without a DNS hub, or for an external forwarder), a DNS hub (`vpc-update --dns-enable-hub true`, which lets sibling VPCs on `tgw-de` resolve `vme.lab` and can be added later) or a reverse PTR zone.

## Transit gateway connectivity

The VPC attaches to the Frankfurt transit gateway `tgw-de` (ID `<tgw-id>`) as a local VPC connection named `vme-vpc-conn`. The TGW carries one classic connection, four NSX-T GRE edge connections and six sibling VPC connections, all with default `permit` prefix filters.

- **Inbound to the VPC:** the four NSX-T edges propagate `10.0.0.0/8` and `0.0.0.0/0` as catch-alls. The other attached VPCs and classic add more-specific routes. East-west reachability is automatic once the connection is `attached`.
- **Outbound from the VPC:** the address prefix `10.10.0.0/16` is advertised to all attached connections.
- **Prefix filters:** none on day one. To keep the storage or migration subnets non-routable across the TGW later, add `deny` filters for those /24 ranges on the `vme-vpc-conn` ingress. No rebuild is needed.

## Operating model

- **Lab lifetime:** the trial license is 60 days and 6 sockets. Socket use is `HVM_NODES x 2`, and the trial holds while that stays at 6 or fewer. Rebuild or convert to a paid license before day 60.
- **Patching:** Ubuntu unattended-upgrades is disabled on HVM hosts to avoid unscheduled reboots. Patch windows are manual and coordinated with VME maintenance mode.
- **Backups:** out of scope for the build. VM-level backup with Veeam for VME or similar is a follow-on.
- **Monitoring and logging:** IBM Cloud Logs and IBM Cloud Monitoring are wired in from day one. OpsRamp is a follow-on.
- **Compliance:** the SCC baseline scan runs at the end of the build and daily after that. Exemptions for accepted findings are recorded in SCC.
- **Deferred to build time:** the VLAN IDs on the workload plane (100, 200 and 300 are suggested), the NFS share size (expected VM count times disk size) and whether `vme-bm-01` needs a floating IP or the workstation reaches it through the TGW.

## Resource naming

All resources carry the `vme-` prefix. The VPC's automatically created default resources are renamed at creation so the account never shows auto-generated names.

- Default network ACL: `vme-acl-main`.
- Default routing table: `vme-rt-main`.
- Default security group: `vme-sg-vpc-baseline`. It is renamed and attached to no interface, because per-plane groups are used.
- Per-plane security groups: `vme-sg-mgmt`, `vme-sg-migration`, `vme-sg-workload`, `vme-sg-storage`, `vme-sg-overlay`.
- Subnets: `vme-subnet-mgmt`, `vme-subnet-migration`, `vme-subnet-workload`, `vme-subnet-storage`, `vme-subnet-overlay`.
- Bare metal hosts: `vme-bm-01` to `vme-bm-NN`. NFS share: `vme-datastore`. TGW connection: `vme-vpc-conn`.
- Service instances: `vme-dns`, `vme-kp`, `vme-logs`, `vme-monitoring`, `vme-scc`.

## Responsibilities

This design is a customer-led integration of two independent vendors' products: IBM Cloud for infrastructure and HPE Morpheus VM Essentials for the hypervisor and management plane. Neither vendor packages, sells, supports or warrants the combined system as one offering.

### IBM

IBM operates the IaaS and is responsible for everything on the infrastructure side of the operating system:

- Physical facilities, power, cooling and physical security in `eu-de`.
- Bare metal hardware lifecycle: provisioning, firmware, fault detection and replacement.
- The VPC SDN control plane and data plane: PCI interfaces, subnets, security-group enforcement, IP-spoofing controls and TGW connectivity.
- The managed services used here: File Storage for VPC mount targets and availability, Key Protect key custody, the DNS Services resolver and Transit Gateway routing.
- Delivery of the stock Ubuntu 24.04 image at first boot. After handover, patching and configuration belong to the customer.
- Service-level commitments in the IBM Cloud Services Description and SLAs.

IBM does not install, configure, operate, license, support or warrant VME. VME is not in the IBM Cloud catalog and has no Cloud Pak or marketplace tile. IBM Cloud support has no obligation to troubleshoot VME, HVM, libvirt, QEMU, OVS configuration or any host-level component that runs on top of the stock image.

### HPE

HPE is responsible for the VME software, meaning the HVM hypervisor package and the Morpheus-derived Manager appliance, under a current license and the HPE end-user license agreement:

- Software functionality, defect fixes and updates on configurations listed in the HPE VM Essentials Software Compatibility Matrix.
- Documentation, knowledge base and licensing portal access.
- Support response by the tier purchased, scoped to issues reproducible on a configuration on the HCL.

IBM Cloud VPC bare metal is not on the HCL, so this is not an HPE-supported configuration. That is the author's own lab finding, not a statement of HPE policy. The June 2025 edition of the matrix states:

> "This document contains the list of hardware that has been tested and confirmed to support HPE Morpheus VM Essentials Software and HPE Morpheus VM Essentials clusters at scale. Hardware not included in this list may be compatible but is untested. Using untested hardware may limit the scope of support services available from HPE support teams."

Under *Standalone Software Hardware Platform Support* it states:

> "At product launch, compatibility and scale testing has been limited to HPE hardware. As time goes on, third-party hardware will be supported in addition to HPE hardware."

Table 13 lists the validated compute platforms in that edition. All are on-premises server SKUs.

| Vendor | Validated families |
|---|---|
| HPE ProLiant | DL320 Gen12; DL360 Gen10+/11/12; DL325 Gen11; DL365 Gen11; DL385 Gen11; DL345 Gen11; DL340 Gen12; DL380 Gen10+/11/12; DL380a Gen11; ML350 Gen12 |
| HPE Synergy | 480 Gen 11 |
| Dell | 660, 670 |

Table 13. Validated compute platforms in the June 2025 matrix.

The matrix lists no public-cloud bare metal, neither IBM nor AWS, Azure, GCP or Oracle Cloud. IBM Cloud VPC exposes bare metal as profile names such as `mx2-metal-96x768` and does not publish the OEM server SKU. Even if a host sat on a chassis that matches an HCL entry, the customer cannot attest to it in a support case. Hypervisor-layer issues filed against this deployment therefore reach the unvalidated-platform boundary named under Status. HPE has no obligation to fix issues that appear only on IBM Cloud bare metal, and can decline to investigate without a reproduction on supported hardware.

HPE's responsibility covers the software and not its deployment on IBM Cloud. Installation onto IBM Cloud bare metal, integration with File Storage, Key Protect, DNS and TGW, and operation of the result are not HPE-delivered services. HPE professional services do not cover them unless contracted separately.

## Customer responsibilities

The customer, directly or through a partner, owns everything between the stock OS image and the running workload, plus the commercial and legal obligations of running third-party software on third-party infrastructure.

| Area | Customer responsibility |
|---|---|
| Operating system | Hardening, patching, kernel updates, time sync, audit logging, user accounts and SSH key management. The IBM stock image is a starting point. |
| Host networking | Configuration of the management, migration, storage and overlay-underlay interfaces (role labels `mgmt0`, `mig0`, `stor0` and `ovl0`); the `mgmt` OVS bridge; VLAN allowlists; MTU alignment on the storage, migration and overlay-underlay planes; per-plane security group rules. Morpheus owns the `cmpt` and `vxln` bridges through host-add. |
| VPC topology | Address prefix planning, CIDR overlap checks against TGW peers, subnet, ACL and security group design and change control, and TGW prefix-filter policy. |
| VME software lifecycle | Download and install of the HVM `.deb`, deployment of the Manager qcow2 appliance, licensing (trial conversion, socket compliance), upgrades and configuration backups. |
| VME integration with IBM Cloud | NFS mount of the share, Key Protect BYOK key creation and service-to-service authorization, DNS records, IAM policies for automation, and agent enrolment into `vme-logs` and `vme-monitoring`. |
| Workload availability | HA policy in VME, surge capacity sizing, fencing decisions for fewer than 3 `HVM_NODES` and maintenance windows. |
| Backup and DR | VM-level backup (Veeam for VME or equivalent), Manager configuration export and replication strategy. Out of scope for the build and the customer's duty in any production extension. |
| Monitoring and incident response | Telemetry to `vme-monitoring`, logs and Activity Tracker to `vme-logs`, dashboards and alerts, on-call rotation, and triage of which vendor owns a symptom before opening a case. OpsRamp or a higher-tier ITSM integration is a separate decision. |
| Key lifecycle | Root-key rotation, disable, revoke and recovery in Key Protect. A lost key makes the share unrecoverable. |
| Compliance posture | Judging whether production workloads on a non-HCL platform are acceptable to internal risk, security and audit teams, and documenting that judgment. The `vme-scc` baseline scan is the evidence record. The customer writes and reviews the exemptions. |
| Licensing | Valid VME licenses for the actual socket count (`HVM_NODES x 2` for this profile), and compliance with the HPE EULA and Morpheus EULA, including audit clauses, limits on reverse engineering and derivative works, and the "AS IS" terms of trial and evaluation licenses. |
| Combined-system support | Acting as integrator of record between IBM Cloud and HPE for any issue that crosses the boundary. Neither vendor coordinates the other on the customer's behalf. |

Table 14. Customer responsibilities.

## Legal and contractual summary

1. HPE Morpheus VM Essentials on IBM Cloud is not an IBM product or a jointly engineered offering. There is no joint reference architecture, support agreement or roadmap between IBM and HPE for this configuration.
2. The HPE end-user license agreement and the Morpheus EULA, as published by HPE and Morpheus Data, govern the use of VME. The customer ensures that all internal users comply with usage restrictions, license scope, audit obligations and warranty disclaimers. Trial and evaluation licenses carry no warranty.
3. The IBM Cloud Services Agreement and the per-service descriptions for VPC, Bare Metal Servers for VPC, File Storage for VPC, Key Protect, DNS Services and Transit Gateway govern IBM Cloud.
4. The hardware is not on the HPE HCL. HPE support for hypervisor-layer issues is constrained, and the customer carries the risk of any defect that cannot be reproduced on a validated platform.
5. Operational accountability sits with the customer. If a partner installs or operates the system, the commercial relationship is between customer and partner, and it does not extend HPE's or IBM's product support.

This section is informational. It does not replace the binding terms of the agreements. Read the current HPE EULA, Morpheus EULA, VME Software Compatibility Matrix and IBM Cloud Services Agreement at the point of purchase.

## What this design does not provide

- **HPE production support.** The hardware is not on the HCL, so support cases for hypervisor issues meet the unvalidated-platform boundary.
- **Alletra-integrated features.** No array snapshots, array-offloaded operations or integrated capacity reporting.
- **True L2 between hosts.** VPC's SDN provides L2 over an overlay. Most workloads do not notice. Some clustering products and network appliances that rely on raw L2 behaviour are affected. [VM networking on HVM and IBM Cloud VPC](network.md) maps what works and what does not for floating IPs, VRRP-style failover, multicast and cross-host L2.
- **Cross-zone or cross-region clustering.** The design is single-zone. Multi-zone VME on VPC is possible, but it adds latency and L2-extension complexity.
- **Disaster recovery.** No replication target and no automated failover to another region. DR is a separate workstream.

## Next steps

- [Design VM networks for HVM on IBM Cloud VPC bare metal](network.md)
- [Build the VPC network and DNS for Morpheus VME, part 1](build-1-vpc-network-and-dns.md), the first of the build parts.
- Clean up: [part 4 of the build guide](build-4-finish-remove-and-repair.md) lists every resource of the build and the order in which to delete them.

## Where these come from

- IBM Cloud VPC, your responsibilities: [https://cloud.ibm.com/docs/vpc?topic=vpc-responsibilities-vpc](https://cloud.ibm.com/docs/vpc?topic=vpc-responsibilities-vpc)
- IBM Cloud, shared responsibilities for using IBM Cloud products: [https://cloud.ibm.com/docs/overview?topic=overview-shared-responsibilities](https://cloud.ibm.com/docs/overview?topic=overview-shared-responsibilities)
- IBM Cloud Bare Metal Servers for VPC: [https://www.ibm.com/products/bare-metal-servers](https://www.ibm.com/products/bare-metal-servers)
- IBM Cloud Services Agreement and service descriptions: [https://www.ibm.com/cloud/architecture/architectures/legal/](https://www.ibm.com/cloud/architecture/architectures/legal/)
- HPE Morpheus VM Essentials Software: [https://www.hpe.com/us/en/morpheus-vm-essentials-software.html](https://www.hpe.com/us/en/morpheus-vm-essentials-software.html)
- HPE Morpheus VM Essentials Software Compatibility Matrix: [https://support.hpe.com/hpesc/public/docDisplay?docId=sd00006560en_us](https://support.hpe.com/hpesc/public/docDisplay?docId=sd00006560en_us)
- Qualification Matrix for HVM Clusters Managed by HPE VM Essentials: [https://support.hpe.com/hpesc/public/docDisplay?docId=sd00006551en_us](https://support.hpe.com/hpesc/public/docDisplay?docId=sd00006551en_us)
- HPE VM Essentials documentation: [https://hpevm-docs.morpheusdata.com/](https://hpevm-docs.morpheusdata.com/)
- HPE Software Licensing, EULA and Additional License Authorizations: [https://www.hpe.com/us/en/software/licensing.html](https://www.hpe.com/us/en/software/licensing.html)
- Morpheus Data Terms and Conditions: [https://morpheusdata.com/eula/](https://morpheusdata.com/eula/)

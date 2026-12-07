# Glossary of VME, Morpheus and IBM Cloud terms

Defines the HPE Morpheus VM Essentials, KVM, IBM Cloud, security, migration, backup and DR terms used in these pages, and the Morpheus data model.

Terms are grouped by area. Each Morpheus data-model entry gives the label the UI shows and the field the API uses for the same object, because they often differ. The "In this build" column gives the names that the build guide creates.

![How Morpheus objects nest in this build. Flow: Host to Datastore; Host to Datastore; Networks to Compute zone pool (reference). Numbered items: 1, Group: scope that gates which Clouds a user sees; 2, Cloud: the integration with the hypervisor; 3, Cluster: the set of hosts; 4, Hosts: the bare metal servers; 5, Datastore shared by both hosts; 6, Networks reference the zone pool.](../images/glossary.drawio.svg)

[Download the diagram](../images/glossary.drawio.svg) to open and edit it in draw.io. Bold labels are the parts this page describes; grey labels are existing context. Layout file: [glossary.json](../diagrams/pages/glossary.json).

- 1: Group: scope that gates which Clouds a user sees
- 2: Cloud: the integration with the hypervisor
- 3: Cluster: the set of hosts
- 4: Hosts: the bare metal servers
- 5: Datastore shared by both hosts
- 6: Networks reference the zone pool

## Terms used in this page

This page is the glossary of the other pages. It defines each term in the table of its area, in the order VME and Morpheus, hypervisor layer, IBM Cloud VPC, security, migration, Morpheus data model, network types and router types.

## VME and Morpheus

| Term | Meaning |
|---|---|
| **VME** | HPE Morpheus VM Essentials. The HPE-branded product that bundles HVM (the hypervisor) and a Morpheus-derived management plane. |
| **Morpheus** | The upstream multi-cloud management product that VME derives from. Concepts such as Cloud, Instance, Layout and Service Plan come from Morpheus and stay in the VME UI. |
| **HVM** | HPE Virtualization Manager. The hypervisor runtime layer: KVM, QEMU, libvirt, Open vSwitch (OVS) integration and an HPE cluster agent, installed on each host from a `.deb` package. |
| **VME Manager** | The management appliance, a qcow2 VM. It runs the web UI, RBAC, the provisioning catalog and lifecycle orchestration, and it issues commands to HVM on each host. Other pages call it the Morpheus UI. |
| **HVM Cluster** | The set of hosts that speak the HVM protocol for live migration, HA and scheduling. In this build it is the same set of nodes that the hypervisor plane uses. |
| **HVM Cluster Layout 1.2** | The current default cluster type: Ubuntu 24.04 hosts, non-HCI (shared NFS storage, not Ceph). |
| **Cloud (Morpheus)** | A managed infrastructure source in Morpheus terms: an HVM cluster, a vSphere cluster, an AWS account. It is not the IBM Cloud platform. |
| **Instance** | A Morpheus-managed VM workload. It wraps the VM with metadata, blueprints and history. In simple cases one Instance is one VM. |
| **Instance Type** | The abstract product, for example "Ubuntu" or "MySQL". |
| **Layout** | A recipe that binds one Instance Type to one or more Virtual Images for a technology, for example "Ubuntu 24.04 on HVM". |
| **Virtual Image** | A bootable disk image registered in the Morpheus catalog. For HVM it is a qcow2 file. |
| **Service Plan** | The sizing of a VM (vCPU, RAM, disk). It is the Morpheus counterpart of an IBM Cloud profile or a VMware VM template's resource shape. |
| **Blueprint** | A multi-tier application composition: web, app, database, scripts and networks. The smoke test in the build guide does not use blueprints. |

## Hypervisor layer

| Term | Meaning |
|---|---|
| **KVM** | Kernel-based Virtual Machine, the Linux kernel's virtualization subsystem. |
| **QEMU** | The userspace component that emulates devices for KVM VMs. |
| **libvirt** | The hypervisor abstraction API that HVM uses to manage QEMU and KVM. |
| **qcow2** | The KVM disk image format. It supports thin provisioning and snapshots. |
| **OVS (Open vSwitch)** | A software switch that HVM uses to attach VMs to host network interfaces with VLAN tagging. The build uses it on the workload and overlay network planes. |
| **QEMU Guest Agent (QGA)** | An agent inside the VM that lets the hypervisor signal the guest, for example `fsfreeze` for application-consistent snapshots and Re-IP. Several Zerto and Veeam features need it. |

## IBM Cloud VPC

| Term | Meaning |
|---|---|
| **VPC** | Virtual Private Cloud. The customer's private network on IBM Cloud. |
| **Subnet** | A zonal IPv4 subnet inside a VPC. |
| **Zone** | A failure domain inside a region. `eu-de-2` is one of three zones in `eu-de`. |
| **Security group (SG)** | A stateful firewall attached at the VNI level. |
| **PGW (Public Gateway)** | A zonal NAT for outbound public internet traffic, attached per subnet. It does not allow inbound public connections. |
| **TGW (Transit Gateway)** | IBM Cloud's router across VPCs, Classic and regions. |
| **VNI (Virtual Network Interface)** | The addressable NIC abstraction inside a VPC. Each bare metal PCI interface gets a VNI. |
| **Floating IP** | A public ingress IP that attaches to a VNI. This build removes it once VPN and TGW reachability is confirmed. |
| **Bare Metal for VPC** | Physical hosts presented as VPC-attached resources. This build uses them as the HVM hosts. |
| **File Storage for VPC** | IBM's VPC-native NFS service. This build uses it as the shared VME datastore. |

## Security and compliance

| Term | Meaning |
|---|---|
| **Key Protect** | IBM Cloud's HSM-backed key management service. This build holds the customer-managed root key that wraps the File Storage encryption key in it. |
| **BYOK** | Bring Your Own Key. The customer holds the root key in their own key management service and does not rely on a platform-managed default. |
| **SCC** | Security and Compliance Center. IBM Cloud's posture-management service. It scans a scope against a profile, for example CIS IBM Cloud Foundations, and produces a findings report. |
| **CIS Benchmark** | A configuration profile published by the Center for Internet Security. This build uses the CIS IBM Cloud Foundations profile. |
| **CBR** | Context-Based Restriction. An IBM Cloud control that limits which network zones can call a service API. This build does not enable it on day one. |

## Migration, backup and DR

| Term | Meaning |
|---|---|
| **Morpheus migration tool** | A built-in feature of the VME Manager that moves VMs from a registered vSphere Cloud to a registered HVM Cloud. It performs cold migration only. |
| **HCX** | VMware's cross-platform migration product. It is the closest VMware equivalent of the Morpheus migration tool (an approximate mapping for orientation). |
| **CBT (Changed Block Tracking)** | An incremental-backup mechanism that reads only the blocks changed since the last backup. |
| **NBD (Network Block Device)** | Veeam's network-mode transport. The data path runs over IP through the hypervisor. It is the only transport mode available for VME. |
| **CDP (Continuous Data Protection)** | Replication of every write in near real time, which gives an RPO of seconds. It is Zerto's defining capability. |
| **RPO (Recovery Point Objective)** | How much recent data you can afford to lose. For CDP it is seconds. For a nightly backup it is about 24 hours. |
| **RTO (Recovery Time Objective)** | How long you can afford to be down. Failover-test and real-failover comparisons depend on RTO. |
| **VPG (Virtual Protection Group)** | A Zerto group of VMs that replicate consistently and recover together. |
| **VRA (Virtual Replication Appliance)** | A per-host Zerto component that intercepts writes at the libvirt and QEMU layer. |
| **ZVM (Zerto Virtual Manager)** | The Zerto control plane. There is one per site. |
| **LTR (Long-Term Retention)** | Zerto's offload of daily checkpoints to S3-compatible storage for compliance retention. |

## Morpheus data model: UI label and API field

The first column is what the UI shows. The second is what the API calls the same object.

| UI label | API field | What it is | In this build |
|---|---|---|---|
| **Group** | `site` | The organisational scope that holds one or more Clouds. It controls which Clouds the Provisioning wizard offers a user. | `vme-lab` |
| **Cloud** | `zone` | A Morpheus integration with a hypervisor or IaaS. For HVM there is one Cloud per hypervisor instance. | `vme-hvm-cloud` |
| **Cluster** | `cluster` / `ComputeServerGroup` | The set of compute hosts that run a hypervisor in a Cloud. | `vme-cluster` |
| **Compute → Hosts** | `server` (`ComputeServer`) | One hypervisor host. | `vme-bm-01`, `vme-bm-02` |
| **Network** | `network` | A layer-3 reachable, VLAN-like network presented to VMs. | `Compute VLAN 100`, `Compute VLAN 200`, `Compute VLAN 300` (created by the host-add agent) |
| **Network → Routers** | `networkRouter` (`zonePool` in network form fields) | A virtual switch or router configuration. For OVS it ties a bridge to a cluster's hosts. | `Compute` (type `openVSwitch`, created by the host-add agent) |
| **Network → Network Groups** | `networkGroup` | A bundle of networks, for failover or round-robin selection. | not used |
| **Network → IP Pools** | `networkPool` | An IP address management pool (static or DHCP) for a network. | not used |
| **Network → Floating IPs** | `floatingIp` | Cloud-style reserved or elastic IPs. | not used (private build) |
| **Network → Domains** | `networkDomain` | A DNS suffix or domain record applied to VMs. | `vme.lab` |
| **Network → Proxies** | `networkProxy` | An HTTP proxy configuration for hosts and VMs. | not used |
| **Network → Integrations** | `networkServer` | An external SDN integration such as NSX-T or ACI. | not used (`null`, plain OVS) |
| **Storage → Data Stores** | `datastore` | A storage pool that a VM disk can be created on. | `vme-datastore` (NFS-backed, shared), `local`, `morpheus-images`, `morpheus-cloud-init` |
| **Trust** | trust providers | Certificate and secret stores. | not used |

Group and Cloud are not bound implicitly. `POST /api/clusters` with `cluster.group.id` and `cluster.cloud.id` records the Cluster inside that pair, but it does not add the Cloud to the Group's `zones[]`. Write the binding with `PUT /api/groups/{id}/update-zones` and the body `{"group": {"zones": [{"id": <cloud_id>}, ...]}}`. Without the binding, Create Instance greys out every Instance Type, because the Group exposes no Clouds, although the Cluster page looks correct. The cluster-creation script of step 25 in [part 3 of the build guide](build-3-install-and-cluster.md) writes the binding.

## Network types

| Type id | Code | UI name | Use |
|---|---|---|---|
| `36` | `ovsBridge` | OVS Bridge | The type that the `zoneNetworkOptions` endpoint of the HVM Provisioning wizard offers for a bridge that exists on the hosts. Create it with the JSON API (`POST /api/networks` with `type.id=36` and `zonePool.id=<cluster pool>`). The UI form "+ Add Network" does not offer this type. |
| `37` | `ovsPortGroup` | OVS Port Group | The type of the `Compute VLAN N` networks that the host-add agent creates for each VLAN. Provisioning uses them. Creating one by hand in the UI form needs a `switchId` and fails with a generic "error saving network". |
| `1` | `host` | Host Network | The UI form "+ Add Network" offers it and it accepts `vlanId`. It saves, but the Provisioning wizard filters host-type networks out for KVM and HVM, so the record cannot provision a VM. |

The wizard filter is observed behaviour and is not documented. `/api/options/zoneNetworkOptions?provisionTypeId=22` (the KVM provision type) returns the networks that the agent created and `ovsBridge` records, and ignores `host` records. The official API documentation says only that configuration options vary by network type.

Two behaviours of `ovsBridge` records on Morpheus 8.1.2 are not documented:

- A new `ovsBridge` record is absent from `zoneNetworkOptions` until a `PUT /api/networks/{id}` touches it. A no-op description rewrite is enough. `scripts/create-vm-network.sh` sends this PUT right after the create, then polls the wizard endpoint for up to 10 seconds to confirm the network is visible. Download [`create-vm-network.sh`](../scripts/create-vm-network.sh) from this page.
- The API cannot delete an `ovsBridge` record. `DELETE /api/networks/{id}` returns "This network type is not removable by the user." with or without `?force=true` and at cluster scope. Remove a mistyped or abandoned network in the Manager UI, after removing the instances that reference it.

## Router types

For HVM clouds only one router type can be created: `id=7`, `code=openVSwitch`, name "VM Network (OVS)". The other types in `/api/network-router-types` (NSX-T, VyOS, Tungsten and others) need those SDN products and do not apply.

The `openVSwitch` type advertises two operating modes in its schema, selected by `config.isOverlay`.

| Mode | Fields the schema requires | What the schema says it does |
|---|---|---|
| **Non-overlay**, `isOverlay=false` | `bridgeName` (from the `ovsBridges` option source); `portName` (only when creating a new bridge) | Binds an OVS bridge name and an uplink interface on each cluster host, as a handle for VLAN-tagged tenant networks. |
| **Overlay**, `isOverlay=true` | `overlayPort` (default `4789`, VXLAN); `overlayId` (24-bit VNI); `overlayInterfaceName` (the underlay NIC); `cidr` | Intent: terminate VXLAN tunnels between cluster hosts over the chosen underlay NIC. |

Overlay mode does not work at the router-create endpoint on HVM 8.1.2. A router created with the full overlay schema (`isOverlay=true`, `overlayId=5000`, `overlayPort=4789`, an underlay interface and a CIDR) returns `HTTP 200 success:true`. Within seconds Morpheus sets `status` to `failed` with no message, the `locations[]` array stays empty because the agent does not pick up the work, and the OVS databases of the hosts do not change. `DELETE /api/networks/routers/{id}` then returns `HTTP 400 "unknown error removing router"`. The record can only be disabled with `PUT enabled=false` and removed in the UI. The cluster does create an overlay bridge, `vxln`, from `server.config.overlayInterfaceName` when the cluster is created. Cross-host layer 2 on HVM uses `vxln` with VXLAN tunnels, as in [VM networking on HVM and IBM Cloud VPC](network.md) and [Connect two VMs on the HVM overlay network](tutorial-overlay-vms.md).

## What a Router is in this build

The `openVSwitch` type has no native layer-3 capability in either mode. Morpheus's own type metadata states it:

```text
routerType:  "internal"
hasRouting:  false
hasFirewall: false
hasDhcp:     false
hasNat:      false
hasBgp:      false
```

The same data model also holds real SDN routers (NSX-T, VyOS, ACI) where the `has*` flags are true. The name "Router" comes from those types. For OVS it does not describe the object. The router record names the OVS bridges and the hosts that carry them. IP routing happens in IBM Cloud: VPC routing carries traffic between the subnets of a VPC, and the TGW carries it between VPCs.

## How the pieces connect in this build

The host-add agent in step 25 of [part 3 of the build guide](build-3-install-and-cluster.md) creates the objects in this tree:

```text
Group "vme-lab"
  └─ Cloud "vme-hvm-cloud"               bound to the Group with update-zones
       ├─ Cluster "vme-cluster"
       │    └─ Hosts "vme-bm-01", "vme-bm-02"
       ├─ Compute zone pool               created with the cluster
       │    └─ referenced by every network as network.zonePool.id
       ├─ Datastores (cluster scope)
       │    ├─ vme-datastore              NFS-backed, shared
       │    ├─ local                      per host
       │    ├─ morpheus-images            per host, base qcow2 cache
       │    └─ morpheus-cloud-init        per host, cloud-init ISOs
       ├─ Network router "Compute"        type openVSwitch, one location per host
       ├─ Networks "Compute VLAN 100", "Compute VLAN 200", "Compute VLAN 300"
       └─ Domain "vme.lab"
```

The host data plane is the same on each host. Morpheus creates the OVS bridges `cmpt` (workload) and `vxln` (overlay). The management bridge `mgmt` is yours. Step 17 of [part 2b of the build guide](build-2b-hosts-and-host-setup.md) creates it.

Two points that surprise readers:

1. **Networks do not reference routers.** They reference the compute zone pool (`zonePool.id`). The data model has no foreign key from a network to a router, and any apparent link is a matching name.
2. **Routers hold no routing state.** The router record lists the hosts that carry the bridge. Frames are tagged and delivered by the bridge and the VPC.

## Terms that look alike

- **Zone and Cluster.** A Zone is the Cloud, the integration. A Cluster is the host group inside it. One Zone can hold several Clusters. The build creates one of each.
- **Router and Network.** A Router (`networkRouter`, type `openVSwitch`) is the bridge or switch configuration in non-overlay mode, or a managed VXLAN segment in overlay mode, which does not work on 8.1.2. A Network (`network`, type `ovsBridge`) is what VMs attach to at provision time. The two records are not linked by ID: networks reference the ComputeZonePool (`zonePool.id`), not a router. A network's `zonePool.id` is not a router id.
- **Datastore and storage pool.** Morpheus says "Datastore" for any storage pool. For HVM it is a libvirt directory pool (`libvirt-dir`). The shared NFS pool that the operator manages is one of those pools whose target path is NFS-mounted.
- **`networkServer` and Router.** A `networkServer` is an external SDN controller (NSX-T, ACI) that manages the networks. This build has none, and the OVS Router is internal to Morpheus.
- **Server and host.** Morpheus uses "server" in a general sense. In an HVM context it is always a physical hypervisor host.
- **Instance and VM.** An Instance is the Morpheus-managed wrapper with metadata, blueprints and history. A Server, or VirtualMachine, is the KVM domain.

## API reference

The official reference for the JSON API (`/api/...` paths with Bearer authentication) is [apidocs.morpheusdata.com](https://apidocs.morpheusdata.com/). It covers endpoint shapes, request bodies, response fields, pagination and the authentication flow. It documents only the public JSON API. It does not document the UI controller paths (`/infrastructure/...` with session cookies and form-encoded bodies). This build uses those paths for HVM resources where the JSON layer rejects writes: host adds (`/infrastructure/clusters/{id}/worker`), network creates (`/infrastructure/networks`), OVS Router creates and Storage Bucket registers. To discover them, use "Copy as cURL" in the Safari Web Inspector.

| Pattern | Meaning |
|---|---|
| `/api/...` with `Authorization: Bearer` (JSON) | The documented public API. Reliable for reads; mixed for HVM writes. |
| `/infrastructure/...` with session cookies and `X-XSRF-TOKEN` (form-encoded) | The UI controller path. It is the supported write surface for HVM resources: networks, routers, hosts. |
| `_method=DELETE` in a form body | Rails method override. Cookie-authenticated UI controller paths need it to delete. |
| `/api/clusters/{id}/...` (cluster scope) | The right scope for datastores and hosts. |
| `/api/zones/{id}/...` (zone scope) | Avoid. It accepts writes but often produces records that cannot be deleted cleanly in 8.1. |
| `refType` values | `ComputeServer` is one host, `ComputeServerGroup` is a cluster, `ComputeZone` is a cloud or zone. |
| `server.serverGroup.id` | The cluster id. Servers reference their cluster through `serverGroup.id`; `cluster.id` is null. |
| `network.zonePool.id` | The ComputeZonePool id, the cluster's auto-created pool . It is not a `NetworkRouter` id. Networks bind to the cluster's pool, not to the OVS Router. Router ids and zone pool ids are separate sequences. |

## Next steps

- [Review Morpheus VM Essentials architecture on IBM Cloud](architecture.md)
- [Build HPE Morpheus VM Essentials on IBM Cloud VPC bare metal](build.md)

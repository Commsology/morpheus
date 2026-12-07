# Compare VM networking on vSphere, NSX-T, OpenShift and VME

Map VM-network constructs across vSphere, NSX-T, OpenShift Virtualization and HPE VME on IBM Cloud VPC. Each cell names the construct, not yes or no.

Use this page to translate concepts between platforms, for example "what is the equivalent of the NSX T1 router here?" or "is there a NAD `layer2` analogue on VME?". It is a mapping for orientation and not a buyer's matrix. A yes without the construct behind it does not help when you build something. [VM networking on HVM and IBM Cloud VPC bare metal](network.md) is the depth-first reference for the VME column. This page is breadth-first.

![Default VM network on four platforms. Flow: Virtual machine to VM Network port group (attaches to); Virtual machine to VLAN-backed or (attaches to); Virtual machine to Pod network, or (attaches to); Virtual machine to VME Network (attaches to). Numbered items: 1, vSphere; 2, NSX-T; 3, OpenShift Virtualization; 4, VME / HVM.](../images/platform-network-comparison.drawio.svg)

[Download the diagram](../images/platform-network-comparison.drawio.svg) to open and edit it in draw.io. Bold labels are the parts this page describes; grey labels are existing context. Layout file: [platform-network-comparison.json](../diagrams/pages/platform-network-comparison.json).

- 1: vSphere
- 2: NSX-T
- 3: OpenShift Virtualization
- 4: VME / HVM

## Terms used in this page

- **NAD (NetworkAttachmentDefinition):** the Kubernetes object that defines a secondary network for a pod or VM through Multus.
- **UDN and CUDN:** UserDefinedNetwork (namespaced) and ClusterUserDefinedNetwork (cluster-scoped), the OVN-Kubernetes objects for primary and secondary networks.
- **TZ:** an NSX transport zone, either overlay or VLAN.
- **T0 and T1:** NSX tier-0 and tier-1 logical routers.
- **DFW:** the NSX Distributed Firewall.
- **VNI:** an IBM Cloud VPC virtual network interface.
- **FIP, PGW, TGW, NVA, ALB, NLB:** VPC floating IP, public gateway, transit gateway, network virtual appliance, application load balancer and network load balancer.
- **Port group:** a vSphere or VME grouping of switch ports that share a VLAN and policy.

## Conventions in the tables

- **vSphere** — vCenter + ESXi + standard / distributed vSwitch. *No NSX in this column.* If a capability only exists with NSX, the cell says "Requires NSX-T".
- **NSX-T** — NSX 4.2.x current GA. Overlay TZ, VLAN TZ, T0/T1 routers, DFW, Federation. Built-in T0/T1 load balancer is **deprecated since NSX 4.0**; new deployments use NSX Advanced LB (Avi). Notes flag IBM Cloud VMware Solutions specifics where they differ from generic NSX. *Note: IBM Cloud is winding down new VMware Solutions deployments (EoM Oct 2025); the column remains useful for migrations and for existing customers.*
- **OpenShift Virt** — OpenShift Virtualization (KubeVirt) on **OCP 4.20 (current GA)**, with OVN-Kubernetes as the cluster network. Secondary networks via NetworkAttachmentDefinition (NAD) with Multus, bindings `bridge` / `localnet` / `layer2` / `sriov` / `macvtap` / `passt`. **UserDefinedNetwork (UDN, namespaced) GA in 4.18; ClusterUserDefinedNetwork (CUDN, cluster-scoped) GA in 4.19; Localnet topology GA on CUDN since 4.19. BGP via FRR-K8s + `RouteAdvertisements` CRD GA in 4.20** (backported to 4.19.12). EVPN integration is roadmap, not in 4.20. **`passt` binding on primary UDN is Tech Preview in 4.20**; everything else cited here is GA.
- **VME / HVM** — HPE Morpheus VM Essentials on IBM Cloud VPC bare metal, the design in [the architecture page](architecture.md) and [the network reference](network.md). The network types are in the "Network types" section of the network reference. The underlay is IBM Cloud VPC.

Cells use these conventions:

- **Construct name in bold** when there is one (`OVS Port Group`, `T1 logical router`, `NetworkAttachmentDefinition`).
- *"External"* — the platform itself does not provide the capability; it has to be supplied by an adjacent system.
- *"No"* — the capability is not available with the platform's standard tooling and there is no clean integration path.
- Footnote markers `[1]` `[2]` reference numbered notes immediately under each category table.

---

## 1. Segmentation

How VMs get attached to networks and how those networks are sliced.

| Capability | vSphere | NSX-T | OpenShift Virt | VME / HVM |
|---|---|---|---|---|
| Default "just attach a VM" network | **`VM Network`** port group on `vSwitch0` | **VLAN-backed segment** on default VLAN TZ, or overlay segment on Overlay TZ | **Pod network** by default; **UDN Layer2 primary** is the pattern for VM-friendly namespaces (per-namespace primary network with persistent IPs and live migration, all GA in 4.20) | **VME Network** (default group), bound to `cmpt` |
| VLAN-tagged segment | **Standard / Distributed port group** with VLAN ID | **VLAN-backed segment** on VLAN TZ | NAD with **`localnet`** binding + VLAN, via OVN localnet bridge mapping | **OVS Port Group** on `cmpt` with VLAN tag *(requires the VLAN in `allow_vlans` on the workload VNI — [network.md](network.md), section "`allow_vlans` controls VLAN trunking")* |
| Cross-host overlay segment (no fabric VLAN consumed) | *Requires NSX-T* | **Overlay segment** on Overlay TZ (Geneve) | NAD with **`layer2`** binding for secondary; **UDN / CUDN `Layer2` topology** for primary (GA in 4.18/4.19) — OVN-Kubernetes Geneve overlay | The `vxln` overlay bridge that Morpheus creates, with VXLAN tunnels between the hosts that `setup-overlay-tunnels.sh` adds; the overlay router type does not work *([network.md](network.md), section "External Layer 2 overlays")* [1] |
| Isolated / host-local segment (no uplink) | vSwitch without uplinks; "internal-only" port group | Overlay segment with no edge connection | NAD with no physical attachment, or `layer2` with no router | OVS or Linux bridge with no PCI uplink port |
| Bridged to a physical NIC, untagged | Port group on uplink, VLAN ID 0 | VLAN-backed segment, VLAN 0 | NAD with **`bridge`** binding on the host bridge | **Linux Bridge** type, or OVS Port Group on `cmpt` with no VLAN |
| SR-IOV / PCI passthrough | **SR-IOV port group** (vmkernel SR-IOV) | SR-IOV with NSX bypass *(constrained)* | **SR-IOV Network Operator** + NAD `sriov` (on bare-metal-capable nodes — including Satellite); on VPC-BM-backed OpenShift the official pattern is NMState+OVS over VNIs, not SR-IOV | *Not available on IBM Cloud VPC BM* [2] |
| L2 stretch between clusters / sites | *External* | **NSX Federation** — Global Manager federates Local Managers; stretched overlay segments and stretched T0/T1 across up to 3 locations via **RTEPs** (Remote Tunnel Endpoints) on Edge nodes | *External* (Submariner for L3) | *External*; same overlay-on-OVS pattern as the cross-host overlay row, but with VTEPs across clusters [1] |

Notes for the Segmentation table:

1. Building the overlay on VME is documented in [network.md](network.md), section "External Layer 2 overlays". The same OVS+VXLAN pattern works between clusters by adding remote-cluster VTEP IPs as additional VXLAN ports; the only extra requirement is IP reachability between the cluster underlays (TGW, VPN, or Direct Link).
2. SR-IOV inside a guest depends on the host exposing PFs and VFs. **IBM Cloud VPC BM uses a DPU architecture** — the SmartNIC is an **AMD Pensando DSC2-200 G2 DPU** (PCI vendor `1dd8`, device `1002`; subsystem string *"DSC2-200 50/100/200G 2-port 32G RAM 64G eMMC G2 DPU"*) running its own embedded Ubuntu Core OS. **Observed on a bare metal host of the build**: each VNI appears as a separate PCI Ethernet controller bound to the `ionic` upstream Linux driver — `0000:b1:00.0` ... `0000:b4:00.0`, one per VNI. IBM and Canonical describe the design as providing a *"secure air gap between tenant's compute instances and cloud infrastructure"* (Canonical, *Achieving Performant Single-Tenant Cloud Isolation*, 2023). The DPU **is** the VPC SDN data plane and owns the physical NIC's PFs/VFs; what the customer host sees as a VNI is the DPU's externalised handoff, not a PCI VF the customer can detach and pass to a guest. There are also no GPU bare-metal profiles on VPC — the GPU offerings (`gx2`, `gx3`) are virtual server instances, not bare metal — so "use GPU PCI passthrough on a GPU BM" is not an alternative path. Red Hat's [OpenShift Virtualization on IBM Cloud planning doc](https://cloud.ibm.com/docs/openshift?topic=openshift-virt-plan) confirms the model by directing VPC-BM-backed OpenShift Virt to NMState + OVS bridges over VNIs as the GA networking path, not SR-IOV. On-prem HVM clusters on HPE hardware do support SR-IOV per HPE's HCL — the constraint is the cloud BM platform, not VME the product. *Sources:* [IBM: New SmartNIC brings exciting changes](https://www.ibm.com/new/announcements/new-smartnic-brings-exciting-changes-to-ibm-cloud-bare-metal-servers-vpc) (Sept 2023); [Canonical: Cloud isolation with Pensando Elba DPU](https://canonical.com/blog/cloud-isolation-ibm-bare-metal-ubuntu-core).

---

## 2. L2 services

What a VM can do at Layer 2 across hosts.

| Capability | vSphere | NSX-T | OpenShift Virt | VME / HVM |
|---|---|---|---|---|
| MAC learning across hosts | Standard — vSwitch / vDS learns natively | Yes — overlay learns via NSX central control plane | `layer2` / `localnet` — yes via OVN; pod network — pods have unique MACs known to OVN | Yes — VPC bare metal MAC-learns VM MACs as long as `allow_ip_spoofing` is on *([network.md](network.md), section "IP spoofing and MAC handling")* |
| Broadcast within a segment | Yes (vSwitch floods) | Yes (overlay floods, IGMP snooping optional) | `layer2` — yes within the overlay | Yes within a single host's OVS bridge; cross-host requires external overlay [3] |
| Multicast across hosts | Yes (snooping configurable) | Yes — overlay head-end replication; IGMP snooping on segments; PIM-SM on T0 uplinks for north-south | Yes on `layer2` — OVN floods via the `MC_FLOOD` group; IGMP snooping is opt-in (`mcast-snooping-enable=true`); link-local 224.0.0.0/24 is always flooded | *Not supported on VPC* [3]; with external VXLAN overlay, works via head-end replication but flood-multiplies |
| GARP-based VIP failover (VM↔VM) | Yes — classic L2 behaviour | **Yes** — overlay propagates GARP; IP Discovery profile snoops; MAC moves propagated via control plane (CCP). *Caveat: disable SpoofGuard on the segment or pre-bind the VIP, or VRRP floating IPs get blocked.* | `layer2` — yes within the overlay | **No** for VM-to-VM cross-host *([network.md](network.md), section "VRRP and keepalived between VMs" and "VIP and secondary IP")*. Use VPC ALB with VM IP as pool member. |
| GARP-based VIP failover (host↔host) | Yes | Yes | n/a | **Yes** via bare-metal "VIP" (floatable VLAN interface) — for BM HA, not VM HA *([network.md](network.md), section "VIP and secondary IP")* |
| Promiscuous mode for a VM | Per-port-group toggle (vSwitch / vDS) | **MAC Discovery profile** with MAC Learning + Unknown Unicast Flooding (designed for nested-hypervisor / multi-MAC-behind-vNIC cases) — not classic vSphere promiscuous, but the supported NSX equivalent for flooded-frame reception | Not a first-class binding option — use **`macvtap`** binding (CNI sets macvtap promisc, passes all frames) or **`sriov`** with the VF in trust+promisc mode; `bridge` binding's `macspoofchk` actively blocks it | OVS access port sees only its VLAN; SPAN/mirror requires `ovs-vsctl` mirror rules out-of-band |
| Jumbo frames (VM-visible MTU) | Yes — per port group / per VM | Yes — per segment / per TZ | Per NAD / per overlay; OVN-K honours MTU annotation | Yes on intra-VPC east-west planes; workload plane stays 1500 because PGW/TGW won't fragment *([network.md](network.md), section "Security groups, ACLs and MTU")* |

Notes for the L2 services table:

3. IBM Cloud VPC's SDN does not document support for broadcast or multicast across the overlay. Within a single OVS bridge on a single host, broadcast and multicast work as normal (it's just OVS); the constraint only bites when you need it to cross hosts. External overlay (see the section "External Layer 2 overlays" in the network reference) sidesteps the constraint by encapsulating L2 broadcast inside unicast UDP between host VNIs.

---

## 3. L3 services

Routing, address translation, and addressing services for VMs.

| Capability | vSphere | NSX-T | OpenShift Virt | VME / HVM |
|---|---|---|---|---|
| Inter-segment routing | *External* | **T0 / T1 logical router** | Pod network: handled by OVN. **UDN/CUDN `Layer3` topology** (GA — namespaced UDN since 4.18, CUDN since 4.19) routes within a network's primary network. *Layer3 UDNs do not support live migration with IP preservation (subnet is per-node) — use Layer2 for VM-heavy namespaces.* Bridge between distinct UDNs still needs a router pod or VM | **OVS Bridge Domain** (Routers tab) as a logical L3 boundary; or a router VM / NVA |
| SNAT (egress masquerade) | *External* | T0 / T1 SNAT | OVN egress; `EgressIP` CR | **Public gateway** on subnet-workload (subnet-wide masquerade); for per-tenant SNAT, router VM |
| DNAT (inbound port-forwarding) | *External* | T0 / T1 DNAT | Service `type=LoadBalancer` for L4; Ingress for L7 | *Not native to VPC for a VM* — VPC LB or DNAT NVA *([network.md](network.md), section "Floating IP expectations")* |
| DHCP for VMs | BYO (DHCP appliance / external) | **Segment DHCP** service on T1 | OVN DHCP for pod net; BYO on secondary nets | **cloud-init static** injection; BYO DHCP on the VLAN; VPC will not DHCP VMs *(custom MAC, [network.md](network.md), section "IPAM, DHCP and addressing")* |
| DNS for VMs | External | T1 **DNS forwarder** | CoreDNS for pod network; BYO for secondary | **IBM Cloud DNS Services** + private zone `vme.lab` *([architecture.md](architecture.md), "Name resolution")* |
| BGP peering | *External* | T0 BGP to upstream | FRR via MetalLB BGP; **OVN-K BGP integration (FRR-K8s + `RouteAdvertisements` CRD) GA in OCP 4.20** (backported to 4.19.12) — advertises selected CUDN pod subnets and EgressIPs to provider routers and imports provider routes into OVN-K. *EVPN integration is roadmap, not in 4.20.* | *External* — would require running FRR / BIRD on a VM or NVA |

No category-specific notes.

---

## 4. North-south connectivity

Public ingress, egress, and tenant edges.

| Capability | vSphere | NSX-T | OpenShift Virt | VME / HVM |
|---|---|---|---|---|
| Public IP attached directly to a VM | *External* | NAT on T0; `1:1 NAT` rule | `EgressIP` for egress; `LoadBalancer` service for ingress | **No** — VPC FIP attaches to a VNI, not a VM; use VPC LB *([network.md](network.md), section "Floating IP expectations")* |
| Managed L4 load balancer | *External* | **NSX Advanced LB (Avi)** — built-in T0/T1 LB **deprecated** since NSX 4.0 [5] | `Service type=LoadBalancer` → MetalLB (bare-metal) or cloud LB | **VPC NLB** (public/private/Private-Path) — IBM Cloud managed; **public/private NLB pool members are VSIs only** (no BM, no arbitrary IPs); Private Path NLB accepts subnet reserved IPs [6] |
| Managed L7 load balancer | *External* | **NSX Advanced LB (Avi)** (WAF, GSLB, scriptable policies) — built-in LB deprecated [5] | **Ingress** (HAProxy/nginx) / Service Mesh | **VPC ALB** (IBM Cloud managed) — path/header/host/query/body/SNI rules, cookie session affinity, TLS 1.2/1.3 termination + re-encrypt, HTTP/2 (listener), WebSocket, redirect rules (301/302/303/307/308); pool members include arbitrary private IPs via the "Other" tab — VME-hosted VMs qualify [6] |
| Site-to-site VPN | *External* | **IPsec VPN** on T0 | *External* or Submariner | **VPC VPN gateway** (IBM Cloud managed) |
| Per-tenant routed edge | *External* | **T1 router per tenant** under shared T0 | **UDN** (namespaced, GA 4.18) / **CUDN** (cluster-scoped, GA 4.19) — per-namespace primary network in `Layer2` / `Layer3` / `Localnet` topology with built-in tenant isolation, persistent VM IPs (opt-in via `ipam.lifecycle: Persistent`), live migration on `Layer2` primary, and BGP route advertisement (GA 4.20) | Per-tenant router VM; no built-in multi-tenant edge |
| Multiple FIPs per network interface | *External* | NAT pool on T0 | Multiple `LoadBalancer` services | **Yes**, but requires `allow_ip_spoofing=false` AND `enable_infrastructure_nat=false` on the VNI — *mutually exclusive with this build's spoofing-on workload VNI* *([network.md](network.md), section "Floating IP expectations")* |

Notes for the North-south table:

5. *"NSX Load Balancer Will be Deprecated"* — Broadcom KB 395937. NSX 4.x retains the built-in LB for existing deployments but VMware directs all new deployments to NSX Advanced LB (Avi).
6. VPC public NLB accepts a Floating IP for ingress; VPC ALB does **not** — ALB exposes a DNS FQDN backed by IBM-managed public IPs. ALB's "Other" tab pool member type is what makes ingress to a VME-hosted VM tractable ([network.md](network.md), section "Floating IP expectations" updated to reflect this).

No category-specific notes.

---

## 5. Security

Firewalling, segmentation, and policy.

| Capability | vSphere | NSX-T | OpenShift Virt | VME / HVM |
|---|---|---|---|---|
| Per-VM stateful firewall (microsegmentation) | *Requires NSX-T* | **Distributed Firewall (DFW)** — per-vNIC, stateful | **NetworkPolicy** (pod network); **MultiNetworkPolicy** on secondary NADs | *Not native* — VPC SGs at the host VNI edge + in-guest firewall [4] |
| Declarative network policy | *Requires NSX-T* | DFW with sections / contexts / tags | `NetworkPolicy` (pod / UDN traffic); `MultiNetworkPolicy` for Multus secondaries; **`AdminNetworkPolicy` / `BaselineAdminNetworkPolicy`** (cluster-scoped, tiered) GA in 4.20 | *No declarative model* — SG rules and in-guest config are imperative |
| Identity-aware / user-context policy | *Requires NSX-T* | **Identity Firewall** (AD-aware) | Service-mesh sidecars (Istio / OSSM) | *External* |
| L7-aware policy | *Requires NSX-T or external* | DFW **Layer 7 Context Profiles** match App-IDs (~1000+ signatures), TLS/SSL attributes, and FQDN allow/deny via DNS snooping — generic HTTP URL/method matching is **WAF territory (NSX Advanced LB)**, not DFW | Ingress / Service Mesh | External (VPC ALB does L7 routing; in-guest reverse proxy) |
| Flow-level audit (per-flow allow/deny logs) | *Requires NSX-T or external* | DFW rule logging → syslog / log analyzer | OVN-K flow logging / Network Observability operator | **VPC Flow Logs** (subnet-level, IBM Cloud managed) |

Notes for the Security table:

4. The build does scope `allow_ip_spoofing` to the workload VNI only ([architecture.md](architecture.md), "Security boundaries"), and per-plane SGs enforce cross-plane isolation, but neither construct gives per-VM rules — SGs see traffic at the VNI edge after OVS has already mixed VM tenants together.

---

## 6. HA and mobility

What survives a live migration; how VIPs move; what stays bound to what.

| Capability | vSphere | NSX-T | OpenShift Virt | VME / HVM |
|---|---|---|---|---|
| Live migration | **vMotion** | vMotion + NSX state | KubeVirt **VM live migration** | **HVM live migration** (libvirt RAM transfer on `mig0`) |
| Network identity preserved on migration | MAC, IP, port group preserved | MAC, IP, segment binding, **DFW per-vNIC rules and stateful conntrack** preserved (DVFilter slot-2) | **Default pod network**: MAC + IP preserved (OVN ARP-proxy + DHCP replay). **UDN `Layer2` primary** (GA 4.20): MAC + IP preserved, TCP connections kept — requires `topology: Layer2`, `role: Primary`, `ipam.lifecycle: Persistent`. **UDN `Layer3` primary**: live migration with IP preservation **not supported** (subnet is per-node). **Secondary NADs**: MAC preserved via VMI spec, IP preserved only with `allowPersistentIPs: true` + `IPAMClaim`; brief reconvergence on the secondary segment | MAC, IP, VLAN preserved; VME Network must exist on destination *([network.md](network.md), section "Live migration")* |
| VIP migration mechanism | GARP (in-guest VRRP/keepalived) | GARP within overlay; or NSX-LB-managed VIP | MetalLB Layer2 (GARP) or BGP mode; LoadBalancer service | **VPC ALB** with both VMs as pool members (NLB pool members are VSIs only, so a VME VM cannot be one); bare-metal "VIP" for BM-to-BM only *([network.md](network.md), section "VRRP and keepalived between VMs" and "VIP and secondary IP")* |
| Cross-host segment realised before migration | port group is cluster-wide | overlay segment is cluster-wide | NAD is cluster-scoped (or namespaced) | VME Network must be bound on every host the VM can land on |
| Anti-affinity / placement constraints | DRS rules | DRS + NSX-aware placement | KubeVirt VMI selectors / tolerations | VME placement rules (Manager-side); not network-aware by default |

No category-specific notes.

---

## 7. IPAM

Address allocation, reservation, multi-IP.

| Capability | vSphere | NSX-T | OpenShift Virt | VME / HVM |
|---|---|---|---|---|
| Built-in IP allocator (stateful, system-of-record) | *None* — BYO DHCP / external IPAM | **Segment DHCP + IP pools** on T1 | Kubernetes IPAM (pod net); Whereabouts / NAD IPAM for secondary nets | **Static range on VME Network object** → injected via cloud-init *(not a stateful allocator)* |
| Static reservation (pin an IP to a VM) | BYO | Reservation in DHCP pool | Static IPAM in NAD or VMI annotation | Set on VME instance, or use external IPAM with cloud-init metadata |
| Multiple IPs per vNIC | BYO inside guest | Multiple addresses on a segment port | Multus secondary attachments | Multi-vNIC per VM is native *([network.md](network.md), section "Multi-NIC VMs, MTU and live migration")*; secondary IPs on a single vNIC done in-guest |
| IP returned to pool on VM delete | BYO | Yes (managed) | Yes (managed) | Manual — delete VM doesn't re-pool the IP unless you maintain an external IPAM |

No category-specific notes.

---

## 8. Observability

Counters, flow records, capture.

| Capability | vSphere | NSX-T | OpenShift Virt | VME / HVM |
|---|---|---|---|---|
| Per-port packet / byte counters | `esxcli` / vCenter metrics per vmnic and port group | NSX manager per-segment-port stats | OVN-K / kube-ovn metrics; per-pod | `ovs-ofctl dump-ports cmpt` per host; **VPC VNI counters** via IBM Cloud Monitoring |
| Flow records (NetFlow / IPFIX) | **vDS NetFlow** export | **IPFIX** from segments; DFW logs | Network Observability operator (eBPF) | **VPC Flow Logs** (IBM Cloud); no in-VME flow records |
| Port mirroring / SPAN | **vDS port mirroring** | NSX SPAN to remote dest | OVN-K mirroring (limited); often eBPF in practice | `ovs-vsctl` mirror rules per host *(out-of-band)* |
| Distributed tracing of inter-VM flows | *External* | DFW tagged flows + Log Insight | Network Observability + service mesh | *External* — would require in-guest tooling |
| End-to-end packet capture from the manager | vCenter `pktcap-uw` from ESXi | NSX trace flow | `oc debug` + `tcpdump` on the pod's node | SSH to host + `tcpdump`; no Manager-integrated capture |

No category-specific notes.

---

## How to use this

- **Mapping a concept:** find the row, read across — the cell tells you the construct on each platform and any constraint.
- **Picking a platform for a workload:** look at the *capabilities the workload requires*, not the totals. A row of "Yes" on one platform and "No" on another only matters if the workload actually exercises that row.
- **Building a migration runbook:** the rows where the construct *names differ* but the behaviour is equivalent (e.g. `VM Network` ↔ `OVS Port Group`) are the easy migrations; rows where capability is present on one side and absent on the other (e.g. DFW vs no native microsegmentation on VME) are where the migration cost lives.

## What this is not

- Not a buyer's checklist. None of these platforms exist in isolation; the right comparison is *platform + the surrounding ecosystem you've already built*.
- Not version-specific. VMware, NSX-T, OpenShift, and VME each evolve quickly. Treat the cells as "the construct as of the date this file was last edited" and verify against the current docs for the version you're running.
- Not exhaustive. Each platform has dozens of niche capabilities that aren't in the table (VMware DPDK, NSX TraceFlow, OpenShift Hardware Network Plugin, VME Tasks library). Add rows when a real comparison demands them.

## Next steps

- [Design VM networks for HVM on IBM Cloud VPC bare metal](network.md)
- [Review Morpheus VM Essentials architecture on IBM Cloud](architecture.md)

## Sources

For VME-specific cells, sourcing is in [network.md](network.md), section "Where these come from". Per-claim citations for the other three columns:

### NSX-T (NSX 4.2)

- [MAC Discovery segment profile](https://techdocs.broadcom.com/us/en/vmware-cis/nsx/vmware-nsx/4-0/administration-guide/segments/segment-profiles/understanding-mac-discovery-segment-profile.html) — backs the the L2 services table promiscuous-mode cell.
- [NSX Load Balancer deprecation (Broadcom KB 395937)](https://knowledge.broadcom.com/external/article/395937) — backs the the North-south table LB cells.
- [NSX Advanced Load Balancer](https://techdocs.broadcom.com/us/en/vmware-cis/nsx/vmware-nsx/4-2/administration-guide/advanced-load-balancer-avi.html)
- [Layer 7 Context Profiles (DFW)](https://techdocs.broadcom.com/us/en/vmware-cis/nsx/vmware-nsx/4-1/administration-guide/security/layer-7-context-profile.html) and [FQDN filtering](https://techdocs.broadcom.com/us/en/vmware-security-load-balancing/vdefend/vdefend-firewall/9-1/vdefend-distributed-firewall/configuring-distributed-firewall/fqdn-filtering.html) — back the the Security table L7-aware policy cell.
- [Multicast on NSX](https://techdocs.broadcom.com/us/en/vmware-cis/nsx/vmware-nsx/4-2/administration-guide/networking-settings/configuring-an-nsx-multicast.html) — backs the the L2 services table multicast cell.
- [IP Discovery segment profile](https://techdocs.broadcom.com/us/en/vmware-cis/nsx/vmware-nsx/4-2/administration-guide/segments/segment-profiles/understanding-ip-discovery-segment-profile.html) and [SpoofGuard](https://techdocs.broadcom.com/us/en/vmware-cis/nsx/nsxt-dc/3-2/administration-guide/manager-mode/logical-switches-and-configuring-vm-attachment/switching-profiles/understanding-spoofguard.html) — back the the L2 services table GARP/VIP failover cell and its caveat.
- [DFW migration / vMotion behaviour](https://techdocs.broadcom.com/us/en/vmware-cis/nsx/vmware-nsx/4-1/migration-guide/migrating-distributed-firewall-configuration.html) — backs the the HA and mobility table DFW-preserves-state cell.
- [Federation — Tier-0 in Federation](https://techdocs.broadcom.com/us/en/vmware-cis/nsx/vmware-nsx/4-2/administration-guide/managing-nsx-t-in-multiple-locations/nsx-t-federation/networking-topologies-in-nsx-federation/tier-0-in-federation.html) and [RTEP / Edge nodes for stretched networking](https://techdocs.broadcom.com/us/en/vmware-cis/nsx/vmware-nsx/4-2/installation-guide/getting-started-with-federation/configuring-global-and-local-managers/add-a-location/configure-edge-nodes-for-stretched-networking.html) — back the the Segmentation table L2-stretch cell.

### OpenShift Virtualization and OVN-Kubernetes (OCP 4.20 GA, with 4.18 and 4.19 for when each feature shipped)

- [OCP 4.20 — Primary networks (UDN / CUDN)](https://docs.redhat.com/en/documentation/openshift_container_platform/4.20/html/multiple_networks/primary-networks) — current support boundary for `Layer2` / `Layer3` / `Localnet` topologies on UDN and CUDN.
- [OCP 4.20 — Virtualization Networking](https://docs.redhat.com/en/documentation/openshift_container_platform/4.20/html/virtualization/networking) and [OCP 4.20 — Live migration](https://docs.redhat.com/en/documentation/openshift_container_platform/4.20/html/virtualization/live-migration) — back the the Segmentation table, the North-south table, the HA and mobility table KubeVirt-on-UDN cells.
- [OCP 4.20 — Advanced networking (BGP routing)](https://docs.redhat.com/en/documentation/openshift_container_platform/4.20/html/advanced_networking/bgp-routing) and [Red Hat Dev: Exposing OpenShift networks using BGP](https://developers.redhat.com/articles/2025/10/23/exposing-openshift-networks-using-bgp) — back the the L3 services table BGP cell (FRR-K8s + `RouteAdvertisements` GA in 4.20).
- [OCP 4.20 — Network security (NetworkPolicy / ANP / BANP)](https://docs.redhat.com/en/documentation/openshift_container_platform/4.20/html-single/network_security/index) — backs the the Security table declarative policy cell (ANP/BANP GA in 4.20).
- [What's new in Red Hat OpenShift Virtualization 4.20](https://www.redhat.com/en/blog/whats-new-in-red-hat-openshift-virtualization-4.20) — back-of-house reference for the 4.18→4.20 deltas (UDN/CUDN GA timeline, `passt`-on-primary-UDN Tech Preview, EVPN deferred).
- [OCP 4.19 release notes (CUDN GA, Localnet GA, persistent-IP live migration GA)](https://docs.redhat.com/en/documentation/openshift_container_platform/4.19/html/release_notes/ocp-4-19-release-notes) — establishes the GA version of each feature still in scope for 4.20.
- [OVN-Kubernetes Multihoming](https://ovn-kubernetes.io/master/features/multiple-networks/multi-homing/), [Live Migration](https://ovn-kubernetes.io/master/features/live-migration/), [MultiNetworkPolicies](https://ovn-kubernetes.io/master/features/multiple-networks/multi-network-policies/), and [RouteAdvertisements](https://ovn-kubernetes.io/master/features/bgp-integration/route-advertisements/) — upstream OVN-K reference (often more current than the downstream docs).
- [OVN IP Multicast (OVSCon 2019)](https://www.openvswitch.org/support/ovscon2019/day1/1422-OVS-OVN%2719%20-%20IP%20Multicast%20in%20OVN.pdf) and [OpenStack OVN IGMP guide](https://docs.openstack.org/neutron/latest/admin/ovn/igmp.html) — back the the L2 services table multicast cell.
- [KubeVirt Interfaces and Networks](https://kubevirt.io/user-guide/network/interfaces_and_networks/) and [macvtap binding](https://kubevirt.io/user-guide/network/net_binding_plugins/macvtap/) — back the the L2 services table promiscuous-mode cell.
- [MetalLB Layer 2 concept](https://metallb.universe.tf/concepts/layer2/) and [Red Hat MetalLB-BGP blog](https://www.redhat.com/en/blog/metallb-in-bgp-mode) — back the the HA and mobility table VIP migration cell.
- [kubevirt/ipam-extensions (`allowPersistentIPs` for secondary NADs)](https://github.com/kubevirt/ipam-extensions) — backs the secondary-network IP-preservation caveat in the HA and mobility table.

### VMware vSphere (without NSX)

- [VMware vSphere documentation portal](https://techdocs.broadcom.com/us/en/vmware-cis/vsphere.html) — root; specific feature pages cited inline where load-bearing.

### OpenShift Virtualization on IBM Cloud

- <https://cloud.ibm.com/docs/openshift?topic=openshift-virt-overview>
- [Planning your OpenShift Virtualization deployment on IBM Cloud](https://cloud.ibm.com/docs/openshift?topic=openshift-virt-plan) — establishes NMState + OVS bridges over VNIs as the GA "Advanced networking" path for VPC-BM-backed OpenShift Virt (4.20+); used as corroboration that SR-IOV from VPC NICs is not the supported path.

### IBM Cloud VPC bare metal hardware (SmartNIC and DPU)

- [IBM: New SmartNIC brings exciting changes to IBM Cloud Bare Metal Servers VPC](https://www.ibm.com/new/announcements/new-smartnic-brings-exciting-changes-to-ibm-cloud-bare-metal-servers-vpc) (September 2023) — announces the new generation SmartNIC.
- [Canonical: Achieving Performant Single-Tenant Cloud Isolation with IBM Cloud Bare Metal Servers, Ubuntu Core, Snaps, and AMD Pensando Elba DSC2-200 DPU](https://canonical.com/blog/cloud-isolation-ibm-bare-metal-ubuntu-core) — identifies the silicon (Pensando Elba DSC2-200), the embedded OS (Ubuntu Core), and the architectural framing ("secure air gap between tenant compute and cloud infrastructure"). Backs the the Segmentation table SR-IOV footnote.
- [Bare-metal x86-64 server profiles](https://cloud.ibm.com/docs/vpc?topic=vpc-bare-metal-servers-profile) — establishes the BM profile families (no GPU family on VPC BM).

When a cell makes a load-bearing claim about a non-VME platform, verify against the current official docs for the version you're running before relying on it.

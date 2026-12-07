# VM networking on HVM and IBM Cloud VPC bare metal

This reference lists the VM networks you can build on HPE VM Essentials hosts on IBM Cloud VPC bare metal, and the constraints that decide where each works.

It covers the workload-network layer of the lab design in `vme-vpc`, zone `eu-de-2`. Build steps are in [Build VME on IBM Cloud VPC bare metal](build.md). The design rationale for the host planes is in [HPE Morpheus VM Essentials architecture on IBM Cloud VPC](architecture.md).

![The three layers a VM network crosses. Flow: Network object to Tenant VM; Tenant VM to OVS bridge cmpt; OVS bridge cmpt to Uplink wkld0; Uplink wkld0 to VNI on; Security group to VNI on (filters). Numbered items: 1, Manager object that renders the libvirt interface; 2, VM attached at provisioning time; 3, Bridge owned by Morpheus; 4, Host NIC trunked into the VPC; 5, VPC interface the fabric sees.](../images/network.drawio.svg)

[Download the diagram](../images/network.drawio.svg) to open and edit it in draw.io. Bold labels are the parts this page describes; grey labels are existing context. Layout file: [network.json](../diagrams/pages/network.json).

- 1: Manager object that renders the libvirt interface
- 2: VM attached at provisioning time
- 3: Bridge owned by Morpheus
- 4: Host NIC trunked into the VPC
- 5: VPC interface the fabric sees

## Terms used in this page

- **VME Manager:** the management appliance. Under **Infrastructure > Networks** it holds the network types, VLANs and IP address management (IPAM).
- **HVM host:** a bare metal host running the HPE hypervisor stack: libvirt, a tap device per VM and an Open vSwitch (OVS) bridge.
- **VME Network:** a named, cloud-scoped object that VMs attach to at provisioning time.
- **`cmpt`:** the OVS bridge that the Morpheus host-add agent creates on each host. Its one uplink is the workload PCI interface.
- **VNI (virtual network interface):** the IBM Cloud VPC object behind each bare metal PCI interface. It has a MAC address, a VPC-assigned IP, an `allow_vlans` list and an IP spoofing setting.
- **`allow_vlans`:** the list of 802.1Q VLAN IDs that VPC forwards on a VNI.
- **IP spoofing check:** the VPC check that outbound packets carry the source IP that VPC assigned to the interface.
- **PGW and TGW:** the public gateway (outbound NAT) and the transit gateway (Layer 3 router between VPCs and classic).
- **NVA:** a network virtual appliance, such as a router VM running HAProxy or nginx.
- **ALB and NLB:** the IBM Cloud VPC application load balancer (Layer 7) and network load balancer (Layer 4).
- **VTEP and VXLAN:** a VXLAN tunnel endpoint, and the tunnel protocol that carries Layer 2 frames inside UDP between hosts.
- **GARP:** a gratuitous ARP frame that announces a new owner of an IP address.
- **FIP:** a VPC floating IP, a public address that attaches to a VNI.

## How the layers fit together

The stack has three layers, and the constraints sit where they meet. Table 1 lists them from the top.

| Layer | What it controls |
|---|---|
| VME Manager | Network types, VLANs and IPAM, under **Infrastructure > Networks** |
| HVM host | libvirt, a tap device per VM, the OVS bridge `cmpt` and its uplink (`wkld0`) |
| IBM Cloud VPC | The VNI on the workload PCI interface, `allow_vlans`, IP spoofing and security groups |

Table 1. The three layers of VM networking.

The page is for operators who design or troubleshoot a tenant VM network. It assumes the host planes `mgmt0`, `mig0`, `wkld0` and `stor0` and the OVS-on-workload-interface model from the architecture page. The Linux names are role labels. Hosts use their `enp*` device names, as the architecture page explains.

Not covered: in-guest network stacks (firewalld, nftables, application load balancers), Kubernetes CNI on top of VMs, Layer 3 routing inside the guest, VPC routing in general, HVM cluster control traffic (HA heartbeats, RBD, membership, which use `mgmt0`) and the Manager appliance's own network. The Manager sits on the `mgmt` OVS bridge, not on `cmpt`.

## What a network is to VME

In the Manager UI under **Infrastructure > Networks**, a Network is a named, cloud-scoped object. For an HVM cloud it carries:

- A network type, which selects the libvirt `<interface>` mode the Manager renders.
- A target bridge name on the host (`cmpt`, `virbr0` or a custom Linux bridge). The bridge must exist on every host that can run the VM.
- An optional VLAN tag, for the OVS bridge type only. A Linux bridge does not tag at the bridge level.
- An optional CIDR, gateway and DNS block. This is metadata for IPAM and cloud-init injection. The Manager does not run DHCP or routing, and these fields set the values that cloud-init writes into the guest.
- Cloud and group scope, which decides which provisioning workflows can pick the network.

The named network must exist on every HVM host in the cluster, with the same bridge name. A VM attached to `Compute VLAN 100` on `vme-bm-01` can migrate to `vme-bm-02` only if `cmpt` exists there too. It does on a Morpheus-bootstrapped cluster, because host-add runs `netplan-ovs-cmpt.service` on every host. The Manager refuses a migration to a host where the network does not resolve.

## Network types

For an HVM cloud, Table 2 lists the types under **Infrastructure > Networks > Add**. The UI separates the network type (a Manager object) from the host bridge it binds to (chosen with the Group and Host Bridge dropdown). Labels can differ between VME point releases, so match on intent.

| Network type | Binds to | VLAN tagged by | Typical use |
|---|---|---|---|
| OVS Port Group | An OVS bridge on the host (`cmpt`) | OVS, per access port | Standard tenant network. This design uses it. Each network is one VLAN on `cmpt`. The libvirt model is `<interface type='bridge'>` with `<virtualport type='openvswitch'>`. |
| OVS Bridge Domain (Routers tab) | A logical Layer 3 boundary across OVS port groups | Not applicable | Tenant routing between port groups with an in-cluster router |
| Linux Bridge | A plain `brctl` bridge | The host sub-interface or upstream | Segments already untagged on a dedicated interface |
| Bridge with no uplink | An OVS or Linux bridge with no PCI uplink | Not applicable | Host-local inter-VM segments confined to one host |
| SR-IOV or PCI passthrough | A physical function with VFs (`<interface type='hostdev'>`) | The VF firmware | Throughput-sensitive workloads that bypass OVS. Not usable here. |

Table 2. VME network types.

SR-IOV is not usable on IBM Cloud VPC bare metal. On `vme-bm-01`, each of the four VNIs appears as a separate PCI Ethernet controller (`0000:b1:00.0` to `0000:b4:00.0`). Each reports as AMD Pensando Systems DSC Ethernet Controller `[1dd8:1002]`, subsystem "DSC2-200 50/100/200G 2-port 32G RAM 64G eMMC G2 DPU", and is bound to the upstream `ionic` Linux driver. The DPU runs its own embedded Ubuntu Core OS and is the VPC SDN data plane. IBM and Canonical describe the design as a "secure air gap between tenant compute and cloud infrastructure". The host sees one PCI device per VNI but cannot create or pass VFs across that boundary, because the DPU owns the physical NIC's functions. VPC has no GPU bare metal profiles, so GPU passthrough is not an alternative. OpenShift Virtualization on VPC bare metal uses NMState and OVS bridges over VNIs for the same reason.

### What VME does not provide

- **A working overlay router type on HVM 8.1.2.** The `openVSwitch` router type has an overlay schema (`isOverlay`, `overlayId`, `overlayPort`, `overlayInterfaceName`, `cidr`). The UI form renders the Overlay checkbox and the JSON API accepts it. A probe showed it does not work end to end. `POST /api/networks/routers` with `isOverlay=true` returns `HTTP 200 success:true`. Within seconds Morpheus sets the router `status` to `failed` with no error message. `locations[]` stays empty, no agent acts on it and no VXLAN ports appear in either host's OVS database. `DELETE` returns `HTTP 400 "unknown error removing router"`. `/api/options/clusterNetworkInterfaces` returns empty for any parameter shape, and `/api/options/ovsBridges` returns only the empty placeholder `{name:"Select", value:""}`, so the form's dropdowns cannot fill. The Overlay checkbox has no runtime support behind it. The cluster-level overlay is different: when the cluster is created with an `overlayInterfaceName`, the host-add agent builds the OVS bridge `vxln`, and `scripts/setup-overlay-tunnels.sh` adds the VXLAN tunnels to it. The section on external overlays describes both. The probe write-up and schema table are in [Morpheus and VME glossary](glossary.md).
- **A managed NAT or floating IP type.** The Manager does not allocate or attach a public IP to a VM. The VPC topology decides external reachability: the public gateway for outbound, and a load balancer or DNAT for inbound.
- **A load balancer as a network.** A VME Network does not own a load balancer. Create an IBM Cloud VPC ALB or NLB separately and point it at VM IPs that stay stable, which needs static IPAM.
- **Network policies.** VME has no per-network microsegmentation like OpenShift `NetworkPolicy`. VPC security groups enforce at the VNI edge (host level, not per VM), and in-guest firewalls do the rest.

## The OVS workload model

The design binds OVS Port Groups to `cmpt`, with one VLAN per network.

- One OVS bridge per host, `cmpt`, created by the Morpheus host-add agent during cluster bootstrap through `netplan-ovs-cmpt.service`, defined in `/etc/netplan/61-mvm-compute.yaml`. The operator does not create it. A pre-created bridge that owns the workload interface blocks the Morpheus claim and breaks tenant VM provisioning. The build guide covers cleanup of a legacy bridge.
- The uplink is the workload PCI device (`WKLD_IF` in step 17 of [part 2b of the build guide](build-2b-hosts-and-host-setup.md)), and it carries no host IP. Renaming it to `wkld0` is a deferred hardening task.
- Libvirt creates one tenant access port per VM, tagged with the VLAN of the VME Network.
- VLANs 100, 200 and 300 are in use. They match the `Compute VLAN 100/200/300` port-group networks that Morpheus creates from `cluster.server.config.computeVlans` at cluster-create (see `scripts/create-hvm-cluster.sh`). Each must also be in `allow_vlans` on the `pci3-workload` VNI in VPC. A missing entry is the most common cause of silent packet loss.
- `cmpt` has exactly one PCI uplink. A second PCI interface on the same OVS bridge is unsupported on VPC bare metal. IBM Cloud's bare metal networking guide says a server can have only one uplink set on a given vSwitch, and the same rule applies to OVS.

Adding a VLAN-backed network takes two coordinated changes:

1. **VPC:** add the VLAN ID to `allow_vlans` on the workload VNI of every host. This edits the VNI on each bare metal server (re-run Terraform or the CLI per host). `scripts/provision-vm.sh` does it when it meets a VLAN that VPC does not yet admit.
2. **VME:** rebuild the cluster with the VLAN added to `VME_COMPUTE_VLANS`, so Morpheus creates the matching `Compute VLAN N` record. Without a rebuild, create the Network in **Infrastructure > Networks** with type OVS Port Group, Host Bridge `cmpt` and the new VLAN ID.

The bridge needs no edit. `cmpt` carries any VLAN, and the access port's `tag=` selects which.

## IPAM, DHCP and addressing

VME does not run a DHCP server. Table 3 lists the ways to give a guest an IP.

| Method | How it works | Use |
|---|---|---|
| cloud-init static | VME injects network-config v2 through cloud-init. It uses the CIDR, gateway and DNS on the VME Network and an IP that it picks from a static range you define on the network. | The default here. It works on any cloud-init image and needs no DHCP infrastructure. |
| External DHCP | A DHCP server on the same VLAN, as a VM or an appliance | An existing DHCP authority, such as an IPAM appliance or AD-integrated DHCP |
| In-guest static | A golden image with hard-coded config and cloud-init networking disabled | Images tied to one network. This is fragile. |

Table 3. Ways to address a guest.

VPC does not offer DHCP to a VM on a bare metal host, for two reasons. The VPC DHCP service on a subnet serves the VNIs attached to it, such as the host's `wkld0`, not VMs that the host bridges. [IBM Cloud's bare metal networking guide](https://cloud.ibm.com/docs/vpc?topic=vpc-bare-metal-servers-network) also states that platform DHCP does not work with custom MAC addresses, because the SDN replies only for MACs it allocated. Every VM has a libvirt-generated custom MAC. A VPC subnet CIDR therefore has no role in addressing VMs unless you reuse it.

The VM network's CIDR is yours to choose, independent of `subnet-workload` (10.10.20.0/24). The build aligns each tenant VLAN with a dedicated VPC subnet, so cloud-init's static config and VPC's Layer 3 routing agree (Table 4).

| Tier | VLAN | Morpheus network | VPC subnet | CIDR | Gateway |
|---|---|---|---|---|---|
| prod | 100 | `Compute VLAN 100` | `vme-subnet-prod` | 10.10.40.0/24 | 10.10.40.1 |
| dev | 200 | `Compute VLAN 200` | `vme-subnet-dev` | 10.10.50.0/24 | 10.10.50.1 |
| dmz | 300 | `Compute VLAN 300` | `vme-subnet-dmz` | 10.10.60.0/24 | 10.10.60.1 |

Table 4. Tenant tiers, VLANs and CIDRs.

Morpheus creates the `Compute VLAN N` records at cluster-create with `cidr`, `gateway`, `dnsPrimary` and `dnsSecondary` all `null`. `scripts/create-hvm-cluster.sh` fills them from Table 4 after creation, and `scripts/provision-vm.sh` does the same on first use, so a second run on a filled network changes nothing. Without the fill, cloud-init gives the guest an IP but no default route and no DNS. The VM then ARPs for every off-link address. It looks alive on the host and is unreachable from the operator or the Manager.

The CIDRs can differ, but four things must agree: the VLAN child VNI's VPC subnet, the Morpheus network's `cidr` and `gateway`, and the cloud-init config. The chosen CIDR must not collide with the VPC, with sibling VPCs on `tgw-de`, or with any classic or NSX-T prefix already advertised.

## Multi-NIC VMs, MTU and live migration

### Multi-NIC VMs

A VM can have several vNICs, each on a different VME Network and so on a different VLAN of `cmpt`. Cloud-init configures them in the order the Manager emits the libvirt XML, normally the network order in the provisioning form. MACs are libvirt-generated unless overridden. libvirt allows many vNICs per guest. A VM that spans prod and dmz must be deliberate, because the VPC security group model assumes that. Document such VMs.

### MTU

End-to-end MTU on the workload plane is 1500 unless you raise it everywhere. That covers the guest interface, the OVS bridge, the OVS access port, the OVS uplink (`wkld0`), the VPC VNI and every peer in the path. VPC does not fragment, so an MTU mismatch shows as silent drops for packet sizes between the two MTUs.

The design runs the storage (`stor0`) and migration (`mig0`) planes at jumbo frames (9000) end to end because they never leave the VPC. The netplan in [part 2b of the build guide](build-2b-hosts-and-host-setup.md), step 17, leaves both at 1500 until you add `mtu: 9000`, so set it and test it as that step describes. The workload plane stays at 1500 because tenant traffic leaves through the PGW or TGW, and jumbo frames cannot be guaranteed across them.

### Live migration

`mig0` carries the libvirt-to-libvirt RAM transfer. For a VM to be migratable:

- Every candidate host has `cmpt` and the same set of VME Network objects.
- The destination's `pci3-workload` VNI has every VLAN the VM uses in `allow_vlans`.
- `sg-migration` allows the libvirt ports 49152-49215 between hosts in `subnet-migration`.
- MTU on `mig0` is 9000 on every host. One host at 1500 makes large RAM pages migrate slowly or hang.

Migration does not rebind the VM's MAC, IP or VLAN tag. Only the host changes.

### What HVM VM networking does not do

- No native overlay. See the section on external overlays.
- No per-VM rate limiting or QoS in the Manager UI. You can apply `tc` or OVS QoS rules per host out of band. They are not portable across hosts.
- No Layer 2 stretch between VME clusters. A cluster is a network island, and crossing clusters needs Layer 3 routing.
- No promiscuous-mode containers (Docker, or Kubernetes on the host with `--network host` semantics on `cmpt`) unless you add the host as an OVS port by hand. That is outside this design.
- No native firewall per VME Network. Use VPC security groups at the host edge plus in-guest firewalls.
- No IPAM database that survives a Network re-create. If you delete and re-create a VME Network with a static range, attached VMs can collide at the next provisioning. Record allocations out of band.

## External Layer 2 overlays

The overlay router type does not work on HVM 8.1.2, and the cluster-level bridge `vxln` has no tunnels until `scripts/setup-overlay-tunnels.sh` adds them. VME needs only a bridge on each host to attach VMs to. Anything that ends as a Linux or OVS bridge on every host can be registered as a VME OVS Port Group and used as is. Table 5 compares three options.

| Option | Mechanism | Control plane | Microsegmentation | Cost and fit |
|---|---|---|---|---|
| OVS and VXLAN on a dedicated bridge | Static VXLAN tunnels between hosts with OVS's built-in VXLAN port type. MAC learning is by the kernel and OVS on the overlay bridge. | None. Each host has a static peer list that grows as N(N-1)/2. | No (host-edge security groups only) | Low: `ovs-vsctl` per host. Smallest change from the OVS-on-host model. Scales cleanly to about 10 hosts. |
| Full OVN on the hosts | `ovn-controller` per host with dynamic Geneve tunnels. The logical switch does MAC learning. | OVN northbound and southbound databases and `ovn-northd`, extra services to host and back up | Yes (OVN ACLs) | Medium: a real control plane to run, monitor and upgrade. Justified for OVN-style policies or more than about 10 hosts. |
| In-guest overlay (WireGuard mesh, Tailscale, Nebula) | A Layer 3 mesh inside the guests, so not Layer 2 | The mesh product's own | Per product | Low to medium, out of band. Use it when the workload works at Layer 3. Morpheus is not involved. |

Table 5. Options for an external overlay.

All three share three VPC underlay constraints:

- **Unicast only.** VXLAN and Geneve use head-end replication. Multicast underlay groups are not available.
- **Security group rule.** `sg-workload` must allow the overlay UDP port between host workload VNIs: 4789 for VXLAN, 6081 for Geneve.
- **MTU.** Encapsulation adds about 50 bytes. With the 1500-byte workload plane, the VM-visible MTU is about 1450. Raising the underlay to jumbo would need a dedicated VPC subnet and VNI for the overlay traffic. The workload VNI's MTU is per VNI, and a change affects every flow on it, including external traffic that the PGW and TGW do not fragment.

The hardware is not on HPE's Compatibility List, so this is not an HPE-supported configuration. That is the author's lab finding, not a statement of HPE policy. Host-side OVS tunnels therefore do not reduce HPE support further. Keep new bridges separate from `cmpt`, so that an `hpe-vm` upgrade that re-asserts its OVS config does not collide with the overlay.

The design also has a dedicated overlay NIC (`pci5-overlay`, bridge `vxln`) with its own subnet, described in the architecture page. [Run two VMs on the HVM native overlay](tutorial-overlay-vms.md) runs `scripts/setup-overlay-tunnels.sh` on that NIC. The recipe in the next section builds the same kind of segment on the workload NIC with no change to the `cmpt` and VLAN model. Use the tutorial when the hosts have the fifth NIC, because its underlay is a separate subnet with MTU 9000. Use the recipe when they do not. Both were run on two hosts.

## Build an OVS and VXLAN overlay on `br-overlay`

The goal is one Layer 2 segment across every HVM host, registered as a VME Network, with no change to `cmpt` or the VLAN model. It was run on two hosts.

### Step 1: Open the underlay port in the workload security group

VXLAN is UDP 4789 between host workload VNIs. This rule allows it inbound on `sg-workload` from the workload subnet.

```bash
ibmcloud is security-group-rule-add vme-sg-workload inbound udp \
  --port-min 4789 --port-max 4789 \
  --remote 10.10.20.0/24
```

Run it once per VPC.

### Step 2: Create the bridge and the VXLAN ports on each host

Each host gets N-1 VXLAN ports, one per peer. For two hosts, `vme-bm-01` gets one tunnel to the workload-subnet address of `vme-bm-02` (`<bm02-workload-ip>`) and `vme-bm-02` gets one back (`<bm01-workload-ip>`). Each address is the one that `ip -br addr` shows on the host's workload interface in `10.10.20.0/24`. This command builds the bridge on `vme-bm-01`, sets its MTU to 1450 and adds the tunnel to the peer.

```bash
ovs-vsctl --may-exist add-br br-overlay
ip link set br-overlay mtu 1450 up

ovs-vsctl --may-exist add-port br-overlay vxlan-bm02 \
  -- set interface vxlan-bm02 type=vxlan \
     options:remote_ip=<bm02-workload-ip> \
     options:key=5000 \
     options:dst_port=4789
```

On `vme-bm-02`, run the same commands with the port named `vxlan-bm01` and `options:remote_ip=<bm01-workload-ip>`.

- `key=5000` is the VXLAN network identifier, the overlay's tenant ID. Use any 24-bit number outside the range you reserve for later overlays. `key=flow` would carry several tenants on one bridge by tagging access ports.
- `dst_port=4789` is the IANA-assigned VXLAN port and matches the rule in step 1.
- The underlay source IP is implicit. OVS uses the host routing table to reach `remote_ip`, which leaves through `wkld0`, so the flat workload plane needs no `local_ip`.

OVS persists this configuration in `ovsdb`, so it survives reboots. To survive an `hpe-vm` upgrade that can wipe the OVS database, wrap the commands in a systemd one-shot service, `/etc/systemd/system/vme-overlay.service`. Use `--may-exist` and `--if-exists` so it is idempotent. Order it after `openvswitch-switch.service` and before `libvirtd.service`.

### Step 3: Register the bridge as a VME Network

In **Infrastructure > Networks > + ADD**, use the values in Table 6.

| Field | Value |
|---|---|
| Type | `OVS Port Group` |
| Host Bridge | `br-overlay`, visible to VME once the bridge exists on every host |
| VLAN | Blank. The overlay is one untagged segment. |
| CIDR, gateway, DNS | A fresh tenant CIDR such as 192.168.50.0/24. It must not collide with the VPC, sibling VPCs on `tgw-de` or other VME Networks. |
| Name | `net-overlay` |

Table 6. Fields for the overlay network.

VMs on `net-overlay` get tap interfaces on `br-overlay` on whichever host they land on. OVS encapsulates inter-host traffic in VXLAN and sends it out of `wkld0`.

### Step 4: Check the overlay

Run the first two commands on every host to see the bridge and its peers. Run `tcpdump` on `wkld0` and trigger traffic from a VM to see VXLAN packets. From a VM on host A, `arping` a VM on host B to test Layer 2 reachability. The `ping` command with `-s 1422` tests the MTU (1422 is 1450 minus 28 bytes of IP and ICMP headers).

```bash
ovs-vsctl show
ovs-ofctl dump-ports br-overlay
tcpdump -i wkld0 -nn 'udp port 4789'
arping -c 3 -I eth0 <peer-vm-ip>
ping -M do -s 1422 -c 3 <peer-vm-ip>
```

### Step 5: Add or remove a host

When the cluster grows, every existing host gets a new VXLAN port that points at the new host, and the new host gets ports back to every existing one. That is a few `ovs-vsctl` commands per box. Doing it often is the point to move to OVN, which finds VTEPs dynamically. To remove a host, delete the ports that reference it on every surviving host:

```bash
ovs-vsctl --if-exists del-port br-overlay vxlan-bm03
```

### Overlay failure modes

| Symptom | Likely cause | Check |
|---|---|---|
| Two VMs on one host reach each other, cross-host fails | Security group rule missing or wrong peer IP | `tcpdump -i wkld0 -nn udp port 4789` on the receiver. Silence means a security group drop or a wrong VTEP. |
| Small pings work, large ones hang | MTU mismatch between guest and `br-overlay` | `ping -M do -s 1422` from a VM. If it works but the application stalls, lower the guest MTU. |
| Worked before a host reboot, fails after | `ovsdb` wiped, or `openvswitch-switch` ordering | `ovs-vsctl show` after boot. A missing `br-overlay` means the systemd one-shot is missing or mis-ordered. |
| Worked after an `hpe-vm` upgrade install, failed after the first reboot | The upgrade replaced the OVS config | Re-run step 2 and make the one-shot assert on every boot. |
| New host's VMs cannot reach the overlay | Asymmetric mesh: existing hosts have no port to the new host | `ovs-vsctl list-ports br-overlay` on each existing host shows one VXLAN port per peer. |

Table 7. Overlay failure modes.

The overlay has three limits:

- **No microsegmentation between overlay VMs.** Security groups see only the encapsulated UDP on `wkld0`, not the inner flows. Enforce per-VM policy in the guest or move to OVN.
- **Flood-based broadcast and multicast.** Within one overlay network identifier, broadcast and multicast work, because OVS floods to all VXLAN peers. A chatty multicast workload multiplies traffic by the number of peers, so keep high-rate multicast off it.
- **No Layer 3 between overlays.** Each `key=` is an isolated Layer 2 segment. Routing between segments needs a router VM with a leg in each.

## IBM Cloud VPC constraints for a VM-hosting bare metal host

This section covers the parts of VPC that limit what the VME and HVM layers can do. IBM Cloud documentation covers VPC networking in full.

### One VNI per PCI interface

Each VPC subnet appears to the bare metal host as a separate PCI device with its own MAC, VPC-assigned IP, `allow_vlans` list and IP spoofing setting. Table 8 lists the VNIs.

| VNI | Linux role | Subnet | OVS uplink | IP spoofing | Allowed VLANs |
|---|---|---|---|---|---|
| `pci1-mgmt` | `mgmt0` | `subnet-mgmt` 10.10.0.0/24 | No | Off | `[10]` for the Manager VM child attachment |
| `pci2-migration` | `mig0` | `subnet-migration` 10.10.10.0/24 | No | Off | None |
| `pci3-workload` | `wkld0` | `subnet-workload` 10.10.20.0/24 | Yes (`cmpt`) | On | 100, 200, 300 |
| `pci4-storage` | `stor0` | `subnet-storage` 10.10.30.0/24 | No | Off | None |
| `pci5-overlay` | `ovl0` | `vme-subnet-overlay` 10.10.70.0/24 | Yes (`vxln`) | Off | None listed |

Table 8. VNIs of each host.

Only `pci3-workload` carries tenant VM traffic on VLANs. `pci5-overlay` carries VXLAN tunnels between hosts.

Hard limits from IBM Cloud documentation for x86 bare metal. Check the current bare metal networking page before relying on the upper bounds.

- 8 PCI interfaces at most per bare metal server. The server must be stopped to add or remove one.
- 25 network interfaces (PCI and VLAN combined) is the maximum that [IBM Cloud documents](https://cloud.ibm.com/docs/vpc?topic=vpc-bare-metal-servers-network) as recommended for everyday operation.
- 128 network interfaces is the absolute maximum through the CLI or API. Past 25, vMotion-style live migration performance can suffer, and the same caveat applies to HVM live migration. IBM's documentation names NSX-T for large fan-out designs.
- No documented cap on the number of VLAN IDs in one VNI's `allow_vlans` list. The documentation shows 3-entry examples and states no maximum, so treat the count as constrained.

## VLAN, spoofing and security controls

### `allow_vlans` controls VLAN trunking

VPC forwards only frames whose 802.1Q tag matches the VNI's `allow_vlans` list. Untagged frames go to the VNI's primary VLAN. A VLAN that is on `cmpt` but not in `allow_vlans` is dropped silently at the VPC edge. Packets leave the host and OVS counters rise as if all is well, and the destination never sees them. This is the most common cause of a network that works inside a host but not between hosts.

- Add the VLAN to `allow_vlans` on the VNI of every host that can run a VM on that network. A missing host makes the VM unreachable after a live migration to it. IBM's bare metal networking guide makes the same point for vMotion: "only VMs with the VLAN ID `333` can migrate between the two servers" when 333 is the only common entry in both servers' lists.
- A second workload VNI on a separate subnet avoids dozens of VLANs on one VNI, because no per-list cap is documented.
- Removing a VLAN from `allow_vlans` while VMs use it cuts them off on that host at once.

A VLAN ID maps to only one VPC subnet across a bare metal server's interfaces. IBM's guide says: "if you create VLAN interfaces with VLAN ID `111` within subnet A and within subnet B, the two network interfaces can't work as expected." IBM's guide gives a 1:1 mapping of VLAN ID to subnet. The guide describes the older child-VLAN-interface model, not the VNI-with-`allow_vlans` model used here, but the SDN constraint is the same. Associate each tenant VLAN with one VPC subnet and do not reuse the ID elsewhere on the same server.

### IP spoofing and MAC handling

IBM Cloud documentation describes two checks at the VNI.

- **IP spoofing check** (on by default). VPC drops outbound packets whose source IP differs from the IP assigned to the interface. Setting `allow_ip_spoofing = true` disables the check. That makes the OVS-on-host model work for VM IPs.
- **MAC spoofing check.** The IP spoofing documentation says: "MAC address spoofing is not supported. Any traffic leaving a network interface with a spoofed MAC address is dropped, and this behavior can't be disabled."
- **MAC learning on bare metal.** The bare metal networking guide says: "with bare metal servers, you can use a different MAC address, and IBM Cloud® 'learns' the MAC address that you're using and allows traffic to flow." A VM's libvirt-generated MAC, different from `wkld0`'s, is learnt and allowed, provided `allow_ip_spoofing` is on so the VM's IP also passes. VSI interfaces have no such leniency.

Enabling IP spoofing on the workload VNI lets VPC MAC-learn the VMs behind OVS. Together the two behaviours make OVS-style VM hosting on VPC bare metal possible. The cost is that VPC no longer protects the subnet from a VM that sends arbitrary source IPs. Security then rests on VPC security groups (per VNI, at the host edge, so they apply to traffic leaving the host and not between VMs on one OVS bridge), in-guest firewalls and any router or load balancer in front of tenant VMs.

IAM controls the toggle separately. Only operators with the **IP Spoofing Operator** role can change it, and each change creates an Activity Tracker event. The design enables IP spoofing on `pci3` only, so no other plane holds the privilege.

## Security groups, ACLs and MTU

| Tool | Scope | Stateful | What it sees on the workload plane |
|---|---|---|---|
| Security group `vme-sg-workload` | Per VNI | Yes | All traffic the host's `wkld0` VNI sends or receives, including VM traffic that leaves through OVS. It does not see VM-to-VM traffic that stays on one `cmpt`. |
| Network ACL `vme-acl-main` | Per subnet | No | All traffic that crosses the subnet edge. It cannot tell VMs on different VLANs of one VNI apart. |

Table 9. Security groups and network ACLs on the workload plane.

- VLAN-on-OVS isolates tenants at Layer 2 on one host. Two VMs on different VLANs, such as `Compute VLAN 100` and `Compute VLAN 300`, cannot talk on `cmpt`.
- Security groups and ACLs cannot enforce per-VM rules, because they see traffic at the VNI or subnet edge, where it is mixed with everything else that leaves the host.
- Per-VM policy belongs in the guest, or in a router or firewall VM on each tenant VLAN.

### MTU and jumbo frames

VPC supports MTU 9000 on subnets where you set it on the VNI. The design uses jumbo frames on `mig0` and `stor0`, which never cross the PGW or TGW. Workload-plane VMs that reach the internet or cross the TGW stay at 1500, because the PGW and TGW do not fragment and many internet paths cap at 1500.

For an east-west VM workload that benefits from jumbo frames, such as NFS between guests or replication, either confine it to one VLAN whose `allow_vlans` sits on a VNI set to MTU 9000, with 9000 end to end (guest, OVS, uplink, peer host), or accept 1500. OVS has no per-VLAN MTU control that overrides the uplink. The uplink MTU is the ceiling.

## What VPC does not do for VM-hosted workloads

- **Attach a floating IP directly to a VM.** A floating IP attaches to a VNI that VPC knows, which is the host's `wkld0` VNI and not the VM. With `enable_infrastructure_nat` on (the default), the floating IP translates to the VNI's primary IP, which is the host. Reaching the VM then needs host-side iptables DNAT. Clean ways to expose a VM:
  - A VPC load balancer with the VM as a pool member, where the load balancer holds the public address. The ALB is the one that fits (see the section on floating IP expectations).
  - A DNAT NVA, a tenant router VM (HAProxy, nginx or a custom NVA) that holds an extra IP on a dedicated VNI and translates to the VM. It has more moving parts and is worth it only when the load balancer's features fall short.
  - More than one floating IP on a VNI needs both `allow_ip_spoofing = false` and `enable_infrastructure_nat = false`. The design runs the workload VNI with spoofing on, so multiple floating IPs on `wkld0` are not available.
- **Carry broadcast and multicast across hosts at scale.** VPC's SDN is Layer 2 over an overlay. Bulk broadcast and multicast are not documented as supported, so assume protocols that rely on them do not work across hosts unless you verify them.
  - GARP-based VIP failover (VRRP, keepalived) between VMs on different hosts is not reliable. The GARP frame from the new owner is not flooded across the overlay to peer hosts. There is a narrow exception: the VPC SDN observes GARP and RARP on bare metal VLAN interfaces created with `allow_interface_to_float = true`, as a signal to re-bind that VLAN interface to the new host. That serves host-level HA between bare metal servers and not VM-to-VM HA (see the section on VIP and secondary IP). The cloud-native option for VM-to-VM HA is a load balancer with both VMs as health-checked targets, which gives one highly available virtual IP with no Layer 2 dependency.
  - IP multicast (PIM, IGMP-driven multicast video) is not documented as supported. Clustering products that depend on multicast for membership need unicast.
  - Discovery protocols (mDNS or Bonjour, SSDP) stay inside one OVS bridge on one host.
- **Allow MAC spoofing in the VSI sense.** Even where bare metal MAC learning applies, traffic with a MAC never learnt on that interface is dropped, and the check cannot be disabled. Protocols that rotate MACs or authenticate by MAC need testing.
- **Extend Layer 2 across VPCs.** TGW is Layer 3 only. A workload that needs one broadcast domain across two VPCs must be placed in one VPC.
- **Show a guest every frame on its VLAN.** OVS forwards only frames that match the access port's VLAN. Span or mirror needs OVS mirror rules per host, applied out of band.

VPC's Layer 2 over an overlay also helps:

- No split-brain on `mgmt0`. The management subnet works for all hosts or none, because VPC's control plane decides reachability and a flaky switch cannot partition it.
- Per-VNI redundancy is automatic. No LACP or bond is needed in the OS, and VPC handles physical NIC failure.
- Unicast Layer 2 across hosts works. Two VMs on the same VLAN on different hosts can ARP each other, because the SDN proxies the ARP, and they share a broadcast domain as far as the VM stack can tell.

## Where the layers interact

Three cases look right in one layer and fail where two layers meet: VLANs, IP spoofing and MTU.

### VLAN must match in two places

A VM on `Compute VLAN 100` reaches a destination on the same VLAN and the same host, because OVS tags and switches locally. It fails to reach one on another host when VLAN 100 is on `cmpt` (the access port has `tag=100`) but is not in `allow_vlans` on `wkld0`'s VNI on the source host, the destination host or both. `ovs-ofctl dump-ports cmpt` shows packets transmitted, and `tcpdump` on the destination's `wkld0` shows nothing. Add the VLAN to `allow_vlans` on every host's workload VNI.

### IP spoofing off drops all VM egress

On a newly built host, VMs come up, get IPs from cloud-init and can ARP inside their host, but reach nothing else. The `pci3-workload` VNI was created without `allow_ip_spoofing = true`. Set it on the VNI. No reboot is needed. It is easy to miss when adding a host after the build, because a manual add-host shortcut may skip a setting that the original Terraform or CLI set on the first hosts.

### MTU mismatch on the storage or migration plane

NFS mounts succeed and small reads work, but large reads stall. Or live migration starts and then hangs at high RAM use. One host has `mig0` or `stor0` at MTU 1500 while the rest are at 9000, and VPC does not fragment. Run `ip link show mig0` on each host and compare. Run `ping -M do -s 8972 <peer>` between each pair.

## Floating IPs, failover and routing

### Floating IP expectations

A common request is a public IP for VM X. A VPC floating IP attaches to a VNI, and with infrastructure NAT on, inbound traffic on it is translated to the VNI's primary IP, which is the host. A direct floating IP to VM mapping is not clean. The options, with the pool-member rules from IBM Cloud's load balancer documentation:

- **VPC application load balancer (ALB).** ALB pool members include arbitrary private IPs through the console's "Other" tab, the same mechanism IBM documents for Power Systems Virtual Servers over Direct Link. A VME-hosted VM's IP qualifies if the ALB's subnet can reach it. The ALB exposes a DNS FQDN backed by IBM-managed public IPs, and you cannot attach a customer floating IP to it. It gives path, header, host and cookie Layer 7 rules, TLS termination and re-encryption, HTTP/2 and WebSocket.
- **VPC network load balancer (NLB).** Public and private NLB pool members are VSIs only. They do not accept bare metal servers or arbitrary IPs. The Private Path NLB accepts subnet reserved IPs, but it exposes services to consumer VPCs through virtual private endpoints and is not for public ingress. The NLB does not fit ingress to a VME VM.
- **DNAT on a tenant router VM** (HAProxy, nginx or an NVA) behind a floating IP on a separate VNI. Use it when you need a customer-owned public IP or behaviour the ALB lacks.
- **Cloud Internet Services global load balancer** with the VM IP as origin. It helps only if you already use CIS.

More than one floating IP on a VNI needs `allow_ip_spoofing = false` and `enable_infrastructure_nat = false`. The workload VNI keeps spoofing on, so the ALB route is the one that avoids the need. If an application embeds its public IP, the ALB still works when the application is told to advertise the IP that the ALB's FQDN resolves to.

## VRRP and keepalived between VMs

Failover does not work reliably between VMs on different hosts here. VRRP in a guest emits a GARP on the VM's vNIC. The frame leaves OVS on `wkld0`'s VNI, but the SDN does not flood it across the VPC overlay to the peer host's `wkld0`, so the other VMs never relearn the MAC. The options depend on what fails over:

- **ALB with both VMs as pool members.** It fits VM-to-VM HA here. The "Other" tab accepts the VM IPs, health checks reroute at the load balancer, and no Layer 2 or GARP dependency remains. It works wherever each VM runs. An ALB is Layer 7 (HTTP, HTTPS, TCP listener) with higher per-connection latency than the NLB's Layer 4 direct server return.
- **NLB.** Not applicable. Public and private NLB pool members are VSIs only, so a VME VM cannot be a pool member.
- **Bare metal "VIP".** It does not solve VM-to-VM HA here (see the section on VIP and secondary IP). It floats between bare metal servers, not VMs, and it needs a VPC VLAN interface (the older child-NIC model), not the VNI and OVS-VLAN model used here.

For a non-HTTP TCP or UDP service that needs load balancing across VME VMs, the options are a tenant-side load balancer VM running HAProxy or nginx that sits behind a public NLB whose pool member is that VSI, or placing the failover pair on one host and using in-host VRRP and OVS. If an IP and MAC pair must follow a workload between hosts, because legacy software tolerates no IP change, there is no clean answer. The ALB route changes the client-facing IP to the ALB's.

## Multicast, migration, TGW and security group cases

### Multicast-based clustering

Products that rely on PIM, IGMP or raw Layer 2 multicast for membership need unicast mode. Examples are some older Oracle RAC interconnects, some message buses and mDNS-based discovery between VMs on different hosts. Many products offer a unicast option.

### Live migration with mismatched networks

The Manager refuses a migration to a host where the VM's attached Network does not resolve. A mismatch arises when `cmpt` was renamed on one host, when a VLAN was removed from one host's `allow_vlans` and the Network was re-created, or when a host was added without the OVS uplink. **Infrastructure > Networks > [network] > Hosts** lists where the network is realised. A host missing from that list is a host the VM cannot migrate to.

### TGW routing to and from tenant VM CIDRs

Tenant VMs on private CIDRs different from `subnet-workload` (for example 192.168.100.0/24) are outside the VPC address prefix and not advertised over the TGW. East-west reachability from other VPCs or classic on `tgw-de` fails unless you either put the VM tier on the `subnet-workload` CIDR (untagged, or on one VLAN that maps 1:1 to the subnet) and lose VLAN-based tenant isolation, or NAT the tenant CIDR to the host's `wkld0` IP on egress with an NVA or router VM. The design uses tenant-private CIDRs, so VM traffic to the wider TGW fabric is one-way through NAT. Incoming reachability from another VPC needs the load balancer or NVA approach from the section on floating IP expectations.

### Security group changes are immediate and silent

Removing a rule from `vme-sg-workload` drops the conntrack entries it permitted. Existing TCP connections see traffic stop with no RST, and application sessions can hang for minutes before they time out. Add new rules before removing old ones, and coordinate changes with workload teams.

## VIP and secondary IP

IBM Cloud documentation uses "VIP" and "secondary IP" for two different constructs. They differ in failover, MAC behaviour and fit for this design (Table 10).

| | Traditional VIP | Secondary or additional IP |
|---|---|---|
| Meaning | An IP and MAC pair that floats together between hosts. ARP entries for the VIP point to one MAC wherever it lives. | An extra IP on an interface that already has its own MAC. When the IP moves to another interface, the IP-to-MAC mapping changes and clients relearn. |
| IBM Cloud equivalent | Bare metal "VIP": a VPC VLAN interface created with `--interface-type vlan --allow-interface-to-float true`. IBM: "Each interface has a primary IP that negotiates with VRRP to determine which server owns the VIP." | VNI secondary IP or floating IP re-attach: a reserved IP added to a VNI and moved to another server's VNI through the API. IBM's pages call it a "secondary IP" and sometimes a "VIP". |
| MAC behaviour | The MAC moves with the IP (the floatable VLAN interface's MAC). | The MAC changes. The IP takes the immutable MAC of the VNI it is on. |
| Failover mechanism | VRRP in the guest decides the owner, the new owner emits GARP, and the VPC SDN sees GARP or RARP and re-binds the VLAN interface to the new bare metal server. | The API call. The SDN updates its IP-to-VNI mapping, and proxy ARP answers with the new MAC. No GARP broadcast is needed. |
| VM-to-VM HA here | No. It re-binds between bare metal hosts, not between VMs on them, and it needs the older VLAN interface model. | No, not directly. The IP moves at the VNI (host) level, not into a VM. An in-host bridge or NAT would be needed to route it onto the VM's tap. |

Table 10. VIP and secondary IP in IBM Cloud.

Neither construct gives an in-guest VIP that follows a VM across hosts. That needs a VPC load balancer (a single load-balancer-owned address, health-checked and IBM-managed) or application-layer failover such as DNS or application-aware clients. The bare metal VIP serves HA of the bare metal host, not of VMs on it. The bare metal guide's note that VPC "detects GARP or RARP" to float a VLAN interface does not contradict the claim that GARP is not flooded across the overlay. The SDN reads GARP on a marked floatable VLAN interface as a control-plane signal to re-bind it, and does not flood the frame to peers.

## Can I do this?

Table 11 answers common requests for this design.

| What you want | Possible | How, or why not |
|---|---|---|
| Add a tenant VLAN | Yes | Add it to `allow_vlans` on every host's workload VNI, and add an OVS Port Group bound to `cmpt` with that VLAN. |
| Isolate two tenants on one host | Yes | Use different VLANs on `cmpt`. OVS does not bridge them. |
| Isolate two tenants across hosts | Yes | The VLAN tag crosses the VPC fabric on the workload VNI. |
| Cross-host Layer 2 segment without using a VPC VLAN | Yes, with an overlay | The overlay router type is non-functional on HVM 8.1.2. Use the cluster-level `vxln` bridge with `setup-overlay-tunnels.sh`, or OVS and VXLAN (or OVN) on a separate bridge, registered as a VME network. |
| OVN-style Layer 2 secondary network as in OpenShift Virtualization | Yes, with an external OVN install | Run OVN on the hosts. VME uses the resulting bridge as is. |
| Give one VM a public IP | Not directly | A floating IP attaches to a VNI and translates to the host with infrastructure NAT on. Front the VM with a VPC ALB, using the "Other" tab. |
| Public ingress to a VME VM through a VPC NLB | No | Public and private NLB pool members are VSIs only. Use the ALB. |
| Several floating IPs on the workload VNI | No | It needs `allow_ip_spoofing=false` and `enable_infrastructure_nat=false`, and the design needs spoofing on. |
| VRRP failover across hosts for an in-VM VIP | Not reliably | Use an ALB with both VM IPs as pool members. The bare metal VIP floats between hosts. |
| An IP and MAC pair that follows a VM between hosts | No | Neither the bare metal VIP nor the secondary IP delivers this for in-guest IPs. |
| IP multicast between VMs on different hosts | Not documented as supported | Use unicast clustering. |
| Reach a VM CIDR from a sibling VPC over TGW | Only if the tenant CIDR is in the VPC address prefix, or you NAT | The TGW carries only advertised prefixes. |
| Reuse a VLAN ID across two VPC subnets on one server | No | VPC needs a 1:1 VLAN ID to subnet mapping. |
| Use one Network from any host | Yes | A VME Network is cloud-scoped. Make sure `cmpt` and the VLAN exist on every host. |
| Multi-NIC VM across prod and dmz | Yes, deliberately | Attach two Networks at provisioning. |
| Jumbo frames on tenant VM traffic | Narrowly | Only on flows that stay inside the VPC, never across the PGW or TGW. |
| Per-VM rate limiting | Out of band | OVS QoS or `tc` per host. It is not portable and not in the UI. |
| Per-VM network policy | No native support | Use an in-guest firewall or a router VM per tier. |
| Layer 2 stretch between VPCs | No | TGW is Layer 3 only. |
| Layer 2 stretch between zones of one VPC | Not in this design | The design is single-zone. |
| Your own DHCP server | Yes | Run a DHCP VM on the same VLAN. |
| DHCP from VPC into a VM | No | VPC does not DHCP custom MACs, and VM MACs are always custom. Use cloud-init static. |
| SR-IOV NIC into a VM | No on VPC bare metal | The SmartNIC owns the physical function. There are no GPU bare metal profiles either. |
| Sniff all traffic on a VLAN from a guest | Not without an OVS mirror | OVS forwards only to ports that match the access port's VLAN. |
| Live-migrate a multi-NIC VM | Yes | Both Networks must resolve on the destination host. |
| A second PCI uplink on `cmpt` | No | One uplink per OVS bridge on VPC bare metal, the same as VPC's one uplink per vSwitch. |
| Snapshot a VM's network config | Yes | The VME Network ID, VLAN and IP are stored on the VM record. Export them through the API. |

Table 11. What this design can and cannot do.

## Worked examples

### Add a tenant network `net-stage` on VLAN 400

1. In VPC, append `400` to `allow_vlans` on each host's workload VNI. This loop reads the workload VNI of `vme-bm-01` and updates it. Repeat for every host, then read the field back with `ibmcloud is virtual-network-interface <id> --output json | jq .allow_vlans`.

   ```bash
   for vni in $(ibmcloud is bare-metal-server-network-attachments vme-bm-01 \
       --output json | jq -r '.[] | select(.name | test("workload")) | .virtual_network_interface.id'); do
     ibmcloud is virtual-network-interface-update "$vni" --allow-vlans 100,200,300,400
   done
   ```

2. In VME, open **Infrastructure > Networks > + ADD**. Set the type to `OVS Port Group`, the Host Bridge to `cmpt` (selected through the Group), the VLAN to `400`, the CIDR, gateway and DNS to your IPAM plan and the name to `net-stage`. Save.
3. Provision a test VM on `net-stage`. From another VM on the same VLAN on a different host, ping it. If the ping fails, recheck `allow_vlans` on both hosts. A single missing host is the most common cause.

### Expose a VM as `https://app.vme.lab` to TGW peers

You cannot put a VPC floating IP on the VM. Two paths work:

- **ALB path:** create a private application load balancer in `subnet-workload`, or in a new `subnet-lb` for security group separation. Add the VM's IP on `net-prod` as a pool member through the "Other" tab, with a listener on 443. Point `app.vme.lab` at the load balancer's FQDN. The load balancer is managed and health-checked, and there is no NVA to maintain.
- **DNAT NVA path:** run an HAProxy VM that holds an extra IP on `net-prod`, translates to the app VM and sits behind a security group rule that admits the inbound CIDR.

### Multi-NIC jump host across prod and dmz

A jump host on `net-dmz`, reachable from the operator CIDR through the TGW, can SSH to instances on `net-prod`.

1. Provision the VM with two vNICs: nic0 on `net-dmz` and nic1 on `net-prod`.
2. Cloud-init assigns an IP from each Network's range.
3. In the guest, set the default route through `net-dmz`'s gateway and a route for `net-prod`'s CIDR through `net-prod`'s gateway.
4. Disable IP forwarding, because this is a jump host and not a router. Restrict inbound SSH to the operator CIDR with `sg-workload` rules, and audit the host as a security boundary.

The VM shows two MACs on `cmpt` on whichever host runs it, one in VLAN 300 (the dmz tier in the design) and one in VLAN 100. VPC sees both as VM-sourced traffic on `wkld0` and, because `allow_ip_spoofing = true`, lets them out. Security groups apply at the VNI edge, so per-VLAN filtering is your in-guest configuration.

## Check a network that does not work

Run these in order before you open a vendor case. The first command shows which VLANs the VPC permits on the workload VNI, and whether infrastructure NAT is on. Together with `allow_ip_spoofing`, infrastructure NAT controls floating IP and VM MAC behaviour.

```bash
ibmcloud is virtual-network-interface <wkld-vni-id> --output json \
    | jq '{allow_vlans, allow_ip_spoofing, enable_infrastructure_nat}'
```

On the host, these commands show what OVS has connected, the port counters (rising RX with no application traffic means you are picking up broadcast) and the MTU of each relevant interface:

```bash
ovs-vsctl show
ovs-vsctl list-ports cmpt
ovs-vsctl get port <port-name> tag
ovs-ofctl dump-ports cmpt
ip -br link show
ip link show cmpt
```

The hosts use their `enp*` device names, so read the MTU of the management, migration, workload and storage interfaces from the full listing.

Between hosts, this command tests the jumbo path on the storage and migration planes. Between VMs, `arping` from one VM to the other VM's IP confirms Layer 2 reachability across hosts on a VLAN.

```bash
ping -M do -s 8972 -c 3 <peer-host-ip-on-same-subnet>
arping -c 3 -I eth0 <peer-vm-ip>
```

In the Manager UI, **Infrastructure > Networks > [network] > Hosts** shows where a Network is realised.

## Next steps

- [VM-network capability comparison](platform-network-comparison.md) maps these constructs to vSphere, NSX-T and OpenShift Virtualization.
- [HPE Morpheus VM Essentials architecture on IBM Cloud VPC](architecture.md) holds the per-plane VPC design, IP spoofing scope, TGW prefixes, DNS and the list of what the design does not provide.
- [Build VME on IBM Cloud VPC bare metal](build.md) holds the VLAN, OVS bridge and network creation steps.

## Where these come from

IBM Cloud VPC, networking and bare metal:

- Networking overview for Bare Metal Servers on VPC: [https://cloud.ibm.com/docs/vpc?topic=vpc-bare-metal-servers-network](https://cloud.ibm.com/docs/vpc?topic=vpc-bare-metal-servers-network). PCI and VLAN interface model, MAC learning, custom MAC and DHCP behaviour, one uplink per vSwitch, VLAN ID and subnet uniqueness, 8 PCI, 25 recommended and 128 maximum interfaces, VIP as a floatable VLAN interface, and the cross-host `allow_vlans` requirement.
- Managing network interfaces for bare metal servers on VPC: [https://cloud.ibm.com/docs/vpc?topic=vpc-managing-nic-for-bare-metal-servers](https://cloud.ibm.com/docs/vpc?topic=vpc-managing-nic-for-bare-metal-servers). Interface fields, "Allow interfaces to float" (GARP and RARP re-bind), the VIP creation procedure with `--interface-type vlan --allow-interface-to-float true`, and `enable_infrastructure_nat` and the multiple-floating-IP rule.
- Managing network interfaces (VSI): [https://cloud.ibm.com/docs/vpc?topic=vpc-using-instance-vnics](https://cloud.ibm.com/docs/vpc?topic=vpc-using-instance-vnics). "Each network is assigned a unique and immutable MAC address", the basis of the secondary IP behaviour.
- About IP spoofing checks: [https://cloud.ibm.com/docs/vpc?topic=vpc-ip-spoofing-about](https://cloud.ibm.com/docs/vpc?topic=vpc-ip-spoofing-about). IP and MAC spoofing rules, the IP Spoofing Operator role and the Activity Tracker event.
- Creating network interfaces with floating IP addresses: [https://cloud.ibm.com/docs/vpc?topic=vpc-fip-working](https://cloud.ibm.com/docs/vpc?topic=vpc-fip-working). Floating IP attachment, the multiple-floating-IP rule, and the default gateway needed on a secondary interface.
- FAQ for virtual network interfaces: [https://cloud.ibm.com/docs/vpc?topic=vpc-vni-faq](https://cloud.ibm.com/docs/vpc?topic=vpc-vni-faq). Coexistence of the VNI and older child-NIC models.
- Service limitations: [https://cloud.ibm.com/docs/vpc?topic=vpc-limitations](https://cloud.ibm.com/docs/vpc?topic=vpc-limitations). No native VPC peering, no IPv6, ICMP, TCP and UDP only.

IBM Cloud VPC, design:

- Network design for VPC virtual servers: [https://cloud.ibm.com/docs/virtualization-solutions?topic=virtualization-solutions-virt-sol-network-design](https://cloud.ibm.com/docs/virtualization-solutions?topic=virtualization-solutions-virt-sol-network-design). ALB and NLB selection, NLB single VIP and direct server return, floating IP, PGW and VPN summary.
- Comparing the network load balancer with the application load balancer: [https://cloud.ibm.com/docs/vpc?topic=vpc-nlb-vs-elb](https://cloud.ibm.com/docs/vpc?topic=vpc-nlb-vs-elb). NLB public and private pool members are VSIs only, Private Path NLB accepts subnet reserved IPs, and ALB accepts arbitrary IPs.
- About load balancers: [https://cloud.ibm.com/docs/vpc?topic=vpc-load-balancers-about](https://cloud.ibm.com/docs/vpc?topic=vpc-load-balancers-about). ALB Layer 7 rules, TLS 1.2 and 1.3 termination and re-encryption, HTTP/2 and WebSocket.
- Layer 7 load balancing: [https://cloud.ibm.com/docs/vpc?topic=vpc-layer-7-load-balancing](https://cloud.ibm.com/docs/vpc?topic=vpc-layer-7-load-balancing). Redirect rules (301, 302, 303, 307, 308) and policy actions.
- Working with VPC load balancers: [https://cloud.ibm.com/docs/vpc?topic=vpc-load-balancers](https://cloud.ibm.com/docs/vpc?topic=vpc-load-balancers). The "Other" tab pool member type.

HPE Morpheus VM Essentials and HVM:

- HPE Morpheus VM Essentials documentation: [https://hpevm-docs.morpheusdata.com/](https://hpevm-docs.morpheusdata.com/)
- HVM Cluster Networking, HPE Support: [https://support.hpe.com/hpesc/public/docDisplay?docId=sd00007027en_us](https://support.hpe.com/hpesc/public/docDisplay?docId=sd00007027en_us). The OVS cluster networking model, and compute VLANs that create OVS port groups selectable as VME Networks.
- Network Considerations, HPE Support: [https://support.hpe.com/hpesc/public/docDisplay?docId=sd00006472en_us](https://support.hpe.com/hpesc/public/docDisplay?docId=sd00006472en_us)
- How to configure non-management networks, HPE community: [https://community.hpe.com/t5/hpe-morpheus-vm-essentials/how-to-configure-non-management-networks/td-p/7244455](https://community.hpe.com/t5/hpe-morpheus-vm-essentials/how-to-configure-non-management-networks/td-p/7244455). The OVS Port Group and Host Bridge UI flow, `hpe-vm configure network` for host-side OVS setup, and the GUI-driven VLAN model (do not put VLANs in netplan).
- HPE VM Essentials Software Compatibility Matrix: [https://support.hpe.com/hpesc/public/docDisplay?docId=sd00006560en_us](https://support.hpe.com/hpesc/public/docDisplay?docId=sd00006560en_us)

Third-party:

- FortiGate-VM A-P HA on IBM VPC, Fortinet: [https://docs.fortinet.com/document/fortigate-public-cloud/7.6.0/ibm-cloud-administration-guide/944419/deploying-fortigate-vm-a-p-ha-on-ibm-vpc-cloud-byol](https://docs.fortinet.com/document/fortigate-public-cloud/7.6.0/ibm-cloud-administration-guide/944419/deploying-fortigate-vm-a-p-ha-on-ibm-vpc-cloud-byol). Independent confirmation that VPC HA for VNI-backed instances is API-driven (floating IP reassignment and route table updates), not GARP-driven.
- IBM, New SmartNIC brings exciting changes to IBM Cloud Bare Metal Servers for VPC: [https://www.ibm.com/new/announcements/new-smartnic-brings-exciting-changes-to-ibm-cloud-bare-metal-servers-vpc](https://www.ibm.com/new/announcements/new-smartnic-brings-exciting-changes-to-ibm-cloud-bare-metal-servers-vpc)
- Canonical, cloud isolation with the Pensando Elba DPU: [https://canonical.com/blog/cloud-isolation-ibm-bare-metal-ubuntu-core](https://canonical.com/blog/cloud-isolation-ibm-bare-metal-ubuntu-core)

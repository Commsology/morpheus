# Build the VPC network and DNS for Morpheus VME, part 1

Create the VPC, subnets, security groups, gateways and private DNS that HPE Morpheus VM Essentials (VME) needs, in steps 1 to 8.

![Part 1: the network and DNS the build creates. Flow: 0 and 6  tgw-de (existing) to VPC vme-vpc, zone eu-de-2 (attached); Reserved IPs per host to Five subnets; Five security groups to Five subnets (filters); Public gateway to Five subnets (outbound); Private DNS zone to VPC vme-vpc, zone eu-de-2 (resolves for). Numbered items: 1-3, VPC, subnets, reserved IPs (steps 2 to 4); 0, 4-6  Address check, security groups, gateway, transit gateway attachment (steps 1 and 5 to 7); 7, DNS (step 8).](../images/build-1.drawio.svg)

[Download the diagram](../images/build-1.drawio.svg) to open and edit it in draw.io. Bold labels are the resources this part creates and grey labels are existing context. Layout file: [build-1.json](../diagrams/pages/build-1.json).

- 1-3: VPC, five subnets and reserved IPs (steps 2 to 4)
- 4-6: security groups, public gateway and the tgw-de attachment (steps 5 to 7)
- 7: private DNS zone (step 8)


## Before you begin

This is part 1 of the [build guide](build.md). Read [Getting started](getting-started.md) and [the architecture](architecture.md) first. Set the variables below once in your shell; later parts use them. The build needs what [Getting started](getting-started.md) lists: the `ibmcloud` CLI signed in to the account, an existing transit gateway, and a VPC SSH key.

## Terms used in this page

The terms of the build guide are defined on [the build guide index](build.md#terms-used-in-this-tutorial). Terms specific to this part:

- **CIDR:** the address range of a network, written as an address and a prefix length such as `10.10.0.0/16`.
- **Security group:** a stateful firewall that VPC attaches to a network interface.
- **Private DNS zone:** a DNS zone that only permitted VPCs resolve, held in IBM Cloud DNS Services.

## Set the variables

The commands read their settings from shell variables. Set them once in the shell that runs the build, or in `.env`.

```bash
# Identity / scoping
export VME_PREFIX="vme"                                    # name prefix for all resources
export VME_RG="${VME_RG:-vme-lab-rg}"                      # resource group name
export VME_REGION="${VME_REGION:-eu-de}"                   # IBM Cloud region
export VME_ZONE="${VME_ZONE:-eu-de-2}"                     # zone within region
export VME_SSH_KEY_NAME="${VME_SSH_KEY_NAME:-vme-key}"     # SSH key name in VPC

# Transit gateway (existing)
export VME_TGW_NAME="${VME_TGW_NAME:-tgw-de}"
export VME_TGW_ID="${VME_TGW_ID:-<tgw-id>}"

# Bare metal
export VME_BM_PROFILE="${VME_BM_PROFILE:-mx2-metal-96x768}"
# IBM Cloud rotates public images regularly — the patch-number suffix changes.
# Resolve the newest available 24-04 amd64 image at run time rather than hardcoding.
export VME_BM_IMAGE="${VME_BM_IMAGE:-$(ibmcloud is images --visibility public --status available --output JSON | \
  jq -r '[.[] | select(.name | startswith("ibm-ubuntu-24-04") and (.operating_system.architecture=="amd64"))] | sort_by(.created_at) | last | .name')}"
export VME_BM_COUNT=2

# Networking
export VME_VPC_NAME="${VME_PREFIX}-vpc"
export VME_VPC_CIDR="10.10.0.0/16"
export VME_SUBNET_MGMT_CIDR="10.10.0.0/24"
export VME_SUBNET_MIGRATION_CIDR="10.10.10.0/24"
export VME_SUBNET_WORKLOAD_CIDR="10.10.20.0/24"
export VME_SUBNET_STORAGE_CIDR="10.10.30.0/24"
export VME_SUBNET_OVERLAY_CIDR="10.10.70.0/24"

# Workload VLANs (allowed on pci3)
export VME_VLAN_PROD=100
export VME_VLAN_DEV=200
export VME_VLAN_DMZ=300

# Operator access
export VME_OPERATOR_CIDR="${VME_OPERATOR_CIDR:-0.0.0.0/0}"  # tighten to your IP

# Public gateway — attached to subnet-mgmt and subnet-workload only (step 6)
export VME_PGW_NAME="${VME_PGW_NAME:-${VME_PREFIX}-pgw}"

# Storage
export VME_SHARE_NAME="${VME_PREFIX}-datastore"
export VME_SHARE_SIZE_GB=2000
export VME_SHARE_IOPS_TIER=10  # IOPS per GB

# VME ISO + Manager appliance (step 22 in part 3)
export VME_ISO_PATH="${VME_ISO_PATH:-/path/to/HPE_VM_Essentials_SW_image_v8.1.2_S5Q83-11069.iso}"
export VME_DEB_NAME="${VME_DEB_NAME:-hpe-vm_1.0.14-1_amd64.deb}"
export VME_QCOW2_GZ_NAME="${VME_QCOW2_GZ_NAME:-hpe-vm-essentials-8.1.2-1.qcow2.gz}"

# VME Manager appliance config (consumed by hpe-vm --install)
export VME_MGR_HOSTNAME="${VME_MGR_HOSTNAME:-vme-mgr-01}"
export VME_MGR_IP="${VME_MGR_IP:-10.10.0.20}"
export VME_MGR_NETMASK="${VME_MGR_NETMASK:-255.255.255.0}"
export VME_MGR_GATEWAY="${VME_MGR_GATEWAY:-10.10.0.1}"
export VME_MGR_DNS="${VME_MGR_DNS:-161.26.0.10}"     # IBM Cloud private DNS
# Admin password: NEVER inline. Set in the shell at run-time:
#   read -s -p "VME admin password: " VME_MGR_ADMIN_PASS; export VME_MGR_ADMIN_PASS

# Observability — IBM Cloud Logs (step 9 in part 2)
export VME_LOGS_NAME="${VME_LOGS_NAME:-${VME_PREFIX}-logs}"
export VME_LOGS_PLAN="${VME_LOGS_PLAN:-standard}"
export VME_LOGS_RETENTION_DAYS=30

# Observability — IBM Cloud Monitoring / Sysdig (step 10 in part 2)
export VME_MONITORING_NAME="${VME_MONITORING_NAME:-${VME_PREFIX}-monitoring}"
export VME_MONITORING_PLAN="${VME_MONITORING_PLAN:-graduated-tier}"

# Compliance — Security and Compliance Center (step 32 in part 4)
export VME_SCC_NAME="${VME_SCC_NAME:-${VME_PREFIX}-scc}"
export VME_SCC_PLAN="${VME_SCC_PLAN:-security-compliance-center-standard}"
# Profile is referenced by name from the SCC catalog. Verify the current
# version string with: ibmcloud scc profile list
export VME_SCC_PROFILE_NAME="${VME_SCC_PROFILE_NAME:-CIS IBM Cloud Foundations Benchmark v1.1.0}"
```


The variables fall into these groups. Each default is the value this build was tested with.

| Group | Variables | Meaning |
|---|---|---|
| Scope | `VME_PREFIX`, `VME_RG`, `VME_REGION`, `VME_ZONE`, `VME_SSH_KEY_NAME` | Name prefix for every resource, resource group, region, zone and the VPC SSH key name. |
| Transit gateway | `VME_TGW_NAME`, `VME_TGW_ID` | Name and ID of the existing transit gateway. Replace the ID with your own. |
| Hosts | `VME_BM_PROFILE`, `VME_BM_IMAGE`, `VME_BM_COUNT` | Bare metal profile `mx2-metal-96x768`, the newest public Ubuntu 24.04 amd64 image (resolved at run time, because IBM Cloud changes the patch suffix), and the host count. |
| Networks | `VME_VPC_CIDR`, `VME_SUBNET_*_CIDR` | VPC range `10.10.0.0/16` and the five subnets: management `10.10.0.0/24`, migration `10.10.10.0/24`, workload `10.10.20.0/24`, storage `10.10.30.0/24`, overlay `10.10.70.0/24`. |
| Workload VLANs | `VME_VLAN_PROD`, `VME_VLAN_DEV`, `VME_VLAN_DMZ` | VLAN IDs 100, 200 and 300, allowed on the workload attachment. |
| Operator access | `VME_OPERATOR_CIDR` | Source range allowed to reach SSH and HTTPS. The default `0.0.0.0/0` is open; set it to your own address range. |
| Storage | `VME_SHARE_NAME`, `VME_SHARE_SIZE_GB`, `VME_SHARE_IOPS_TIER` | Share name, 2000 GB and 10 IOPS per GB. |
| Manager | `VME_ISO_PATH`, `VME_DEB_NAME`, `VME_QCOW2_GZ_NAME`, `VME_MGR_*` | ISO path, package names, and the Manager hostname `vme-mgr-01`, address `10.10.0.20`, netmask, gateway `10.10.0.1` and DNS. |
| Services | `VME_LOGS_*`, `VME_MONITORING_*`, `VME_SCC_*` | Names and plans of the Logs, Monitoring and SCC instances, Logs retention (30 days) and the SCC profile name. |

`VME_MGR_ADMIN_PASS` is the Manager's admin password. Keep it out of `.env` and set it in the shell when you need it. The optional step 30 in part 4 also puts it in `scripts/nsx.env` and `scripts/vcenter.env`; delete those two files when that step is done.

```bash
read -s -p "VME admin password: " VME_MGR_ADMIN_PASS; export VME_MGR_ADMIN_PASS
```

Check that the CLI points at the right account, resource group and region before you start.

```bash
ibmcloud target -g "${VME_RG}" -r "${VME_REGION}"
ibmcloud is target --gen 2
ibmcloud is regions       # sanity check
ibmcloud is zones "${VME_REGION}"
```


The commands print the targeted region and its zones. Check that `eu-de-2` is in the list.

## Step 1: Check that the VPC range does not overlap the transit gateway

The transit gateway advertises every attached network. If `10.10.0.0/16` overlaps a range it already carries, routing breaks after the attachment in step 7. Pull the latest route report and search it for `10.10.` prefixes.

```bash
REPORT_ID=$(ibmcloud tg route-reports "${VME_TGW_ID}" --output json | jq -r '.[0].id')

# All prefixes advertised across tgw-de today
ibmcloud tg route-report "${VME_TGW_ID}" "${REPORT_ID}" --output json \
  | jq -r '.connections[] | .name as $n | (.routes[]?.prefix // empty) | "\($n)\t\(.)"' \
  | sort -u | grep -E '^\S+\s+10\.10\.' && echo "OVERLAP — pick a different CIDR" \
                                          || echo "10.10.0.0/16 is clear"
```


The command prints `10.10.0.0/16 is clear`. If it prints `OVERLAP`, change `VME_VPC_CIDR` and the five `VME_SUBNET_*_CIDR` values before you continue. The catch-all prefixes `0.0.0.0/0` and `10.0.0.0/8` from the NSX-T edges are expected and do not count as overlap.

## Step 2: Create the VPC and rename its default resources

Create the VPC with manual address prefix management. With automatic management, VPC allocates a prefix of `10.243.64.0/18` in `eu-de-2`, which collides with VPCs already attached to the transit gateway. The `ibmcloud is` plugin (up to version 2.43) does not accept name flags for the default network ACL, routing table and security group on `vpc-create`, so the commands rename those three defaults afterwards. This keeps auto-generated names out of the account.

```bash
ibmcloud is vpc-create "${VME_VPC_NAME}" \
  --resource-group-name "${VME_RG}" \
  --address-prefix-management manual

export VME_VPC_ID=$(ibmcloud is vpcs --output JSON | \
  jq -r ".[] | select(.name==\"${VME_VPC_NAME}\") | .id")

# Look up the auto-created default IDs
export VME_DEF_ACL_ID=$(ibmcloud is vpc "${VME_VPC_ID}" --output JSON | jq -r '.default_network_acl.id')
export VME_DEF_RT_ID=$(ibmcloud is vpc "${VME_VPC_ID}" --output JSON | jq -r '.default_routing_table.id')
export VME_DEF_SG_ID=$(ibmcloud is vpc "${VME_VPC_ID}" --output JSON | jq -r '.default_security_group.id')

# Rename so the account never shows auto-generated default names
ibmcloud is network-acl-update          "${VME_DEF_ACL_ID}" --name "${VME_PREFIX}-acl-main"
ibmcloud is vpc-routing-table-update    "${VME_VPC_ID}" "${VME_DEF_RT_ID}" --name "${VME_PREFIX}-rt-main"
ibmcloud is security-group-update       "${VME_DEF_SG_ID}" --name "${VME_PREFIX}-sg-vpc-baseline"

# Add the single address prefix for this VPC in the build zone
ibmcloud is vpc-address-prefix-create \
  "${VME_PREFIX}-prefix-${VME_ZONE}" \
  "${VME_VPC_ID}" \
  "${VME_ZONE}" \
  "${VME_VPC_CIDR}"

echo "VPC ID: ${VME_VPC_ID}"
```


The VPC `vme-vpc` exists with the prefix `vme-prefix-eu-de-2` (`10.10.0.0/16`). Its default ACL, routing table and security group are named `vme-acl-main`, `vme-rt-main` and `vme-sg-vpc-baseline`.

## Step 3: Create the five subnets

Each subnet is one network plane and attaches to its own PCI port on every host: management, migration (live migration between hosts), workload (VM traffic), storage (NFS) and overlay (VXLAN between hosts). All five are in the same zone.

```bash
# Management subnet
ibmcloud is subnet-create "${VME_PREFIX}-subnet-mgmt" "${VME_VPC_ID}" \
  --zone "${VME_ZONE}" \
  --ipv4-cidr-block "${VME_SUBNET_MGMT_CIDR}" \
  --resource-group-name "${VME_RG}"

# Migration subnet
ibmcloud is subnet-create "${VME_PREFIX}-subnet-migration" "${VME_VPC_ID}" \
  --zone "${VME_ZONE}" \
  --ipv4-cidr-block "${VME_SUBNET_MIGRATION_CIDR}" \
  --resource-group-name "${VME_RG}"

# Workload subnet
ibmcloud is subnet-create "${VME_PREFIX}-subnet-workload" "${VME_VPC_ID}" \
  --zone "${VME_ZONE}" \
  --ipv4-cidr-block "${VME_SUBNET_WORKLOAD_CIDR}" \
  --resource-group-name "${VME_RG}"

# Storage subnet
ibmcloud is subnet-create "${VME_PREFIX}-subnet-storage" "${VME_VPC_ID}" \
  --zone "${VME_ZONE}" \
  --ipv4-cidr-block "${VME_SUBNET_STORAGE_CIDR}" \
  --resource-group-name "${VME_RG}"

# Overlay underlay subnet (VXLAN VTEP underlay; carries OVS VXLAN frames between hosts)
ibmcloud is subnet-create "${VME_PREFIX}-subnet-overlay" "${VME_VPC_ID}" \
  --zone "${VME_ZONE}" \
  --ipv4-cidr-block "${VME_SUBNET_OVERLAY_CIDR}" \
  --resource-group-name "${VME_RG}"

# Capture IDs
export VME_SUBNET_MGMT_ID=$(ibmcloud is subnets --output json | jq -r ".[] | select(.name==\"${VME_PREFIX}-subnet-mgmt\") | .id")
export VME_SUBNET_MIGRATION_ID=$(ibmcloud is subnets --output json | jq -r ".[] | select(.name==\"${VME_PREFIX}-subnet-migration\") | .id")
export VME_SUBNET_WORKLOAD_ID=$(ibmcloud is subnets --output json | jq -r ".[] | select(.name==\"${VME_PREFIX}-subnet-workload\") | .id")
export VME_SUBNET_STORAGE_ID=$(ibmcloud is subnets --output json | jq -r ".[] | select(.name==\"${VME_PREFIX}-subnet-storage\") | .id")
export VME_SUBNET_OVERLAY_ID=$(ibmcloud is subnets --output json | jq -r ".[] | select(.name==\"${VME_PREFIX}-subnet-overlay\") | .id")
```


The five subnets `vme-subnet-mgmt`, `-migration`, `-workload`, `-storage` and `-overlay` exist.

## Step 4: Reserve the host and Manager addresses

DHCP in a VPC subnet hands out addresses from `.4`. To get predictable addresses, reserve them first and bind each network interface to its reserved IP when the host is created. Host *i* gets the last octet `10 + i` on every plane, so `vme-bm-01` is `.11` and `vme-bm-02` is `.12`. The management subnet also holds `10.10.0.20` for the Manager VM. The management attachments of the hosts did not take their reserved `.11` and `.12`: they received `10.10.0.4` and `10.10.0.5` from DHCP. Step 14 in part 2b lists the addresses your hosts received. The workload plane has no host address, because its port is an OVS uplink.

```bash
# Manager VM IP — single reservation in the mgmt subnet
ibmcloud is subnet-reserved-ip-create "${VME_SUBNET_MGMT_ID}" \
  --name "${VME_PREFIX}-mgr-mgmt-rip" \
  --address "${VME_MGR_IP}"

# Per-host reservations on mgmt, migration, storage, and overlay subnets
# (no workload-plane reservation — pci3 is an OVS uplink with no host IP)
for i in $(seq 1 ${VME_BM_COUNT:-2}); do
  HOST_NAME=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$i")
  HOST_OCTET=$((10 + i))

  ibmcloud is subnet-reserved-ip-create "${VME_SUBNET_MGMT_ID}" \
    --name "${HOST_NAME}-mgmt-rip" \
    --address "10.10.0.${HOST_OCTET}"

  ibmcloud is subnet-reserved-ip-create "${VME_SUBNET_MIGRATION_ID}" \
    --name "${HOST_NAME}-mig-rip" \
    --address "10.10.10.${HOST_OCTET}"

  ibmcloud is subnet-reserved-ip-create "${VME_SUBNET_STORAGE_ID}" \
    --name "${HOST_NAME}-stor-rip" \
    --address "10.10.30.${HOST_OCTET}"

  ibmcloud is subnet-reserved-ip-create "${VME_SUBNET_OVERLAY_ID}" \
    --name "${HOST_NAME}-overlay-rip" \
    --address "10.10.70.${HOST_OCTET}"
done

# Verify
ibmcloud is subnet-reserved-ips "${VME_SUBNET_MGMT_ID}"      --output JSON | jq -r '.[] | "\(.name)\t\(.address)"'
ibmcloud is subnet-reserved-ips "${VME_SUBNET_MIGRATION_ID}" --output JSON | jq -r '.[] | "\(.name)\t\(.address)"'
ibmcloud is subnet-reserved-ips "${VME_SUBNET_STORAGE_ID}"   --output JSON | jq -r '.[] | "\(.name)\t\(.address)"'
ibmcloud is subnet-reserved-ips "${VME_SUBNET_OVERLAY_ID}"   --output JSON | jq -r '.[] | "\(.name)\t\(.address)"'
```


The four listings show the reserved IPs by name and address.

Pass reserved IPs to later commands by ID, not by name. The plugin (version 2.43) resolves names unreliably in `network-attachment-create` and prints its help text instead of an error. Resolve the IDs now:

```bash
export VME_MGR_MGMT_RIP_ID=$(ibmcloud is subnet-reserved-ips "${VME_SUBNET_MGMT_ID}" --output JSON | \
  jq -r '.[] | select(.name=="vme-mgr-mgmt-rip") | .id')
for i in $(seq 1 ${VME_BM_COUNT:-2}); do
  HOST_NAME=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$i")
  eval "export VME_${i}_MGMT_RIP_ID=$(ibmcloud is subnet-reserved-ips "${VME_SUBNET_MGMT_ID}" --output JSON | jq -r ".[] | select(.name==\"${HOST_NAME}-mgmt-rip\") | .id")"
  eval "export VME_${i}_MIG_RIP_ID=$(ibmcloud is subnet-reserved-ips  "${VME_SUBNET_MIGRATION_ID}" --output JSON | jq -r ".[] | select(.name==\"${HOST_NAME}-mig-rip\") | .id")"
  eval "export VME_${i}_STOR_RIP_ID=$(ibmcloud is subnet-reserved-ips "${VME_SUBNET_STORAGE_ID}" --output JSON | jq -r ".[] | select(.name==\"${HOST_NAME}-stor-rip\") | .id")"
done
```

## Step 5: Create the security groups

Create one security group per plane. Each admits only the traffic that plane needs. The management group admits SSH and HTTPS from `VME_OPERATOR_CIDR` and all traffic inside the management subnet. The migration group admits libvirt ports 49152 to 49215 and SSH inside the migration subnet. The storage group admits NFS (port 2049) and rpcbind (port 111) inside the storage subnet. The overlay group admits VXLAN (UDP 4789) and ICMP from members of itself. The workload group admits the whole workload subnet, SSH and ICMP from the operator range, and all protocols from the management subnet so the in-guest agent can call the Manager.

```bash
# Management SG
ibmcloud is security-group-create "${VME_PREFIX}-sg-mgmt" "${VME_VPC_ID}" \
  --resource-group-name "${VME_RG}"
export VME_SG_MGMT_ID=$(ibmcloud is security-groups --output json | jq -r ".[] | select(.name==\"${VME_PREFIX}-sg-mgmt\") | .id")

# Allow SSH from operator
ibmcloud is security-group-rule-add "${VME_SG_MGMT_ID}" inbound tcp \
  --port-min 22 --port-max 22 --remote "${VME_OPERATOR_CIDR}"
# Allow VME Manager HTTPS from operator
ibmcloud is security-group-rule-add "${VME_SG_MGMT_ID}" inbound tcp \
  --port-min 443 --port-max 443 --remote "${VME_OPERATOR_CIDR}"
# Intra-subnet ICMP and TCP for cluster mgmt comms
ibmcloud is security-group-rule-add "${VME_SG_MGMT_ID}" inbound all \
  --remote "${VME_SUBNET_MGMT_CIDR}"
# Outbound: allow all (default deny outbound is uncommon; verify per policy)
ibmcloud is security-group-rule-add "${VME_SG_MGMT_ID}" outbound all --remote 0.0.0.0/0

# Migration SG
ibmcloud is security-group-create "${VME_PREFIX}-sg-migration" "${VME_VPC_ID}" \
  --resource-group-name "${VME_RG}"
export VME_SG_MIGRATION_ID=$(ibmcloud is security-groups --output json | jq -r ".[] | select(.name==\"${VME_PREFIX}-sg-migration\") | .id")

# Libvirt migration ports between hosts
ibmcloud is security-group-rule-add "${VME_SG_MIGRATION_ID}" inbound tcp \
  --port-min 49152 --port-max 49215 --remote "${VME_SUBNET_MIGRATION_CIDR}"
# SSH for migration tunnel (used by libvirt qemu+ssh transport)
ibmcloud is security-group-rule-add "${VME_SG_MIGRATION_ID}" inbound tcp \
  --port-min 22 --port-max 22 --remote "${VME_SUBNET_MIGRATION_CIDR}"
ibmcloud is security-group-rule-add "${VME_SG_MIGRATION_ID}" outbound all --remote 0.0.0.0/0

# Workload SG (permissive within tenant subnets for lab; tighten per VM in production).
#
# This SG ends up on tenant VMs' VLAN child VNIs (via scripts/provision-vm.sh
# passing --vni-sgs at attachment-create). It needs to admit:
#   - operator SSH (port 22 from ${VME_OPERATOR_CIDR})
#   - operator ICMP for diagnostics
#   - intra-tenant traffic on the parent workload subnet
#   - Morpheus Manager callback (subnet-mgmt) so the in-guest agent can register
ibmcloud is security-group-create "${VME_PREFIX}-sg-workload" "${VME_VPC_ID}" \
  --resource-group-name "${VME_RG}"
export VME_SG_WORKLOAD_ID=$(ibmcloud is security-groups --output json | jq -r ".[] | select(.name==\"${VME_PREFIX}-sg-workload\") | .id")

ibmcloud is security-group-rule-add "${VME_SG_WORKLOAD_ID}" inbound all \
  --remote "${VME_SUBNET_WORKLOAD_CIDR}"
ibmcloud is security-group-rule-add "${VME_SG_WORKLOAD_ID}" inbound tcp \
  --port-min 22 --port-max 22 --remote "${VME_OPERATOR_CIDR}"
ibmcloud is security-group-rule-add "${VME_SG_WORKLOAD_ID}" inbound icmp \
  --remote "${VME_OPERATOR_CIDR}"
ibmcloud is security-group-rule-add "${VME_SG_WORKLOAD_ID}" inbound icmp_tcp_udp \
  --remote "${VME_SUBNET_MGMT_CIDR}"
ibmcloud is security-group-rule-add "${VME_SG_WORKLOAD_ID}" outbound all --remote 0.0.0.0/0

# Storage SG
ibmcloud is security-group-create "${VME_PREFIX}-sg-storage" "${VME_VPC_ID}" \
  --resource-group-name "${VME_RG}"
export VME_SG_STORAGE_ID=$(ibmcloud is security-groups --output json | jq -r ".[] | select(.name==\"${VME_PREFIX}-sg-storage\") | .id")

# NFS
ibmcloud is security-group-rule-add "${VME_SG_STORAGE_ID}" inbound tcp \
  --port-min 2049 --port-max 2049 --remote "${VME_SUBNET_STORAGE_CIDR}"
ibmcloud is security-group-rule-add "${VME_SG_STORAGE_ID}" inbound udp \
  --port-min 2049 --port-max 2049 --remote "${VME_SUBNET_STORAGE_CIDR}"
# rpcbind / portmapper
ibmcloud is security-group-rule-add "${VME_SG_STORAGE_ID}" inbound tcp \
  --port-min 111 --port-max 111 --remote "${VME_SUBNET_STORAGE_CIDR}"
ibmcloud is security-group-rule-add "${VME_SG_STORAGE_ID}" outbound all --remote 0.0.0.0/0

# Overlay SG — VXLAN underlay between hosts (host-to-host UDP 4789 + ICMP for diag)
ibmcloud is security-group-create "${VME_PREFIX}-sg-overlay" "${VME_VPC_ID}" \
  --resource-group-name "${VME_RG}"
export VME_SG_OVERLAY_ID=$(ibmcloud is security-groups --output json | jq -r ".[] | select(.name==\"${VME_PREFIX}-sg-overlay\") | .id")

# VXLAN port between hosts in the overlay subnet (self-referencing SG)
ibmcloud is security-group-rule-add "${VME_SG_OVERLAY_ID}" inbound udp \
  --port-min 4789 --port-max 4789 --remote "${VME_SG_OVERLAY_ID}"
# ICMP for diagnostics
ibmcloud is security-group-rule-add "${VME_SG_OVERLAY_ID}" inbound icmp \
  --remote "${VME_SG_OVERLAY_ID}"
ibmcloud is security-group-rule-add "${VME_SG_OVERLAY_ID}" outbound all --remote 0.0.0.0/0
```

The rules in this step name the protocol `all`. Run `ibmcloud is security-group-rule-add --help` to see the protocol names of your plugin. Plugin version 17.4.0 lists `any` and not `all`. Use the name that your plugin lists for "all protocols"; the rule it creates admits every protocol from the given source.


The five groups `vme-sg-mgmt`, `-migration`, `-workload`, `-storage` and `-overlay` exist. The workload group is attached to each tenant VM's VLAN child interface when the VM is provisioned. VPC puts the default baseline group on a VLAN child interface unless the creation command passes `--vni-sgs`, and the baseline group blocks the operator and the Manager callback. Always pass `--vni-sgs` when you create a VLAN child interface by hand.

## Step 6: Create the public gateway

A public gateway gives outbound NAT. Attach it to the management and workload subnets only. The migration and storage subnets stay east-west only (see [Architecture](architecture.md)). Inbound public traffic is still controlled by the security groups. Create the gateway before the hosts so that an `apt install` of a package that is not on the IBM mirror works on first boot.

```bash
ibmcloud is public-gateway-create "${VME_PGW_NAME}" "${VME_VPC_ID}" "${VME_ZONE}" \
  --resource-group-name "${VME_RG}"

export VME_PGW_ID=$(ibmcloud is public-gateways --output JSON | \
  jq -r ".[] | select(.name==\"${VME_PGW_NAME}\") | .id")
echo "PGW ID: ${VME_PGW_ID}"

# Attach to mgmt + workload subnets only
ibmcloud is subnet-update "${VME_SUBNET_MGMT_ID}"     --pgw "${VME_PGW_ID}"
ibmcloud is subnet-update "${VME_SUBNET_WORKLOAD_ID}" --pgw "${VME_PGW_ID}"

# Verify attachments — expect mgmt + workload to show the PGW; migration + storage to show none
for SUBNET_ID in "${VME_SUBNET_MGMT_ID}" "${VME_SUBNET_MIGRATION_ID}" "${VME_SUBNET_WORKLOAD_ID}" "${VME_SUBNET_STORAGE_ID}"; do
  ibmcloud is subnet "${SUBNET_ID}" --output JSON | \
    jq -r '"\(.name)\tpgw=\(.public_gateway.name // "none")"'
done | column -t -s $'\t'
```


The verification loop shows `pgw=vme-pgw` for the management and workload subnets and `pgw=none` for the migration and storage subnets.

The Logs and Monitoring agents in steps 19 and 20 use the private endpoints, so their traffic uses the IBM Cloud private network and not the public gateway.

## Step 7: Attach the VPC to the transit gateway

Add a VPC connection to the existing Frankfurt transit gateway `tgw-de`. This joins the VPC to the Classic, NSX-T edge and sibling-VPC network and makes the hosts reachable from the VPN as soon as they start.

```bash
export VME_VPC_CRN=$(ibmcloud is vpc "${VME_VPC_ID}" --output json | jq -r .crn)

ibmcloud tg connection-create "${VME_TGW_ID}" \
  --name "${VME_PREFIX}-vpc-conn" \
  --network-type vpc \
  --network-id "${VME_VPC_CRN}"

# Wait for the connection to become attached
while true; do
  STATUS=$(ibmcloud tg connections "${VME_TGW_ID}" --output json | \
    jq -r ".[] | select(.name==\"${VME_PREFIX}-vpc-conn\") | .status")
  echo "TGW connection status: ${STATUS}"
  [[ "${STATUS}" == "attached" ]] && break
  sleep 15
done
```


The loop prints `attached` when the connection is ready. Then create a fresh route report, because old reports are read-only snapshots, and list the prefixes that the new connection advertises.

```bash
# Force a fresh report (older reports are read-only snapshots)
ibmcloud tg route-report-create "${VME_TGW_ID}"
REPORT_ID=$(ibmcloud tg route-reports "${VME_TGW_ID}" --output json | jq -r '.[0].id')
ibmcloud tg route-report "${VME_TGW_ID}" "${REPORT_ID}" --output json \
  | jq -r '.connections[] | select(.name=="'"${VME_PREFIX}"'-vpc-conn") | .routes[]?.prefix'
# Expect: 10.10.0.0/16 (or the four /24 specifics once subnets are created)
```


The report lists `10.10.0.0/16`, or the five `/24` prefixes once the subnets exist. No prefix filters are added: the transit gateway's default `permit` matches the rest of the account. To hide the migration or storage subnets from the fabric later, add `deny` filters for those two `/24` ranges on the `vme-vpc-conn` ingress.

## Step 8: Create the private DNS zone and resolver

Create a DNS Services instance and the private zone `vme.lab`, add the VPC as a permitted network, and add A records from the reserved IPs. The VPC's built-in private resolver (`161.26.0.7` and `.8`) then serves `vme.lab` with no custom resolver in the VPC.

```bash
# Provision the DNS Services instance (Standard plan, global)
ibmcloud resource service-instance-create vme-dns dns-svcs standard-dns global \
  -g "${VME_RG}"

export VME_DNS_GUID=$(ibmcloud resource service-instance vme-dns --output JSON | \
  jq -r '.[0].guid')

# Create the private zone
ibmcloud dns zone-create vme.lab --instance "${VME_DNS_GUID}" \
  --description "VME lab cluster on IBM Cloud VPC"

export VME_DNS_ZONE_ID=$(ibmcloud dns zones --instance "${VME_DNS_GUID}" --output JSON | \
  jq -r '.[] | select(.name=="vme.lab") | .id')

# Add the VPC as a permitted network — this is what makes the VPC's
# system resolver start serving vme.lab. No custom resolver needed.
VPC_CRN=$(ibmcloud is vpc "${VME_VPC_ID}" --output JSON | jq -r '.crn')
ibmcloud dns permitted-network-add "${VME_DNS_ZONE_ID}" \
  --type vpc --vpc-crn "${VPC_CRN}" --instance "${VME_DNS_GUID}"

# Manager A record (Manager VM is deployed in step 23 in part 3 at this IP)
ibmcloud dns resource-record-create "${VME_DNS_ZONE_ID}" \
  --type A --name "${VME_MGR_HOSTNAME}" --ipv4 "${VME_MGR_IP}" --ttl 300 \
  --instance "${VME_DNS_GUID}"

# Per-host A records — IPs come from the step 4 reservations. The hosts do not exist yet.
# Step 14 in part 2b tells you to update these two records if the hosts receive other
# management addresses.
for i in $(seq 1 ${VME_BM_COUNT:-2}); do
  HOST_NAME=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$i")
  HOST_OCTET=$((10 + i))
  ibmcloud dns resource-record-create "${VME_DNS_ZONE_ID}" \
    --type A --name "${HOST_NAME}" --ipv4 "10.10.0.${HOST_OCTET}" --ttl 300 \
    --instance "${VME_DNS_GUID}"
done

# Verify from outside (records exist) and inside (resolver works)
ibmcloud dns resource-records "${VME_DNS_ZONE_ID}" --instance "${VME_DNS_GUID}"
# After the hosts are up, from any host: dig @161.26.0.7 +short vme-bm-01.vme.lab
```


The listing shows the records `vme-mgr-01` and `vme-bm-01`, `vme-bm-02`. After the hosts are up, `dig @161.26.0.7 +short vme-bm-01.vme.lab` from any host returns the address. The VPC's public resolver is `161.26.0.10` and `.11`; only `161.26.0.7` and `.8` serve DNS Services zones. Read the resolver addresses with `ibmcloud is vpc <name> --output JSON | jq .dns.resolver`.

### Let VPN clients resolve vme.lab

`161.26.0.7` and `.8` are VPC-internal addresses and are not reachable from outside `vme-vpc`. Operators on the IBM Cloud client-to-site VPN therefore need a custom resolver in `vme-vpc` and a forwarding rule on the resolver of the VPN's own VPC. This assumes that the VPN's VPC already has a DNS Services custom resolver and that the VPN server hands its address to clients through `client_dns_server_ips`. Check with `ibmcloud is vpn-servers --all-resource-groups --output JSON | jq '.[] | {name, client_dns_server_ips}'`. The flag `--all-resource-groups` is needed, because servers in other resource groups are otherwise not listed. `<vpn-dns-instance>` stands for the name of the DNS Services instance that holds the custom resolver of the VPN's VPC, and `<vpn-resolver-name>` for the name of that resolver. The two addresses of that resolver are the `<resolver-ip-1>` and `<resolver-ip-2>` values in the Classic-zone rule in the next section.

The custom resolver in `vme-vpc` gets one address in each of two subnets. Its locations take 60 to 90 seconds to provision. The resolver starts disabled with health `CRITICAL`, and enabling it while it is `CRITICAL` fails with "Cannot enable a custom resolver that is CRITICAL", so the loop waits for `HEALTHY`. A transit gateway connection, open network ACLs and non-overlapping ranges are enough for cross-VPC queries. No `enable_hub` or resolution binding is needed. Replace `VPN_DNS_GUID` and `VPN_RESOLVER_ID` with the values of your VPN-side resolver.

```bash
# 1. Create the resolver in vme-vpc with HA across two subnets
MGMT_SUBNET_CRN=$(ibmcloud is subnets --vpc "${VME_VPC_ID}" --output JSON \
  | jq -r '.[] | select(.name=="'"${VME_PREFIX}"'-subnet-mgmt") | .crn')
WORK_SUBNET_CRN=$(ibmcloud is subnets --vpc "${VME_VPC_ID}" --output JSON \
  | jq -r '.[] | select(.name=="'"${VME_PREFIX}"'-subnet-workload") | .crn')

ibmcloud dns custom-resolver-create -i "${VME_DNS_GUID}" \
  --name "${VME_PREFIX}-vpc-resolver" \
  --description "Answers vme.lab for VPN-client queries forwarded from VPNaaS-VPC" \
  --location "${MGMT_SUBNET_CRN}" \
  --location "${WORK_SUBNET_CRN}"

export VME_VPC_RESOLVER_ID=$(ibmcloud dns custom-resolvers -i "${VME_DNS_GUID}" --output JSON \
  | jq -r '.[] | select(.name=="'"${VME_PREFIX}"'-vpc-resolver") | .id')

# 2. Locations take ~60-90s to provision. Resolver is created enabled=false / health=CRITICAL;
#    enable only once both locations are HEALTHY (custom-resolver-update otherwise fails with
#    "Cannot enable a custom resolver that is CRITICAL").
while true; do
  H=$(ibmcloud dns custom-resolver "${VME_VPC_RESOLVER_ID}" -i "${VME_DNS_GUID}" --output JSON | jq -r '.health')
  echo "resolver health: ${H}"
  [[ "${H}" == "HEALTHY" ]] && break
  sleep 15
done
ibmcloud dns custom-resolver-update "${VME_VPC_RESOLVER_ID}" -i "${VME_DNS_GUID}" --enabled true

# Grab the allocated IPs (one per subnet location, e.g. 10.10.0.6 and 10.10.20.7)
export VME_VPC_RESOLVER_IPS=$(ibmcloud dns custom-resolver "${VME_VPC_RESOLVER_ID}" \
  -i "${VME_DNS_GUID}" --output JSON | jq -r '[.locations[].dns_server_ip] | join(",")')
echo "vme-vpc-resolver IPs: ${VME_VPC_RESOLVER_IPS}"

# 3. Add the forwarding rule on the VPNaaS-VPC's resolver.
#    Replace VPN_DNS_GUID / VPN_RESOLVER_ID with the values from your VPN-side custom resolver.
#    VPN_DNS_GUID=$(ibmcloud resource service-instance <vpn-dns-instance> --output JSON | jq -r '.[0].guid')
#    VPN_RESOLVER_ID=$(ibmcloud dns custom-resolvers -i "${VPN_DNS_GUID}" --output JSON | jq -r '.[] | select(.name=="<vpn-resolver-name>") | .id')
ibmcloud dns custom-resolver-forwarding-rule-create "${VPN_RESOLVER_ID}" \
  -i "${VPN_DNS_GUID}" \
  --type zone --match vme.lab \
  --description "Forward vme.lab to ${VME_PREFIX}-vpc-resolver" \
  --dns-svcs "${VME_VPC_RESOLVER_IPS}"
```


The resolver shows `HEALTHY`, then prints one address per subnet, for example `10.10.0.6` and `10.10.20.7`.

### Resolve Classic zones from inside the VPC

The Manager and the hosts must resolve names in IBM Cloud Classic and VMware on IBM Cloud private zones (for example `*.<classic-zone>`, used in step 30 in part 4). The default private resolver does not follow custom-resolver forwarding rules. The hosts use `vme-vpc-resolver` automatically from DHCP, because the management subnet is one of its locations. The Manager gets the same addresses through the `-D` flag of the install in step 23. A forwarding rule on `vme-vpc-resolver` sends the Classic zone to the VPN-side resolver, which crosses the transit gateway like any UDP port 53 packet. Replace the zone name with the zone of your VMware environment. Without this rule the vCenter and NSX-T integration probes in step 30 in part 4 fail with "Nsx-t not reachable" or "Unable to connect to vCenter", because the route over the transit gateway works and only the name lookup is missing.

```bash
# <classic-zone> is the private DNS zone of your VMware-on-IBM-Cloud environment. It holds
# the host names of vCenter (<vcenter-host>) and NSX-T (<nsx-host>).
# <resolver-ip-1>,<resolver-ip-2> are the addresses of the VPN-side resolver.
# Find them in the locations of that custom resolver.
CLASSIC_ZONE="<classic-zone>"

ibmcloud dns custom-resolver-forwarding-rule-create "${VME_VPC_RESOLVER_ID}" \
  -i "${VME_DNS_GUID}" \
  --type zone --match "${CLASSIC_ZONE}" \
  --description "Forward the Classic VMware-on-IBM-Cloud zone to the VPN-side resolver via TGW" \
  --dns-svcs "<resolver-ip-1>,<resolver-ip-2>"

# Verify from any HVM host (DHCP-assigned resolver inside vme-vpc):
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} \
  "getent hosts <nsx-host>.${CLASSIC_ZONE} && getent hosts <vcenter-host>.${CLASSIC_ZONE}"
```


The `getent` check, run once the hosts are up and `VME_BM01_MGMT_IP` is set in step 16 of part 2b, prints the vCenter and NSX hostnames with their addresses.

To make `ping vme-bm-0N.vme.lab` work over the VPN, the management security group needs an inbound ICMP rule. By default it admits ICMP only from `10.10.0.0/24`, which excludes the VPN client pool.

```bash
ibmcloud is security-group-rule-add "${VME_SG_MGMT_ID}" inbound icmp \
  --icmp-type 8 --remote 0.0.0.0/0
```

Limit `--remote` to the VPN's `client_ip_pool` or `10.0.0.0/8` outside a lab. The Manager appliance ignores ICMP at the operating-system level, so test it with `https://vme-mgr-01.vme.lab/` or SSH.

Test name resolution with `dig`, not `ping`. On macOS, `ping`, `curl` and `ssh` use `mDNSResponder`, which caches a failed lookup for the negative TTL (often more than 5 minutes), so the name keeps reporting "Unknown host" after the forwarder exists. `dig` bypasses that cache.

```bash
# Connected to the VPN:
dig vme-mgr-01.vme.lab +short       # returns 10.10.0.20
dig vme-bm-01.vme.lab +short        # returns the address in the record: 10.10.0.11, or 10.10.0.4 once corrected
# Once dig confirms, flush mDNSResponder so ping/curl/ssh see it too:
sudo dscacheutil -flushcache && sudo killall -HUP mDNSResponder
```


## Next steps

- Continue with [Build logging, hosts and storage for Morpheus VME, part 2](build-2-observability-hosts-and-storage.md). It starts with step 9 and creates IBM Cloud Logs.
- Clean up: [part 4 of the build guide](build-4-finish-remove-and-repair.md) lists every resource of the build and the order to delete them. The build bills by the hour while it exists, so delete it the day the work ends.


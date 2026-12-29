# Create and set up the VME bare metal hosts, part 2b

Order the two bare metal hosts, reach them, configure their network, mount the NFS share and install the logging and monitoring agents, in steps 14 to 20.

![Part 2b: the hosts and their set-up. Flow: Two bare metal hosts to IBM Cloud Monitoring (metrics); Two bare metal hosts to IBM Cloud Logs (logs); Operator access to Two bare metal hosts (operator SSH); Two bare metal hosts to Host OS: netplan, OVS (set up); Host OS: netplan, OVS to NFS share (mounts). Numbered items: 3-4, Hosts and operator access; 8, Host setup.](../images/build-2.drawio.svg)

[Download the diagram](../images/build-2.drawio.svg) to open and edit it in draw.io. The diagram is shared with [part 2](build-2-observability-hosts-and-storage.md). Bold labels are the resources the build creates; this part creates the hosts and sets them up.

- 3-4: two bare metal hosts and operator access (steps 14 to 16)
- 8: host configuration (steps 17 to 20)

## Before you begin

This is part 2b of the [build guide](build.md). Finish [Build logging, keys and storage for Morpheus VME, part 2](build-2-observability-hosts-and-storage.md) first, so that the Logs and Monitoring instances, the root keys and the NFS share exist. The commands use the `VME_*` variables from [part 1](build-1-vpc-network-and-dns.md) and the `VME_LOGS_*`, `VME_MONITORING_*` and `VME_SHARE_*` variables that part 2 set. Set them again in each new shell.

## Terms used in this page

The terms of the build guide are defined on [the build guide index](build.md#terms-used-in-this-tutorial). Terms specific to this part:

- **Jumbo frames:** Ethernet frames with an MTU of 9000 instead of 1500.
- **Netplan:** the Ubuntu network configuration format that the hosts use. It writes the configuration that `systemd-networkd` applies.
- **Fluent Bit:** the log collector that the IBM Cloud Logs agent is built on.

## Step 14: Create the two bare metal hosts

Create each host with all five network attachments in one `bare-metal-server-create` call. The management attachment uses the `--pnac-*` flags and the other four come from a `--network-attachments` JSON document. Each interface binds to its reserved IP from step 4 in part 1, so the addresses follow the design and not the order in which DHCP answers. The workload attachment (`pci3-workload`) allows the VLANs 100, 200 and 300 and has IP spoofing on, because VMs send frames with their own MAC and IP addresses. The other attachments have spoofing off. The profile `mx2-metal-96x768` supports up to 128 network attachments per server, 8 of them PCI attachments. [API reference for `create-bare-metal-server`](https://cloud.ibm.com/apidocs/vpc#create-bare-metal-server).

The JSON uses the reserved IP IDs of the host: `VME_MGMT_RIP_ID`, `VME_MIG_RIP_ID`, `VME_STOR_RIP_ID` and `VME_OVERLAY_RIP_ID`. The loop sets them from the reserved IPs that step 4 created, looking each one up by its name (`${HOST_NAME}-mgmt-rip`, `-mig-rip`, `-stor-rip` and `-overlay-rip`).

```bash
for i in $(seq 1 ${VME_BM_COUNT:-2}); do
  HOST_NAME=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$i")

  # Reserved IP IDs of this host, looked up by name
  rip_id() { ibmcloud is subnet-reserved-ips "$1" --output JSON | jq -r ".[] | select(.name==\"${HOST_NAME}-$2\") | .id"; }
  VME_MGMT_RIP_ID=$(rip_id "${VME_SUBNET_MGMT_ID}" mgmt-rip)
  VME_MIG_RIP_ID=$(rip_id "${VME_SUBNET_MIGRATION_ID}" mig-rip)
  VME_STOR_RIP_ID=$(rip_id "${VME_SUBNET_STORAGE_ID}" stor-rip)
  VME_OVERLAY_RIP_ID=$(rip_id "${VME_SUBNET_OVERLAY_ID}" overlay-rip)

  # Build the JSON describing pci2/pci3/pci4/pci5 attachments for this host
  cat > "/tmp/${HOST_NAME}-attachments.json" <<EOF
[
  {
    "name": "pci2-migration",
    "interface_type": "pci",
    "virtual_network_interface": {
      "name": "${HOST_NAME}-pci2-vni",
      "subnet": {"id": "${VME_SUBNET_MIGRATION_ID}"},
      "security_groups": [{"id": "${VME_SG_MIGRATION_ID}"}],
      "primary_ip": {"id": "${VME_MIG_RIP_ID}"}
    }
  },
  {
    "name": "pci3-workload",
    "interface_type": "pci",
    "allowed_vlans": [${VME_VLAN_PROD}, ${VME_VLAN_DEV}, ${VME_VLAN_DMZ}],
    "virtual_network_interface": {
      "name": "${HOST_NAME}-pci3-vni",
      "subnet": {"id": "${VME_SUBNET_WORKLOAD_ID}"},
      "security_groups": [{"id": "${VME_SG_WORKLOAD_ID}"}],
      "allow_ip_spoofing": true
    }
  },
  {
    "name": "pci4-storage",
    "interface_type": "pci",
    "virtual_network_interface": {
      "name": "${HOST_NAME}-pci4-vni",
      "subnet": {"id": "${VME_SUBNET_STORAGE_ID}"},
      "security_groups": [{"id": "${VME_SG_STORAGE_ID}"}],
      "primary_ip": {"id": "${VME_STOR_RIP_ID}"}
    }
  },
  {
    "name": "pci5-overlay",
    "interface_type": "pci",
    "virtual_network_interface": {
      "name": "${HOST_NAME}-pci5-vni",
      "subnet": {"id": "${VME_SUBNET_OVERLAY_ID}"},
      "security_groups": [{"id": "${VME_SG_OVERLAY_ID}"}],
      "primary_ip": {"id": "${VME_OVERLAY_RIP_ID}"},
      "allow_ip_spoofing": false
    }
  }
]
EOF

  # Primary pci1-mgmt via --pnac-* flags; pci2/3/4 via --network-attachments.
  ibmcloud is bare-metal-server-create \
    --name "${HOST_NAME}" \
    --zone "${VME_ZONE}" \
    --profile "${VME_BM_PROFILE}" \
    --image "${VME_BM_IMAGE}" \
    --keys "${VME_SSH_KEY_NAME}" \
    --pnac-name      pci1-mgmt \
    --pnac-vni-name  "${HOST_NAME}-pci1-vni" \
    --pnac-vni-subnet "${VME_SUBNET_MGMT_ID}" \
    --pnac-vni-sgs   "${VME_SG_MGMT_ID}" \
    --pnac-vni-rip   "${VME_MGMT_RIP_ID}" \
    --network-attachments "@/tmp/${HOST_NAME}-attachments.json" \
    --resource-group-name "${VME_RG}"

  rm -f "/tmp/${HOST_NAME}-attachments.json"
  echo "Submitted: ${HOST_NAME}"
done
```


Bare metal provisioning takes 10 to 20 minutes per host, and the hosts provision in parallel. The wait loop ends when both hosts are `running` and exits with an error if one is `failed`.

```bash
for i in $(seq 1 ${VME_BM_COUNT:-2}); do
  HOST_NAME=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$i")
  while true; do
    STATUS=$(ibmcloud is bare-metal-server "${HOST_NAME}" --output json | jq -r '.status')
    echo "${HOST_NAME}: ${STATUS}"
    [[ "${STATUS}" == "running" ]] && break
    [[ "${STATUS}" == "failed" ]] && { echo "FAILED — investigate"; exit 1; }
    sleep 60
  done
done

# Verify each host has 5 PCI attachments with the expected IPs
for i in $(seq 1 ${VME_BM_COUNT:-2}); do
  HOST_NAME=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$i")
  echo "--- ${HOST_NAME} ---"
  ibmcloud is bare-metal-server-network-attachments "${HOST_NAME}" --output JSON | \
    jq -r '.[] | "\(.name)\t\(.primary_ip.address // "no-ip")\t\(.virtual_network_interface.name)"' | column -t -s $'\t'
done
```


The listing shows five attachments for each host with their addresses. The management attachments received `10.10.0.4` and `10.10.0.5` from DHCP, and not the reserved `.11` and `.12`. The migration, storage and overlay attachments received the reserved addresses. The examples from step 17 on show `10.10.0.4` for `vme-bm-01` and `10.10.0.5` for `vme-bm-02`; your listing shows your own management addresses. The A records from step 8 in part 1 use `.11` and `.12`. If your management addresses differ, update the two records now with `ibmcloud dns resource-record-update`.

### Add the overlay attachment to an existing host

An overlay attachment cannot be hot-added to a host. Stop the host, attach, and start it again. Do `vme-bm-02` first. While `vme-bm-01` is stopped, the Manager VM is offline and you have no console to diagnose with, and the first run proves the procedure before you touch the Manager host. Afterwards, add the overlay netplan file from step 17. No reboot is needed: the interface comes up with its DHCP address and MTU 9000.

```bash
HOST_NAME="${VME_PREFIX}-bm-02"     # the host to change; repeat for vme-bm-01 afterwards

# 1. Pre-create the overlay VNI bound to the host's pre-reserved IP
ibmcloud is virtual-network-interface-create \
  --name "${HOST_NAME}-pci5-vni" \
  --rip "${HOST_NAME}-overlay-rip" \
  --sgs "${VME_SG_OVERLAY_ID}" \
  --allow-ip-spoofing false \
  --enable-infrastructure-nat true \
  --resource-group-name "${VME_RG}"

# 2. Stop the BM
ibmcloud is bare-metal-server-stop "${HOST_NAME}" --type hard --force
# wait for status=stopped

# 3. Attach
ibmcloud is bare-metal-server-network-attachment-create "${HOST_NAME}" \
  --interface-type pci \
  --vni "${HOST_NAME}-pci5-vni" \
  --name pci5-overlay

# 4. Start the BM
ibmcloud is bare-metal-server-start "${HOST_NAME}"
# wait for status=running
```


## Step 15: Move the management interface to the right security group and turn off IP spoofing

Two defaults of the primary interface created with `--pnac-vni-*` are wrong, and both are silent. First, plugin version 2.43 ignores `--pnac-vni-sgs`, so the interface gets the default group `vme-sg-vpc-baseline` and not `vme-sg-mgmt`. The baseline group admits traffic only from its own members, so management SSH times out as soon as the host is up. Interfaces created through the `--network-attachments` JSON get their groups correctly. Second, the primary interface is created with IP spoofing on although the design wants it off on the management plane. Interfaces created through the JSON keep the `allow_ip_spoofing` value they are given. Fix both for the primary interface of every host. The long flag `--allow-ip-spoofing` is required: `--ais` alone prints help.

```bash
SG_MGMT_ID=$(ibmcloud is security-groups --output JSON | jq -r '.[] | select(.name=="vme-sg-mgmt") | .id')
SG_BASELINE_ID=$(ibmcloud is security-groups --output JSON | jq -r '.[] | select(.name=="vme-sg-vpc-baseline") | .id')

for i in $(seq 1 ${VME_BM_COUNT:-2}); do
  HOST_NAME=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$i")
  VNI_MGMT=$(ibmcloud is bare-metal-server-network-attachments "${HOST_NAME}" --output JSON | \
    jq -r '.[] | select(.subnet.name=="vme-subnet-mgmt") | .virtual_network_interface.id')

  # SG: detach default, attach vme-sg-mgmt
  ibmcloud is security-group-target-add    "${SG_MGMT_ID}"     "${VNI_MGMT}"
  ibmcloud is security-group-target-remove "${SG_BASELINE_ID}" "${VNI_MGMT}" --force

  # Spoofing: turn off (CLI requires the long flag --allow-ip-spoofing; --ais alone dumps help)
  ibmcloud is virtual-network-interface-update "${VNI_MGMT}" --allow-ip-spoofing false
done
```


Check one interface:

```bash
ibmcloud is virtual-network-interface "${VNI_MGMT}" --output JSON | \
  jq '{name, allow_ip_spoofing, sgs:[.security_groups[].name]}'
```

The output shows `allow_ip_spoofing` as `false` and the groups as `["vme-sg-mgmt"]`.

## Step 16: Reach the hosts

Because the VPN lands on `tgw-de`, the management subnet is reachable directly once step 7 in part 1 is complete. No floating IP is needed.

```bash
# Pick up the vme-bm-01 mgmt IP and confirm reachability over the VPN+TGW path
export VME_BM01_MGMT_IP=$(ibmcloud is bare-metal-server "${VME_PREFIX}-bm-01" --output json | \
  jq -r '.primary_network_interface.primary_ip.address')

export VME_BM02_MGMT_IP=$(ibmcloud is bare-metal-server "${VME_PREFIX}-bm-02" --output json | \
  jq -r '.primary_network_interface.primary_ip.address')
echo "vme-bm-01: ${VME_BM01_MGMT_IP}  vme-bm-02: ${VME_BM02_MGMT_IP}"

ping -c 3 "${VME_BM01_MGMT_IP}"   # expect replies via VPN → tgw-de → vme-vpc-conn
```

The later parts use `VME_BM01_MGMT_IP` and `VME_BM02_MGMT_IP` wherever a command connects to a host.


Replies come back over the VPN, `tgw-de` and `vme-vpc-conn`. Without the VPN, or for a public bootstrap path, attach a floating IP to the management interface of `vme-bm-01`. If you narrowed `VME_OPERATOR_CIDR`, also check that `vme-sg-mgmt` admits SSH and HTTPS from the VPN's egress range on `tgw-de`.

```bash
export VME_BM01_NIC_ID=$(ibmcloud is bare-metal-server "${VME_PREFIX}-bm-01" --output json | \
  jq -r '.primary_network_interface.id')

ibmcloud is floating-ip-reserve "${VME_PREFIX}-fip-bm01" \
  --nic "${VME_BM01_NIC_ID}" \
  --bm "${VME_PREFIX}-bm-01" \
  --resource-group-name "${VME_RG}"

export VME_BM01_FIP=$(ibmcloud is floating-ips --output json | \
  jq -r ".[] | select(.name==\"${VME_PREFIX}-fip-bm01\") | .address")

echo "vme-bm-01 floating IP: ${VME_BM01_FIP}"
```


## Step 17: Configure the host network and install Open vSwitch

Do this on each host as root. Use `vme-bm-01` as the jump host to `vme-bm-02` if you have no VPN. Shell variables from your workstation are not set on the hosts. Where a command on a host uses `VME_SHARE_MOUNT_PATH`, export it there first, with the mount path that step 13 printed.

### Find which interface carries which subnet

VPC binds interfaces to PCI slots in a different order on each host, so the Linux device names differ per host. The `enp*` names stay: renaming them to logical names with first-boot link files caused a loss of management SSH access on the test hosts. List the address of each interface and record the names for the management, migration, storage and workload subnets.

```bash
MGMT_IF=$(ip -br addr | awk '$3 ~ /^10\.10\.0\./   {print $1; exit}')
MIG_IF=$( ip -br addr | awk '$3 ~ /^10\.10\.10\./  {print $1; exit}')
WKLD_IF=$(ip -br addr | awk '$3 ~ /^10\.10\.20\./  {print $1; exit}')
STOR_IF=$(ip -br addr | awk '$3 ~ /^10\.10\.30\./  {print $1; exit}')
echo "mgmt=${MGMT_IF}  mig=${MIG_IF}  wkld=${WKLD_IF}  stor=${STOR_IF}"
```


An example for `vme-bm-01` (your slot names vary):

```text
enp177s0np0  10.10.0.4/24       # mgmt
enp178s0np0  10.10.10.11/24     # mig
enp179s0np0  10.10.30.11/24     # stor
enp180s0np0  10.10.20.6/24      # wkld
```

### Write the netplan files

cloud-init's `50-cloud-init.yaml` puts every interface on DHCP, and each secondary interface then gets its own default route. The route with the lowest metric wins, often a secondary one with the implicit metric 0. SSH replies leave through the wrong interface, hit a security group that does not admit the operator, and are dropped. The signs are a host that is reachable inside the VPC and not from the operator, and `ip route show default | wc -l` greater than 1. Replace the file with `01-base.yaml`. It declares every interface under its real device name, matched by MAC address, and the secondary planes keep DHCP with `use-routes: false` and `use-dns: false`, so only the management interface supplies the default route and the resolver.

The netplan key must be the OS device name, and not a logical alias such as `mig-link`. The host-add agent of Morpheus (`/opt/morpheus-node/bin/build-ovs.py`, run during `provisionFinalize`) reads `/etc/netplan/*.yaml` and looks up `computeInterfaceName` and `overlayInterfaceName` as keys under `network.ethernets`. With aliases the lookup fails, the script stops with `KeyError: None` and the cluster goes to `status=failed` without a usable message.

The block takes every interface name from the variables that the "Find which interface carries which subnet" commands set, so it works whichever `enp*` names the host has. On the test hosts the management interface was `enp177s0np0` and the workload interface was `enp180s0np0`. The `${WKLD_IF:?...}` expansion stops the script if the workload interface has no address in `10.10.20.0/24`, instead of writing a wrong name.

```bash
# Per host — capture MAC by subnet membership (per-host PCI-slot shuffle handled by MAC match)
get_mac() { cat /sys/class/net/$1/address; }
MGMT_IF=$(ip -br addr | awk '$3 ~ /^10\.10\.0\./  {print $1; exit}')
MIG_IF=$( ip -br addr | awk '$3 ~ /^10\.10\.10\./ {print $1; exit}')
STOR_IF=$(ip -br addr | awk '$3 ~ /^10\.10\.30\./ {print $1; exit}')
WKLD_IF=$(ip -br addr | awk '$3 ~ /^10\.10\.20\./ {print $1; exit}')  # the workload NIC is attached when the host is created
OVL_IF=$(ip -br addr  | awk '$3 ~ /^10\.10\.70\./ {print $1; exit}')

MAC_MGMT=$(get_mac "$MGMT_IF")
MAC_MIG=$(get_mac  "$MIG_IF")
MAC_STOR=$(get_mac "$STOR_IF")
MAC_WKLD=$(get_mac "$WKLD_IF")
MAC_OVL=$(get_mac  "$OVL_IF")

# Write 01-base.yaml — the canonical netplan with enp* keys
cat > /etc/netplan/01-base.yaml <<EOF
network:
  ethernets:
    ${MGMT_IF}:
      dhcp4: true
      dhcp6: true
      match: {macaddress: "${MAC_MGMT}"}
      set-name: ${MGMT_IF}
    ${MIG_IF}:
      dhcp4: true
      dhcp4-overrides: {use-dns: false, use-routes: false}
      match: {macaddress: "${MAC_MIG}"}
    ${STOR_IF}:
      dhcp4: true
      dhcp4-overrides: {use-dns: false, use-routes: false}
      match: {macaddress: "${MAC_STOR}"}
    ${WKLD_IF:?no interface has an address in 10.10.20.0/24}:
      dhcp4: true
      dhcp4-overrides: {use-dns: false, use-routes: false}
      match: {macaddress: "${MAC_WKLD}"}
  openvswitch: {}
  version: 2
  vlans:
    ${MGMT_IF}.10:
      id: 10
      link: ${MGMT_IF}
EOF
chmod 600 /etc/netplan/01-base.yaml

# Separate file for the overlay underlay (added after the four-plane original)
cat > /etc/netplan/61-mvm-overlay.yaml <<EOF
network:
  version: 2
  ethernets:
    ${OVL_IF}:
      dhcp4: true
      dhcp4-overrides: {use-dns: false, use-routes: false}
      match: {macaddress: "${MAC_OVL}"}
      mtu: 9000
EOF
chmod 600 /etc/netplan/61-mvm-overlay.yaml

# Remove the obsolete cloud-init default
rm -f /etc/netplan/50-cloud-init.yaml

netplan generate     # validate syntax before applying
netplan apply

# Verify exactly one default route (must be via the mgmt interface)
ip route show default
ip route show default | wc -l       # expect 1
```


The final check prints one default route, through the management interface. The notice "Cannot find unique matching interface for <management interface>" on `netplan apply` is harmless: the management entry has `set-name` for an interface that already has that name.

The overlay file sets `mtu: 9000` so VXLAN frames from tenant VMs fit without fragmentation. The storage and migration entries keep the MTU of 1500 from DHCP, which is lower than the design target of 9000. To reach 9000, add `mtu: 9000` to the migration and storage entries on every host, run `netplan apply`, and create the File Storage share's mount target at MTU 9000. DHCP-supplied MTU is unreliable across VPC fabrics. The effect of staying at 1500 is lower east-west throughput for live migration and NFS, not wrong results.

### Install Open vSwitch

Install OVS and do not create the workload bridge. The host-add agent in step 25 in part 3 creates and owns the workload bridge `cmpt` with the workload interface as its uplink, kept in `/etc/netplan/61-mvm-compute.yaml`. A bridge of your own that claims the interface, such as `br-vm`, makes `netplan-ovs-cmpt.service` fail at host-add with `"--may-exist add-port cmpt enp180s0np0" but enp180s0np0 is actually attached to bridge br-vm`. The cluster then has no working workload bridge and tenant VMs fail with `Error running vm`. If a host already has `br-vm`, run `ovs-vsctl --if-exists del-br br-vm && systemctl reset-failed netplan-ovs-cmpt.service && systemctl restart netplan-ovs-cmpt.service`. The management bridge `mgmt` is separate and is built in step 21.

```bash
apt update
apt install -y openvswitch-switch
systemctl is-active openvswitch-switch    # expect: active
```


`systemctl is-active` prints `active`.

### Test jumbo frames

Ping with the don't-fragment bit set and a payload of 8972 bytes. A reply means a 9000-byte path. Run this test only after you have added `mtu: 9000` to the storage and migration entries as the previous section describes. With the netplan as written there, both planes stay at 1500 and every ping fails with "Message too long". The migration test uses `${MIG_IF}`, the interface name that the "Find which interface carries which subnet" commands found from the migration subnet.

```bash
# Storage plane: ping the File Storage mount target with DF set, payload 8972
MOUNT_HOST=$(echo "${VME_SHARE_MOUNT_PATH}" | cut -d: -f1)
ping -M do -s 8972 -c 4 "${MOUNT_HOST}"
# Expect: no fragmentation, all replies received

# Migration plane: ping a peer host's migration address from this host
# (run from vme-bm-01, targeting vme-bm-02's migration IP, etc.)
ping -M do -s 8972 -I "${MIG_IF}" -c 4 10.10.10.12
```


A reply to every ping means the path carries 9000 bytes. A "Message too long" error means a smaller MTU somewhere on the path: the interface, the netplan entry or, for storage, the share. NFS or live migration over a fragmenting link works but slowly.

## Step 18: Mount the NFS share on both hosts

Mount the share with NFS version 4.1 and AUTH_SYS security. `vers=4.1` is the version File Storage for VPC supports; without it the client negotiates and sometimes picks version 3. `sec=sys` matters because without it the mount can come up with `sec=null`, the server treats every request as `nobody:nogroup`, and writes by root are silently denied while the mount looks healthy. Run the commands on both hosts.

```bash
export VME_SHARE_MOUNT_PATH="<mount path printed in step 13>"
apt-get install -y nfs-common      # required on a fresh stock image

mkdir -p /mnt/vme-datastore

# Add to fstab for persistence
cat >> /etc/fstab <<EOF
${VME_SHARE_MOUNT_PATH} /mnt/vme-datastore nfs4 vers=4.1,sec=sys,rw,hard,rsize=1048576,wsize=1048576,timeo=600,retrans=2,_netdev 0 0
EOF

mount /mnt/vme-datastore

# Verify — the `sec=` option in the mount line reads `sec=sys`, not `sec=null`
mount | grep vme-datastore
df -h /mnt/vme-datastore

# Cross-host visibility test (run on vme-bm-02 after vme-bm-01 has mounted, and vice versa)
echo "hello from $(hostname) $(date)" > /mnt/vme-datastore/test-$(hostname).txt
ls -la /mnt/vme-datastore/
```


The `mount` line shows `sec=sys`. `df` shows the share, and each host sees the test file of the other.

## Step 19: Install the IBM Cloud Logs agent

The agent is a Fluent Bit collector. It reads the systemd journal and syslog and posts to the private Logs endpoint. The hosts have no public egress by design, so fetch the installer once on the workstation, pin its SHA-256 and copy it to the hosts. On 28 December 2026 the host name `logs-router.cloud.ibm.com` in the download command did not resolve in public DNS, so check the current installer location in IBM Cloud Logs documentation. Steps 19 and 20 can be skipped for a smoke test.

```bash
# 19a — On the operator workstation: fetch and pin the installer once.
mkdir -p ~/vme-artifacts
curl -fsSL https://logs-router.cloud.ibm.com/installer/install-logs-router-agent.sh \
  -o ~/vme-artifacts/install-logs-router-agent.sh
chmod +x ~/vme-artifacts/install-logs-router-agent.sh

# Pin the SHA so re-runs detect upstream installer drift.
sha256sum ~/vme-artifacts/install-logs-router-agent.sh \
  | tee ~/vme-artifacts/install-logs-router-agent.sh.sha256
```


Then copy the installer and the key to each host. The key goes in as a file with mode 0600, so it does not appear in `ps` output, and is deleted after the install. The script first checks that the private endpoint resolves on the host, because a missing private resolver is the most common failure.

```bash
# 19b — Per host: scp installer + ingestion key in, run installer, configure journal input.
for HOST_OCTET in $(seq 11 $((10 + VME_BM_COUNT))); do
  HOST_NAME=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$((HOST_OCTET - 10))")
  HOST_IP=$(ibmcloud is bare-metal-server "${HOST_NAME}" --output json | \
    jq -r '.primary_network_interface.primary_ip.address')

  # Copy the installer and the ingestion key as a 0600 file (avoids the key
  # appearing in `ps` on the host during install).
  scp -i ~/.ssh/vme_ed25519 \
      ~/vme-artifacts/install-logs-router-agent.sh \
      root@${HOST_IP}:/root/install-logs-router-agent.sh
  ssh -i ~/.ssh/vme_ed25519 root@${HOST_IP} \
      "umask 077 && printf '%s' '${VME_LOGS_INGEST_KEY}' > /root/.logs-ingest-key"

  ssh -i ~/.ssh/vme_ed25519 root@${HOST_IP} \
      VME_LOGS_INGEST_ENDPOINT="${VME_LOGS_INGEST_ENDPOINT}" \
      VME_ZONE="${VME_ZONE}" \
      HOST_NAME="${HOST_NAME}" \
      bash -s <<'REMOTE'
set -euo pipefail

# Sanity-check the private endpoint resolves on this host before invoking the
# installer; a missing private DNS resolver here is the most common failure.
getent hosts "${VME_LOGS_INGEST_ENDPOINT%%/*}" >/dev/null || {
  echo "ERROR: ${VME_LOGS_INGEST_ENDPOINT} does not resolve on this host."
  echo "  Confirm systemd-resolved is using 161.26.0.7/8 (DHCP from mgmt subnet)."
  exit 1
}

INGEST_KEY=$(cat /root/.logs-ingest-key)

bash /root/install-logs-router-agent.sh \
  --ingestion-endpoint "https://${VME_LOGS_INGEST_ENDPOINT}" \
  --ingestion-key      "${INGEST_KEY}" \
  --tags               "vme-host=${HOST_NAME},vme-zone=${VME_ZONE},vme-cluster=lab"

# Shred the key file immediately — the agent's own config now holds it 0600.
shred -u /root/.logs-ingest-key

# Tail systemd journal for the services the architecture cares about,
# in addition to the agent's default /var/log/* coverage.
mkdir -p /etc/logs-router-agent/conf.d
cat > /etc/logs-router-agent/conf.d/journal.conf <<'CONF'
[INPUT]
    Name systemd
    Tag  host.journal
    Systemd_Filter _SYSTEMD_UNIT=ssh.service
    Systemd_Filter _SYSTEMD_UNIT=libvirtd.service
    Systemd_Filter _SYSTEMD_UNIT=openvswitch-switch.service
CONF

systemctl restart logs-router-agent
systemctl --no-pager status logs-router-agent | head -20
REMOTE
done
```


Open the Logs console from the workstation at `https://${VME_LOGS_GUID}.dashboards.${VME_REGION}.logs.cloud.ibm.com`, the hostnames `vme-bm-01` and `vme-bm-02` appear within about 2 minutes and `host.journal` events flow. If a host is missing, read the agent log on it.

```bash
journalctl -u logs-router-agent -n 200 --no-pager
# Common failures:
#   - DNS NXDOMAIN on .ingress.private — systemd-resolved not using 161.26.0.7/8
#   - "401 Unauthorized" — wrong ingestion key, or service-ID policy not Sender role
#   - "no route to host" — sg-mgmt outbound rule blocking 166.8.0.0/14
#   - "TLS handshake failure" — agent OS clock skew, or endpoint typo (public vs private)
```


The usual causes are:

- NXDOMAIN on `.ingress.private`: `systemd-resolved` is not using `161.26.0.7` and `.8`.
- `401 Unauthorized`: wrong ingestion key, or the service ID has no `Sender` role on the instance.
- `no route to host`: `vme-sg-mgmt` blocks outbound traffic to `166.8.0.0/14`.
- TLS handshake failure: clock skew on the host, or an endpoint typo (public instead of private).

## Step 20: Install the IBM Cloud Monitoring agent

The posture is the same as for Logs. Fetch the installer once on the workstation, resolve the `ibm.biz` redirector, pin the SHA-256, and copy the installer in. The agent sends metrics to `ingest.private.<region>.monitoring.cloud.ibm.com`.

```bash
# 20a — On the operator workstation: resolve the ibm.biz redirector once,
# fetch the resolved installer, and pin its SHA.
RESOLVED_URL=$(curl -sLo /dev/null -w '%{url_effective}' https://ibm.biz/install-sysdig-agent)
echo "Resolved Sysdig installer URL: ${RESOLVED_URL}"

curl -fsSL "${RESOLVED_URL}" \
  -o ~/vme-artifacts/install-sysdig-agent.sh
chmod +x ~/vme-artifacts/install-sysdig-agent.sh

sha256sum ~/vme-artifacts/install-sysdig-agent.sh \
  | tee ~/vme-artifacts/install-sysdig-agent.sh.sha256
```

Then run the installer on each host and enable the libvirt connector, which reports per-VM metrics.

```bash
# 20b — Per host: scp installer + access key in, run installer, configure libvirt connector.
for HOST_OCTET in $(seq 11 $((10 + VME_BM_COUNT))); do
  HOST_NAME=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$((HOST_OCTET - 10))")
  HOST_IP=$(ibmcloud is bare-metal-server "${HOST_NAME}" --output json | \
    jq -r '.primary_network_interface.primary_ip.address')

  scp -i ~/.ssh/vme_ed25519 \
      ~/vme-artifacts/install-sysdig-agent.sh \
      root@${HOST_IP}:/root/install-sysdig-agent.sh
  ssh -i ~/.ssh/vme_ed25519 root@${HOST_IP} \
      "umask 077 && printf '%s' '${VME_MONITORING_ACCESS_KEY}' > /root/.sysdig-access-key"

  ssh -i ~/.ssh/vme_ed25519 root@${HOST_IP} \
      VME_MONITORING_INGEST_ENDPOINT="${VME_MONITORING_INGEST_ENDPOINT}" \
      VME_ZONE="${VME_ZONE}" \
      HOST_NAME="${HOST_NAME}" \
      bash -s <<'REMOTE'
set -euo pipefail

getent hosts "${VME_MONITORING_INGEST_ENDPOINT}" >/dev/null || {
  echo "ERROR: ${VME_MONITORING_INGEST_ENDPOINT} does not resolve on this host."
  echo "  Confirm systemd-resolved is using 161.26.0.7/8 (DHCP from mgmt subnet)."
  exit 1
}

ACCESS_KEY=$(cat /root/.sysdig-access-key)

bash /root/install-sysdig-agent.sh \
  -a "${ACCESS_KEY}" \
  -c "${VME_MONITORING_INGEST_ENDPOINT}" \
  -ac "sysdig_capture_enabled: false" \
  --tags "vme-cluster:lab,vme-host:${HOST_NAME},vme-zone:${VME_ZONE}"

shred -u /root/.sysdig-access-key

# Enable the libvirt connector for per-VM metrics
mkdir -p /etc/sysdig
cat >> /etc/sysdig/dragent.yaml <<'CONF'
app_checks:
  - name: libvirt
    check_module: libvirt
    pattern:
      comm: libvirtd
    conf:
      uri: qemu:///system
CONF

systemctl restart dragent
systemctl --no-pager status dragent | head -20
REMOTE
done
```


The Monitoring console shows both hosts with the tag `vme-cluster=lab`. The libvirt connector shows per-VM rows once the smoke-test VM of step 29 in part 3 runs. A production build would commit the pinned installer and its hash to a private artifact repository instead of resolving the redirector on each build.

## Next steps

- Continue with [Install Morpheus VME and create its cluster, part 3](build-3-install-and-cluster.md). It starts with step 21 and installs the VME packages.
- Clean up: [part 4 of the build guide](build-4-finish-remove-and-repair.md) lists every resource of the build and the order to delete them. The build bills by the hour while it exists, so delete it the day the work ends.

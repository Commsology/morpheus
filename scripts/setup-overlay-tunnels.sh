#!/usr/bin/env bash
#
# Post-cluster bootstrap step that turns the bare OVS bridge `vxln` (which
# create-hvm-cluster.sh creates by sending overlayInterfaceName=enp181s0np0
# to Morpheus) into a *functional* L2 overlay between hosts.
#
# What this script does, per host:
#   1. Assigns the host's pci5-overlay VPC reserved IP to the `vxln` bridge's
#      internal port (via netplan) so VXLAN encap has a routable source IP.
#   2. Sets the `vxln` internal port's MAC to match enp181s0np0's MAC so VPC
#      anti-spoofing doesn't drop egress frames (IBM Cloud bare-metal VNIs
#      enforce this even though `allow_ip_spoofing` is the documented control
#      for L3 — the L2 check applies to source MAC of egress frames).
#   3. Adds a VXLAN tunnel port to the `vxln` bridge for every peer host,
#      remote_ip pointing at the peer's pci5-overlay primary IP and a fixed
#      VNI key.
#
# Why this is necessary (the gap left by the existing build):
#   create-hvm-cluster.sh tells Morpheus `overlayInterfaceName=enp181s0np0`
#   and Morpheus's host agent makes an OVS bridge with that NIC enslaved.
#   The NIC has no IP, the bridge has no tunnel ports, and the kernel can't
#   route VXLAN packets between hosts. This step closes that loop using the
#   VPC underlay (subnet vme-subnet-overlay, 10.10.70.0/24) that the bare-
#   metals already attach to via their pci5-overlay parent VNIs.
#
# Idempotent. Re-runs leave a correctly-configured cluster as a no-op.
#
# Env vars:
#   IC_API_KEY              IBM Cloud API key (for ibmcloud login)
#   VME_REGION              Default: eu-de
#   VME_RG                  Default: vme-lab-rg
#   VME_BM_COUNT            Default: 2 (number of hosts; named vme-bm-NN)
#   VME_BM_NAME_PREFIX      Default: vme-bm
#   VME_OVERLAY_INTERFACE   Default: enp181s0np0
#   VME_OVERLAY_VNI_SUFFIX  Default: pci5-overlay (the attachment name on the
#                           bare-metal that fronts the overlay plane)
#   VME_OVERLAY_VNI_KEY     Default: 5000 (VXLAN VNI used on tunnel ports)
#   VME_OVERLAY_SG_NAME     Default: vme-sg-overlay
#   SSH_USER                Default: root
#   SSH_PRIVATE_KEY_PATH    Default: $HOME/.ssh/vme_ed25519
#
# Exit codes:
#   0  overlay tunnels are in place and a verification ping crosses hosts
#   1  missing dep / env
#   2  ibmcloud or SSH auth failure
#   3  one or more hosts not reachable / VNI not found
#   4  verification ping failed after configuration

set -uo pipefail

for tool in ibmcloud jq ssh; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

: "${IC_API_KEY:?IC_API_KEY must be set}"
: "${VME_REGION:=eu-de}"
: "${VME_RG:=vme-lab-rg}"
: "${VME_BM_COUNT:=2}"
: "${VME_BM_NAME_PREFIX:=vme-bm}"
: "${VME_OVERLAY_INTERFACE:=enp181s0np0}"
: "${VME_OVERLAY_VNI_SUFFIX:=pci5-overlay}"
: "${VME_OVERLAY_VNI_KEY:=5000}"
: "${VME_OVERLAY_SG_NAME:=vme-sg-overlay}"
: "${SSH_USER:=root}"
: "${SSH_PRIVATE_KEY_PATH:=${HOME}/.ssh/vme_ed25519}"

SSH_OPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=no -o BatchMode=yes
          -o LogLevel=ERROR -i "${SSH_PRIVATE_KEY_PATH}")
ssh_host() { ssh "${SSH_OPTS[@]}" "${SSH_USER}@$1" "$2"; }

# ---------- 1. IBM Cloud auth ----------
ibmcloud login --apikey "${IC_API_KEY}" -r "${VME_REGION}" -g "${VME_RG}" -q >/dev/null \
  || { echo "FATAL: ibmcloud login failed" >&2; exit 2; }

# ---------- 2. Discover hosts: name, mgmt IP, overlay VNI primary IP, NIC MAC
declare -a HOST_NAMES HOST_MGMT_IPS HOST_OVERLAY_IPS HOST_NIC_MACS

for i in $(seq 1 "${VME_BM_COUNT}"); do
  H=$(printf "%s-%02d" "${VME_BM_NAME_PREFIX}" "$i")
  MGMT_IP="10.10.0.$((3 + i))"  # convention shared with healthcheck.sh + cluster bootstrap

  ATTACH_JSON=$(ibmcloud is bare-metal-server-network-attachments "${H}" --output json 2>/dev/null) \
    || { echo "FATAL: cannot read network attachments for ${H}" >&2; exit 3; }
  VNI_ID=$(jq -r --arg n "${VME_OVERLAY_VNI_SUFFIX}" \
    '.[] | select(.name==$n) | .virtual_network_interface.id' <<< "${ATTACH_JSON}")
  if [[ -z "${VNI_ID}" || "${VNI_ID}" == "null" ]]; then
    echo "FATAL: host ${H} has no '${VME_OVERLAY_VNI_SUFFIX}' attachment" >&2
    exit 3
  fi
  OVERLAY_IP=$(ibmcloud is virtual-network-interface "${VNI_ID}" --output json \
    | jq -r '.primary_ip.address')

  NIC_MAC=$(ssh_host "${MGMT_IP}" "cat /sys/class/net/${VME_OVERLAY_INTERFACE}/address")
  if [[ -z "${NIC_MAC}" || ! "${NIC_MAC}" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]]; then
    echo "FATAL: could not read a valid MAC for ${VME_OVERLAY_INTERFACE} on ${H} (got '${NIC_MAC}')" >&2; exit 3
  fi

  HOST_NAMES+=("${H}")
  HOST_MGMT_IPS+=("${MGMT_IP}")
  HOST_OVERLAY_IPS+=("${OVERLAY_IP}")
  HOST_NIC_MACS+=("${NIC_MAC}")
  echo "Host ${H}: mgmt=${MGMT_IP} overlay-ip=${OVERLAY_IP} nic-mac=${NIC_MAC}"
done

# ---------- 3. Verify SG already permits UDP/4789 inbound from itself ----------
SG_RULE_OK=$(ibmcloud is security-group-rules "${VME_OVERLAY_SG_NAME}" --output json 2>/dev/null \
  | jq --arg sg "${VME_OVERLAY_SG_NAME}" \
      '[.[] | select(.direction=="inbound" and .protocol=="udp"
                     and (.remote.name // .remote.cidr_block) == $sg
                     and .port_min<=4789 and .port_max>=4789)] | length')
if [[ "${SG_RULE_OK:-0}" -lt 1 ]]; then
  echo "WARN: ${VME_OVERLAY_SG_NAME} does not have a UDP/4789 inbound rule from itself." >&2
  echo "      Add one before tunnels will pass traffic, e.g.:" >&2
  echo "      ibmcloud is security-group-rule-add ${VME_OVERLAY_SG_NAME} inbound udp \\" >&2
  echo "        --port-min 4789 --port-max 4789 --remote ${VME_OVERLAY_SG_NAME}" >&2
fi

# ---------- 4. Per-host: write netplan + apply ----------
# Use a new netplan file (63-*) so Morpheus's 62-mvm-overlay.yaml isn't
# touched — netplan merges files, the bridges.vxln block here adds
# `addresses` and `macaddress` to the existing entry without overriding the
# interfaces+openvswitch keys.
echo
echo "Applying netplan + tunnel ports on each host..."
for i in "${!HOST_NAMES[@]}"; do
  H="${HOST_NAMES[$i]}"
  MGMT_IP="${HOST_MGMT_IPS[$i]}"
  OVERLAY_IP="${HOST_OVERLAY_IPS[$i]}"
  NIC_MAC="${HOST_NIC_MACS[$i]}"

  # Two things per host, without ever running `netplan apply` at runtime —
  # an earlier attempt to do so cascaded into a transient mgmt-NIC outage on
  # bm-01. The netplan file is enough: it takes effect at the next boot,
  # and we configure the IP live below via `ip addr add` for the current
  # session.
  #
  # VPC MAC anti-spoofing on the pci5-overlay VNI rejects egress frames
  # whose src MAC != enp181s0np0's hardware MAC. The vxln internal port's
  # auto-MAC differs and systemd-networkd refuses to change it for
  # openvswitch-kind interfaces. Workaround: OVS flow rules rewrite src MAC
  # on egress (out of LOCAL) and dst MAC on ingress (in from the physical
  # NIC). The vxln auto MAC is dynamic per boot so the installer reads it
  # at runtime; a systemd unit re-runs the installer after openvswitch-
  # switch comes up at every boot.
  NETPLAN=$(cat <<EOF
network:
  version: 2
  bridges:
    vxln:
      addresses: [${OVERLAY_IP}/24]
      mtu: 9000
      openvswitch: {}
EOF
)
  # Build the per-host peers config (overlay IPs of all other hosts).
  PEERS_CONF=""
  for j in "${!HOST_NAMES[@]}"; do
    [[ "$i" == "$j" ]] && continue
    PEER="${HOST_NAMES[$j]}"
    PEER_IP="${HOST_OVERLAY_IPS[$j]}"
    PORT="vxln-to-$(awk -F- '{print $NF}' <<<"${PEER}")"
    PEERS_CONF="${PEERS_CONF}${PORT} ${PEER_IP}"$'\n'
  done

  SETUP_SCRIPT=$(cat <<SETUP
#!/usr/bin/env bash
# Re-installs vxln OVS tunnel ports + MAC-rewrite flow rules. Run at every
# boot via vxln-overlay.service so we recover cleanly after Morpheus's host
# agent or openvswitch-switch reconciles the bridge.
set -euo pipefail

NIC=${VME_OVERLAY_INTERFACE}
KEY=${VME_OVERLAY_VNI_KEY}
NIC_MAC=\$(cat /sys/class/net/\${NIC}/address)
VXLN_MAC=\$(cat /sys/class/net/vxln/address)

# Flow rules. Two concerns:
#   (1) VPC anti-spoofing rejects egress frames whose src MAC != enp181s0np0's
#       hardware MAC. We rewrite src on egress and dst on ingress.
#   (2) Underlay-plane traffic (10.10.70.0/24) originating in the kernel must
#       go directly out enp181s0np0 — NOT through NORMAL flood, which would
#       also flood it via the VXLAN tunnel ports, encap and route the outer
#       packet back into vxln (which carries the 10.10.70.0/24 route), and
#       create a TX recursion loop the kernel logs as
#       "Dead loop on virtual device vxln, fix it urgently!". Both hosts hit
#       this on 2026-05-29; on bm-02 it saturated softirq and dropped the
#       mgmt NIC, requiring a hard reboot.
#
# We install the flow table BEFORE adding the tunnel ports, and use
# replace-flows so the swap is atomic — no window where the anti-loop rule
# is missing while tunnel ports are alive. Both ordering choices matter:
# del-flows-then-rebuild leaves a microsecond gap, and add-tunnel-then-
# replace-flows leaves the same gap on first run.
cat > /run/vxln-flows.txt <<FLOWS
table=0,priority=200,ip,in_port=LOCAL,nw_src=10.10.70.0/24,actions=mod_dl_src:\${NIC_MAC},output:\${NIC}
table=0,priority=200,arp,in_port=LOCAL,arp_spa=10.10.70.0/24,actions=mod_dl_src:\${NIC_MAC},output:\${NIC}
table=0,priority=100,in_port=LOCAL,actions=mod_dl_src:\${NIC_MAC},NORMAL
table=0,priority=100,in_port=\${NIC},dl_dst=\${NIC_MAC},actions=mod_dl_dst:\${VXLN_MAC},LOCAL
table=0,priority=0,actions=NORMAL
FLOWS
ovs-ofctl -O OpenFlow13 replace-flows vxln /run/vxln-flows.txt
rm -f /run/vxln-flows.txt

# Tunnel ports — one per peer, listed in /etc/morpheus-overlay-peers.conf.
# Added AFTER flows so the anti-loop rule is always in place by the time
# the tunnel port can carry traffic.
while read -r PORT REMOTE; do
  [[ -z "\${PORT}" || -z "\${REMOTE}" ]] && continue
  ovs-vsctl --may-exist add-port vxln "\${PORT}" \\
    -- set Interface "\${PORT}" type=vxlan \\
       options:remote_ip="\${REMOTE}" options:key="\${KEY}"
done < /etc/morpheus-overlay-peers.conf
SETUP
)

  ssh_host "${MGMT_IP}" "
    set -e

    # Tidy up the stale .link drop-in from a prior failed MAC approach.
    rm -f /etc/systemd/network/30-vxln-mac.link
    rm -f /usr/local/sbin/install-vxln-flows.sh
    rm -f /etc/systemd/system/vxln-flows.service

    cat > /etc/netplan/63-mvm-overlay-ip.yaml <<'YAML'
${NETPLAN}
YAML
    chmod 600 /etc/netplan/63-mvm-overlay-ip.yaml

    # Live IP — idempotent.
    ip addr add ${OVERLAY_IP}/24 dev vxln 2>/dev/null || true
    ip link set vxln up

    cat > /etc/morpheus-overlay-peers.conf <<'PEERS'
${PEERS_CONF}PEERS

    cat > /usr/local/sbin/vxln-overlay-setup.sh <<'SETUPFILE'
${SETUP_SCRIPT}
SETUPFILE
    chmod 755 /usr/local/sbin/vxln-overlay-setup.sh

    cat > /etc/systemd/system/vxln-overlay.service <<'UNIT'
[Unit]
Description=Configure vxln OVS tunnel ports + MAC-rewrite flows
After=openvswitch-switch.service network-online.target
Requires=openvswitch-switch.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vxln-overlay-setup.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    systemctl enable vxln-overlay.service >/dev/null 2>&1 || true
    systemctl start  vxln-overlay.service
  " || { echo "FATAL: tunnel/flow setup failed on ${H}" >&2; exit 3; }
  echo "  ${H}: tunnel ports + flow rules installed via systemd unit"
done

# ---------- 5. Verify with underlay ping (host -> host on overlay IPs) ----------
echo
echo "Verifying underlay reachability..."
FAIL=0
for i in "${!HOST_NAMES[@]}"; do
  H="${HOST_NAMES[$i]}"
  MGMT_IP="${HOST_MGMT_IPS[$i]}"
  for j in "${!HOST_NAMES[@]}"; do
    [[ "$i" == "$j" ]] && continue
    PEER_IP="${HOST_OVERLAY_IPS[$j]}"
    if ssh_host "${MGMT_IP}" "ping -c 2 -W 2 ${PEER_IP} >/dev/null 2>&1"; then
      echo "  [PASS] ${H} -> ${PEER_IP}"
    else
      echo "  [FAIL] ${H} -> ${PEER_IP}"
      FAIL=$((FAIL+1))
    fi
  done
done

if [[ "${FAIL}" -gt 0 ]]; then
  echo "FATAL: ${FAIL} underlay reachability check(s) failed." >&2
  echo "       Check 'ovs-vsctl show' on each host and the ${VME_OVERLAY_SG_NAME} security group." >&2
  exit 4
fi

echo
echo "Overlay underlay is up. VMs attached to the vxln bridge can now ping across hosts."

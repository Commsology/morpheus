#!/usr/bin/env bash
#
# Tutorial step 4: prove the two VMs can ping each other over the HVM native
# overlay (vxln bridge), with three layers of evidence:
#
#   1. ICMP ping  — basic L3 reachability across hosts
#   2. arping     — L2/ARP frames traverse the overlay (not just routed IP)
#   3. tcpdump on each host's underlay NIC — confirms encap traffic
#      (VXLAN UDP/4789 or Geneve UDP/6081) carries the test traffic
#
# Reads artifacts/tutorial-overlay-state.json (written by
# tutorial-overlay-vm-provision.sh).
#
# Dependencies:
#   curl, jq, ssh, scp on the operator host (no local expect needed —
#   expect runs on the HVM host, where virsh lives).
#   expect + tcpdump available on each HVM host.
#
# Env vars:
#   VME_OVERLAY_TUTORIAL_PASS  — ubuntu user password (same as provision)
#   VME_OVERLAY_INTERFACE      — underlay NIC for encap capture (default enp181s0np0)
#   SSH_PRIVATE_KEY_PATH       — default ~/.ssh/vme_ed25519
#   SSH_USER                   — default root
#   VME_OVERLAY_PING_COUNT     — default 4

set -uo pipefail

for tool in jq ssh scp; do
  command -v "$tool" >/dev/null \
    || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

require_var() { [ -n "${!1:-}" ] || { echo "FATAL: $1 must be set${2:+ ($2)}" >&2; exit 1; }; }
require_var VME_OVERLAY_TUTORIAL_PASS
: "${VME_OVERLAY_INTERFACE:=enp181s0np0}"
: "${SSH_USER:=root}"
: "${SSH_PRIVATE_KEY_PATH:=${HOME}/.ssh/vme_ed25519}"
: "${VME_OVERLAY_PING_COUNT:=4}"

STATE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/artifacts"
STATE_FILE="${STATE_DIR}/tutorial-overlay-state.json"
[[ -f "${STATE_FILE}" ]] || {
  echo "FATAL: state file not found: ${STATE_FILE}" >&2
  echo "       Run tutorial-overlay-vm-provision.sh twice (one per host) first." >&2
  exit 1; }

VM_COUNT=$(jq '.vms | length' "${STATE_FILE}")
[[ "${VM_COUNT}" -lt 2 ]] && {
  echo "FATAL: state file has ${VM_COUNT} VM(s); need 2." >&2; exit 1; }

A_NAME=$(jq -r '.vms[0].name'      "${STATE_FILE}")
A_HOST=$(jq -r '.vms[0].host_name' "${STATE_FILE}")
A_HOSTIP=$(jq -r '.vms[0].host_ip' "${STATE_FILE}")
A_IP=$(jq -r '.vms[0].ip'          "${STATE_FILE}")
B_NAME=$(jq -r '.vms[1].name'      "${STATE_FILE}")
B_HOST=$(jq -r '.vms[1].host_name' "${STATE_FILE}")
B_HOSTIP=$(jq -r '.vms[1].host_ip' "${STATE_FILE}")
B_IP=$(jq -r '.vms[1].ip'          "${STATE_FILE}")

[[ "${A_HOSTIP}" == "${B_HOSTIP}" ]] && {
  echo "FATAL: both VMs landed on the same host (${A_HOSTIP}). The overlay only" >&2
  echo "       crosses hosts when VMs are on different hosts. Run cleanup, then" >&2
  echo "       provision with explicit different --host arguments." >&2
  exit 2; }

echo "VM A: ${A_NAME}  on ${A_HOST} (${A_HOSTIP})  overlay-ip=${A_IP}"
echo "VM B: ${B_NAME}  on ${B_HOST} (${B_HOSTIP})  overlay-ip=${B_IP}"
echo "Underlay NIC for tcpdump: ${VME_OVERLAY_INTERFACE}"
echo

SSH_OPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=no -o BatchMode=yes
          -o LogLevel=ERROR -i "${SSH_PRIVATE_KEY_PATH}")

ssh_host() { ssh "${SSH_OPTS[@]}" "${SSH_USER}@$1" "$2"; }

# ---------- Resolve VM-A's libvirt domain name on its host ----------
echo "[1/5] Resolving VM-A libvirt domain on ${A_HOST}..."
DOMAINS=$(ssh_host "${A_HOSTIP}" "virsh list --all --name" 2>/dev/null | grep -v '^$' || true)
DOMAIN=$(awk -v n="${A_NAME}" 'index($0, n) { print; exit }' <<< "${DOMAINS}")
if [[ -z "${DOMAIN}" ]]; then
  echo "FATAL: no libvirt domain on ${A_HOST} matches '${A_NAME}'. Available:" >&2
  echo "${DOMAINS}" | sed 's/^/  /' >&2
  exit 3
fi
echo "  domain=${DOMAIN}"

# ---------- Check expect is available on the host ----------
ssh_host "${A_HOSTIP}" "command -v expect >/dev/null" \
  || { echo "FATAL: 'expect' not installed on ${A_HOST}. Run: apt install -y expect" >&2; exit 3; }

# ---------- Start tcpdump on both hosts ----------
HOSTS=("${A_HOSTIP}" "${B_HOSTIP}")
HOST_NAMES=("${A_HOST}" "${B_HOST}")

echo "[2/5] Starting tcpdump on both host underlays..."
TCPDUMP_PIDS=()
for i in 0 1; do
  HIP="${HOSTS[$i]}"
  ssh_host "${HIP}" "bash -c '
    rm -f /tmp/overlay-cap.txt /tmp/overlay-cap.pid
    nohup tcpdump -l -i ${VME_OVERLAY_INTERFACE} -nn -c 200 \"udp port 4789 or udp port 6081\" \
      > /tmp/overlay-cap.txt 2>&1 &
    echo \$! > /tmp/overlay-cap.pid
    sleep 0.3
    echo started PID=\$(cat /tmp/overlay-cap.pid) on \$(hostname)
  '" &
  TCPDUMP_PIDS+=($!)
done
FAILED=0
for pid in "${TCPDUMP_PIDS[@]}"; do
  wait "${pid}" || FAILED=$((FAILED+1))
done
[[ "${FAILED}" -gt 0 ]] && { echo "FATAL: tcpdump start failed on ${FAILED} host(s)" >&2; exit 3; }
sleep 2

# ---------- Build expect script locally, scp to host, run ----------
echo "[3/5] Logging into ${A_NAME} console via virsh on ${A_HOST}, running ping + arping..."

LOCAL_EXPECT=$(mktemp -t overlay-verify.XXXX.exp)
LOCAL_OUT=$(mktemp -t overlay-console.XXXX.txt)

cat > "${LOCAL_EXPECT}" <<'EXPECT_TEMPLATE'
#!/usr/bin/expect -f
# Template - placeholders are substituted by tutorial-overlay-verify.sh.
set timeout 90
log_user 1
set domain  "__DOMAIN__"
set pass    "__PASS__"
set target  "__TARGET_IP__"
set count   "__COUNT__"

spawn virsh console $domain
# Send a newline to wake the console (cloud-init may still be writing).
send "\r"
expect {
  -re {login:[^\r\n]*$}     { }
  -re {[\$#] $}             { send "exit\r"; exp_continue }
  timeout                   { send_user "\nTIMEOUT waiting for login\n"; exit 1 }
}
send "ubuntu\r"
expect {
  -re {[Pp]assword:}        { }
  timeout                   { send_user "\nTIMEOUT waiting for password prompt\n"; exit 1 }
}
send "$pass\r"
expect {
  -re {ubuntu@[^ ]+:[^ ]+[\$#] $}    { }
  -re {Login incorrect}              { send_user "\nLOGIN FAIL\n"; exit 1 }
  timeout                            { send_user "\nTIMEOUT after password\n"; exit 1 }
}
send "ip -4 -o addr show scope global\r"
expect -re {ubuntu@[^ ]+:[^ ]+[\$#] $}
send "IFACE=\$(ip -o -4 addr show scope global | head -1 | awk '{print \$2}'); echo IFACE=\$IFACE\r"
expect -re {ubuntu@[^ ]+:[^ ]+[\$#] $}
send "ping -c $count -W 2 $target; echo PING_EXIT=\$?\r"
expect {
  -re {PING_EXIT=([0-9]+)}  { }
  timeout                   { send_user "\nTIMEOUT ping\n"; exit 1 }
}
expect -re {ubuntu@[^ ]+:[^ ]+[\$#] $}
send "sudo arping -c $count -I \$IFACE $target 2>&1; echo ARPING_EXIT=\$?\r"
expect {
  -re {ARPING_EXIT=([0-9]+)}  { }
  timeout                     { send_user "\nTIMEOUT arping\n"; exit 1 }
}
expect -re {ubuntu@[^ ]+:[^ ]+[\$#] $}
send "echo ---DONE---\r"
expect -re {ubuntu@[^ ]+:[^ ]+[\$#] $}
# Exit virsh console with Ctrl+]
send "\035"
expect eof
EXPECT_TEMPLATE

# Substitute placeholders. Using `|` as sed delimiter — values are unlikely
# to contain it. The password could contain anything; sed-escape it.
PASS_ESC=$(printf '%s' "${VME_OVERLAY_TUTORIAL_PASS}" | sed 's/[|&]/\\&/g')
sed -i.bak \
  -e "s|__DOMAIN__|${DOMAIN}|" \
  -e "s|__PASS__|${PASS_ESC}|" \
  -e "s|__TARGET_IP__|${B_IP}|" \
  -e "s|__COUNT__|${VME_OVERLAY_PING_COUNT}|" \
  "${LOCAL_EXPECT}"
rm -f "${LOCAL_EXPECT}.bak"

# scp the script to the host and run it.
REMOTE_EXPECT="/tmp/overlay-verify.exp"
scp "${SSH_OPTS[@]}" "${LOCAL_EXPECT}" "${SSH_USER}@${A_HOSTIP}:${REMOTE_EXPECT}" >/dev/null
ssh_host "${A_HOSTIP}" "expect -f ${REMOTE_EXPECT}" > "${LOCAL_OUT}" 2>&1
EXPECT_RC=$?
ssh_host "${A_HOSTIP}" "rm -f ${REMOTE_EXPECT}" || true
rm -f "${LOCAL_EXPECT}"

echo "  expect exit=${EXPECT_RC}"
echo "  console transcript: ${LOCAL_OUT}"

# ---------- Stop tcpdump and fetch captures ----------
echo "[4/5] Stopping tcpdump and fetching captures..."
LOCAL_CAPS=()
for i in 0 1; do
  HIP="${HOSTS[$i]}"
  HNAME="${HOST_NAMES[$i]}"
  ssh_host "${HIP}" \
    "kill \$(cat /tmp/overlay-cap.pid 2>/dev/null) 2>/dev/null || true; sleep 0.5; sync" || true
  LCAP="${STATE_DIR}/overlay-cap-${HNAME}.txt"
  if scp "${SSH_OPTS[@]}" "${SSH_USER}@${HIP}:/tmp/overlay-cap.txt" "${LCAP}" >/dev/null 2>&1; then
    echo "  ${HNAME}: ${LCAP}"
  else
    echo "  ${HNAME}: WARN scp failed" >&2
    LCAP=""
  fi
  LOCAL_CAPS+=("${LCAP}")
done

# ---------- Assertions ----------
echo
echo "[5/5] Assertions"
echo "─────────────────────────────────────"

OVERALL=0

PING_EXIT=$(grep -oE 'PING_EXIT=[0-9]+' "${LOCAL_OUT}" | tail -1 | cut -d= -f2 || true)
PING_RX=$(grep -oE '[0-9]+ received' "${LOCAL_OUT}" | tail -1 | awk '{print $1}' || true)
if [[ "${PING_EXIT:-1}" == "0" && "${PING_RX:-0}" -gt 0 ]]; then
  echo "[PASS] ping ${A_NAME} -> ${B_IP}  (${PING_RX}/${VME_OVERLAY_PING_COUNT} received)"
else
  echo "[FAIL] ping ${A_NAME} -> ${B_IP}  (exit=${PING_EXIT:-?}, received=${PING_RX:-?})"
  OVERALL=1
fi

ARPING_EXIT=$(grep -oE 'ARPING_EXIT=[0-9]+' "${LOCAL_OUT}" | tail -1 | cut -d= -f2 || true)
ARPING_REPLY=$(grep -ciE '(Unicast reply|reply from)' "${LOCAL_OUT}" || true)
if [[ "${ARPING_EXIT:-1}" == "0" && "${ARPING_REPLY:-0}" -gt 0 ]]; then
  echo "[PASS] arping ${A_NAME} -> ${B_IP}  (${ARPING_REPLY} reply line(s) seen)"
else
  echo "[FAIL] arping ${A_NAME} -> ${B_IP}  (exit=${ARPING_EXIT:-?}, replies=${ARPING_REPLY:-0})"
  OVERALL=1
fi

ENCAP_HITS=0
ENCAP_HOST=""
for i in 0 1; do
  CAP="${LOCAL_CAPS[$i]}"
  [[ -z "${CAP}" || ! -f "${CAP}" ]] && continue
  HIT=$(grep -cE 'IP .* > .*\.(4789|6081):' "${CAP}" 2>/dev/null || echo 0)
  [[ "${HIT}" =~ ^[0-9]+$ ]] || HIT=0
  if [[ "${HIT}" -gt 0 ]]; then
    ENCAP_HITS=$((ENCAP_HITS + HIT))
    ENCAP_HOST="${HOST_NAMES[$i]}"
  fi
done
if [[ "${ENCAP_HITS}" -gt 0 ]]; then
  echo "[PASS] encap visible on ${ENCAP_HOST} ${VME_OVERLAY_INTERFACE} (${ENCAP_HITS} VXLAN/Geneve packets captured)"
else
  echo "[FAIL] no VXLAN/Geneve traffic captured on either underlay during test window"
  echo "       capture files: ${LOCAL_CAPS[*]}"
  OVERALL=1
fi

echo "─────────────────────────────────────"
if [[ "${OVERALL}" == "0" ]]; then
  echo "overlay tunnel verified — ping flowed through ${VME_OVERLAY_INTERFACE} encap on cross-host path"
else
  echo "verification FAILED — review ${LOCAL_OUT} and ${STATE_DIR}/overlay-cap-*.txt"
fi
exit "${OVERALL}"

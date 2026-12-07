#!/usr/bin/env bash
#
# Tutorial step 2/3: provision a single VM with one overlay-only NIC attached
# to the Morpheus Network created by tutorial-overlay-network-create.sh.
#
# Unlike scripts/provision-vm.sh this script does NOT touch IBM Cloud or
# VPC subnets — the overlay has no VPC representation. It also injects a
# cloud-init userData that sets the ubuntu user's password (so `virsh console`
# can log in) and writes a netplan for the static overlay IP.
#
# Run twice, once per host:
#   ./tutorial-overlay-vm-provision.sh --name vme-overlay-vm-01 --host bm-vme-01 --ip 192.168.50.10
#   ./tutorial-overlay-vm-provision.sh --name vme-overlay-vm-02 --host bm-vme-02 --ip 192.168.50.11
#
# Idempotent: if an instance with the same name already exists and is running,
# the script exits 0 after appending it to the state file (if missing).
#
# Required env vars:
#   VME_MGR_IP, VME_MGR_ADMIN_PASS, VME_UI_ADMIN_USER
#   VME_OVERLAY_TUTORIAL_PASS  — password for the ubuntu user inside the guest
#
# Optional env vars:
#   VME_OVERLAY_NETWORK_NAME   Default: Tutorial Overlay
#   VME_OVERLAY_CIDR_PREFIX    Default: 24
#   VME_OVERLAY_IMAGE_PATTERN  Default: Ubuntu 24.04 (substring match, stock catalog)
#   VME_OVERLAY_PLAN_CODE      Default: smallest KVM plan by maxMemory
#   VME_OVERLAY_DISK_GB        Default: 10
#   VME_KEY_NAME               Default: vme-key
#   VME_DATASTORE_NAME         Default: vme-datastore
#   VME_VM_BOOT_TIMEOUT        Default: 600

set -uo pipefail

usage() {
  cat <<EOF
Usage: $0 --name <vm-name> --host bm-vme-XX --ip <overlay-ip>

  --name <vm>           VM name (e.g. vme-overlay-vm-01)
  --host <host>         Morpheus host server name (bm-vme-01, bm-vme-02, ...)
  --ip   <ip>           Static IPv4 inside VME_OVERLAY_CIDR (e.g. 192.168.50.10)
  --plan <code-or-name> Override plan resolution
  --image <name>        Override image resolution (substring is fine)
  --disk <gb>           Override disk size (default 10)
  --dry-run             Print payload, do not POST
EOF
}

NAME=""; HOST=""; IP=""; PLAN_OVERRIDE=""; IMAGE_OVERRIDE=""; DISK=""; DRY_RUN=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)  usage; exit 0 ;;
    --name)     NAME="$2"; shift 2 ;;
    --host)     HOST="$2"; shift 2 ;;
    --ip)       IP="$2"; shift 2 ;;
    --plan)     PLAN_OVERRIDE="$2"; shift 2 ;;
    --image)    IMAGE_OVERRIDE="$2"; shift 2 ;;
    --disk)     DISK="$2"; shift 2 ;;
    --dry-run)  DRY_RUN=1; shift ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

for v in NAME HOST IP; do
  [[ -z "${!v}" ]] && { echo "FATAL: --${v,,} is required" >&2; usage >&2; exit 1; }
done

for tool in curl jq; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

require_var() { [ -n "${!1:-}" ] || { echo "FATAL: $1 must be set${2:+ ($2)}" >&2; exit 1; }; }
require_var VME_MGR_IP
require_var VME_MGR_ADMIN_PASS
require_var VME_OVERLAY_TUTORIAL_PASS "ubuntu user password for tutorial VMs"
: "${VME_UI_ADMIN_USER:=admin}"
: "${VME_OVERLAY_NETWORK_NAME:=Tutorial Overlay}"
: "${VME_OVERLAY_CIDR_PREFIX:=24}"
: "${VME_OVERLAY_IMAGE_PATTERN:=Ubuntu 24.04}"
: "${VME_KEY_NAME:=vme-key}"
: "${VME_DATASTORE_NAME:=vme-datastore}"
: "${VME_VM_BOOT_TIMEOUT:=600}"
: "${VME_BM_COUNT:=2}"
: "${DISK:=10}"
# Most modern guest OSes (Ubuntu 24.04 included) refuse layouts below 1 GB.
# Floor the default plan picker so it doesn't pick kvm-vm-512 and get rejected.
: "${VME_OVERLAY_MIN_RAM_BYTES:=1073741824}"

STATE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/artifacts"
STATE_FILE="${STATE_DIR}/tutorial-overlay-state.json"
mkdir -p "${STATE_DIR}"

API="https://${VME_MGR_IP}"
CURL=(curl -sS -k --max-time 30)

# ---------- Auth ----------
TOKEN=$("${CURL[@]}" -X POST \
  --data-urlencode "grant_type=password" --data-urlencode "scope=write" \
  --data-urlencode "client_id=morph-api" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" \
  "${API}/oauth/token" | jq -r '.access_token // empty')
[[ -z "${TOKEN}" ]] && { echo "FATAL: bearer-token auth failed" >&2; exit 2; }
AUTH=(-H "Authorization: Bearer ${TOKEN}")

# ---------- State helpers ----------
# State file shape:
#   {"network_name": "...", "vms": [{"name", "host_name", "host_ip", "instance_id", "ip"}, ...]}
state_init_if_missing() {
  if [[ ! -f "${STATE_FILE}" ]]; then
    jq -n --arg n "${VME_OVERLAY_NETWORK_NAME}" \
      '{network_name: $n, vms: []}' > "${STATE_FILE}"
  fi
}

state_upsert_vm() {
  local name="$1" host_name="$2" host_ip="$3" instance_id="$4" ip="$5"
  state_init_if_missing
  local tmp; tmp=$(mktemp)
  jq --arg n "${name}" --arg hn "${host_name}" --arg hip "${host_ip}" \
     --argjson iid "${instance_id}" --arg ip "${ip}" \
     '.vms = ((.vms | map(select(.name != $n))) +
              [{name: $n, host_name: $hn, host_ip: $hip, instance_id: $iid, ip: $ip}])' \
     "${STATE_FILE}" > "${tmp}" && mv "${tmp}" "${STATE_FILE}"
}

# ---------- Resolve host -> id + mgmt IP ----------
# sshHost is Morpheus's canonical management IP for KVM hosts (verified in
# artifacts/captures/*.json). Fall back to external/internal IP if absent.
HOSTS_JSON=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/servers?max=200" \
  | jq '[.servers[] | select(.computeServerType.code=="mvmHost")
        | {id, name, ip: (.sshHost // .externalIp // .internalIp // "")}]')
HOST_REC=$(jq --arg n "${HOST}" 'map(select(.name==$n)) | .[0] // empty' <<< "${HOSTS_JSON}")
[[ -z "${HOST_REC}" || "${HOST_REC}" == "null" ]] && {
  echo "FATAL: host '${HOST}' not in cluster. Known hosts:" >&2
  jq -r '.[] | "  \(.name) (id=\(.id), ip=\(.ip))"' <<< "${HOSTS_JSON}" >&2
  exit 3; }
HOST_ID=$(jq -r '.id' <<< "${HOST_REC}")
HOST_IP=$(jq -r '.ip' <<< "${HOST_REC}")
[[ -z "${HOST_IP}" || "${HOST_IP}" == "null" ]] && {
  echo "FATAL: Morpheus has no SSH/internal IP recorded for host '${HOST}'" >&2; exit 3; }
echo "Host: ${HOST} (id=${HOST_ID}) mgmt-ip=${HOST_IP}"

# ---------- Idempotency: instance already exists? ----------
EXISTING=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "phrase=${NAME}" -G "${API}/api/instances" \
  | jq --arg n "${NAME}" 'first(.instances[]? | select(.name==$n) | {id, status, statusMessage}) // empty')

if [[ -n "${EXISTING}" && "${EXISTING}" != "null" ]]; then
  EXISTING_ID=$(jq -r '.id' <<< "${EXISTING}")
  EXISTING_STATUS=$(jq -r '.status' <<< "${EXISTING}")
  case "${EXISTING_STATUS}" in
    running)
      echo "[OK] Instance '${NAME}' already running (id=${EXISTING_ID})"
      state_upsert_vm "${NAME}" "${HOST}" "${HOST_IP}" "${EXISTING_ID}" "${IP}"
      exit 0 ;;
    failed|error)
      echo "FATAL: instance '${NAME}' exists but is in '${EXISTING_STATUS}'. Run tutorial-overlay-cleanup.sh first." >&2
      jq '.' <<< "${EXISTING}" >&2
      exit 2 ;;
    provisioning|deploying|pending|stopped)
      echo "Instance '${NAME}' exists (id=${EXISTING_ID}, status=${EXISTING_STATUS}). Will poll."
      INSTANCE_ID="${EXISTING_ID}"
      ;;
    *)
      echo "Instance '${NAME}' exists with status=${EXISTING_STATUS}. Will poll."
      INSTANCE_ID="${EXISTING_ID}"
      ;;
  esac
fi

# ---------- Resolve network ----------
NET_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks?max=200" \
  | jq -r --arg n "${VME_OVERLAY_NETWORK_NAME}" \
      '.networks[]? | select(.name==$n) | .id' | head -1)
[[ -z "${NET_ID}" || "${NET_ID}" == "null" ]] && {
  echo "FATAL: Morpheus Network '${VME_OVERLAY_NETWORK_NAME}' not found." >&2
  echo "       Run scripts/tutorial-overlay-network-create.sh first." >&2
  exit 3; }
echo "Network: id=${NET_ID} name='${VME_OVERLAY_NETWORK_NAME}'"

if [[ -z "${INSTANCE_ID:-}" ]]; then

# ---------- Resolve image ----------
IMG_PATTERN="${IMAGE_OVERRIDE:-${VME_OVERLAY_IMAGE_PATTERN}}"
IMG_JSON=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "phrase=${IMG_PATTERN}" -G "${API}/api/virtual-images?max=200&filterType=All")
IMAGE_ID=$(jq -r --arg p "${IMG_PATTERN}" \
  '.virtualImages[]?
    | select((.name | test($p; "i")) and (.status=="Active" or .systemImage==true))
    | .id' <<< "${IMG_JSON}" | head -1)
IMAGE_NAME=$(jq -r --argjson id "${IMAGE_ID:-0}" '.virtualImages[]? | select(.id==$id) | .name' <<< "${IMG_JSON}" | head -1)
[[ -z "${IMAGE_ID}" || "${IMAGE_ID}" == "null" ]] && {
  echo "FATAL: no Virtual Image matching '${IMG_PATTERN}'. Try: scripts/provision-vm.sh --list-images" >&2
  exit 3; }
echo "Image: id=${IMAGE_ID} name='${IMAGE_NAME}'"

# ---------- Resolve plan ----------
PLANS_JSON=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/service-plans?max=200")
if [[ -n "${PLAN_OVERRIDE}" ]]; then
  PLAN_ID=$(jq -r --arg p "${PLAN_OVERRIDE}" \
    '.servicePlans[] | select(.provisionType.code=="kvm" and (.code==$p or .name==$p)) | .id' \
    <<< "${PLANS_JSON}" | head -1)
  PLAN_DESC="${PLAN_OVERRIDE}"
else
  # Smallest active KVM plan with at least VME_OVERLAY_MIN_RAM_BYTES of memory.
  PICK=$(jq --argjson min "${VME_OVERLAY_MIN_RAM_BYTES}" \
    '[.servicePlans[] | select(.provisionType.code=="kvm" and .active==true and (.maxMemory // 0) >= $min)] | sort_by(.maxMemory) | .[0]' \
    <<< "${PLANS_JSON}")
  PLAN_ID=$(jq -r '.id' <<< "${PICK}")
  PLAN_DESC=$(jq -r '"\(.code) (\(.maxMemory) bytes mem)"' <<< "${PICK}")
fi
[[ -z "${PLAN_ID}" || "${PLAN_ID}" == "null" ]] && {
  echo "FATAL: no KVM plan resolved (override='${PLAN_OVERRIDE}')." >&2
  exit 3; }
echo "Plan: id=${PLAN_ID} (${PLAN_DESC})"

# ---------- Resolve key pair ----------
KEY_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/key-pairs?max=200" \
  | jq -r --arg n "${VME_KEY_NAME}" '.keyPairs[]? | select(.name==$n) | .id' | head -1)
[[ -z "${KEY_ID}" || "${KEY_ID}" == "null" ]] && {
  echo "FATAL: key pair '${VME_KEY_NAME}' not found in Morpheus" >&2
  exit 3; }

# ---------- Resolve datastore ----------
DATASTORE_ID=$("${CURL[@]}" "${AUTH[@]}" \
  "${API}/api/clusters/${HOST_ID}/datastores" 2>/dev/null \
  | jq -r --arg n "${VME_DATASTORE_NAME}" '.datastores[]? | select(.name==$n) | .id' | head -1)
if [[ -z "${DATASTORE_ID}" || "${DATASTORE_ID}" == "null" ]]; then
  CLUSTER_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/servers/${HOST_ID}" \
    | jq -r '.server.serverGroup.id // empty')
  if [[ -n "${CLUSTER_ID}" ]]; then
    DATASTORE_ID=$("${CURL[@]}" "${AUTH[@]}" \
      "${API}/api/clusters/${CLUSTER_ID}/datastores" 2>/dev/null \
      | jq -r --arg n "${VME_DATASTORE_NAME}" '.datastores[]? | select(.name==$n) | .id' | head -1)
  fi
fi
[[ -z "${DATASTORE_ID}" || "${DATASTORE_ID}" == "null" ]] && {
  echo "FATAL: datastore '${VME_DATASTORE_NAME}' not found on cluster" >&2; exit 3; }
echo "Datastore: id=${DATASTORE_ID}"

# ---------- Resolve instance type + layout from image's osType ----------
IMG_DETAIL=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/virtual-images/${IMAGE_ID}")
OS_TYPE_CODE=$(jq -r '.virtualImage.osType.code // empty' <<< "${IMG_DETAIL}")
OS_VERSION=$(jq -r '.virtualImage.osType.osVersion // empty' <<< "${IMG_DETAIL}")
OS_FAMILY=$(awk -F. '{print tolower($1)}' <<< "${OS_TYPE_CODE}")
case "${OS_FAMILY}" in
  ubuntu)        INSTANCE_TYPE_CODE="ubuntu" ;;
  cent|centos)   INSTANCE_TYPE_CODE="centos" ;;
  oracle)        INSTANCE_TYPE_CODE="oraclelinux" ;;
  rocky|rhel|almalinux|debian|fedora|suse|opensuse)
                 INSTANCE_TYPE_CODE="${OS_FAMILY}" ;;
  *) echo "FATAL: unsupported image OS family '${OS_FAMILY}' (code=${OS_TYPE_CODE})" >&2; exit 3 ;;
esac

INSTANCE_TYPE_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "code=${INSTANCE_TYPE_CODE}" -G "${API}/api/instance-types" \
  | jq -r --arg c "${INSTANCE_TYPE_CODE}" \
      '.instanceTypes[]? | select(.code==$c) | .id' | head -1)
[[ -z "${INSTANCE_TYPE_ID}" || "${INSTANCE_TYPE_ID}" == "null" ]] && {
  echo "FATAL: instanceType code='${INSTANCE_TYPE_CODE}' not found" >&2; exit 3; }

LAYOUTS_JSON=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "groupId=1" --data-urlencode "cloudId=1" \
  --data-urlencode "instanceTypeId=${INSTANCE_TYPE_ID}" \
  -G "${API}/api/options/layoutsForCloud")
LAYOUT_ID=$(jq -r --arg v "${OS_VERSION}" \
  '[.data[]? | select(.version != null and (.version == $v or (.version | startswith($v + "-")) or (.version | startswith($v + "."))))]
   | sort_by(.value) | last | .value // empty' <<< "${LAYOUTS_JSON}")
LAYOUT_CODE=$(jq -r --argjson lid "${LAYOUT_ID:-0}" \
  '.data[]? | select(.value==$lid) | (.layoutCode // .code // .name)' <<< "${LAYOUTS_JSON}")
[[ -z "${LAYOUT_ID}" || "${LAYOUT_ID}" == "null" ]] && {
  echo "FATAL: no layout for instanceTypeId=${INSTANCE_TYPE_ID} matching version=${OS_VERSION}" >&2
  jq '.data[]? | {id: .value, name, version}' <<< "${LAYOUTS_JSON}" >&2
  exit 3; }
echo "InstanceType: id=${INSTANCE_TYPE_ID} code=${INSTANCE_TYPE_CODE} layout=${LAYOUT_ID}/${LAYOUT_CODE}"

# ---------- Build cloud-init userData ----------
# Static IP via netplan, ubuntu user password via chpasswd, serial console
# explicitly enabled (default-on for Ubuntu cloud images but be defensive).
# Netplan matches NIC by glob 'e*' so it works whether the first NIC is
# ens3, enp1s0, eth0, etc.
USER_DATA=$(cat <<EOF
#cloud-config
hostname: ${NAME}
chpasswd:
  expire: false
  users:
    - name: ubuntu
      password: ${VME_OVERLAY_TUTORIAL_PASS}
      type: text
ssh_pwauth: false
package_update: false
write_files:
  - path: /etc/netplan/60-overlay.yaml
    permissions: '0600'
    content: |
      network:
        version: 2
        ethernets:
          overlay:
            match:
              name: "e*"
            addresses: [${IP}/${VME_OVERLAY_CIDR_PREFIX}]
            dhcp4: false
            dhcp6: false
runcmd:
  - [chmod, '0600', /etc/netplan/60-overlay.yaml]
  - [netplan, apply]
  - [bash, -c, "systemctl enable --now serial-getty@ttyS0.service 2>/dev/null || true"]
  - [bash, -c, "apt-get install -y iputils-arping 2>/dev/null || true"]
EOF
)

# ---------- Build instance payload ----------
CONFIG_BLOCK=$(jq -nc \
  --argjson hid "${HOST_ID}" \
  --arg userData "${USER_DATA}" \
  '{kvmHostId: $hid, createUser: false, userData: $userData}')

INSTANCE_PAYLOAD=$(jq -nc \
  --arg     name       "${NAME}" \
  --arg     itCode     "${INSTANCE_TYPE_CODE}" \
  --argjson layoutId   "${LAYOUT_ID}" \
  --arg     layoutCode "${LAYOUT_CODE}" \
  --argjson planId     "${PLAN_ID}" \
  --argjson imageId    "${IMAGE_ID}" \
  --argjson keyId      "${KEY_ID}" \
  --argjson disk       "${DISK}" \
  --argjson dsId       "${DATASTORE_ID}" \
  --argjson netId      "${NET_ID}" \
  --arg     ip         "${IP}" \
  --argjson config     "${CONFIG_BLOCK}" \
  '{
    zoneId: 1,
    instance: {
      name: $name,
      cloud: {id: 1},
      site:  {id: 1},
      type:  $itCode,
      instanceType: {code: $itCode},
      layout: {id: $layoutId, code: $layoutCode},
      plan:   {id: $planId},
      virtualImage: {id: $imageId},
      keyPair: {id: $keyId}
    },
    volumes: [
      {rootVolume: true, sizeGB: $disk, datastoreId: $dsId}
    ],
    networkInterfaces: [
      {network: {id: $netId}, ipAddress: $ip, ipMode: "static"}
    ],
    config: $config
  }')

if (( DRY_RUN )); then
  echo "DRY RUN: would POST ${API}/api/instances"
  jq '.' <<< "${INSTANCE_PAYLOAD}"
  exit 0
fi

# ---------- POST /api/instances ----------
echo "POST ${API}/api/instances ..."
RESP=$("${CURL[@]}" "${AUTH[@]}" -X POST \
  -H "Content-Type: application/json" -d "${INSTANCE_PAYLOAD}" \
  -w "\n__HTTP:%{http_code}" \
  "${API}/api/instances")
HTTP=$(grep -oE '__HTTP:[0-9]+' <<< "${RESP}" | cut -d: -f2)
BODY=${RESP%__HTTP:*}
SUCCESS=$(jq -r '.success // false' <<< "${BODY}" 2>/dev/null)
INSTANCE_ID=$(jq -r '.instance.id // empty' <<< "${BODY}" 2>/dev/null)

if [[ "${HTTP}" != "200" || "${SUCCESS}" != "true" || -z "${INSTANCE_ID}" ]]; then
  echo "FATAL: /api/instances rejected (HTTP ${HTTP})" >&2
  jq '.' <<< "${BODY}" >&2 2>/dev/null || echo "${BODY:0:1500}" >&2
  exit 2
fi
echo "Instance accepted: id=${INSTANCE_ID}"

fi

# ---------- Poll for VM up ----------
# instance.status="running" requires the Morpheus agent inside the guest to
# call home. With an overlay-only NIC the guest cannot reach the Manager, so
# instance.status stays "provisioning" forever even when the VM is happily
# running on the host. Use server.status="provisioned" + powerState="on" as
# the canonical "VM is up on the hypervisor" signal.
echo "Waiting for VM up (up to ${VME_VM_BOOT_TIMEOUT}s)..."
DEADLINE=$(( $(date +%s) + VME_VM_BOOT_TIMEOUT ))
i=0
while [[ $(date +%s) -lt $DEADLINE ]]; do
  i=$((i+1))
  INFO=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/instances/${INSTANCE_ID}")
  ISTATUS=$(jq -r '.instance.status // ""' <<< "${INFO}")
  ISTATUS_MSG=$(jq -r '.instance.statusMessage // ""' <<< "${INFO}")
  SID=$(jq -r '.instance.servers[0]? // empty' <<< "${INFO}")
  if [[ -n "${SID}" ]]; then
    SINFO=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/servers/${SID}")
    SSTATUS=$(jq -r '.server.status // ""' <<< "${SINFO}")
    PSTATE=$(jq -r '.server.powerState // ""' <<< "${SINFO}")
  else
    SSTATUS=""; PSTATE=""
  fi
  printf "[%3d] instance=%-12s server=%-12s power=%-4s %s\n" \
    "$i" "${ISTATUS}" "${SSTATUS}" "${PSTATE}" "${ISTATUS_MSG}"
  case "${ISTATUS}" in
    failed|error)
      echo "FATAL: instance entered '${ISTATUS}' — ${ISTATUS_MSG}" >&2
      exit 2 ;;
  esac
  if [[ "${ISTATUS}" == "running" ]] || \
     ( [[ "${SSTATUS}" == "provisioned" ]] && [[ "${PSTATE}" == "on" ]] ); then
    state_upsert_vm "${NAME}" "${HOST}" "${HOST_IP}" "${INSTANCE_ID}" "${IP}"
    echo "Instance '${NAME}' up: id=${INSTANCE_ID} server=${SID} host=${HOST} overlay-ip=${IP}"
    [[ "${ISTATUS}" != "running" ]] && \
      echo "(note: instance.status=${ISTATUS} — agent unreachable on overlay-only NIC; VM is up on hypervisor)"
    echo "State updated: ${STATE_FILE}"
    exit 0
  fi
  sleep 10
done

echo "WARN: VM did not reach 'up' within ${VME_VM_BOOT_TIMEOUT}s" >&2
exit 4

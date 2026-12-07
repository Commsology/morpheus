#!/usr/bin/env bash
#
# Day-2: provisions a single VM end-to-end (VPC VLAN child VNI + Morpheus
# Instance + DNS).

set -uo pipefail

usage() {
  cat <<EOF
Usage: $0 --name <vm> --tier prod|dev|dmz \\
          --plan <name-or-code> --disk <gb> --image <name> \\
          [--ssh-key <path>] [--user-data <file>] \\
          [--host bm-vme-01|bm-vme-02|auto] \\
          [--mac-mode pin|float] [--dns-register|--no-dns-register] \\
          [--reconcile] [--dry-run]

  $0 --list-plans      Print KVM service plans and exit
  $0 --list-images     Print registered Virtual Images and exit
EOF
}

NAME=""; TIER=""; PLAN=""; DISK=""; IMAGE=""
SSH_KEY=""; USER_DATA=""; HOST="auto"
MAC_MODE="float"; DNS_REGISTER=1
RECONCILE=0; DRY_RUN=0
LIST_PLANS=0; LIST_IMAGES=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)         usage; exit 0 ;;
    --name)            NAME="$2"; shift 2 ;;
    --tier)            TIER="$2"; shift 2 ;;
    --plan)            PLAN="$2"; shift 2 ;;
    --disk)            DISK="$2"; shift 2 ;;
    --image)           IMAGE="$2"; shift 2 ;;
    --ssh-key)         SSH_KEY="$2"; shift 2 ;;
    --user-data)       USER_DATA="$2"; shift 2 ;;
    --host)            HOST="$2"; shift 2 ;;
    --mac-mode)        MAC_MODE="$2"; shift 2 ;;
    --dns-register)    DNS_REGISTER=1; shift ;;
    --no-dns-register) DNS_REGISTER=0; shift ;;
    --reconcile)       RECONCILE=1; shift ;;
    --dry-run)         DRY_RUN=1; shift ;;
    --list-plans)      LIST_PLANS=1; shift ;;
    --list-images)     LIST_IMAGES=1; shift ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

for tool in curl jq ibmcloud; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

require_var() { [ -n "${!1:-}" ] || { echo "FATAL: $1 must be set${2:+ ($2)}" >&2; exit 1; }; }
require_var IC_API_KEY
require_var VME_MGR_IP
require_var VME_MGR_ADMIN_PASS
: "${VME_UI_ADMIN_USER:=admin}"
: "${VME_REGION:=eu-de}"
: "${VME_ZONE:=eu-de-2}"
: "${VME_RG:=vme-lab-rg}"
: "${VME_VPC_NAME:=vme-vpc}"
: "${VME_CLUSTER_NAME:=vme-cluster}"
: "${VME_DEFAULT_SSH_PUBKEY:=${HOME}/.ssh/vme_ed25519.pub}"
: "${VME_DNS_ZONE_FWD:=vme.lab}"
: "${VME_DNS_ZONE_REV:=10.10.in-addr.arpa}"
: "${VME_PARENT_VNI_WORKLOAD:=pci3-workload}"
: "${VME_VM_BOOT_TIMEOUT:=900}"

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

# ---------- --list-plans ----------
if (( LIST_PLANS )); then
  echo "KVM service plans available for provisioning:"
  printf "  %-5s %-22s %s\n" "id" "code" "name"
  "${CURL[@]}" "${AUTH[@]}" "${API}/api/service-plans?max=200" \
    | jq -r '.servicePlans[] | select(.provisionType.code=="kvm") | "\(.id)\t\(.code)\t\(.name)"' \
    | awk -F'\t' '{ printf "  %-5s %-22s %s\n", $1, $2, $3 }'
  exit 0
fi

# ---------- --list-images ----------
if (( LIST_IMAGES )); then
  echo "Registered Virtual Images:"
  printf "  %-5s %-30s %-12s %s\n" "id" "name" "status" "storage"
  "${CURL[@]}" "${AUTH[@]}" "${API}/api/virtual-images?max=200" \
    | jq -r '.virtualImages[] | "\(.id)\t\(.name)\t\(.status)\t\(.storageProvider.name // "<none>")"' \
    | awk -F'\t' '{ printf "  %-5s %-30s %-12s %s\n", $1, $2, $3, $4 }'
  exit 0
fi

# ---------- Required args (provisioning mode) ----------
for v in NAME TIER PLAN DISK IMAGE; do
  [[ -z "${!v}" ]] && { echo "FATAL: --${v,,} is required" >&2; usage >&2; exit 1; }
done

[[ "${TIER}" =~ ^(prod|dev|dmz)$ ]] || { echo "FATAL: --tier must be prod|dev|dmz" >&2; exit 1; }
[[ "${MAC_MODE}" =~ ^(pin|float)$ ]] || { echo "FATAL: --mac-mode must be pin|float" >&2; exit 1; }

[[ -z "${SSH_KEY}" ]] && SSH_KEY="${VME_DEFAULT_SSH_PUBKEY}"
[[ ! -f "${SSH_KEY}" ]] && { echo "FATAL: SSH public key not found: ${SSH_KEY}" >&2; exit 1; }
SSH_KEY_CONTENT=$(cat "${SSH_KEY}")

# ---------- Tier metadata ----------
case "${TIER}" in
  prod) VLAN=100; CIDR="10.10.40.0/24"; GATEWAY="10.10.40.1" ;;
  dev)  VLAN=200; CIDR="10.10.50.0/24"; GATEWAY="10.10.50.1" ;;
  dmz)  VLAN=300; CIDR="10.10.60.0/24"; GATEWAY="10.10.60.1" ;;
esac

# Resolve the Morpheus network record for this VLAN.
#
# Morpheus auto-creates one ovsPortGroup network per VLAN listed in
# `config.computeVlans` at cluster-create time, named "Compute VLAN <N>"
# (e.g. "Compute VLAN 100") with vlanId set. That's the canonical record
# to attach a tenant VM to. The earlier "net-prod" / "net-dev" / "net-dmz"
# ovsBridge records from prior project iterations were stub records
# (config:null, vlanId:null, no router binding) — those were orphaned and
# cleaned up 2026-05-27.
NET_NAME="Compute VLAN ${VLAN}"
NET_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks?max=100" \
  | jq -r --arg n "${NET_NAME}" --argjson v "${VLAN}" \
      '.networks[]? | select(.name==$n and .vlanId==$v) | .id' | head -1)

[[ -z "${NET_ID}" || "${NET_ID}" == "null" ]] && {
  echo "FATAL: Morpheus network '${NET_NAME}' (vlanId=${VLAN}) not found." >&2
  echo "       Cluster must have been created with config.computeVlans" >&2
  echo "       containing ${VLAN}; see scripts/create-hvm-cluster.sh." >&2
  exit 3; }

# Morpheus auto-creates the "Compute VLAN N" networks at cluster-create with
# cidr/gateway/dns all null. The cloud-init template uses those fields to
# generate the guest's network-config; if they are null, the VM boots with an
# IP only — no default route, no DNS — and ARPs for every off-link address
# until something injects a route. Idempotent PUT here populates the fields
# from the tier table above, so this script is self-sufficient and re-running
# on an already-populated network is a no-op.
: "${VME_DNS_PRIMARY:=161.26.0.10}"
: "${VME_DNS_SECONDARY:=161.26.0.11}"
NET_CIDR_LIVE=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks/${NET_ID}" \
  | jq -r '.network.cidr // empty')
if [[ -z "${NET_CIDR_LIVE}" ]]; then
  echo "Populating Morpheus network ${NET_NAME} with cidr/gateway/dns..."
  PUT_RESP=$("${CURL[@]}" -X PUT "${AUTH[@]}" -H "Content-Type: application/json" \
    -d "$(jq -nc --arg cidr "${CIDR}" --arg gw "${GATEWAY}" \
      --arg dns1 "${VME_DNS_PRIMARY}" --arg dns2 "${VME_DNS_SECONDARY}" \
      '{network: {cidr: $cidr, gateway: $gw, dnsPrimary: $dns1, dnsSecondary: $dns2}}')" \
    "${API}/api/networks/${NET_ID}")
  if [[ "$(jq -r '.success' <<< "${PUT_RESP}")" != "true" ]]; then
    echo "FATAL: failed to populate network ${NET_ID} metadata. Response:" >&2
    jq . <<< "${PUT_RESP}" >&2; exit 2
  fi
fi

VPC_SUBNET_NAME="vme-subnet-${TIER}"
echo "Tier: ${TIER}  vlan=${VLAN}  cidr=${CIDR}  morpheusNet=${NET_ID}  vpcSubnet=${VPC_SUBNET_NAME}"

# ---------- Image resolution ----------
# Match by name. Active user-uploaded images (our register-image.sh pattern)
# AND systemImage:true stock catalog entries (which lack a status field but
# get qcow2 content fetched on demand from Morpheus's internal source).
IMAGE_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "phrase=${IMAGE}" -G "${API}/api/virtual-images?filterType=All" \
  | jq -r --arg n "${IMAGE}" \
      '.virtualImages[]? | select(.name==$n and (.status=="Active" or .systemImage==true)) | .id' | head -1)

[[ -z "${IMAGE_ID}" || "${IMAGE_ID}" == "null" ]] && {
  echo "FATAL: Virtual Image '${IMAGE}' not found. Run: $0 --list-images" >&2
  exit 3
}
echo "Image: id=${IMAGE_ID} name=${IMAGE}"

# ---------- Plan resolution ----------
PLAN_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/service-plans?max=200" \
  | jq -r --arg p "${PLAN}" '.servicePlans[]
      | select(.provisionType.code=="kvm" and (.code==$p or .name==$p))
      | .id' | head -1)

[[ -z "${PLAN_ID}" || "${PLAN_ID}" == "null" ]] && {
  echo "FATAL: KVM service plan '${PLAN}' not found. Run: $0 --list-plans" >&2
  exit 3
}
echo "Plan: id=${PLAN_ID} requested=${PLAN}"

# ---------- Morpheus key-pair resolution ----------
# The right Morpheus field for instance create is `instance.keyPair.id`
# (referring to an uploaded key-pair record), NOT `config.sshKey` with raw
# content. Verified live 2026-05-27: sending config.sshKey:"ssh-ed25519 …"
# stored the string on the instance record but did NOT inject the key into
# the guest's authorized_keys at cloud-init time. keyPair.id is the spec-
# compliant path used by every Morpheus-managed hypervisor (AWS / vCenter / HVM).
: "${VME_KEY_NAME:=vme-key}"
KEY_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/key-pairs?max=200" \
  | jq -r --arg n "${VME_KEY_NAME}" '.keyPairs[]? | select(.name==$n) | .id' | head -1)
[[ -z "${KEY_ID}" || "${KEY_ID}" == "null" ]] && {
  echo "FATAL: Morpheus key-pair '${VME_KEY_NAME}' not found." >&2
  echo "       Upload it via scripts/create-hvm-cluster.sh or the UI." >&2
  exit 3; }
echo "Key pair:       id=${KEY_ID} name=${VME_KEY_NAME}"

# ---------- IBM Cloud auth + host pick ----------
ibmcloud login --apikey "${IC_API_KEY}" -r "${VME_REGION}" -g "${VME_RG}" -q >/dev/null \
  || { echo "FATAL: ibmcloud login failed" >&2; exit 2; }

HOSTS_JSON=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/servers?max=200" \
  | jq '[.servers[] | select(.computeServerType.code=="mvmHost") | {id, name}]')

[[ "$(jq 'length' <<< "${HOSTS_JSON}")" -eq 0 ]] && {
  echo "FATAL: no mvmHost servers found in cluster" >&2; exit 3; }

if [[ "${HOST}" == "auto" ]]; then
  ALL_INST=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/instances?max=500")
  # Q-1 correction: .containers[] is an array of integer IDs (not nested objects)
  # in this Morpheus version, so use .servers[]? from the instance, which
  # holds the host server IDs the instance's VMs live on.
  PICK=$(jq --argjson hosts "${HOSTS_JSON}" '
    . as $inst | $hosts | map(. as $h | {
      id: $h.id, name: $h.name,
      vms: ($inst.instances // [] | map(select(.servers[]? == $h.id)) | length)
    }) | sort_by(.vms, .id) | .[0]' <<< "${ALL_INST}")
  HOST_ID=$(jq -r '.id' <<< "${PICK}")
  HOST_NAME=$(jq -r '.name' <<< "${PICK}")
  echo "Host (auto): ${HOST_NAME} (id=${HOST_ID})"
else
  HOST_NAME="${HOST}"
  HOST_ID=$(jq -r --arg n "${HOST_NAME}" '.[] | select(.name==$n) | .id' <<< "${HOSTS_JSON}")
  [[ -z "${HOST_ID}" || "${HOST_ID}" == "null" ]] && {
    echo "FATAL: host '${HOST_NAME}' not in cluster" >&2; exit 3; }
  echo "Host (explicit): ${HOST_NAME} (id=${HOST_ID})"
fi

# ---------- Ensure VLAN allowed on parent VNIs (both hosts, for allow_to_float) ----------
for h in $(jq -r '.[].name' <<< "${HOSTS_JSON}"); do
  PARENT_JSON=$(ibmcloud is bare-metal-server-network-attachments "${h}" --output json 2>/dev/null)
  PARENT_EXISTS=$(jq -r --arg pn "${VME_PARENT_VNI_WORKLOAD}" \
    '[.[] | select(.name==$pn)] | length' <<< "${PARENT_JSON}")
  if [[ "${PARENT_EXISTS}" == "0" ]]; then
    echo "FATAL: host '${h}' has no '${VME_PARENT_VNI_WORKLOAD}' parent attachment." >&2
    echo "       Run scripts/add-hvm-host.sh '${h}' first, or check host is fully provisioned." >&2
    exit 4
  fi
  ALLOWED=$(jq -r --arg pn "${VME_PARENT_VNI_WORKLOAD}" \
    '.[] | select(.name==$pn) | .allowed_vlans // [] | join(" ")' <<< "${PARENT_JSON}")
  if [[ " ${ALLOWED} " != *" ${VLAN} "* ]]; then
    echo "Adding VLAN ${VLAN} to ${h}/${VME_PARENT_VNI_WORKLOAD}..."
    NEW_LIST="${ALLOWED// /,}${ALLOWED:+,}${VLAN}"
    if (( ! DRY_RUN )); then
      ibmcloud is bare-metal-server-network-attachment-update "${h}" "${VME_PARENT_VNI_WORKLOAD}" \
        --allowed-vlans "${NEW_LIST}" >/dev/null \
        || { echo "FATAL: allow-vlan update failed on ${h}" >&2; exit 4; }
    fi
  fi
done

# ---------- VPC VLAN child VNI ----------
VNI_NAME="pci3-vlan${VLAN}-${NAME}"

EXISTING_VNI=$(ibmcloud is bare-metal-server-network-attachments "${HOST_NAME}" --output json 2>/dev/null \
  | jq -r --arg n "${VNI_NAME}" '.[] | select(.name==$n) | .virtual_network_interface.id')

if [[ -n "${EXISTING_VNI}" && "${EXISTING_VNI}" != "null" ]]; then
  echo "VPC VNI ${VNI_NAME} already exists (id=${EXISTING_VNI}) — reusing"
  VNI_ID="${EXISTING_VNI}"
else
  if (( DRY_RUN )); then
    echo "DRY: would create VPC VLAN child VNI ${VNI_NAME} on ${HOST_NAME}"
    VNI_ID="DRY"
  else
    echo "Creating VPC VLAN child VNI ${VNI_NAME} on ${HOST_NAME}..."
    SUBNET_ID=$(ibmcloud is subnet "${VPC_SUBNET_NAME}" --output json | jq -r '.id')
    [[ -z "${SUBNET_ID}" || "${SUBNET_ID}" == "null" ]] && {
      echo "FATAL: VPC subnet '${VPC_SUBNET_NAME}' not found" >&2; exit 4; }
    # Resolve workload SG by name so tenant VMs get the right ingress/egress
    # rules at create time instead of inheriting vme-sg-vpc-baseline (which
    # only admits intra-baseline traffic and breaks operator + Manager reach).
    : "${VME_SG_WORKLOAD_NAME:=vme-sg-workload}"
    SG_WORKLOAD_ID=$(ibmcloud is security-groups --output json | \
      jq -r --arg n "${VME_SG_WORKLOAD_NAME}" '.[] | select(.name==$n) | .id')
    [[ -z "${SG_WORKLOAD_ID}" || "${SG_WORKLOAD_ID}" == "null" ]] && {
      echo "FATAL: security group '${VME_SG_WORKLOAD_NAME}' not found" >&2; exit 4; }
    ATTACH_JSON=$(ibmcloud is bare-metal-server-network-attachment-create \
      "${HOST_NAME}" \
      --interface-type vlan \
      --vlan "${VLAN}" \
      --vni-subnet "${SUBNET_ID}" \
      --vni-ais false \
      --vni-auto-delete true \
      --vni-name "${VNI_NAME}" \
      --vni-sgs "${SG_WORKLOAD_ID}" \
      --allow-to-float true \
      --name "${VNI_NAME}" \
      --output json) \
      || { echo "FATAL: VPC VNI create failed" >&2; exit 4; }
    VNI_ID=$(jq -r '.virtual_network_interface.id' <<< "${ATTACH_JSON}")
    echo "  created VNI id=${VNI_ID}  sg=${VME_SG_WORKLOAD_NAME}"
  fi
fi

# ---------- Capture RIP + MAC ----------
if (( DRY_RUN )); then
  # Synthetic dry-run placeholder using the tier's network base
  VM_IP="${CIDR%.0/*}.42"
  VM_MAC="02:00:dr:y0:00:00"
else
  VNI_JSON=$(ibmcloud is virtual-network-interface "${VNI_ID}" --output json)
  VM_IP=$(jq -r '.ips[0].address' <<< "${VNI_JSON}")
  VM_MAC=$(jq -r '.mac_address' <<< "${VNI_JSON}")
fi
echo "Network identity: ip=${VM_IP} mac=${VM_MAC}"

# ---------- DNS register ----------
if (( DNS_REGISTER )) && (( ! DRY_RUN )); then
  FQDN="${NAME}.${VME_DNS_ZONE_FWD}"
  REV_LAST=$(awk -F. '{print $4}' <<< "${VM_IP}")
  REV_MID=$(awk -F. '{print $3}' <<< "${VM_IP}")

  # 2a. Morpheus internal DNS (Network Domain id=1, vme.lab)
  for kind in '"recordType":"A","name":"'"${NAME}"'","content":"'"${VM_IP}"'"' \
              '"recordType":"PTR","name":"'"${REV_LAST}.${REV_MID}"'","content":"'"${FQDN}"'"'; do
    RESP=$("${CURL[@]}" "${AUTH[@]}" -X POST -H "Content-Type: application/json" \
      -d "{\"networkDomainRecord\":{${kind}}}" \
      -w "\n__HTTP:%{http_code}" \
      "${API}/api/networks/domains/1/records")
    HTTP=$(grep -oE '__HTTP:[0-9]+' <<< "${RESP}" | cut -d: -f2)
    BODY=${RESP%__HTTP:*}
    if [[ "${HTTP}" == "200" ]]; then
      jq -r '"Morpheus DNS: \(.success // false)  \(.msg // .networkDomainRecord.name // "")"' <<< "${BODY}"
    else
      echo "WARN: Morpheus DNS POST returned HTTP ${HTTP} (non-fatal)"
    fi
  done

  # 2b. VPC DNS Services (private zone the VPNaaS resolver uses)
  if [[ -z "${VME_DNS_INSTANCE_ID:-}" ]]; then
    echo "WARN: VME_DNS_INSTANCE_ID not set — skipping VPC DNS register (non-fatal)"
  else
    ZONES_JSON=$(ibmcloud dns zones -i "${VME_DNS_INSTANCE_ID}" --output json 2>&1)
    if [[ "${ZONES_JSON}" != \[* ]]; then
      echo "WARN: 'ibmcloud dns zones' failed — skipping VPC DNS register (non-fatal): ${ZONES_JSON:0:200}"
    else
      ZONE_FWD_ID=$(jq -r --arg z "${VME_DNS_ZONE_FWD}" '.[] | select(.name==$z) | .id' <<< "${ZONES_JSON}")
      ZONE_REV_ID=$(jq -r --arg z "${VME_DNS_ZONE_REV}" '.[] | select(.name==$z) | .id' <<< "${ZONES_JSON}")

      if [[ -n "${ZONE_FWD_ID}" ]]; then
        if RESP=$(ibmcloud dns resource-record-create "${ZONE_FWD_ID}" \
            --type A --name "${NAME}" --ipv4 "${VM_IP}" \
            -i "${VME_DNS_INSTANCE_ID}" --output json 2>&1); then
          jq -r '"VPC DNS A: \(.name) → \(.rdata.ip)"' <<< "${RESP}"
        else
          echo "WARN: VPC DNS A record create failed (non-fatal): ${RESP:0:200}"
        fi
      else
        echo "WARN: VPC DNS forward zone '${VME_DNS_ZONE_FWD}' not found (non-fatal)"
      fi

      if [[ -n "${ZONE_REV_ID}" ]]; then
        if RESP=$(ibmcloud dns resource-record-create "${ZONE_REV_ID}" \
            --type PTR --name "${REV_LAST}.${REV_MID}" --ptrdname "${FQDN}" \
            -i "${VME_DNS_INSTANCE_ID}" --output json 2>&1); then
          jq -r '"VPC DNS PTR: \(.name) → \(.rdata.ptrdname)"' <<< "${RESP}"
        else
          echo "WARN: VPC DNS PTR record create failed (non-fatal): ${RESP:0:200}"
        fi
      else
        echo "WARN: VPC DNS reverse zone '${VME_DNS_ZONE_REV}' not found — skipping PTR (non-fatal)"
      fi
    fi
  fi
fi

# ============================================================
# Phase 2 — Create the Morpheus instance
# ============================================================
#
# Body shape and runtime-resolution algorithm — key constraints:
#
#   - `instance.instanceType.code` and `instance.layout.id` are tightly coupled
#     (layout binds to one instanceType). We resolve both at runtime from the
#     virtual image's osType.
#   - `config.kvmHostId` pins the VM to a specific host. The HOST_ID we used
#     to create the VPC VLAN child VNI in Phase 1 must match.
#   - `networkInterfaces[].ipAddress` + `ipMode:"static"` makes Morpheus push
#     the IP into the libvirt domain XML as a fixed binding.
#   - `containers` in the response is an array of integer ids on this Morpheus
#     version. To get host placement back, read `/api/servers/{id}` from the
#     `servers` array, not `containers[].server`.

if (( DRY_RUN )); then
  echo "DRY: skipping Morpheus instance create"
  exit 0
fi

# ---------- SSH public key ----------
: "${SSH_KEY:=${VME_DEFAULT_SSH_PUBKEY}}"
[[ -r "${SSH_KEY}" ]] || {
  echo "FATAL: SSH public key not readable: ${SSH_KEY}" >&2; exit 1; }
SSH_PUBKEY=$(cat "${SSH_KEY}")

# ---------- User-data (optional) ----------
USER_DATA_CONTENT=""
if [[ -n "${USER_DATA}" ]]; then
  [[ -r "${USER_DATA}" ]] || {
    echo "FATAL: user-data file not readable: ${USER_DATA}" >&2; exit 1; }
  USER_DATA_CONTENT=$(cat "${USER_DATA}")
fi

# ---------- Resolve instanceType + layout from the image's osType ----------
IMG_DETAIL=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/virtual-images/${IMAGE_ID}")
OS_TYPE_CODE=$(jq -r '.virtualImage.osType.code // empty' <<< "${IMG_DETAIL}")
OS_VERSION=$(jq -r '.virtualImage.osType.osVersion // empty' <<< "${IMG_DETAIL}")

# osType.code is e.g. "ubuntu.24.04.64" — family is the first dot-segment.
OS_FAMILY=$(awk -F. '{print tolower($1)}' <<< "${OS_TYPE_CODE}")
case "${OS_FAMILY}" in
  ubuntu)              INSTANCE_TYPE_CODE="ubuntu" ;;
  cent|centos)         INSTANCE_TYPE_CODE="centos" ;;  # osType code is "cent.<ver>.64"
  oracle)              INSTANCE_TYPE_CODE="oraclelinux" ;;  # osType "oracle.linux.64" → "oraclelinux"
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

[[ -z "${OS_VERSION}" ]] && {
  echo "FATAL: image's osType.osVersion is empty — cannot disambiguate layout" >&2
  echo "       (image=${IMAGE} id=${IMAGE_ID})" >&2; exit 3; }

# layoutsForCloud quirk (spec §11 Q-3): instanceTypeId is honored, instanceTypeCode is not.
# Layout versions on Morpheus often carry a flavour suffix (e.g. CentOS layout
# version="9-stream" when the image osType.osVersion="9"). Fetch all layouts
# for the instance type on this cloud and prefix-match the image's version.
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
  echo "FATAL: no Morpheus layout for instanceTypeId=${INSTANCE_TYPE_ID} matching version=${OS_VERSION}" >&2
  echo "Layouts available on this cloud for that instance type:" >&2
  jq '.data[]? | {id: .value, name, version}' <<< "${LAYOUTS_JSON}" >&2
  exit 3; }
echo "InstanceType:   id=${INSTANCE_TYPE_ID} code=${INSTANCE_TYPE_CODE}"
echo "Layout:         id=${LAYOUT_ID} code=${LAYOUT_CODE} (version=${OS_VERSION})"

# ---------- Datastore resolution ----------
# Resolve the shared NFS-backed datastore (vme-datastore) at runtime. We pin
# the VM's root volume to it rather than sending datastoreId:"auto", which
# leaves the volume with datastore:null and crashes applyDiskConfig at the
# .datastore.serverGroup deref. Override via VME_DATASTORE_NAME if needed.
: "${VME_DATASTORE_NAME:=vme-datastore}"
DATASTORE_ID=$("${CURL[@]}" "${AUTH[@]}" \
  "${API}/api/clusters/${HOST_ID}/datastores" 2>/dev/null \
  | jq -r --arg n "${VME_DATASTORE_NAME}" '.datastores[]? | select(.name==$n) | .id' | head -1)
if [[ -z "${DATASTORE_ID}" || "${DATASTORE_ID}" == "null" ]]; then
  # Fall back: search cluster id from the chosen host's serverGroup
  CLUSTER_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/servers/${HOST_ID}" \
    | jq -r '.server.serverGroup.id // empty')
  if [[ -n "${CLUSTER_ID}" ]]; then
    DATASTORE_ID=$("${CURL[@]}" "${AUTH[@]}" \
      "${API}/api/clusters/${CLUSTER_ID}/datastores" 2>/dev/null \
      | jq -r --arg n "${VME_DATASTORE_NAME}" '.datastores[]? | select(.name==$n) | .id' | head -1)
  fi
fi
[[ -z "${DATASTORE_ID}" || "${DATASTORE_ID}" == "null" ]] && {
  echo "FATAL: datastore '${VME_DATASTORE_NAME}' not found on the cluster." >&2
  echo "       Register it via scripts/register-datastore.sh first." >&2; exit 3; }
echo "Datastore:      id=${DATASTORE_ID} name=${VME_DATASTORE_NAME}"

# ---------- Build the POST /api/instances body ----------
# config block carries HVM-specific fields per clusterServerCreateConfigHVM.yaml.
# `createUser: true` is what makes Morpheus's HVM cloud-init template inject
# the instance.keyPair user(s) into the guest. With createUser: false the key
# is recorded but never written to the guest. userData is optional.
CONFIG_BLOCK=$(jq -nc \
  --argjson hid "${HOST_ID}" \
  --arg userData "${USER_DATA_CONTENT}" \
  'if $userData == "" then {kvmHostId: $hid, createUser: true}
                       else {kvmHostId: $hid, createUser: true, userData: $userData} end')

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
  --arg     ip         "${VM_IP}" \
  --arg     mac        "${VM_MAC}" \
  --arg     macMode    "${MAC_MODE}" \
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
      ({network: {id: $netId}, ipAddress: $ip, ipMode: "static"}
        + (if $macMode == "pin" then {macAddress: $mac} else {} end))
    ],
    config: $config
  }')

# ---------- POST /api/instances ----------
echo
echo "POST ${API}/api/instances ..."
RESP=$("${CURL[@]}" "${AUTH[@]}" -X POST \
  -H "Content-Type: application/json" -d "${INSTANCE_PAYLOAD}" \
  -w "\n__HTTP:%{http_code}" \
  "${API}/api/instances")
HTTP=$(grep -oE '__HTTP:[0-9]+' <<< "${RESP}" | cut -d: -f2)
BODY=${RESP%__HTTP:*}
SUCCESS=$(jq -r '.success // false' <<< "${BODY}" 2>/dev/null)
INSTANCE_ID=$(jq -r '.instance.id // empty' <<< "${BODY}" 2>/dev/null)

echo "HTTP: ${HTTP}"
if [[ "${HTTP}" != "200" || "${SUCCESS}" != "true" || -z "${INSTANCE_ID}" ]]; then
  echo "FATAL: /api/instances rejected." >&2
  echo "Raw body: ${BODY}" >&2
  jq '.' <<< "${BODY}" >&2 2>/dev/null || true
  exit 2
fi
echo "Instance create accepted: id=${INSTANCE_ID}"

# ---------- Poll for status=running ----------
echo "Waiting for status=running (up to ${VME_VM_BOOT_TIMEOUT}s)..."
DEADLINE=$(( $(date +%s) + VME_VM_BOOT_TIMEOUT ))
i=0
while [[ $(date +%s) -lt $DEADLINE ]]; do
  i=$((i+1))
  INFO=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/instances/${INSTANCE_ID}")
  STATUS=$(jq -r '.instance.status // ""' <<< "${INFO}")
  STATUS_MSG=$(jq -r '.instance.statusMessage // ""' <<< "${INFO}")
  printf "[%3d] status=%-12s %s\n" "$i" "${STATUS}" "${STATUS_MSG}"
  case "${STATUS}" in
    running)
      SERVER_ID=$(jq -r '.instance.servers[0]? // empty' <<< "${INFO}")
      echo "Instance '${NAME}' ready: id=${INSTANCE_ID} server=${SERVER_ID} ip=${VM_IP}"
      exit 0 ;;
    failed|error)
      echo "FATAL: instance entered '${STATUS}' — ${STATUS_MSG}" >&2
      exit 2 ;;
  esac
  sleep 10
done

echo "WARN: instance did not reach status=running within ${VME_VM_BOOT_TIMEOUT}s" >&2
exit 4

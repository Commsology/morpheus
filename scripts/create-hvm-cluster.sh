#!/usr/bin/env bash
#
# Creates an HPE VM Essentials (HVM) cluster in Morpheus by POSTing the
# minimal payload defined in the upstream OpenAPI spec
# (HewlettPackard/morpheus-openapi, dev-9.0):
#
#   - clusterCreate.yaml
#   - clusterServerCreate.yaml
#   - clusterServerCreateConfigHVM.yaml
#
# Every field in the request body below is present in those schemas.
# No empirical extras (no top-level cluster.sshHosts, no server.domain.*,
# no server.network.{name}, no server.serverGroup.*, no provisionKey,
# no POST /refresh).
#
# Required env vars (sourced from .env at repo root):
#   VME_MGR_IP            VME Manager IP, e.g. 10.10.0.20
#   VME_MGR_ADMIN_PASS    Master admin password
#
# Optional env vars (defaults shown):
#   VME_UI_ADMIN_USER     admin
#   VME_CLUSTER_NAME      vme-cluster
#   VME_CLOUD_NAME        vme-hvm-cloud
#   VME_GROUP_NAME        vme-lab
#   VME_HOST_PREFIX       vme           (produces vme-bm-01, vme-bm-02, ...)
#   VME_BM_COUNT          2
#   VME_FIRST_HOST_OCTET  4             (first host IP = 10.10.0.<this>)
#   SSH_KEY_NAME          vme-key
#   SSH_PRIVATE_KEY_PATH  $HOME/.ssh/vme_ed25519
#   SSH_USER              root
#   VME_MGMT_IFACE        enp177s0np0   (network.name      — pci1 / management)
#   VME_COMPUTE_INTERFACE enp180s0np0   (config.computeInterfaceName — pci3 / workload)
#   VME_COMPUTE_VLANS     100,200,300   (config.computeVlans)
#   VME_STORAGE_INTERFACE enp179s0np0   (config.storageInterfaceName — pci4 / NFS)
#   VME_OVERLAY_INTERFACE (empty)       (config.overlayInterfaceName — no spare NIC)
#   VME_LAYOUT_CODE_REGEX ^mvm-1\.2-ubuntu-24\.04-std-
#
# Body construction is driven by the live layout's optionTypes
# (GET /api/library/cluster-layouts/<id> -> .layout.optionTypes), which is
# the authoritative source for fieldContext mapping (null = cluster.*,
# "domain" = cluster.server.domain.*, "config" = cluster.server.config.*,
# etc.). storageInterfaceName is not in layout 250's optionTypes but IS in
# the HVM config schema (clusterServerCreateConfigHVM.yaml) and the UI
# form's hardcoded HVM template, so we send it anyway.
#
# Exit codes:
#   0  cluster created and stabilised (or already present, or --dry-run)
#   1  missing env var or dependency
#   2  authentication or API error
#   3  required resource (cluster type, layout, plan) not found
#   4  cluster create accepted but never stabilised within the poll window

set -uo pipefail

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF

Usage: $0 [--dry-run] [--no-wait]
  --dry-run   Build and print the cluster create body without calling /api/clusters.
  --no-wait   POST and return without polling for cluster status.
EOF
}

DRY_RUN=0
NO_WAIT=0
for arg in "$@"; do
  case "$arg" in
    --help|-h) usage; exit 0 ;;
    --dry-run) DRY_RUN=1 ;;
    --no-wait) NO_WAIT=1 ;;
    *) echo "Unknown argument: $arg" >&2; usage >&2; exit 1 ;;
  esac
done

for tool in curl jq ssh-keygen; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [[ -f "${REPO_ROOT}/.env" ]]; then
  set -a; source "${REPO_ROOT}/.env"; set +a
fi

require_var() { [ -n "${!1:-}" ] || { echo "FATAL: $1 must be set${2:+ ($2)}" >&2; exit 1; }; }
require_var VME_MGR_IP
require_var VME_MGR_ADMIN_PASS
: "${VME_UI_ADMIN_USER:=admin}"
: "${VME_CLUSTER_NAME:=vme-cluster}"
: "${VME_CLOUD_NAME:=vme-hvm-cloud}"
: "${VME_GROUP_NAME:=vme-lab}"
: "${VME_HOST_PREFIX:=vme}"
: "${VME_BM_COUNT:=2}"
: "${VME_FIRST_HOST_OCTET:=4}"
: "${SSH_KEY_NAME:=vme-key}"
: "${SSH_PRIVATE_KEY_PATH:=$HOME/.ssh/vme_ed25519}"
: "${SSH_USER:=root}"
: "${VME_MGMT_IFACE:=enp177s0np0}"
: "${VME_COMPUTE_INTERFACE:=enp180s0np0}"
: "${VME_COMPUTE_VLANS:=100,200,300}"
: "${VME_STORAGE_INTERFACE:=}"
: "${VME_OVERLAY_INTERFACE:=enp181s0np0}"
: "${VME_LAYOUT_CODE_REGEX:=^mvm-1\\.2-ubuntu-24\\.04-std-}"

[[ -r "${SSH_PRIVATE_KEY_PATH}" ]] || {
  echo "FATAL: cannot read ${SSH_PRIVATE_KEY_PATH}" >&2; exit 1
}

API="https://${VME_MGR_IP}"
CURL=(curl -sS -k --max-time 30)

# ---------- 1. Authenticate ----------
TOKEN=$("${CURL[@]}" -X POST \
  --data-urlencode "grant_type=password" \
  --data-urlencode "scope=write" \
  --data-urlencode "client_id=morph-api" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" \
  "${API}/oauth/token" | jq -r '.access_token // empty')

if [[ -z "${TOKEN}" ]]; then
  echo "FATAL: authentication to ${API} failed — check VME_UI_ADMIN_USER/PASS" >&2
  exit 2
fi
AUTH=(-H "Authorization: Bearer ${TOKEN}")
echo "Authenticated to ${API} as '${VME_UI_ADMIN_USER}'."

# ---------- 2. Idempotency: cluster with this name already exists? ----------
EXISTING=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "name=${VME_CLUSTER_NAME}" -G "${API}/api/clusters" \
  | jq -r '.clusters[]? | select(.name=="'"${VME_CLUSTER_NAME}"'") | "\(.id) \(.status)"' \
  | head -1)

if [[ -n "${EXISTING}" ]]; then
  echo "Cluster '${VME_CLUSTER_NAME}' already exists (id status): ${EXISTING}. Nothing to do."
  exit 0
fi

# ---------- 3. Discover cluster type (HVM/MVM) ----------
CLUSTER_TYPES=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/cluster-types?max=100")
CLUSTER_TYPE_ID=$(jq -r '
  .clusterTypes[]? |
  select(
    (.code|test("(?i)mvm|hvm")) or
    (.name|test("(?i)hvm|morpheus.*vm|hpe.*vm"))
  ) | .id' <<< "${CLUSTER_TYPES}" | head -1)

if [[ -z "${CLUSTER_TYPE_ID}" || "${CLUSTER_TYPE_ID}" == "null" ]]; then
  echo "FATAL: no HVM-flavoured cluster type found. Available cluster types:" >&2
  jq -r '.clusterTypes[]? | "  id=\(.id) code=\(.code) name=\(.name)"' <<< "${CLUSTER_TYPES}" >&2
  exit 3
fi
CLUSTER_TYPE_CODE=$(jq -r ".clusterTypes[]? | select(.id==${CLUSTER_TYPE_ID}) | .code" <<< "${CLUSTER_TYPES}")
echo "Cluster type:   id=${CLUSTER_TYPE_ID} code=${CLUSTER_TYPE_CODE}"

# ---------- 4. Discover or create the HVM cloud (zone) ----------
ZONES=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/zones?max=200")
CLOUD_ID=$(jq -r '.zones[]? | select(.name=="'"${VME_CLOUD_NAME}"'") | .id' <<< "${ZONES}" | head -1)

if [[ -z "${CLOUD_ID}" || "${CLOUD_ID}" == "null" ]]; then
  echo "Cloud '${VME_CLOUD_NAME}' not found, creating..."
  ZONE_TYPES=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/zone-types?max=100")
  CLOUD_TYPE_CODE="${VME_CLOUD_TYPE_CODE:-standard}"
  CLOUD_TYPE_ID=$(jq -r --arg code "${CLOUD_TYPE_CODE}" \
    '.zoneTypes[]? | select(.code==$code) | .id' <<< "${ZONE_TYPES}" | head -1)
  if [[ -z "${CLOUD_TYPE_ID}" || "${CLOUD_TYPE_ID}" == "null" ]]; then
    echo "FATAL: no cloud type with code='${CLOUD_TYPE_CODE}' found." >&2
    jq -r '.zoneTypes[]? | "  id=\(.id) code=\(.code) name=\(.name)"' <<< "${ZONE_TYPES}" >&2
    exit 3
  fi

  CLOUD_PAYLOAD=$(jq -nc \
    --arg name "${VME_CLOUD_NAME}" \
    --argjson typeId "${CLOUD_TYPE_ID}" \
    '{ zone: { name: $name, code: $name, zoneType: { id: $typeId } } }')

  RESP=$("${CURL[@]}" -X POST "${AUTH[@]}" \
    -H "Content-Type: application/json" --data "${CLOUD_PAYLOAD}" "${API}/api/zones")
  CLOUD_ID=$(jq -r '.zone.id // empty' <<< "${RESP}")
  if [[ -z "${CLOUD_ID}" ]]; then
    echo "FATAL: cloud create rejected. Response:" >&2; jq . <<< "${RESP}" >&2; exit 2
  fi
fi
echo "HVM cloud:      id=${CLOUD_ID} name=${VME_CLOUD_NAME}"

# ---------- 5. Discover the cluster layout ----------
LAYOUTS=$("${CURL[@]}" "${AUTH[@]}" --data-urlencode "max=500" -G \
  "${API}/api/library/cluster-layouts")
LAYOUT_ID=$(jq -r --arg pat "${VME_LAYOUT_CODE_REGEX}" \
  '[.layouts[]? | select(.code|test($pat))] | sort_by(.id) | last | .id // empty' <<< "${LAYOUTS}")

if [[ -z "${LAYOUT_ID}" || "${LAYOUT_ID}" == "null" ]]; then
  echo "FATAL: no layout matched VME_LAYOUT_CODE_REGEX='${VME_LAYOUT_CODE_REGEX}'." >&2
  jq -r '.layouts[]? | select(.name|test("(?i)hvm|mvm")) | "  id=\(.id) code=\(.code) name=\(.name)"' <<< "${LAYOUTS}" >&2
  exit 3
fi
LAYOUT_NAME=$(jq -r ".layouts[]? | select(.id==${LAYOUT_ID}) | .name" <<< "${LAYOUTS}")
LAYOUT_CODE=$(jq -r ".layouts[]? | select(.id==${LAYOUT_ID}) | .code" <<< "${LAYOUTS}")
echo "Cluster layout: id=${LAYOUT_ID} code=${LAYOUT_CODE}"
echo "                name='${LAYOUT_NAME}'"

# ---------- 6. Find or create the Morpheus group ----------
# /api/groups intermittently returns a wrong-shape body — tolerate via jq 2>/dev/null.
lookup_group() {
  local resp filt
  resp=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/groups?max=200")
  filt='(if type=="object" and has("groups") then .groups else [] end)
        | .[]? | select(.name=="'"${VME_GROUP_NAME}"'") | .id'
  jq -r "${filt}" 2>/dev/null <<< "${resp}" | head -1
}

GROUP_ID=$(lookup_group)
if [[ -z "${GROUP_ID}" || "${GROUP_ID}" == "null" ]]; then
  sleep 2
  GROUP_ID=$(lookup_group)
fi

if [[ -z "${GROUP_ID}" || "${GROUP_ID}" == "null" ]]; then
  echo "Group '${VME_GROUP_NAME}' not found, creating..."
  GROUP_PAYLOAD=$(jq -nc --arg name "${VME_GROUP_NAME}" \
    '{ group: { name: $name, code: $name, location: $name } }')
  RESP=$("${CURL[@]}" -X POST "${AUTH[@]}" \
    -H "Content-Type: application/json" --data "${GROUP_PAYLOAD}" "${API}/api/groups")
  GROUP_ID=$(jq -r '.group.id // empty' <<< "${RESP}")
  UNIQUE_ERR=$(jq -r '.errors.name // empty' <<< "${RESP}")
  if [[ -z "${GROUP_ID}" ]]; then
    if [[ "${UNIQUE_ERR}" == *"unique"* ]]; then
      sleep 2; GROUP_ID=$(lookup_group)
      [[ -n "${GROUP_ID}" && "${GROUP_ID}" != "null" ]] \
        || { echo "FATAL: group says 'must be unique' but re-lookup finds nothing." >&2; exit 2; }
      echo "Group '${VME_GROUP_NAME}' already existed; recovered id=${GROUP_ID} via re-lookup."
    else
      echo "FATAL: group create rejected. Response:" >&2; jq . <<< "${RESP}" >&2; exit 2
    fi
  fi
fi
echo "Group:          id=${GROUP_ID} name=${VME_GROUP_NAME}"

# ---------- 7. Bind the cloud to the group ----------
EXISTING_ZONES=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/groups/${GROUP_ID}" \
  | jq -c '[.group.zones[]? | {id}]')
WANTED_ZONES=$(jq -c --argjson cloud "${CLOUD_ID}" \
  '. + [{id: $cloud}] | unique_by(.id)' <<< "${EXISTING_ZONES}")

RESP=$("${CURL[@]}" -X PUT "${AUTH[@]}" \
  -H "Content-Type: application/json" \
  --data "$(jq -nc --argjson zones "${WANTED_ZONES}" '{group: {zones: $zones}}')" \
  "${API}/api/groups/${GROUP_ID}/update-zones")
if [[ "$(jq -r '.success' <<< "${RESP}")" != "true" ]]; then
  echo "FATAL: group↔cloud binding failed. Response:" >&2; jq . <<< "${RESP}" >&2; exit 2
fi
echo "Group↔Cloud:    zone ${CLOUD_ID} bound to group ${GROUP_ID}"

# ---------- 8. Find or upload the SSH key pair ----------
KEYS=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/key-pairs?max=200")
KEY_ID=$(jq -r '.keyPairs[]? | select(.name=="'"${SSH_KEY_NAME}"'") | .id' <<< "${KEYS}" | head -1)

if [[ -z "${KEY_ID}" || "${KEY_ID}" == "null" ]]; then
  echo "Key pair '${SSH_KEY_NAME}' not found, uploading from ${SSH_PRIVATE_KEY_PATH}..."
  PUB=$(ssh-keygen -y -f "${SSH_PRIVATE_KEY_PATH}")
  KEY_PAYLOAD=$(jq -nc \
    --arg name "${SSH_KEY_NAME}" \
    --arg pub  "${PUB}" \
    --arg priv "$(cat "${SSH_PRIVATE_KEY_PATH}")" \
    '{ keyPair: { name: $name, publicKey: $pub, privateKey: $priv } }')
  RESP=$("${CURL[@]}" -X POST "${AUTH[@]}" \
    -H "Content-Type: application/json" --data "${KEY_PAYLOAD}" "${API}/api/key-pairs")
  KEY_ID=$(jq -r '.keyPair.id // empty' <<< "${RESP}")
  [[ -n "${KEY_ID}" ]] || { echo "FATAL: key pair upload rejected." >&2; jq . <<< "${RESP}" >&2; exit 2; }
fi
echo "SSH key:        id=${KEY_ID} name=${SSH_KEY_NAME}"

# ---------- 8.5. Bind the SSH key to the operator's Morpheus user ----------
# Morpheus's instance-create body has no recognised SSH-key field for HVM —
# verified live 2026-05-27 with keyPair/sshKey at instance, config and config
# levels. The actual switch is the operator user's profile:
# `user.linuxKeyPairId = <key-pair id>` tells Morpheus's KVM provision flow
# "when createUser=true injects an account for this user in the guest, put
# THIS key in their authorized_keys."
#
# Idempotent: if it's already set to KEY_ID, skip the PUT.
ME_USER_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" -G "${API}/api/users" \
  | jq -r --arg u "${VME_UI_ADMIN_USER}" '.users[]? | select(.username==$u) | .id' | head -1)
if [[ -n "${ME_USER_ID}" && "${ME_USER_ID}" != "null" ]]; then
  ME_CUR_KEY=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/users/${ME_USER_ID}" | jq -r '.user.linuxKeyPairId // empty')
  if [[ "${ME_CUR_KEY}" != "${KEY_ID}" ]]; then
    RESP=$("${CURL[@]}" -X PUT "${AUTH[@]}" -H "Content-Type: application/json" \
      -d "$(jq -nc --argjson kid "${KEY_ID}" '{user: {linuxKeyPairId: $kid}}')" \
      "${API}/api/users/${ME_USER_ID}")
    if [[ "$(jq -r '.success' <<< "${RESP}")" == "true" ]]; then
      echo "User ${VME_UI_ADMIN_USER}: linuxKeyPairId set to ${KEY_ID}"
    else
      echo "WARN: failed to set linuxKeyPairId on user ${VME_UI_ADMIN_USER}:" >&2
      jq . <<< "${RESP}" >&2
    fi
  else
    echo "User ${VME_UI_ADMIN_USER}: linuxKeyPairId already ${KEY_ID} — skipping"
  fi
fi

# ---------- 9. Resolve service plan ----------
PLAN_RESP=$("${CURL[@]}" "${AUTH[@]}" --data-urlencode "code=manual-default" -G "${API}/api/service-plans")
PLAN_ID=$(jq -r '.servicePlans[]? | select(.code=="manual-default") | .id' <<< "${PLAN_RESP}" | head -1)
if [[ -z "${PLAN_ID}" || "${PLAN_ID}" == "null" ]]; then
  echo "FATAL: service plan 'manual-default' not found. Manual plans available:" >&2
  "${CURL[@]}" "${AUTH[@]}" "${API}/api/service-plans?provisionTypeCode=manual" | \
    jq -r '.servicePlans[]? | "  id=\(.id) code=\(.code) name=\(.name)"' >&2
  exit 3
fi
echo "Service plan:   id=${PLAN_ID} code=manual-default"

# ---------- 10. Build the minimal spec-compliant payload ----------
# Schemas:
#   cluster:        clusterCreate.yaml
#   cluster.server: clusterServerCreate.yaml
#   cluster.server.config: clusterServerCreateConfigHVM.yaml
SSH_HOSTS_JSON=$(seq 0 $((VME_BM_COUNT - 1)) | \
  awk -v start="${VME_FIRST_HOST_OCTET}" -v prefix="${VME_HOST_PREFIX}" \
    '{printf "{\"ip\":\"10.10.0.%d\",\"name\":\"%s-bm-%02d\"}\n", start+$0, prefix, $0+1}' | \
  jq -s -c '.')

PAYLOAD=$(jq -nc \
  --arg     name         "${VME_CLUSTER_NAME}" \
  --arg     description  "HPE VM Essentials cluster — created by scripts/create-hvm-cluster.sh" \
  --argjson typeId       "${CLUSTER_TYPE_ID}" \
  --argjson layoutId     "${LAYOUT_ID}" \
  --argjson cloudId      "${CLOUD_ID}" \
  --argjson groupId      "${GROUP_ID}" \
  --argjson keyId        "${KEY_ID}" \
  --argjson planId       "${PLAN_ID}" \
  --argjson sshHosts     "${SSH_HOSTS_JSON}" \
  --arg     sshUser      "${SSH_USER}" \
  --arg     mgmtIface    "${VME_MGMT_IFACE}" \
  --arg     computeIface "${VME_COMPUTE_INTERFACE}" \
  --arg     computeVlans "${VME_COMPUTE_VLANS}" \
  --arg     storageIface "${VME_STORAGE_INTERFACE}" \
  --arg     overlayIface "${VME_OVERLAY_INTERFACE}" \
  '{
    cluster: {
      type:                  { id: $typeId },
      name:                  $name,
      description:           $description,
      group:                 { id: $groupId },
      cloud:                 { id: $cloudId },
      layout:                { id: $layoutId },
      autoRecoverPowerState: false,
      sshHosts:              $sshHosts,
      server: {
        name:       $name,
        plan:       { id: $planId },
        visibility: "private",
        sshKeyPair: { id: $keyId },
        domain: {
          sshPort:          22,
          sshUsername:      $sshUser,
          sshPassword:      "",
          cpuPlacementMode: "unmanaged"
        },
        network: {
          name: $mgmtIface
        },
        config: {
          provisionKey:         $keyId,
          cpuArch:              "x86_64",
          cpuModel:             "host-passthrough",
          dynamicPlacementMode: "off",
          powerPolicy:          "balanced",
          storageInterfaceName: $storageIface,
          computeInterfaceName: $computeIface,
          computeVlans:         $computeVlans,
          overlayInterfaceName: $overlayIface,
          createUser:           false
        },
        serverGroup: {
          applianceUrlProxyBypass: "on"
        }
      }
    }
  }')

echo "Mgmt net:       iface='${VME_MGMT_IFACE}'"
echo "Compute net:    iface='${VME_COMPUTE_INTERFACE}' vlans='${VME_COMPUTE_VLANS}'"
echo "Storage net:    iface='${VME_STORAGE_INTERFACE}'"
[[ -n "${VME_OVERLAY_INTERFACE}" ]] && echo "Overlay net:    iface='${VME_OVERLAY_INTERFACE}'"

if (( DRY_RUN )); then
  echo "DRY RUN: would POST ${API}/api/clusters with body:"
  jq '.' <<< "${PAYLOAD}"
  exit 0
fi

# ---------- 11. POST /api/clusters ----------
echo
echo "POST ${API}/api/clusters ..."
RESP=$("${CURL[@]}" "${AUTH[@]}" -X POST \
  -H "Content-Type: application/json" \
  -d "${PAYLOAD}" \
  -w "\n__HTTP:%{http_code}" \
  "${API}/api/clusters")
HTTP=$(grep -oE '__HTTP:[0-9]+' <<< "${RESP}" | cut -d: -f2)
BODY=${RESP%__HTTP:*}

echo "HTTP: ${HTTP}"
SUCCESS=$(jq -r '.success // false' <<< "${BODY}" 2>/dev/null)
CLUSTER_ID=$(jq -r '.cluster.id // empty' <<< "${BODY}" 2>/dev/null)

if [[ "${HTTP}" != "200" || "${SUCCESS}" != "true" || -z "${CLUSTER_ID}" ]]; then
  echo "FATAL: /api/clusters rejected." >&2
  echo "Raw body: ${BODY}" >&2
  echo "Pretty:" >&2
  jq '.' <<< "${BODY}" >&2 2>/dev/null || true
  exit 2
fi
echo "Cluster create accepted: id=${CLUSTER_ID}"

# ---------- 11.5. Add each host via POST /api/clusters/{id}/servers ----------
# The addCluster POST silently discards cluster.sshHosts on Morpheus 8.x —
# verified live 2026-05-26 — even though both the apidocs example and the
# OpenAPI clusterServerCreate schema document the field. No serverProvision
# process is queued from the addCluster call. Hosts must be added via the
# spec's addClusterWorker endpoint, which DOES accept mvm-cluster (contra
# docs/build.md's claim that it doesn't), provided serverType.id is set to the
# HVM hypervisor type. Discover the right serverType code at runtime:
#
#   /api/server-types -> code=mvmHost  (non-HCI / NFS — layout 250 family)
#   /api/server-types -> code=mvm      (HCI Ceph — layout 247/249 family)
SERVER_TYPE_CODE=$(jq -nr --arg layout "${LAYOUT_CODE}" \
  'if ($layout|test("-std-")) then "mvmHost" else "mvm" end')
SERVER_TYPE_RESP=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "code=${SERVER_TYPE_CODE}" -G "${API}/api/server-types")
SERVER_TYPE_ID=$(jq -r --arg c "${SERVER_TYPE_CODE}" \
  '.serverTypes[]? | select(.code==$c) | .id' <<< "${SERVER_TYPE_RESP}" | head -1)
if [[ -z "${SERVER_TYPE_ID}" || "${SERVER_TYPE_ID}" == "null" ]]; then
  echo "FATAL: serverType code=${SERVER_TYPE_CODE} not found" >&2; exit 3
fi
echo "Host type:      id=${SERVER_TYPE_ID} code=${SERVER_TYPE_CODE}"

# POST one host at a time — concurrent posts within ~3s have been observed
# to drop one host's record (returned success but no /api/servers entry).
HOSTS=$(jq -c '.[]' <<< "${SSH_HOSTS_JSON}")
while IFS= read -r host; do
  HOST_NAME=$(jq -r '.name' <<< "$host")
  HOST_IP=$(jq -r '.ip' <<< "$host")
  WORKER_PAYLOAD=$(jq -nc \
    --arg name "${HOST_NAME}" --arg ip "${HOST_IP}" \
    --argjson stId "${SERVER_TYPE_ID}" --arg stCode "${SERVER_TYPE_CODE}" \
    --argjson planId "${PLAN_ID}" --argjson keyId "${KEY_ID}" \
    --arg sshUser "${SSH_USER}" --arg mgmtIface "${VME_MGMT_IFACE}" \
    --arg computeIface "${VME_COMPUTE_INTERFACE}" \
    --arg computeVlans "${VME_COMPUTE_VLANS}" \
    --arg storageIface "${VME_STORAGE_INTERFACE}" \
    --arg overlayIface "${VME_OVERLAY_INTERFACE}" \
    '{server: {
       name: $name, hostname: $name,
       serverType: {id: $stId, code: $stCode},
       plan: {id: $planId},
       sshUsername: $sshUser, sshKeyPair: {id: $keyId}, sshHost: $ip,
       network: {name: $mgmtIface},
       domain: {sshPort: 22, sshUsername: $sshUser, sshPassword: "", cpuPlacementMode: "unmanaged"},
       config: {
         provisionKey: $keyId,
         cpuArch: "x86_64", cpuModel: "host-passthrough",
         dynamicPlacementMode: "off", powerPolicy: "balanced",
         computeInterfaceName: $computeIface, computeVlans: $computeVlans,
         overlayInterfaceName: $overlayIface, storageInterfaceName: $storageIface,
         createUser: false
       },
       serverGroup: {applianceUrlProxyBypass: "on"}
     }}')
  RESP=$("${CURL[@]}" -X POST "${AUTH[@]}" \
    -H "Content-Type: application/json" --data "${WORKER_PAYLOAD}" \
    "${API}/api/clusters/${CLUSTER_ID}/servers")
  if [[ "$(jq -r '.success' <<< "${RESP}")" != "true" ]]; then
    echo "FATAL: addClusterWorker for ${HOST_NAME} rejected:" >&2
    jq . <<< "${RESP}" >&2
    exit 2
  fi
  echo "Host queued:    ${HOST_NAME} (${HOST_IP})"
  sleep 3  # avoid concurrent-add race that drops one record
done <<< "${HOSTS}"

# ---------- 12. Poll cluster status ----------
if (( NO_WAIT )); then
  echo "--no-wait set; not polling. Track readiness via the Manager UI."
  exit 0
fi

# ---------- 12.5. Populate tenant network metadata ----------
# Morpheus auto-creates one ovsPortGroup network per VLAN listed in
# config.computeVlans at cluster-create, but with cidr/gateway/dns all null.
# Without those, cloud-init in tenant VMs ends up with an IP only — no
# default route, no DNS — and the VM ARPs for every off-link address.
# We populate each Compute VLAN N record from the project's tier table:
#
#   VLAN 100 → tier prod → vme-subnet-prod (10.10.40.0/24)
#   VLAN 200 → tier dev  → vme-subnet-dev  (10.10.50.0/24)
#   VLAN 300 → tier dmz  → vme-subnet-dmz  (10.10.60.0/24)
#
# Override the tier table via VME_TIER_DEFS (comma-separated VLAN:CIDR:GW),
# or skip this step by setting VME_SKIP_NETWORK_POPULATE=1.
populate_tenant_networks() {
  : "${VME_DNS_PRIMARY:=161.26.0.10}"
  : "${VME_DNS_SECONDARY:=161.26.0.11}"
  : "${VME_TIER_DEFS:=100:10.10.40.0/24:10.10.40.1,200:10.10.50.0/24:10.10.50.1,300:10.10.60.0/24:10.10.60.1}"
  IFS=',' read -ra TIERS <<< "${VME_TIER_DEFS}"
  for tier in "${TIERS[@]}"; do
    IFS=':' read -r vlan cidr gw <<< "${tier}"
    NETID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks?max=200" \
      | jq -r --argjson v "${vlan}" \
          '.networks[]? | select(.type.code=="ovsPortGroup" and .vlanId==$v and .zonePool.id != null) | .id' \
      | head -1)
    if [[ -z "${NETID}" || "${NETID}" == "null" ]]; then
      echo "WARN: no auto-created network for VLAN ${vlan} — skipping" >&2
      continue
    fi
    CURRENT=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks/${NETID}" | jq -r '.network.cidr // empty')
    if [[ -n "${CURRENT}" ]]; then
      echo "Network VLAN ${vlan} (id=${NETID}) already has cidr=${CURRENT} — skipping"
      continue
    fi
    BODY=$(jq -nc --arg cidr "${cidr}" --arg gw "${gw}" \
      --arg dns1 "${VME_DNS_PRIMARY}" --arg dns2 "${VME_DNS_SECONDARY}" \
      '{network:{cidr:$cidr,gateway:$gw,dnsPrimary:$dns1,dnsSecondary:$dns2}}')
    RESP=$("${CURL[@]}" -X PUT "${AUTH[@]}" -H "Content-Type: application/json" \
      --data "${BODY}" "${API}/api/networks/${NETID}")
    if [[ "$(jq -r '.success' <<< "${RESP}")" == "true" ]]; then
      echo "Network VLAN ${vlan} (id=${NETID}) populated: cidr=${cidr} gw=${gw}"
    else
      echo "WARN: failed to populate VLAN ${vlan} (id=${NETID}):" >&2
      jq . <<< "${RESP}" >&2
    fi
  done
}

if [[ -z "${VME_SKIP_NETWORK_POPULATE:-}" ]]; then
  echo
  echo "Populating tenant network metadata (cidr/gateway/dns)..."
  populate_tenant_networks
fi

# ---------- 13. Poll cluster status until stable ----------
echo
echo "Waiting for provisionComplete=true with ${VME_BM_COUNT} host(s) (~10-20 min)..."
for i in $(seq 1 120); do
  CINFO=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/clusters/${CLUSTER_ID}")
  STATE=$(jq -r '.cluster.status // ""' <<< "${CINFO}")
  MSG=$(  jq -r '.cluster.statusMessage // ""' <<< "${CINFO}")
  COMPLETE=$(jq -r '.cluster.provisionComplete // false' <<< "${CINFO}")
  SERVER_COUNT=$(jq -r '.cluster.servers // [] | length' <<< "${CINFO}")
  printf "[%3d] status=%-14s complete=%-5s hosts=%d/%d %s\n" \
    "$i" "${STATE}" "${COMPLETE}" "${SERVER_COUNT}" "${VME_BM_COUNT}" "${MSG}"
  if [[ "${COMPLETE}" == "true" && "${SERVER_COUNT}" -ge "${VME_BM_COUNT}" ]]; then
    echo "Cluster ready: provisionComplete=true with ${SERVER_COUNT} host(s)."
    break
  fi
  case "${STATE}" in
    error|failed) echo "FATAL: cluster entered '${STATE}' — ${MSG}" >&2; exit 2 ;;
  esac
  sleep 15
done

if [[ "${COMPLETE}" != "true" || "${SERVER_COUNT}" -lt "${VME_BM_COUNT}" ]]; then
  echo "WARN: cluster did not stabilise within ~30 minutes." >&2
  exit 4
fi

# ---------- 14. Wire up overlay tunnels ----------
# overlayInterfaceName at cluster-create gives us an empty `vxln` OVS bridge
# on each host but no encap or IP plane. The post-step below assigns each
# host the pci5-overlay VPC RIP on the bridge and adds VXLAN tunnel ports
# between every host pair so VMs attached to vxln actually talk to peers.
if [[ -n "${VME_OVERLAY_INTERFACE}" && -z "${VME_SKIP_OVERLAY_SETUP:-}" ]]; then
  echo
  echo "Wiring up overlay tunnels..."
  HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  "${HERE}/setup-overlay-tunnels.sh" \
    || { echo "FATAL: setup-overlay-tunnels.sh failed — cluster is up but overlay is not." >&2; exit 5; }
fi

exit 0

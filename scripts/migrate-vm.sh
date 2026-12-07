#!/usr/bin/env bash
#
# Migrates a single VMware vCenter VM into the local VME (HVM) cluster via
# the Morpheus Manager's bulk-migration feature (virt-v2v under the hood —
# cold/offline, GA Aug 2025 in Morpheus 8.0.8+).
#
# >>> READ THIS BEFORE RUNNING <<<
# The migration API is NOT documented on apidocs.morpheusdata.com. The
# default endpoint paths below are best-guesses based on Morpheus REST
# conventions; the operator MUST confirm them on this Manager build before
# the live run. Two routes to confirm:
#
#   1. Run scripts/probe-migration-api.sh and inspect which paths return
#      2xx or 405 (= path exists, GET rejected → POST candidate).
#   2. Capture the Tools > Migrations flow in browser DevTools (Network
#      tab → save HAR) and record the calls in scripts/migration-api-notes.md.
#
# Override endpoints via env vars (MORPHEUS_MIGRATION_*) if discovery shows
# they differ from the defaults below — see "Endpoint contract" section.
#
# Configuration via env (auto-sourced from repo-root .env if present):
#   Required: VME_MGR_IP, VME_MGR_ADMIN_PASS
#   Optional: VME_UI_ADMIN_USER (default admin)
#             VCENTER_CLOUD_NAME (default vcsvsan)
#             VME_HVM_CLOUD_NAME (default vme-hvm-cloud)
#             VME_DATASTORE_NAME (default vme-datastore)
#             VME_GROUP_NAME (default vme-lab)
#             MORPHEUS_MIGRATION_CREATE_PATH (default /api/migrations)
#             MORPHEUS_MIGRATION_GET_PATH_TPL (default /api/migrations/{id})
#             MORPHEUS_MIGRATION_EXECUTE_PATH_TPL (default /api/migrations/{id}/execute)
#             VME_MIGRATION_TIMEOUT (default 3600 seconds — virt-v2v conversion
#                                    can be slow on large disks)
#
# Usage:
#   scripts/migrate-vm.sh --source-vm <name> --target-network <vlan100|vlan200|vlan300> \\
#                         --target-plan <plan-name-or-code> [--dry-run] [--no-wait]
#
#   scripts/migrate-vm.sh --list-source-vms     List VMs on the vCenter cloud
#   scripts/migrate-vm.sh --list-target-plans   List KVM service plans
#
# Exit codes:
#   0  migration succeeded (or --dry-run completed, or --no-wait dispatched)
#   1  missing env var / dependency / bad arg
#   2  auth / Manager API failure
#   3  resource not found (source VM, target cloud, network, plan, datastore)
#   4  migration plan create rejected
#   5  preparation phase failed
#   6  implementation phase failed
#   7  post-migration verification failed

set -uo pipefail

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
}

SOURCE_VM=""
TARGET_NETWORK=""
TARGET_PLAN=""
DRY_RUN=0
NO_WAIT=0
LIST_SOURCE=0
LIST_PLANS=0
LIST_NETWORKS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)           usage; exit 0 ;;
    --source-vm)         SOURCE_VM="$2"; shift 2 ;;
    --target-network)    TARGET_NETWORK="$2"; shift 2 ;;
    --target-plan)       TARGET_PLAN="$2"; shift 2 ;;
    --dry-run)           DRY_RUN=1; shift ;;
    --no-wait)           NO_WAIT=1; shift ;;
    --list-source-vms)   LIST_SOURCE=1; shift ;;
    --list-target-plans) LIST_PLANS=1; shift ;;
    --list-networks)     LIST_NETWORKS=1; shift ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

for tool in curl jq; do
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
: "${VCENTER_CLOUD_NAME:=vcsvsan}"
: "${VME_HVM_CLOUD_NAME:=vme-hvm-cloud}"
: "${VME_DATASTORE_NAME:=vme-datastore}"
: "${VME_GROUP_NAME:=vme-lab}"
: "${VME_MIGRATION_TIMEOUT:=3600}"

# ---------------------------------------------------------------------------
# Endpoint contract — SPECULATIVE until confirmed via probe-migration-api.sh
# or DevTools HAR capture. Override any of these via env if discovery diverges.
# {id} placeholder gets sed-replaced at call time.
# ---------------------------------------------------------------------------
: "${MORPHEUS_MIGRATION_CREATE_PATH:=/api/migrations}"
: "${MORPHEUS_MIGRATION_GET_PATH_TPL:=/api/migrations/{id}}"
: "${MORPHEUS_MIGRATION_EXECUTE_PATH_TPL:=/api/migrations/{id}/execute}"

API="https://${VME_MGR_IP}"
CURL=(curl -sS -k --max-time 30)

# ---------- Auth ----------
TOKEN=$("${CURL[@]}" -X POST \
  --data-urlencode "grant_type=password" \
  --data-urlencode "scope=write" \
  --data-urlencode "client_id=morph-api" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" \
  "${API}/oauth/token" | jq -r '.access_token // empty')
[[ -n "${TOKEN}" ]] || { echo "FATAL: bearer-token auth failed" >&2; exit 2; }
AUTH=(-H "Authorization: Bearer ${TOKEN}")

# ---------- License precheck ----------
# Morpheus gates the migration feature AND VM-level inventory discovery behind
# the license tier. On the `core` tier (the default VME Essentials inclusion)
# features.migrations and features.discovery are both false, and the migration
# wizard's source-VM picker returns zero rows regardless of vCenter contents.
# Fail fast with a clear message instead of producing a broken empty plan.
LICENSE=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/license" 2>/dev/null)
LIC_TIER=$(jq -r '.license.productTier // ""' <<< "${LICENSE}")
LIC_MIGR=$(jq -r '.license.features.migrations // false' <<< "${LICENSE}")
LIC_DISC=$(jq -r '.license.features.discovery // false' <<< "${LICENSE}")
if [[ "${LIC_MIGR}" != "true" || "${LIC_DISC}" != "true" ]]; then
  cat >&2 <<EOF
FATAL: Morpheus license does not enable VMware-to-VME migration.
       productTier:           ${LIC_TIER:-<unknown>}
       features.migrations:   ${LIC_MIGR}
       features.discovery:    ${LIC_DISC}

       Both features.migrations and features.discovery must be true. On the
       'core' tier (the default VME Essentials inclusion) both are false,
       so source VMs are never ingested into Morpheus inventory and migration
       plans always end up with an empty servers[] array. Upgrade the
       Morpheus license to a tier that includes migrations (Enterprise) and
       re-run.
EOF
  exit 2
fi
echo "License: tier=${LIC_TIER} features.migrations=true features.discovery=true"

# ---------- Source/target cloud resolution ----------
VCENTER_ZONE_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "name=${VCENTER_CLOUD_NAME}" -G "${API}/api/zones" \
  | jq -r --arg n "${VCENTER_CLOUD_NAME}" \
      '.zones[]? | select(.name==$n and (.zoneType.code // "")=="vmware") | .id' | head -1)
if [[ -z "${VCENTER_ZONE_ID}" || "${VCENTER_ZONE_ID}" == "null" ]]; then
  echo "FATAL: source vCenter cloud '${VCENTER_CLOUD_NAME}' not registered." >&2
  echo "       Run scripts/register-vcenter.sh first." >&2
  exit 3
fi

HVM_ZONE_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "name=${VME_HVM_CLOUD_NAME}" -G "${API}/api/zones" \
  | jq -r --arg n "${VME_HVM_CLOUD_NAME}" \
      '.zones[]? | select(.name==$n) | .id' | head -1)
if [[ -z "${HVM_ZONE_ID}" || "${HVM_ZONE_ID}" == "null" ]]; then
  echo "FATAL: HVM destination cloud '${VME_HVM_CLOUD_NAME}' not found." >&2
  exit 3
fi

# ---------- --list-* short-circuits ----------
if (( LIST_SOURCE )); then
  echo "VMs on vCenter cloud '${VCENTER_CLOUD_NAME}' (id=${VCENTER_ZONE_ID}):"
  printf "  %-6s %-30s %-10s %s\n" "id" "name" "power" "os"
  "${CURL[@]}" "${AUTH[@]}" \
    --data-urlencode "cloudId=${VCENTER_ZONE_ID}" -G "${API}/api/instances?max=500" \
    | jq -r '.instances[] | "\(.id)\t\(.name)\t\(.status // "?")\t\(.serverOs.name // .serverOs.code // "?")"' \
    | awk -F'\t' '{printf "  %-6s %-30s %-10s %s\n", $1, $2, $3, $4}'
  exit 0
fi

if (( LIST_PLANS )); then
  echo "KVM service plans (eligible HVM migration targets):"
  printf "  %-6s %-22s %s\n" "id" "code" "name"
  "${CURL[@]}" "${AUTH[@]}" "${API}/api/service-plans?max=200" \
    | jq -r '.servicePlans[] | select(.provisionType.code=="kvm") | "\(.id)\t\(.code)\t\(.name)"' \
    | awk -F'\t' '{printf "  %-6s %-22s %s\n", $1, $2, $3}'
  exit 0
fi

if (( LIST_NETWORKS )); then
  echo "Compute VLAN networks (HVM migration target networks):"
  printf "  %-6s %-25s %-6s %s\n" "id" "name" "vlan" "cidr"
  "${CURL[@]}" "${AUTH[@]}" "${API}/api/networks?max=200" \
    | jq -r '.networks[] | select((.name // "") | startswith("Compute VLAN ")) | "\(.id)\t\(.name)\t\(.vlanId)\t\(.cidr // "")"' \
    | awk -F'\t' '{printf "  %-6s %-25s %-6s %s\n", $1, $2, $3, $4}'
  exit 0
fi

# ---------- Required args for live invocation ----------
for v in SOURCE_VM TARGET_NETWORK TARGET_PLAN; do
  [[ -z "${!v}" ]] && { echo "FATAL: --${v//_/-} (or --$(tr '[:upper:]' '[:lower:]' <<< "$v" | tr '_' '-')) is required" >&2; usage >&2; exit 1; }
done

# Accept short or long forms for --target-network: vlan100 / 100 / "Compute VLAN 100"
case "${TARGET_NETWORK,,}" in
  vlan100|100) TARGET_NETWORK_NAME="Compute VLAN 100" ;;
  vlan200|200) TARGET_NETWORK_NAME="Compute VLAN 200" ;;
  vlan300|300) TARGET_NETWORK_NAME="Compute VLAN 300" ;;
  *)           TARGET_NETWORK_NAME="${TARGET_NETWORK}" ;;
esac

# ---------- Resolve target network ----------
TARGET_NET_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks?max=200" \
  | jq -r --arg n "${TARGET_NETWORK_NAME}" '.networks[]? | select(.name==$n) | .id' | head -1)
if [[ -z "${TARGET_NET_ID}" || "${TARGET_NET_ID}" == "null" ]]; then
  echo "FATAL: target network '${TARGET_NETWORK_NAME}' not found." >&2
  echo "       Run: $0 --list-networks" >&2
  exit 3
fi

# ---------- Resolve target service plan (KVM only) ----------
TARGET_PLAN_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/service-plans?max=200" \
  | jq -r --arg p "${TARGET_PLAN}" '.servicePlans[]
      | select(.provisionType.code=="kvm" and (.code==$p or .name==$p))
      | .id' | head -1)
if [[ -z "${TARGET_PLAN_ID}" || "${TARGET_PLAN_ID}" == "null" ]]; then
  echo "FATAL: KVM service plan '${TARGET_PLAN}' not found. Run: $0 --list-target-plans" >&2
  exit 3
fi

# ---------- Resolve target datastore ----------
HVM_CLUSTER_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "name=${VME_GROUP_NAME:-vme-lab}" -G "${API}/api/clusters" \
  | jq -r '.clusters[0]?.id // empty')
if [[ -z "${HVM_CLUSTER_ID}" ]]; then
  HVM_CLUSTER_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/clusters?max=50" \
    | jq -r --arg z "${HVM_ZONE_ID}" '.clusters[]? | select((.zone.id // .cloud.id // 0|tostring)==$z) | .id' | head -1)
fi
TARGET_DATASTORE_ID=""
if [[ -n "${HVM_CLUSTER_ID}" ]]; then
  TARGET_DATASTORE_ID=$("${CURL[@]}" "${AUTH[@]}" \
    "${API}/api/clusters/${HVM_CLUSTER_ID}/datastores" 2>/dev/null \
    | jq -r --arg n "${VME_DATASTORE_NAME}" '.datastores[]? | select(.name==$n) | .id' | head -1)
fi
if [[ -z "${TARGET_DATASTORE_ID}" || "${TARGET_DATASTORE_ID}" == "null" ]]; then
  echo "FATAL: target datastore '${VME_DATASTORE_NAME}' not resolvable on HVM cluster." >&2
  exit 3
fi

# ---------- Resolve source VM (Morpheus instance on the vCenter cloud) ----------
SOURCE_VM_JSON=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "cloudId=${VCENTER_ZONE_ID}" \
  --data-urlencode "phrase=${SOURCE_VM}" \
  -G "${API}/api/instances?max=50")
SOURCE_INSTANCE_ID=$(jq -r --arg n "${SOURCE_VM}" \
  '.instances[]? | select(.name==$n) | .id' <<< "${SOURCE_VM_JSON}" | head -1)
if [[ -z "${SOURCE_INSTANCE_ID}" ]]; then
  echo "FATAL: source VM '${SOURCE_VM}' not found on vCenter cloud '${VCENTER_CLOUD_NAME}'." >&2
  echo "       Run: $0 --list-source-vms" >&2
  echo "       (Note: Morpheus must have synced the vCenter inventory; allow ~10 min after register-vcenter.sh)" >&2
  exit 3
fi

SOURCE_DETAIL=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/instances/${SOURCE_INSTANCE_ID}")
SOURCE_NAME=$(jq -r '.instance.name' <<< "${SOURCE_DETAIL}")
SOURCE_POWER=$(jq -r '.instance.status // ""' <<< "${SOURCE_DETAIL}")
SOURCE_OS_CODE=$(jq -r '.instance.serverOs.code // ""' <<< "${SOURCE_DETAIL}")
SOURCE_OS_NAME=$(jq -r '.instance.serverOs.name // ""' <<< "${SOURCE_DETAIL}")
SOURCE_SERVER_ID=$(jq -r '.instance.servers[0]? // empty' <<< "${SOURCE_DETAIL}")

# ---------- Pre-flight: source VM constraints ----------
echo "Source:         id=${SOURCE_INSTANCE_ID} name=${SOURCE_NAME}"
echo "                power=${SOURCE_POWER}  os=${SOURCE_OS_NAME} (${SOURCE_OS_CODE})"

if [[ "${SOURCE_POWER}" != "running" ]]; then
  echo "WARN: source VM is not 'running'. Morpheus' preparation phase requires the VM" >&2
  echo "      powered on so its agent can stage. Continuing anyway — Manager will refuse" >&2
  echo "      with a clearer error if it really needs it." >&2
fi

# OS support matrix per virt-v2v-based driver substitution (Morpheus 8.0.8+).
case "${SOURCE_OS_CODE}" in
  ubuntu.22*|ubuntu.24*|ubuntu.25*|ubuntu.26*) ;;
  rhel.8*|rhel.9*|rhel.10*) ;;
  cent.8*|cent.9*|cent.10*|centos.8*|centos.9*|centos.10*) ;;
  rocky.8*|rocky.9*|rocky.10*|almalinux.8*|almalinux.9*) ;;
  windows.2022*|windows.2025*|windows.server.2022*|windows.server.2025*) ;;
  "") echo "WARN: source VM has no osType.code — Morpheus driver substitution may not run." >&2 ;;
  *)
    cat >&2 <<EOF
WARN: source OS '${SOURCE_OS_CODE}' is not in the Morpheus virt-v2v automated
      driver substitution matrix (Ubuntu 22.04+, RHEL/CentOS/Rocky/AlmaLinux 8+,
      Windows Server 2022+). Migration may still work but virtio drivers may
      need manual install in the guest before cutover.
EOF
    ;;
esac

# Check for attached ISOs (Morpheus blocks migration if a CD-ROM has media).
ISO_COUNT=$(jq -r '
  [.instance.volumes[]?, .instance.controllers[]?]
  | map(select((.deviceName // .type // "") | test("cdrom|iso"; "i")))
  | map(select((.cdrom.iso // .iso // .file // "") | length > 0))
  | length' <<< "${SOURCE_DETAIL}" 2>/dev/null)
if [[ "${ISO_COUNT:-0}" != "0" && -n "${ISO_COUNT}" ]]; then
  echo "FATAL: source VM has ${ISO_COUNT} attached ISO(s). Detach them in vCenter first." >&2
  exit 3
fi

echo "Target:         cloud=${VME_HVM_CLOUD_NAME} (id=${HVM_ZONE_ID})  cluster=${HVM_CLUSTER_ID}"
echo "                network=${TARGET_NETWORK_NAME} (id=${TARGET_NET_ID})"
echo "                datastore=${VME_DATASTORE_NAME} (id=${TARGET_DATASTORE_ID})"
echo "                plan=id=${TARGET_PLAN_ID} (${TARGET_PLAN})"

# ---------- Idempotency: existing in-flight migration for this VM ----------
# Tolerant lookup — if the endpoint 404s on this build we just skip the check.
EXISTING_MIG=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "phrase=${SOURCE_NAME}" -G "${API}${MORPHEUS_MIGRATION_CREATE_PATH}?max=20" \
  2>/dev/null \
  | jq -r --arg n "${SOURCE_NAME}" \
      '(.migrations // .migrationPlans // [])[]? | select((.name // "") | contains($n)) | "id=\(.id) status=\(.status // .state // "?")"' \
      2>/dev/null | head -1)
if [[ -n "${EXISTING_MIG}" ]]; then
  echo "Migration plan already exists for '${SOURCE_NAME}': ${EXISTING_MIG}"
  echo "Nothing to do. Inspect via Manager UI Tools > Migrations, or re-run with a fresh source."
  exit 0
fi

# ---------- Build migration request body (SPECULATIVE shape) ----------
# This shape is inferred from Morpheus' usual create-resource conventions:
#   - top-level singular key wrapping the resource
#   - source/target identified by zone IDs
#   - per-VM mappings inside an `instances` array
# Confirm the actual shape against the DevTools HAR before relying on it.
MIGRATION_NAME="migrate-${SOURCE_NAME}-$(date +%Y%m%d-%H%M%S)"
PAYLOAD=$(jq -nc \
  --arg     name      "${MIGRATION_NAME}" \
  --argjson srcZone   "${VCENTER_ZONE_ID}" \
  --argjson dstZone   "${HVM_ZONE_ID}" \
  --argjson srcInst   "${SOURCE_INSTANCE_ID}" \
  --argjson srcServer "${SOURCE_SERVER_ID:-0}" \
  --argjson netId     "${TARGET_NET_ID}" \
  --argjson dsId      "${TARGET_DATASTORE_ID}" \
  --argjson planId    "${TARGET_PLAN_ID}" \
  --arg     srcName   "${SOURCE_NAME}" \
  '{
    migration: {
      name: $name,
      sourceCloud: { id: $srcZone },
      targetCloud: { id: $dstZone },
      instances: [
        {
          sourceInstance: { id: $srcInst },
          sourceServer: ( if $srcServer == 0 then null else { id: $srcServer } end ),
          targetName: $srcName,
          targetPlan: { id: $planId },
          targetDatastore: { id: $dsId },
          networkMappings: [
            { targetNetwork: { id: $netId } }
          ]
        }
      ]
    }
  }')

# ---------- --dry-run ----------
if (( DRY_RUN )); then
  echo
  echo "DRY RUN: would POST ${API}${MORPHEUS_MIGRATION_CREATE_PATH} with body:"
  jq '.' <<< "${PAYLOAD}"
  echo
  cat <<EOF
NOTE: payload shape is SPECULATIVE until confirmed via DevTools HAR (Tools >
      Migrations) or scripts/probe-migration-api.sh. If the live POST returns
      400 with field-shape errors, capture the UI's actual call and reconcile
      this script with scripts/migration-api-notes.md.
EOF
  exit 0
fi

# ---------- Live: create migration plan ----------
echo
echo "POST ${API}${MORPHEUS_MIGRATION_CREATE_PATH} ..."
RESP=$("${CURL[@]}" "${AUTH[@]}" -X POST \
  -H "Content-Type: application/json" \
  -d "${PAYLOAD}" \
  -w "\n__HTTP:%{http_code}" \
  "${API}${MORPHEUS_MIGRATION_CREATE_PATH}")
HTTP=$(grep -oE '__HTTP:[0-9]+' <<< "${RESP}" | cut -d: -f2)
BODY=${RESP%__HTTP:*}
MIG_ID=$(jq -r '(.migration.id // .migrationPlan.id // .id) // empty' <<< "${BODY}" 2>/dev/null)

echo "HTTP: ${HTTP}"
case "${HTTP}" in
  200|201|202) : ;;
  404)
    echo "FATAL: ${MORPHEUS_MIGRATION_CREATE_PATH} returned 404 — wrong endpoint for this build." >&2
    echo "       Run scripts/probe-migration-api.sh to enumerate alternatives, or capture the" >&2
    echo "       Tools > Migrations call via DevTools HAR and re-run with:" >&2
    echo "         MORPHEUS_MIGRATION_CREATE_PATH=<correct-path> scripts/migrate-vm.sh ..." >&2
    exit 4 ;;
  *)
    echo "FATAL: migration plan create rejected (HTTP ${HTTP}). Response:" >&2
    jq '.' <<< "${BODY}" >&2 2>/dev/null || echo "${BODY:0:2000}" >&2
    exit 4 ;;
esac
if [[ -z "${MIG_ID}" ]]; then
  echo "FATAL: migration plan created but response had no id. Inspect the body:" >&2
  jq '.' <<< "${BODY}" >&2 2>/dev/null
  exit 4
fi
echo "Migration plan created: id=${MIG_ID}"

# ---------- Trigger execution ----------
EXECUTE_PATH="${MORPHEUS_MIGRATION_EXECUTE_PATH_TPL/\{id\}/${MIG_ID}}"
echo
echo "POST ${API}${EXECUTE_PATH} (start migration)..."
EXEC_RESP=$("${CURL[@]}" "${AUTH[@]}" -X POST \
  -H "Content-Type: application/json" \
  -d '{}' \
  -w "\n__HTTP:%{http_code}" \
  "${API}${EXECUTE_PATH}")
EXEC_HTTP=$(grep -oE '__HTTP:[0-9]+' <<< "${EXEC_RESP}" | cut -d: -f2)
EXEC_BODY=${EXEC_RESP%__HTTP:*}
case "${EXEC_HTTP}" in
  200|201|202|204) echo "Migration execution dispatched (HTTP ${EXEC_HTTP})." ;;
  *)
    echo "WARN: execute call returned HTTP ${EXEC_HTTP}. Some Manager builds auto-execute on plan create" >&2
    echo "      and reject this second call as redundant. Body:" >&2
    jq '.' <<< "${EXEC_BODY}" >&2 2>/dev/null || true ;;
esac

if (( NO_WAIT )); then
  echo "--no-wait set; not polling. Inspect progress via Tools > Migrations in the Manager UI."
  exit 0
fi

# ---------- Poll for completion ----------
GET_PATH="${MORPHEUS_MIGRATION_GET_PATH_TPL/\{id\}/${MIG_ID}}"
DEADLINE=$(( $(date +%s) + VME_MIGRATION_TIMEOUT ))
i=0
PHASE="unknown"
while [[ $(date +%s) -lt $DEADLINE ]]; do
  i=$((i+1))
  INFO=$("${CURL[@]}" "${AUTH[@]}" "${API}${GET_PATH}")
  PHASE=$(jq -r '(.migration.status // .migration.state // .migrationPlan.status // .status // "")' <<< "${INFO}")
  PMSG=$(jq -r '(.migration.statusMessage // .migration.message // .migrationPlan.statusMessage // .statusMessage // "")' <<< "${INFO}")
  printf "[%3d] phase=%-16s %s\n" "$i" "${PHASE:-(empty)}" "${PMSG}"
  case "${PHASE,,}" in
    *complete*|*done*|*finished*|*success*|migrated)
      echo "Migration reported complete."
      break ;;
    *fail*|*error*|*reject*|*cancel*)
      echo "FATAL: migration entered failure state '${PHASE}': ${PMSG}" >&2
      exit 6 ;;
  esac
  sleep 15
done
if [[ $(date +%s) -ge $DEADLINE ]]; then
  echo "WARN: migration did not reach a terminal state within ${VME_MIGRATION_TIMEOUT}s. Last phase: ${PHASE}" >&2
  exit 6
fi

# ---------- Post-migration verification ----------
# The migration creates a new Morpheus instance on the HVM cloud. Find it
# by name (Morpheus typically keeps the original name) and verify it's running.
echo
echo "Verifying migrated instance on HVM cloud..."
NEW_INST=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "cloudId=${HVM_ZONE_ID}" \
  --data-urlencode "phrase=${SOURCE_NAME}" \
  -G "${API}/api/instances?max=10")
NEW_ID=$(jq -r --arg n "${SOURCE_NAME}" \
  '.instances[]? | select(.name==$n) | .id' <<< "${NEW_INST}" | head -1)
if [[ -z "${NEW_ID}" ]]; then
  echo "FATAL: no instance named '${SOURCE_NAME}' on HVM cloud after migration." >&2
  exit 7
fi
NEW_DETAIL=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/instances/${NEW_ID}")
NEW_STATUS=$(jq -r '.instance.status // ""' <<< "${NEW_DETAIL}")
NEW_IP=$(jq -r '.instance.connectionInfo[0]?.ip // (.instance.containerDetails[0]?.ip // "")' <<< "${NEW_DETAIL}")
echo "Migrated instance: id=${NEW_ID} status=${NEW_STATUS} ip=${NEW_IP:-<not-yet-reported>}"
if [[ "${NEW_STATUS}" != "running" ]]; then
  echo "WARN: migrated instance status is '${NEW_STATUS}', not 'running'. Inspect the Manager UI." >&2
  exit 7
fi

echo
echo "Migration of '${SOURCE_NAME}' complete: ${VCENTER_CLOUD_NAME} -> ${VME_HVM_CLOUD_NAME} (instance id=${NEW_ID})"
exit 0

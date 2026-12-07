#!/usr/bin/env bash
#
# Registers an external VMware vCenter as a managed cloud in the VME Manager
# (the Morpheus-derived management plane). Uses the Bearer JSON API at
# POST /api/zones — the documented, version-stable surface that works on
# this build.
#
# Note on the UI controller path: an earlier iteration of this script tried
# POST /infrastructure/vmware/clusters (mirroring the pattern that
# register-nsx.sh uses for NSX-T). That endpoint turns out to be a
# *cluster-discovery probe* the UI hits during the Add Cloud wizard, not
# the actual save endpoint — the UI's Save submit happens on a second POST
# to a different path that wasn't captured. The JSON API at /api/zones is
# both simpler (one call) and known to work in VME Essentials 8.1.2, so
# that's what we use. NSX-T, by contrast, only saves via its UI controller
# path; that asymmetry is real, not an oversight.
#
# Configuration via env vars (typically sourced from scripts/vcenter.env):
#
#   Manager auth
#     VME_MGR_IP                    VME Manager IP (e.g. 10.10.0.20)
#     VME_UI_ADMIN_USER             Manager admin username (e.g. neil)
#     VME_MGR_ADMIN_PASS            Manager admin password
#
#   vCenter target
#     VCENTER_NAME                  Display name + code for the cloud
#     VCENTER_URL                   https://vcenter.example.com
#                                   (script appends /sdk if absent)
#     VCENTER_USERNAME              vSphere SSO user (e.g. administrator@vsphere.local)
#     VCENTER_PASSWORD
#     VCENTER_DATACENTER            vSphere datacenter name
#     VCENTER_API_VERSION           Default 7.0
#
#   Optional
#     VCENTER_CLUSTER               Specific cluster; empty = discover all
#     VCENTER_DISK_STORAGE_TYPE     Default 'thin'
#     VCENTER_RPC_MODE              Default 'rpc' (alt 'guestexec')
#     VCENTER_NETWORK_SERVER_NAME   Name of an existing NSX-T (or other) network
#                                   integration to link to this cloud at create.
#                                   Resolved to an id via /api/networks/servers.
#                                   Empty = unmanaged networking.
#     VCENTER_INVENTORY_LEVEL       Cloud inventory mode. Default 'basic'.
#                                   Must be 'basic' or 'full' (NOT 'off') for the
#                                   Morpheus VMware->VME migration feature to
#                                   enumerate source VMs. The Manager default is
#                                   'off', which silently breaks migration even
#                                   though zone.serverCount is updated.
#
# Exit codes:
#   0  success (or already registered)
#   1  missing required env var, dependency, or auth failure
#   2  vmware zone type not licensed in this VME instance
#   3  zone create request rejected by Manager
#   4  zone sync entered 'error' state
#   5  zone sync did not converge inside the wait window

set -uo pipefail

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF

Usage: $0 [--dry-run]
  --dry-run   Print the request body (password redacted) without calling the API.
EOF
}

DRY_RUN=0
case "${1:-}" in
  --help|-h) usage; exit 0 ;;
  --dry-run) DRY_RUN=1 ;;
  "")        ;;
  *)         echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
esac

for tool in curl jq; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

require() {
  if [[ -z "${!1:-}" ]]; then
    echo "FATAL: required env var $1 is unset" >&2
    exit 1
  fi
}
for v in VME_MGR_IP VME_UI_ADMIN_USER VME_MGR_ADMIN_PASS \
         VCENTER_NAME VCENTER_URL VCENTER_USERNAME VCENTER_PASSWORD \
         VCENTER_DATACENTER; do
  require "$v"
done
: "${VCENTER_API_VERSION:=7.0}"
: "${VCENTER_CLUSTER:=}"
: "${VCENTER_DISK_STORAGE_TYPE:=thin}"
: "${VCENTER_RPC_MODE:=rpc}"
: "${VCENTER_NETWORK_SERVER_NAME:=}"
: "${VCENTER_INVENTORY_LEVEL:=basic}"

case "${VCENTER_INVENTORY_LEVEL}" in
  off|basic|full) ;;
  *) echo "FATAL: VCENTER_INVENTORY_LEVEL must be off|basic|full (got '${VCENTER_INVENTORY_LEVEL}')" >&2; exit 1 ;;
esac

case "${VCENTER_URL}" in
  */sdk) VCENTER_SDK_URL="${VCENTER_URL}" ;;
  *)     VCENTER_SDK_URL="${VCENTER_URL%/}/sdk" ;;
esac

API="https://${VME_MGR_IP}"
CURL=(curl -sS -k --max-time 30)

# ---------- 1. Authenticate (Bearer) ----------
TOKEN=$("${CURL[@]}" -X POST \
  --data-urlencode "grant_type=password" \
  --data-urlencode "scope=write" \
  --data-urlencode "client_id=morph-api" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" \
  "${API}/oauth/token" | jq -r '.access_token // empty')

if [[ -z "${TOKEN}" ]]; then
  echo "FATAL: bearer-token authentication to ${API} failed — check VME_UI_ADMIN_USER/PASS" >&2
  exit 1
fi
AUTH=(-H "Authorization: Bearer ${TOKEN}")

# ---------- 2. License precheck ----------
VMWARE_TYPE_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/zone-types" \
  | jq -r '.zoneTypes[]? | select(.code=="vmware") | .id' | head -1)

if [[ -z "${VMWARE_TYPE_ID}" || "${VMWARE_TYPE_ID}" == "null" ]]; then
  cat >&2 <<EOF
FATAL: the 'vmware' (vCenter) zone type is not present in this VME instance.

Most likely cause: VME Essentials (the default trial / base SKU) is licensed
for HVM only; multi-hypervisor cloud types like VMware vCenter require a
broader Morpheus Enterprise license.

To confirm, log into the Manager UI and check Infrastructure -> Clouds -> Add:
if 'VMware vCenter' is absent from the Type dropdown, it is a license issue,
not a build problem.
EOF
  exit 2
fi
echo "License OK: vmware zone type present (id=${VMWARE_TYPE_ID})."

# ---------- 3. Idempotency: skip if a zone with this name exists ----------
EXISTING_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "name=${VCENTER_NAME}" -G "${API}/api/zones" \
  | jq -r --arg n "${VCENTER_NAME}" '.zones[]? | select(.name==$n) | .id' | head -1)

if [[ -n "${EXISTING_ID}" && "${EXISTING_ID}" != "null" ]]; then
  echo "Cloud '${VCENTER_NAME}' already registered (id=${EXISTING_ID}). Nothing to do."
  CURRENT_INV=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/zones/${EXISTING_ID}" \
    | jq -r '.zone.inventoryLevel // ""')
  if [[ "${CURRENT_INV}" == "off" || -z "${CURRENT_INV}" ]]; then
    cat >&2 <<EOF
WARN: existing zone has inventoryLevel='${CURRENT_INV:-<unset>}'. Migration
      requires inventoryLevel='basic' or 'full'. To enable without re-registering:

  curl -sk -X PUT -H "Authorization: Bearer \$TOKEN" -H "Content-Type: application/json" \\
    -d '{"zone":{"inventoryLevel":"${VCENTER_INVENTORY_LEVEL}"}}' \\
    "${API}/api/zones/${EXISTING_ID}"
EOF
  fi
  exit 0
fi

# ---------- 4. Resolve network server (NSX) id if requested ----------
NS_ID=""
if [[ -n "${VCENTER_NETWORK_SERVER_NAME}" ]]; then
  NS_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks/servers" \
    | jq -r --arg n "${VCENTER_NETWORK_SERVER_NAME}" \
      '.networkServers[]? | select(.name==$n) | .id' | head -1)
  if [[ -z "${NS_ID}" || "${NS_ID}" == "null" ]]; then
    echo "FATAL: requested network server '${VCENTER_NETWORK_SERVER_NAME}' not found." >&2
    echo "       Register it first (e.g. scripts/register-nsx.sh) or unset" >&2
    echo "       VCENTER_NETWORK_SERVER_NAME to skip the linkage." >&2
    exit 1
  fi
  echo "Will link cloud to network server '${VCENTER_NETWORK_SERVER_NAME}' (id=${NS_ID})."
fi

# ---------- 5. Build the zone-create JSON payload ----------
# config.* uses the field names the Morpheus UI form posts, not the older
# 'credential.username' / 'credential.password' shape (which the API rejects
# with "Enter a username" on this build).
PAYLOAD=$(jq -nc \
  --arg     name        "${VCENTER_NAME}" \
  --arg     code        "${VCENTER_NAME}" \
  --arg     location    "${VCENTER_DATACENTER}" \
  --argjson typeId      "${VMWARE_TYPE_ID}" \
  --arg     apiUrl      "${VCENTER_SDK_URL}" \
  --arg     datacenter  "${VCENTER_DATACENTER}" \
  --arg     cluster     "${VCENTER_CLUSTER}" \
  --arg     apiVersion  "${VCENTER_API_VERSION}" \
  --arg     diskType    "${VCENTER_DISK_STORAGE_TYPE}" \
  --arg     rpcMode     "${VCENTER_RPC_MODE}" \
  --arg     username    "${VCENTER_USERNAME}" \
  --arg     password    "${VCENTER_PASSWORD}" \
  --arg     nsId        "${NS_ID}" \
  --arg     invLevel    "${VCENTER_INVENTORY_LEVEL}" \
  '{
    zone: {
      name:           $name,
      code:           $code,
      location:       $location,
      zoneType:       { id: $typeId, code: "vmware" },
      inventoryLevel: $invLevel,
      config: ({
        apiUrl:           $apiUrl,
        username:         $username,
        password:         $password,
        datacenter:       $datacenter,
        cluster:          $cluster,
        apiVersion:       $apiVersion,
        diskStorageType:  $diskType,
        rpcMode:          $rpcMode
      } + (if $nsId == "" then {} else { networkServer: { id: ($nsId|tonumber) } } end))
    }
  }')

if (( DRY_RUN )); then
  echo "DRY RUN: would POST ${API}/api/zones with body:"
  jq '.zone.config.password = "***REDACTED***"' <<< "${PAYLOAD}"
  exit 0
fi

# ---------- 6. Create the zone ----------
CREATE=$("${CURL[@]}" -X POST "${AUTH[@]}" \
  -H "Content-Type: application/json" \
  --data "${PAYLOAD}" \
  "${API}/api/zones")

SUCCESS=$(jq -r '.success' <<< "${CREATE}")
ZONE_ID=$(jq -r '.zone.id // empty' <<< "${CREATE}")

if [[ "${SUCCESS}" != "true" || -z "${ZONE_ID}" ]]; then
  echo "FATAL: zone create rejected by Manager. Response:" >&2
  jq . <<< "${CREATE}" >&2
  exit 3
fi
echo "Created vCenter cloud '${VCENTER_NAME}' (zone id=${ZONE_ID})."

# ---------- 7. Wait for first sync ----------
echo "Waiting for initial vCenter sync to complete..."
for i in $(seq 1 60); do
  ZONE=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/zones/${ZONE_ID}")
  STATE=$(jq -r '.zone.status // ""' <<< "${ZONE}")
  STATE_MSG=$(jq -r '.zone.statusMessage // ""' <<< "${ZONE}")
  printf "[%2d] status=%-12s  %s\n" "$i" "${STATE:-unknown}" "${STATE_MSG}"
  case "${STATE}" in
    ok)
      echo "vCenter sync complete." ;&
    error)
      [[ "${STATE}" == "error" ]] && { echo "FATAL: sync entered error state: ${STATE_MSG}" >&2; exit 4; }
      break ;;
    syncing|initializing|"")
      sleep 10 ;;
    *)
      sleep 10 ;;
  esac
  if (( i == 60 )); then
    echo "WARN: sync did not complete within ~10 minutes. Inspect the Manager UI" >&2
    echo "      under Infrastructure -> Clouds -> ${VCENTER_NAME}." >&2
    exit 5
  fi
done

# ---------- 8. Backfill the network server's zone back-reference ----------
# Morpheus stores the cloud->NSX link on the zone side (zone.config.networkServer.id)
# but does NOT auto-populate the reverse pointer on the integration. Until the
# integration's zoneId is set AND a refresh is triggered, it permanently
# displays "No associated cloud" — cosmetic but confusing. Set it now.
if [[ -n "${NS_ID}" ]]; then
  echo "Setting back-reference: networkServer ${NS_ID}.zoneId = ${ZONE_ID}"
  PUT_BODY=$(jq -nc --arg url "${NSX_URL:-}" --argjson zid "${ZONE_ID}" '
    {networkServer: ({zone:{id:$zid}, zoneId:$zid, enabled:true}
      + (if $url == "" then {} else {serviceUrl:$url} end))}')
  PUT_RESP=$("${CURL[@]}" -X PUT "${AUTH[@]}" \
    -H "Content-Type: application/json" --data "${PUT_BODY}" \
    "${API}/api/networks/servers/${NS_ID}")
  if [[ "$(jq -r '.success' <<< "${PUT_RESP}")" != "true" ]]; then
    echo "WARN: failed to set back-reference. NSX may stay in 'No associated cloud' state." >&2
    jq . <<< "${PUT_RESP}" >&2
  else
    # Trigger a refresh so NSX recomputes its status with the new back-ref.
    "${CURL[@]}" -X POST "${AUTH[@]}" "${API}/api/networks/servers/${NS_ID}/refresh" >/dev/null
    # Poll briefly — refresh-then-ok typically completes in <30s.
    for i in $(seq 1 12); do
      NS_STATE=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks/servers/${NS_ID}" \
        | jq -r '.networkServer.status // ""')
      [[ "${NS_STATE}" == "ok" ]] && { echo "NSX integration status -> ok"; break; }
      [[ "${NS_STATE}" == "error" ]] && {
        NS_MSG=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks/servers/${NS_ID}" \
          | jq -r '.networkServer.statusMessage // ""')
        echo "WARN: NSX still reports error after back-ref + refresh: ${NS_MSG}" >&2
        break; }
      sleep 5
    done
  fi
fi

exit 0

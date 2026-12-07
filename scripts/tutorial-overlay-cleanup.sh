#!/usr/bin/env bash
#
# Tutorial step 5: tear down the overlay tutorial — delete both VMs, delete
# the Morpheus Network record bound to the vxln bridge, and remove the state
# file. Safe to re-run; missing pieces are no-ops.
#
# Reads artifacts/tutorial-overlay-state.json for VM instance IDs. Falls back
# to scanning Morpheus by name if the state file is missing.
#
# Env vars:
#   VME_MGR_IP, VME_MGR_ADMIN_PASS, VME_UI_ADMIN_USER (auth)
#   VME_OVERLAY_NETWORK_NAME   Default: Tutorial Overlay
#   VME_OVERLAY_VM_NAME_PREFIX Default: vme-overlay-vm-  (used for fallback scan)

set -uo pipefail

for tool in curl jq; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

require_var() { [ -n "${!1:-}" ] || { echo "FATAL: $1 must be set${2:+ ($2)}" >&2; exit 1; }; }
require_var VME_MGR_IP
require_var VME_MGR_ADMIN_PASS
: "${VME_UI_ADMIN_USER:=admin}"
: "${VME_OVERLAY_NETWORK_NAME:=Tutorial Overlay}"
: "${VME_OVERLAY_VM_NAME_PREFIX:=vme-overlay-vm-}"

STATE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/artifacts"
STATE_FILE="${STATE_DIR}/tutorial-overlay-state.json"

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

# ---------- Collect instances to delete (id + name from one API call) ----------
SCAN_JSON=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "phrase=${VME_OVERLAY_VM_NAME_PREFIX}" \
  -G "${API}/api/instances?max=200")
# Merge state-file IDs (in case the instance name has drifted) with the
# prefix scan. jq -c emits one "id name" pair per line.
{
  if [[ -f "${STATE_FILE}" ]]; then
    jq -r '.vms[]? | select(.instance_id) | "\(.instance_id) \(.name)"' "${STATE_FILE}"
  fi
  jq -r --arg p "${VME_OVERLAY_VM_NAME_PREFIX}" \
    '.instances[]? | select(.name | startswith($p)) | "\(.id) \(.name)"' <<< "${SCAN_JSON}"
} | awk '!seen[$1]++' > /tmp/.overlay-cleanup-targets.$$

TARGET_COUNT=$(wc -l < /tmp/.overlay-cleanup-targets.$$ | tr -d ' ')
if [[ "${TARGET_COUNT}" == "0" ]]; then
  echo "No matching instances found."
else
  echo "Will delete ${TARGET_COUNT} instance(s):"
  sed 's/^/  /' /tmp/.overlay-cleanup-targets.$$
fi

# ---------- Delete instances ----------
INSTANCE_IDS=()
while IFS=' ' read -r id name; do
  [[ -z "${id}" ]] && continue
  INSTANCE_IDS+=("${id}")
  echo "DELETE /api/instances/${id}  (${name})"
  RESP=$("${CURL[@]}" "${AUTH[@]}" -X DELETE \
    -w "\n__HTTP:%{http_code}" \
    "${API}/api/instances/${id}?preserveVolumes=false&keepBackups=false&releaseEIPs=true")
  HTTP=$(grep -oE '__HTTP:[0-9]+' <<< "${RESP}" | cut -d: -f2)
  BODY=${RESP%__HTTP:*}
  if [[ "${HTTP}" == "200" ]]; then
    echo "  accepted (HTTP 200)"
  elif [[ "${HTTP}" == "404" ]]; then
    echo "  already gone (HTTP 404)"
  else
    echo "  WARN: HTTP ${HTTP}  body=${BODY:0:300}" >&2
  fi
done < /tmp/.overlay-cleanup-targets.$$
rm -f /tmp/.overlay-cleanup-targets.$$

# ---------- Wait until instances disappear ----------
if [[ "${#INSTANCE_IDS[@]}" != "0" ]]; then
  echo "Waiting for instance(s) to disappear (up to 180s)..."
  DEADLINE=$(( $(date +%s) + 180 ))
  while [[ $(date +%s) -lt $DEADLINE ]]; do
    STILL_THERE=$("${CURL[@]}" "${AUTH[@]}" \
      --data-urlencode "phrase=${VME_OVERLAY_VM_NAME_PREFIX}" \
      -G "${API}/api/instances?max=200" \
      | jq --arg p "${VME_OVERLAY_VM_NAME_PREFIX}" \
          '[.instances[]? | select(.name | startswith($p))] | length')
    [[ "${STILL_THERE}" == "0" ]] && { echo "  all gone."; break; }
    printf "  %d still present...\r" "${STILL_THERE}"
    sleep 5
  done
fi

# ---------- Delete network ----------
NET_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "phrase=${VME_OVERLAY_NETWORK_NAME}" -G "${API}/api/networks" \
  | jq -r --arg n "${VME_OVERLAY_NETWORK_NAME}" \
      '.networks[]? | select(.name==$n) | .id' | head -1)

if [[ -n "${NET_ID}" && "${NET_ID}" != "null" ]]; then
  echo "DELETE /api/networks/${NET_ID}  (${VME_OVERLAY_NETWORK_NAME})"
  RESP=$("${CURL[@]}" "${AUTH[@]}" -X DELETE \
    -w "\n__HTTP:%{http_code}" \
    "${API}/api/networks/${NET_ID}")
  HTTP=$(grep -oE '__HTTP:[0-9]+' <<< "${RESP}" | cut -d: -f2)
  BODY=${RESP%__HTTP:*}
  if [[ "${HTTP}" == "200" ]]; then
    echo "  accepted (HTTP 200)"
  else
    echo "  WARN: HTTP ${HTTP}  body=${BODY:0:300}" >&2
  fi
else
  echo "Network '${VME_OVERLAY_NETWORK_NAME}' not present — nothing to delete."
fi

# ---------- Clean state + captures ----------
if [[ -f "${STATE_FILE}" ]]; then
  rm -f "${STATE_FILE}"
  echo "Removed state file: ${STATE_FILE}"
fi
for cap in "${STATE_DIR}"/overlay-cap-*.txt; do
  [[ -f "${cap}" ]] && rm -f "${cap}" && echo "Removed capture: ${cap}"
done

echo "Cleanup complete."

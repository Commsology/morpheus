#!/usr/bin/env bash
#
# Adds an existing HVM host (already provisioned with hpe-vm.deb) to a
# Morpheus / VME cluster via the documented JSON API.
#
#   POST /api/clusters/{clusterId}/servers     create
#   DELETE /api/clusters/{clusterId}/servers/{id}    remove
#
# (Despite `GET /api/clusters/{id}/servers` returning "Cluster type
# 'mvm-cluster' does not support resource type 'server'", the POST does
# work. Read/write asymmetry, confirmed by probe.)
#
# !!! NOT YET TESTED ON LIVE HOST ADD !!!
#
# The audit that surfaced this path got as far as Morpheus's SSH
# reachability check before bailing out (the probe used an unreachable
# IP). The previous form-based implementation is preserved alongside as
#
#   scripts/add-hvm-host.sh.formpost
#
# If this JSON version fails on a real host-add (e.g. missing fields
# Morpheus needs but the audit body didn't), fall back to the .formpost
# version which is known to work end-to-end.
#
# What this script does:
#   1. Bearer auth.
#   2. Resolve cluster id (by name), cloud id (from env), and the
#      Morpheus internal ids for the host's serverType (mvmHost) and
#      service plan (manual-default). Dynamic resolution rather than
#      hardcoded ids, so different Morpheus versions still work.
#   3. POST a minimal JSON body to /api/clusters/{cid}/servers.
#   4. Verify the host appears in /api/servers.
#
# Configuration via env vars:
#
#   Required
#     VME_MGR_IP             VME Manager IP, e.g. 10.10.0.20
#     VME_MGR_ADMIN_PASS     Master admin password
#
#   Optional, with sensible defaults
#     VME_UI_ADMIN_USER      Default: admin
#     VME_CLUSTER_NAME       Default: vme-cluster
#     VME_CLOUD_ID           Default: 1
#     MGMT_IFACE             Default: enp177s0np0
#                            Network interface name the host's mgmt IP lives
#                            on (Morpheus binds the cluster mgmt traffic to
#                            this interface — defaulted to the SR-IOV VF
#                            name that the build provisions on pci1).
#     VME_HOST_SSH_USER      Default: root
#     VME_HOST_SSH_PASS      Default: (empty)  — Morpheus uses the agent
#                            key it has on file if no password is given.
#                            Set this if your hosts require password auth
#                            for the initial add. NEVER pass via CLI flag
#                            (would leak via /proc/.../cmdline); env var
#                            only.
#
# Positional arguments:
#   $1  host_name   e.g. vme-bm-03
#   $2  host_ip     e.g. 10.10.0.6
#
# Exit codes:
#   0  host added (or already present)
#   1  missing arg, env, or dependency
#   2  authentication or API error
#   3  cluster / serverType / plan resolution failed
#   4  add-host POST rejected

set -uo pipefail

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF

Usage: $0 <host_name> <host_ip> [--dry-run]
  e.g. $0 vme-bm-03 10.10.0.6
EOF
}

DRY_RUN=0
ARGS=()
for arg in "$@"; do
  case "$arg" in
    --help|-h) usage; exit 0 ;;
    --dry-run) DRY_RUN=1 ;;
    *)         ARGS+=("$arg") ;;
  esac
done

if [[ ${#ARGS[@]} -lt 2 ]]; then
  usage >&2; exit 1
fi

HOST_NAME="${ARGS[0]}"
HOST_IP="${ARGS[1]}"

for tool in curl jq; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

require_var() { [ -n "${!1:-}" ] || { echo "FATAL: $1 must be set${2:+ ($2)}" >&2; exit 1; }; }
require_var VME_MGR_IP
require_var VME_MGR_ADMIN_PASS
: "${VME_UI_ADMIN_USER:=admin}"
: "${VME_CLUSTER_NAME:=vme-cluster}"
: "${VME_CLOUD_ID:=1}"
: "${MGMT_IFACE:=enp177s0np0}"
: "${VME_HOST_SSH_USER:=root}"
: "${VME_HOST_SSH_PASS:=}"

API="https://${VME_MGR_IP}"
CURL=(curl -sS -k --max-time 30)

# ---------- 1. Bearer auth ----------
TOKEN=$("${CURL[@]}" -X POST \
  --data-urlencode "grant_type=password" \
  --data-urlencode "scope=write" \
  --data-urlencode "client_id=morph-api" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" \
  "${API}/oauth/token" | jq -r '.access_token // empty')

if [[ -z "${TOKEN}" ]]; then
  echo "FATAL: bearer-token auth failed" >&2; exit 2
fi
AUTH=(-H "Authorization: Bearer ${TOKEN}")

# ---------- 2. Resolve cluster id ----------
CID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "name=${VME_CLUSTER_NAME}" -G "${API}/api/clusters" \
  | jq -r --arg n "${VME_CLUSTER_NAME}" '.clusters[]? | select(.name==$n) | .id' | head -1)

if [[ -z "${CID}" || "${CID}" == "null" ]]; then
  echo "FATAL: cluster '${VME_CLUSTER_NAME}' not found" >&2
  exit 3
fi

# ---------- 3. Idempotency: skip if host already in inventory ----------
EXISTING=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/servers?max=100" \
  | jq -r --arg name "${HOST_NAME}" --arg ip "${HOST_IP}" \
      '.servers[]? | select(.name==$name or .internalIp==$ip or .sshHost==$ip)
       | "id=\(.id) name=\(.name) status=\(.status) ip=\(.sshHost // .internalIp)"')

if [[ -n "${EXISTING}" ]]; then
  echo "Host already in Morpheus inventory:"
  printf '  %s\n' "${EXISTING}"
  echo "Nothing to do."
  exit 0
fi

# ---------- 4. Resolve serverType id (mvmHost) and plan id (manual-default) ----------
SERVER_TYPE_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "phrase=mvm" -G "${API}/api/server-types?max=20" \
  | jq -r '.serverTypes[]? | select(.code=="mvmHost") | .id' | head -1)

if [[ -z "${SERVER_TYPE_ID}" || "${SERVER_TYPE_ID}" == "null" ]]; then
  echo "FATAL: could not resolve serverType id for code=mvmHost" >&2
  echo "       Probe: GET ${API}/api/server-types?phrase=mvm" >&2
  exit 3
fi

PLAN_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "phrase=manual" -G "${API}/api/service-plans?max=20" \
  | jq -r '.servicePlans[]? | select(.code=="manual-default") | .id' | head -1)

if [[ -z "${PLAN_ID}" || "${PLAN_ID}" == "null" ]]; then
  echo "FATAL: could not resolve service plan id for code=manual-default" >&2
  echo "       Probe: GET ${API}/api/service-plans?phrase=manual" >&2
  exit 3
fi

echo "Cluster:        id=${CID} name=${VME_CLUSTER_NAME}"
echo "serverType:     id=${SERVER_TYPE_ID} (mvmHost)"
echo "plan:           id=${PLAN_ID} (manual-default)"

# ---------- 5. Build JSON body ----------
PAYLOAD=$(jq -n \
  --arg     name      "${HOST_NAME}" \
  --arg     ip        "${HOST_IP}" \
  --arg     iface     "${MGMT_IFACE}" \
  --arg     sshUser   "${VME_HOST_SSH_USER}" \
  --arg     sshPass   "${VME_HOST_SSH_PASS}" \
  --argjson cloudId   "${VME_CLOUD_ID}" \
  --argjson typeId    "${SERVER_TYPE_ID}" \
  --argjson planId    "${PLAN_ID}" \
  '{
    server: {
      name:             $name,
      hostname:         $name,
      sshHost:          $ip,
      sshUsername:      $sshUser,
      sshPassword:      $sshPass,
      serverType:       { id: $typeId },
      plan:             { id: $planId },
      cloud:            { id: $cloudId },
      networkInterface: $iface
    }
  }')

if (( DRY_RUN )); then
  echo
  echo "DRY RUN: would POST ${API}/api/clusters/${CID}/servers"
  jq '.server.sshPassword = (if .server.sshPassword == "" then "<empty>" else "***REDACTED***" end)' <<< "${PAYLOAD}"
  exit 0
fi

# ---------- 6. POST ----------
RESP=$("${CURL[@]}" "${AUTH[@]}" -X POST \
  -H "Content-Type: application/json" \
  -d "${PAYLOAD}" \
  -w "\n__HTTP:%{http_code}" \
  "${API}/api/clusters/${CID}/servers")

HTTP=$(grep -oE '__HTTP:[0-9]+' <<< "${RESP}" | cut -d: -f2)
BODY=${RESP%__HTTP:*}
SUCCESS=$(jq -r '.success // false' <<< "${BODY}" 2>/dev/null)

if [[ "${HTTP}" == "200" && "${SUCCESS}" == "true" ]]; then
  SID=$(jq -r '.server.id // ""' <<< "${BODY}")
  echo "Host '${HOST_NAME}' (${HOST_IP}) accepted into cluster ${CID}${SID:+ as server id=${SID}}."
  echo "Morpheus will SSH in and configure the HVM agent over the next ~5-10 minutes."
  echo "Watch progress: /api/servers/${SID:-<id>} → .status, .powerState, .agentInstalled"
  exit 0
fi

echo "FATAL: host add rejected. HTTP ${HTTP}. Response body:" >&2
jq '.' <<< "${BODY}" >&2 2>/dev/null || echo "${BODY:0:1500}" >&2
echo >&2
echo "If this is a previously-working pattern that just broke, fall back to:" >&2
echo "  scripts/add-hvm-host.sh.formpost ${HOST_NAME} ${HOST_IP}" >&2
exit 4

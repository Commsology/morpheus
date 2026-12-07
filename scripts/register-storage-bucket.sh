#!/usr/bin/env bash
#
# Registers (or updates) a Morpheus Storage Bucket pointing at a COS bucket
# via the documented JSON API.
#
#   POST /api/storage-buckets           create
#   PUT  /api/storage-buckets/{id}      update (partial body accepted)
#   GET  /api/storage-buckets           idempotency check
#
# Idempotency: discovers existing records by name. If a record exists the
# script PUTs role/config updates onto it; otherwise it POSTs a new one.
#
# Roles determine which "default*" flags are turned on:
#
#   role=images       defaultVirtualImageTarget=on
#                     defaultDeploymentTarget=on
#                     defaultBackupTarget=off
#   role=vm-backups   defaultBackupTarget=on
#                     defaultVirtualImageTarget=off
#                     defaultDeploymentTarget=off
#   role=mgr-backups  ALL default flags OFF — this bucket is for the Manager
#                     VM appliance backup cron only (Step 17.5); Morpheus
#                     should not auto-target it.
#
# Configuration via env vars:
#
#   Required
#     VME_MGR_IP                 e.g. 10.10.0.20
#     VME_MGR_ADMIN_PASS
#     VME_COS_HMAC_ACCESS_KEY
#     VME_COS_HMAC_SECRET_KEY
#
#   Optional, with defaults
#     VME_UI_ADMIN_USER          Default: admin
#     VME_COS_S3_ENDPOINT_DIRECT Default: derived from VME_REGION
#                                Direct endpoint = IBM Cloud internal
#                                backbone path, no CSE config required.
#
# Arguments:
#   --name <name>     Morpheus storage bucket display name (e.g. vme-cos-images)
#   --bucket <name>   COS bucket name (e.g. vme-images-3cfdf229)
#   --role  <role>    images | vm-backups | mgr-backups
#   --endpoint <url>  Override S3 endpoint (defaults to direct endpoint)
#   --dry-run         Print the JSON body, do not POST/PUT
#
# Exit codes:
#   0  bucket registered (created or updated to match args)
#   1  missing arg, env, or dependency
#   2  authentication or API error
#   4  POST/PUT rejected

set -uo pipefail

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF

Example:
  $0 --name vme-cos-images --bucket vme-images-3cfdf229 --role images
EOF
}

NAME=""
BUCKET=""
ROLE=""
ENDPOINT_OVERRIDE=""
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)   usage; exit 0 ;;
    --name)      NAME="$2"; shift 2 ;;
    --bucket)    BUCKET="$2"; shift 2 ;;
    --role)      ROLE="$2"; shift 2 ;;
    --endpoint)  ENDPOINT_OVERRIDE="$2"; shift 2 ;;
    --dry-run)   DRY_RUN=1; shift ;;
    *)           echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

for v in NAME BUCKET ROLE; do
  if [[ -z "${!v}" ]]; then
    echo "FATAL: --${v,,} is required" >&2
    usage >&2
    exit 1
  fi
done

case "${ROLE}" in
  images|vm-backups|mgr-backups) ;;
  *) echo "FATAL: --role must be one of: images, vm-backups, mgr-backups" >&2; exit 1 ;;
esac

for tool in curl jq; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

require_var() { [ -n "${!1:-}" ] || { echo "FATAL: $1 must be set${2:+ ($2)}" >&2; exit 1; }; }
require_var VME_MGR_IP
require_var VME_MGR_ADMIN_PASS
require_var VME_COS_HMAC_ACCESS_KEY
require_var VME_COS_HMAC_SECRET_KEY
: "${VME_UI_ADMIN_USER:=admin}"
: "${VME_REGION:=eu-de}"
: "${VME_COS_S3_ENDPOINT_DIRECT:=s3.direct.${VME_REGION}.cloud-object-storage.appdomain.cloud}"

ENDPOINT="${ENDPOINT_OVERRIDE:-https://${VME_COS_S3_ENDPOINT_DIRECT}}"

# Role -> default-flag matrix
case "${ROLE}" in
  images)      DEF_BACKUP=false DEF_DEPLOY=true  DEF_VIMG=true  ;;
  vm-backups)  DEF_BACKUP=true  DEF_DEPLOY=false DEF_VIMG=false ;;
  mgr-backups) DEF_BACKUP=false DEF_DEPLOY=false DEF_VIMG=false ;;
esac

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

# ---------- 2. Discover existing record by name ----------
EXISTING_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/storage-buckets?max=100" \
  | jq -r --arg n "${NAME}" '.storageBuckets[]? | select(.name==$n) | .id' | head -1)

# ---------- 3. Build JSON body ----------
# On UPDATE, send only the role flags + config — Morpheus PUT accepts
# partial bodies and we don't want to re-send credentials unless needed.
# On CREATE, include everything.
if [[ -n "${EXISTING_ID}" && "${EXISTING_ID}" != "null" ]]; then
  echo "Storage bucket '${NAME}' exists (id=${EXISTING_ID}); will UPDATE"
  METHOD=PUT
  URL="${API}/api/storage-buckets/${EXISTING_ID}"
  PAYLOAD=$(jq -n \
    --arg     name      "${NAME}" \
    --arg     bucket    "${BUCKET}" \
    --arg     endpoint  "${ENDPOINT}" \
    --arg     accessKey "${VME_COS_HMAC_ACCESS_KEY}" \
    --arg     secretKey "${VME_COS_HMAC_SECRET_KEY}" \
    --argjson defBackup "${DEF_BACKUP}" \
    --argjson defDeploy "${DEF_DEPLOY}" \
    --argjson defVimg   "${DEF_VIMG}" \
    '{
      storageBucket: {
        name:                       $name,
        bucketName:                  $bucket,
        config:                      { accessKey: $accessKey, secretKey: $secretKey, endpoint: $endpoint, region: "" },
        defaultBackupTarget:        $defBackup,
        defaultDeploymentTarget:    $defDeploy,
        defaultVirtualImageTarget:  $defVimg
      }
    }')
else
  echo "Storage bucket '${NAME}' not found; will CREATE"
  METHOD=POST
  URL="${API}/api/storage-buckets"
  PAYLOAD=$(jq -n \
    --arg     name      "${NAME}" \
    --arg     bucket    "${BUCKET}" \
    --arg     endpoint  "${ENDPOINT}" \
    --arg     accessKey "${VME_COS_HMAC_ACCESS_KEY}" \
    --arg     secretKey "${VME_COS_HMAC_SECRET_KEY}" \
    --argjson defBackup "${DEF_BACKUP}" \
    --argjson defDeploy "${DEF_DEPLOY}" \
    --argjson defVimg   "${DEF_VIMG}" \
    '{
      storageBucket: {
        name:                       $name,
        providerType:               "s3",
        bucketName:                 $bucket,
        active:                     true,
        config:                     { accessKey: $accessKey, secretKey: $secretKey, endpoint: $endpoint, region: "" },
        defaultBackupTarget:        $defBackup,
        defaultDeploymentTarget:    $defDeploy,
        defaultVirtualImageTarget:  $defVimg
      }
    }')
fi

echo "Target: ${METHOD} ${URL}"
echo "Role:   ${ROLE}  (backup=${DEF_BACKUP} deploy=${DEF_DEPLOY} virtualImage=${DEF_VIMG})"
echo "Endpoint: ${ENDPOINT}"
echo "Bucket:   ${BUCKET}"

if (( DRY_RUN )); then
  echo
  echo "DRY RUN: would ${METHOD} body (secret redacted):"
  jq '.storageBucket.config.secretKey = "***REDACTED***"' <<< "${PAYLOAD}"
  exit 0
fi

# ---------- 4. Send ----------
RESP=$("${CURL[@]}" "${AUTH[@]}" -X "${METHOD}" \
  -H "Content-Type: application/json" \
  -d "${PAYLOAD}" \
  -w "\n__HTTP:%{http_code}" \
  "${URL}")

HTTP=$(grep -oE '__HTTP:[0-9]+' <<< "${RESP}" | cut -d: -f2)
BODY=${RESP%__HTTP:*}
SUCCESS=$(jq -r '.success // false' <<< "${BODY}" 2>/dev/null)

if [[ "${HTTP}" == "200" && "${SUCCESS}" == "true" ]]; then
  REC=$(jq '.storageBucket' <<< "${BODY}")
  NEW_ID=$(jq -r '.id' <<< "${REC}")
  FLAGS=$(jq -r '"backup=\(.defaultBackupTarget) deploy=\(.defaultDeploymentTarget) virtualImage=\(.defaultVirtualImageTarget)"' <<< "${REC}")
  if [[ "${METHOD}" == "PUT" ]]; then
    echo "Storage bucket '${NAME}' updated (id=${NEW_ID}, ${FLAGS})."
  else
    echo "Storage bucket '${NAME}' created (id=${NEW_ID}, ${FLAGS})."
  fi
  exit 0
fi

echo "FATAL: ${METHOD} rejected. HTTP ${HTTP}." >&2
jq '.' <<< "${BODY}" >&2 2>/dev/null || echo "${BODY:0:1500}" >&2
exit 4

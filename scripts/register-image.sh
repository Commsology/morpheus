#!/usr/bin/env bash
#
# Registers a Morpheus Virtual Image backed by the vme-cos-images bucket.
# Replaces the manual cURL procedure in docs/build.md Step 15.5.
#
# Two source modes:
#   url:<remote-url>          Manager streams URL → COS (canonical)
#   datastore:<remote-path>   Operator pre-stages file on NFS datastore

set -uo pipefail

usage() {
  cat <<EOF
Usage: $0 --name <name> --source url:<url>|datastore:<path> --os-type <code>
       [--image-type qcow2] [--no-cloud-init] [--dry-run]

Example:
  $0 --name rocky-9-cloud \\
     --source url:https://dl.rockylinux.org/pub/rocky/9/images/x86_64/Rocky-9-GenericCloud.latest.x86_64.qcow2 \\
     --os-type rocky.9.64
EOF
}

NAME=""
SOURCE=""
OS_TYPE=""
IMAGE_TYPE="qcow2"
CLOUD_INIT=true
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)        usage; exit 0 ;;
    --name)           NAME="$2"; shift 2 ;;
    --source)         SOURCE="$2"; shift 2 ;;
    --os-type)        OS_TYPE="$2"; shift 2 ;;
    --image-type)     IMAGE_TYPE="$2"; shift 2 ;;
    --no-cloud-init)  CLOUD_INIT=false; shift ;;
    --dry-run)        DRY_RUN=1; shift ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

for v in NAME SOURCE OS_TYPE; do
  [[ -z "${!v}" ]] && { echo "FATAL: --${v,,} is required" >&2; usage >&2; exit 1; }
done

for tool in curl jq; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

require_var() { [ -n "${!1:-}" ] || { echo "FATAL: $1 must be set${2:+ ($2)}" >&2; exit 1; }; }
require_var VME_MGR_IP
require_var VME_MGR_ADMIN_PASS
: "${VME_UI_ADMIN_USER:=admin}"

API="https://${VME_MGR_IP}"
CURL=(curl -sS -k --max-time 60)

# ---------- Auth ----------
TOKEN=$("${CURL[@]}" -X POST \
  --data-urlencode "grant_type=password" --data-urlencode "scope=write" \
  --data-urlencode "client_id=morph-api" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" \
  "${API}/oauth/token" | jq -r '.access_token // empty')

[[ -z "${TOKEN}" ]] && { echo "FATAL: bearer-token auth failed" >&2; exit 2; }
AUTH=(-H "Authorization: Bearer ${TOKEN}")

# ---------- Resolve osType id ----------
OS_TYPE_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/options/osTypes?max=500" \
  | jq -r --arg c "${OS_TYPE}" '.data[]? | select(.value==$c or .code==$c) | .value' | head -1)

if [[ -z "${OS_TYPE_ID}" || "${OS_TYPE_ID}" == "null" ]]; then
  echo "FATAL: os-type '${OS_TYPE}' not found." >&2
  echo "       Available codes:" >&2
  "${CURL[@]}" "${AUTH[@]}" "${API}/api/options/osTypes?max=500" \
    | jq -r '.data[]? | "  \(.value)\t\(.name)"' | sort | head -30 >&2
  exit 3
fi

# ---------- Idempotency ----------
EXISTING_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "phrase=${NAME}" -G "${API}/api/virtual-images" \
  | jq -r --arg n "${NAME}" '.virtualImages[]? | select(.name==$n) | .id' | head -1)

if [[ -n "${EXISTING_ID}" ]]; then
  STATUS=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/virtual-images/${EXISTING_ID}" \
    | jq -r '.virtualImage.status')
  case "${STATUS}" in
    Active)
      echo "Virtual Image '${NAME}' already exists (id=${EXISTING_ID}, status=Active). Nothing to do."
      exit 0
      ;;
    Saving|Downloading|Converting)
      echo "Virtual Image '${NAME}' exists (id=${EXISTING_ID}) but is still in progress (status=${STATUS})." >&2
      echo "Wait for it to finish, or delete it and re-run:" >&2
      echo "  curl -sSk -H \"Authorization: Bearer \$TOKEN\" -X DELETE \"\${API}/api/virtual-images/${EXISTING_ID}\"" >&2
      exit 6
      ;;
    Failed|Errored|*)
      echo "Virtual Image '${NAME}' exists (id=${EXISTING_ID}) in failed state (status=${STATUS})." >&2
      echo "Delete it and re-run:" >&2
      echo "  curl -sSk -H \"Authorization: Bearer \$TOKEN\" -X DELETE \"\${API}/api/virtual-images/${EXISTING_ID}\"" >&2
      exit 6
      ;;
  esac
fi

case "${SOURCE}" in
  url:*)
    URL="${SOURCE#url:}"
    BASENAME=$(basename "${URL%%[?#]*}")
    echo "Creating Virtual Image record (status=Saving)..."

    # NOTE: osType id is the code-string (e.g. "ubuntu.24.04.64") on this Manager, not numeric.
    # Morpheus accepts string OR numeric under .osType.id; we send what /api/options/osTypes returned.
    CREATE_BODY=$(jq -nc \
      --arg name "${NAME}" \
      --arg type "${IMAGE_TYPE}" \
      --arg os   "${OS_TYPE_ID}" \
      --argjson ci "${CLOUD_INIT}" \
      '{virtualImage: {
        name: $name, imageType: $type,
        osType: {id: $os}, isCloudInit: $ci,
        visibility: "public"
      }}')

    if (( DRY_RUN )); then
      echo "DRY: POST /api/virtual-images"; jq '.' <<< "${CREATE_BODY}"
      echo "DRY: POST /api/virtual-images/<id>/upload?filename=${BASENAME}&url=${URL}"
      exit 0
    fi

    CREATE_RESP=$("${CURL[@]}" "${AUTH[@]}" -X POST \
      -H "Content-Type: application/json" -d "${CREATE_BODY}" \
      "${API}/api/virtual-images")
    VI_ID=$(jq -r '.virtualImage.id // empty' <<< "${CREATE_RESP}")
    [[ -z "${VI_ID}" ]] && { echo "FATAL: VI create failed: ${CREATE_RESP}" >&2; exit 4; }
    echo "  created id=${VI_ID}"

    echo "Triggering URL ingest..."
    UPLOAD_URL="${API}/api/virtual-images/${VI_ID}/upload?filename=${BASENAME}&url=${URL}"
    UPLOAD_RESP=$("${CURL[@]}" "${AUTH[@]}" -X POST "${UPLOAD_URL}")
    UPLOAD_OK=$(jq -r '.success // false' <<< "${UPLOAD_RESP}")
    [[ "${UPLOAD_OK}" != "true" ]] && { echo "FATAL: upload trigger failed: ${UPLOAD_RESP}" >&2; exit 4; }

    # URL ingest: Manager streams remote URL → COS, can take minutes
    TIMEOUT="${VME_VI_POLL_TIMEOUT:-600}"
    ;;
  datastore:*)
    DATASTORE_PATH="${SOURCE#datastore:}"
    : "${VME_VI_DATASTORE_HOST:=10.10.0.4}"

    # Pre-flight: confirm the file is reachable from a host (skip in dry-run)
    if (( ! DRY_RUN )); then
      SAFE_PATH=$(printf '%q' "${DATASTORE_PATH}")
      if ! ssh -i ~/.ssh/vme_ed25519 -o BatchMode=yes -o StrictHostKeyChecking=no \
           "root@${VME_VI_DATASTORE_HOST}" "test -f ${SAFE_PATH}"; then
        echo "FATAL: datastore file ${DATASTORE_PATH} not reachable from ${VME_VI_DATASTORE_HOST}" >&2
        exit 3
      fi
    fi

    # NOTE — datastore-mode body shape is unverified against this Manager.
    # URL mode is the primary, exercised path; datastore mode here packs files into the
    # initial POST, but the design spec (§5 step 4/5) says POST create + PUT files=[{path}].
    # First real datastore-mode use must confirm which shape Morpheus 8.1.2 accepts and
    # reconcile spec OR code. Until that test runs, prefer URL mode.
    CREATE_BODY=$(jq -nc \
      --arg name "${NAME}" \
      --arg type "${IMAGE_TYPE}" \
      --arg os   "${OS_TYPE_ID}" \
      --arg path "${DATASTORE_PATH}" \
      --argjson ci "${CLOUD_INIT}" \
      '{virtualImage: {
        name: $name, imageType: $type,
        osType: {id: $os}, isCloudInit: $ci,
        visibility: "public",
        files: [{path: $path}]
      }}')

    if (( DRY_RUN )); then
      echo "DRY: POST /api/virtual-images"; jq '.' <<< "${CREATE_BODY}"
      exit 0
    fi

    CREATE_RESP=$("${CURL[@]}" "${AUTH[@]}" -X POST \
      -H "Content-Type: application/json" -d "${CREATE_BODY}" \
      "${API}/api/virtual-images")
    VI_ID=$(jq -r '.virtualImage.id // empty' <<< "${CREATE_RESP}")
    [[ -z "${VI_ID}" ]] && { echo "FATAL: VI create failed: ${CREATE_RESP}" >&2; exit 4; }
    echo "  created id=${VI_ID} (datastore-backed)"

    # Datastore mode: no upload; Manager indexes the staged file (can take a minute
    # or two for ~600 MB qcow2), so default timeout sits between URL and instant.
    TIMEOUT="${VME_VI_POLL_TIMEOUT:-120}"
    ;;
  *)
    echo "FATAL: --source must start with url: or datastore:" >&2
    exit 1
    ;;
esac

# ---------- Wait for Active ----------
# TIMEOUT is set by the case arm above (600s url, 120s datastore).
START=$(date +%s)
echo "Polling status (timeout ${TIMEOUT}s)..."
while :; do
  RESP=$("${CURL[@]}" "${AUTH[@]}" -w "\n__HTTP:%{http_code}" "${API}/api/virtual-images/${VI_ID}")
  HTTP=$(grep -oE '__HTTP:[0-9]+' <<< "${RESP}" | cut -d: -f2)
  BODY=${RESP%__HTTP:*}
  if [[ "${HTTP}" == "200" ]]; then
    STATUS=$(jq -r '.virtualImage.status // "Unknown"' <<< "${BODY}" 2>/dev/null || echo "Unknown")
    echo "  $(date +%H:%M:%S) status=${STATUS}"
    case "${STATUS}" in
      Active)   break ;;
      Failed|Errored) echo "FATAL: ingest failed (status=${STATUS})" >&2; exit 5 ;;
    esac
  else
    echo "  $(date +%H:%M:%S) WARN: HTTP ${HTTP} from /api/virtual-images/${VI_ID} — will retry" >&2
  fi
  [[ $(( $(date +%s) - START )) -gt ${TIMEOUT} ]] && {
    echo "FATAL: timeout after ${TIMEOUT}s" >&2; exit 5; }
  sleep 10
done

echo "Virtual Image '${NAME}' ready (id=${VI_ID}, status=Active)."

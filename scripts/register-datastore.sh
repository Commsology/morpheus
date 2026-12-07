#!/usr/bin/env bash
#
# Registers a datastore on an HVM cluster in Morpheus / VME via the REST API.
#
#   POST /api/clusters/{cluster_id}/datastores
#
# Background: Morpheus's HVM hypervisor uses libvirt directory pools as its
# datastore concept. The cluster_id (NOT the cloud_id) is the right scope —
# /api/zones/{cloud_id}/datastores POSTs accept the body but leave an orphan
# record that the API can't subsequently manage. /api/clusters/{id}/datastores
# is the right path; the resulting record has refType=ComputeServerGroup and
# is picked up by the agent on each host in the cluster.
#
# For an NFS-backed shared datastore, the pattern is:
#   1. Each host mounts the NFS share at a stable path (see docs/build.md Step 10.5
#      which mounts at /mnt/vme-datastore).
#   2. This script registers a libvirt-dir datastore pointing at that path.
#      Morpheus does NOT manage the NFS connection itself — it just sees a
#      directory on every host that happens to be NFS-backed.
#
# When the three auto-discovered Morpheus datastores (local, morpheus-cloud-
# init, morpheus-images) are already present per host, this script ADDS the
# shared pool on top of them. The shared pool is what enables live migration.
#
# Idempotency: if a datastore with the same name already exists in the
# cluster, exit 0 without modifying it.
#
# Configuration via env vars (typically sourced from .env):
#
#   Required
#     VME_MGR_IP             VME Manager IP, e.g. 10.10.0.20
#     VME_MGR_ADMIN_PASS     Master admin password
#
#   Optional, with sensible defaults
#     VME_UI_ADMIN_USER      Default: admin
#     VME_CLUSTER_NAME       Default: vme-cluster
#     VME_DATASTORE_NAME     Default: vme-datastore
#     VME_DATASTORE_PATH     Default: /mnt/vme-datastore  (must already be
#                                                          mounted on every
#                                                          host in the cluster)
#     VME_DATASTORE_TYPE_CODE  Default: libvirt-dir (the only type that the
#                                                   cluster-scope endpoint
#                                                   accepts for HVM today).
#     VME_DATASTORE_DESC     Default: NFS-backed shared pool (libvirt-dir
#                                     mounted on every host)
#                            Sets the description field so the UI shows
#                            "NFS-backed shared pool" alongside the cosmetic
#                            "Generic" type label.
#
# NB: Morpheus 8.1 has a NFS Pool type (libvirt-netfs-nfs) reachable via the
# UI controller path POST /infrastructure/data-stores. It only registers at
# ZONE scope, and zone-scope datastores in 8.1 have a BROKEN DELETE lifecycle
# (the API returns success:true but the record persists indefinitely). For
# that reason we use cluster-scope libvirt-dir instead, even though it shows
# as "Generic" in the UI. The description field carries the real meaning.
#
# Exit codes:
#   0  datastore registered (or already present)
#   1  missing arg, env, or dependency
#   2  authentication or API error
#   3  cluster not found
#   4  create accepted but never reached online state within the poll window

set -uo pipefail

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF

Usage: $0 [--dry-run] [--no-wait]
  --dry-run   Print the request body without calling /api/clusters/{id}/datastores.
  --no-wait   POST and return without polling for the datastore to reach online=true.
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

for tool in curl jq; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

require_var() { [ -n "${!1:-}" ] || { echo "FATAL: $1 must be set${2:+ ($2)}" >&2; exit 1; }; }
require_var VME_MGR_IP
require_var VME_MGR_ADMIN_PASS
: "${VME_UI_ADMIN_USER:=admin}"
: "${VME_CLUSTER_NAME:=vme-cluster}"
: "${VME_DATASTORE_NAME:=vme-datastore}"
: "${VME_DATASTORE_PATH:=/mnt/vme-datastore}"
: "${VME_DATASTORE_TYPE_CODE:=libvirt-dir}"
: "${VME_DATASTORE_DESC:=NFS-backed shared pool (libvirt-dir mounted on every host)}"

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
  echo "FATAL: authentication failed — check VME_UI_ADMIN_USER + VME_MGR_ADMIN_PASS" >&2
  exit 2
fi
AUTH=(-H "Authorization: Bearer ${TOKEN}")

# ---------- 2. Resolve cluster id ----------
CLUSTER_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "name=${VME_CLUSTER_NAME}" -G "${API}/api/clusters" | \
  jq -r '.clusters[]? | select(.name=="'"${VME_CLUSTER_NAME}"'") | .id' | head -1)

if [[ -z "${CLUSTER_ID}" || "${CLUSTER_ID}" == "null" ]]; then
  echo "FATAL: cluster '${VME_CLUSTER_NAME}' not found in /api/clusters" >&2
  exit 3
fi
echo "Cluster:        id=${CLUSTER_ID} name=${VME_CLUSTER_NAME}"

# ---------- 3. Idempotency: skip if datastore by name exists ----------
DS_LIST=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/clusters/${CLUSTER_ID}/datastores")
EXISTING_ID=$(jq -r --arg n "${VME_DATASTORE_NAME}" \
  '.datastores[]? | select(.name==$n) | .id' <<< "${DS_LIST}" | head -1)

if [[ -n "${EXISTING_ID}" && "${EXISTING_ID}" != "null" ]]; then
  EXISTING_ONLINE=$(jq -r --arg n "${VME_DATASTORE_NAME}" \
    '.datastores[]? | select(.name==$n) | .online' <<< "${DS_LIST}")
  echo "Datastore '${VME_DATASTORE_NAME}' already registered (id=${EXISTING_ID}, online=${EXISTING_ONLINE}). Nothing to do."
  exit 0
fi

# ---------- 4. Build the create payload ----------
# datastoreType.code uniquely identifies the kind (libvirt-dir for HVM dirs).
# Morpheus also accepts datastoreType.id (1 for libvirt-dir) but the code is
# version-stable.
PAYLOAD=$(jq -nc \
  --arg name      "${VME_DATASTORE_NAME}" \
  --arg path      "${VME_DATASTORE_PATH}" \
  --arg typeCode  "${VME_DATASTORE_TYPE_CODE}" \
  --arg desc      "${VME_DATASTORE_DESC}" \
  '{
    datastore: {
      name:           $name,
      description:    $desc,
      datastoreType:  { code: $typeCode },
      config:         { targetPath: $path },
      visibility:     "public",
      active:         true,
      allowWrite:     true,
      allowRead:      true,
      allowProvision: true
    }
  }')

if (( DRY_RUN )); then
  echo "DRY RUN: would POST ${API}/api/clusters/${CLUSTER_ID}/datastores"
  echo "${PAYLOAD}" | jq .
  exit 0
fi

# ---------- 5. POST ----------
RESP=$("${CURL[@]}" -X POST "${AUTH[@]}" \
  -H "Content-Type: application/json" \
  --data "${PAYLOAD}" \
  "${API}/api/clusters/${CLUSTER_ID}/datastores")

SUCCESS=$(jq -r '.success // false' <<< "${RESP}")
if [[ "${SUCCESS}" != "true" ]]; then
  echo "FATAL: datastore create rejected. Response:" >&2
  echo "${RESP}" | jq . >&2
  exit 2
fi

DS_ID=$(jq -r '.datastore.id' <<< "${RESP}")
EXEC_ID=$(jq -r '.executionId // ""' <<< "${RESP}")
echo "Create accepted: datastore id=${DS_ID}${EXEC_ID:+, executionId=${EXEC_ID}}"

# ---------- 6. Poll for online ----------
if (( NO_WAIT )); then
  echo "--no-wait set; not polling. Check status in the Manager UI."
  exit 0
fi

echo "Waiting for online=true (agents scan the targetPath on each host)..."
for i in $(seq 1 36); do
  STATE=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/clusters/${CLUSTER_ID}/datastores/${DS_ID}" | \
    jq -c '.datastore | {status, online, storageSize, freeSpace, externalPath}')
  printf "[%2d] %s\n" "$i" "${STATE}"
  if grep -q '"online":true' <<< "${STATE}"; then
    echo "Datastore online."
    exit 0
  fi
  sleep 5
done

echo "WARN: datastore did not reach online=true within ~3 minutes." >&2
echo "      Inspect via Manager UI -> Infrastructure -> Storage -> Data Stores -> ${VME_DATASTORE_NAME}." >&2
exit 4

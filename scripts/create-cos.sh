#!/usr/bin/env bash
#
# Creates the IBM Cloud Object Storage side of the VME build:
#
#   1. COS service instance        (vme-cos, plan=standard, location=global)
#   2. IAM service authorisation   (COS instance → vme-kp, role=Reader)
#      Required so COS can fetch envelope keys from KP.
#   3. Three KP root keys          (in vme-kp; one per bucket for finest-
#                                   grained rotation)
#   4. Three KP-encrypted buckets  (regional eu-de, class=standard)
#   5. Service credential          (vme-cos-hmac, role=Writer, with HMAC)
#   6. Append HMAC + bucket names to .env (export-prefixed; never overwrites
#                                          existing entries)
#
# Idempotency: every step skips if its target already exists. Safe to re-run.
#
# Configuration via env vars (typically sourced from .env):
#
#   Required
#     IC_API_KEY               IBM Cloud API key (logged in identity)
#
#   Optional, with sensible defaults
#     VME_REGION               Default: eu-de
#     VME_RG                   Default: vme-lab-rg
#     VME_COS_INSTANCE_NAME    Default: vme-cos
#     VME_KP_INSTANCE_NAME     Default: vme-kp
#     VME_COS_SUFFIX           Default: 3cfdf229  (8-char account id prefix —
#                                                  stable, globally unique)
#     VME_COS_BUCKET_CLASS     Default: standard
#
# Bucket / key naming (fixed):
#     vme-images-${SUFFIX}             rootkey: vme-cos-images-rootkey
#     vme-backups-vm-${SUFFIX}         rootkey: vme-cos-backups-vm-rootkey
#     vme-backups-mgr-${SUFFIX}        rootkey: vme-cos-backups-mgr-rootkey
#
# Exit codes:
#   0  all resources present (created or pre-existing)
#   1  missing dependency, env, or arg
#   2  IBM Cloud login / API failure
#   3  KP instance not found
#   4  bucket / key creation failed

set -uo pipefail

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF

Usage: $0 [--dry-run]
  --dry-run   Show what would be created, no changes made.
EOF
}

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --help|-h)  usage; exit 0 ;;
    --dry-run)  DRY_RUN=1 ;;
    *)          echo "Unknown argument: $arg" >&2; usage >&2; exit 1 ;;
  esac
done

for tool in ibmcloud jq curl; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

: "${IC_API_KEY:?IC_API_KEY must be set}"
: "${VME_REGION:=eu-de}"
: "${VME_RG:=vme-lab-rg}"
: "${VME_COS_INSTANCE_NAME:=vme-cos}"
: "${VME_KP_INSTANCE_NAME:=vme-kp}"
: "${VME_COS_SUFFIX:=3cfdf229}"
: "${VME_COS_BUCKET_CLASS:=standard}"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="${REPO_ROOT}/.env"

IMAGES_BUCKET="vme-images-${VME_COS_SUFFIX}"
BACKUPS_VM_BUCKET="vme-backups-vm-${VME_COS_SUFFIX}"
BACKUPS_MGR_BUCKET="vme-backups-mgr-${VME_COS_SUFFIX}"

IMAGES_KEY="vme-cos-images-rootkey"
BACKUPS_VM_KEY="vme-cos-backups-vm-rootkey"
BACKUPS_MGR_KEY="vme-cos-backups-mgr-rootkey"

S3_ENDPOINT="s3.${VME_REGION}.cloud-object-storage.appdomain.cloud"
S3_ENDPOINT_PRIVATE="s3.private.${VME_REGION}.cloud-object-storage.appdomain.cloud"
S3_ENDPOINT_DIRECT="s3.direct.${VME_REGION}.cloud-object-storage.appdomain.cloud"

run() {
  if (( DRY_RUN )); then
    echo "DRY: $*"
  else
    "$@"
  fi
}

# ---------- 0. Authenticate + target ----------
echo "[0/6] Authenticating to IBM Cloud..."
ibmcloud login --apikey "${IC_API_KEY}" -r "${VME_REGION}" -g "${VME_RG}" -q >/dev/null \
  || { echo "FATAL: ibmcloud login failed" >&2; exit 2; }

ACCOUNT_ID=$(ibmcloud account show --output json | jq -r '.account_id')

# ---------- 1. COS instance ----------
echo "[1/6] COS instance '${VME_COS_INSTANCE_NAME}'..."
COS_GUID=$(ibmcloud resource service-instance "${VME_COS_INSTANCE_NAME}" --output json 2>/dev/null \
  | jq -r '.[0].guid // empty')

if [[ -z "${COS_GUID}" ]]; then
  : "${VME_COS_DEPLOYMENT:=premium-global-deployment}"
  echo "      creating (plan=standard, location=global, deployment=${VME_COS_DEPLOYMENT}, rg=${VME_RG})"
  # NB: the standard plan has two deployments (premium-global-deployment and
  # premium-global-deployment-iam). Without -d the CLI prompts interactively
  # and dies with "Could not read from input: EOF" in non-TTY contexts.
  # premium-global-deployment is the legacy default with broad HMAC support;
  # the -iam variant is IAM-only and complicates our HMAC use case.
  run ibmcloud resource service-instance-create \
    "${VME_COS_INSTANCE_NAME}" cloud-object-storage standard global \
    -d "${VME_COS_DEPLOYMENT}" \
    -g "${VME_RG}" -f -q </dev/null >/dev/null
  COS_GUID=$(ibmcloud resource service-instance "${VME_COS_INSTANCE_NAME}" --output json 2>/dev/null \
    | jq -r '.[0].guid // empty')
  if [[ -z "${COS_GUID}" ]]; then
    echo "FATAL: COS instance create reported success but instance still not visible — check provisioning state in IBM Cloud console" >&2
    exit 2
  fi
fi
COS_CRN="crn:v1:bluemix:public:cloud-object-storage:global:a/${ACCOUNT_ID}:${COS_GUID}::"
echo "      guid=${COS_GUID}"

# ---------- 2. KP instance lookup ----------
echo "[2/6] KP instance '${VME_KP_INSTANCE_NAME}'..."
KP_GUID=$(ibmcloud resource service-instance "${VME_KP_INSTANCE_NAME}" --output json 2>/dev/null \
  | jq -r '.[0].guid // empty')
if [[ -z "${KP_GUID}" ]]; then
  echo "FATAL: KP instance '${VME_KP_INSTANCE_NAME}' not found" >&2
  exit 3
fi
KP_CRN_BASE="crn:v1:bluemix:public:kms:${VME_REGION}:a/${ACCOUNT_ID}:${KP_GUID}"
echo "      guid=${KP_GUID}"

# ---------- 3. IAM authorisation COS instance -> KP instance ----------
echo "[3/6] IAM authorisation COS '${VME_COS_INSTANCE_NAME}' -> KP '${VME_KP_INSTANCE_NAME}'..."
HAS_AUTH=$(ibmcloud iam authorization-policies --output json 2>/dev/null \
  | jq --arg cos "${COS_GUID}" --arg kp "${KP_GUID}" '
      [.[]
        | select(
            (.subjects[].attributes[] | select(.name=="serviceInstance" and .value==$cos))
            and
            (.resources[].attributes[] | select(.name=="serviceInstance" and .value==$kp))
          )
      ] | length')

if [[ "${HAS_AUTH:-0}" -gt 0 ]]; then
  echo "      already authorised (instance-scoped policy exists)"
else
  # Check for an existing wildcard policy too (any-COS -> any-KMS)
  HAS_WILDCARD=$(ibmcloud iam authorization-policies --output json 2>/dev/null \
    | jq '[.[]
            | select(
                (.subjects[].attributes[] | select(.name=="serviceName" and .value=="cloud-object-storage"))
                and
                (.resources[].attributes[] | select(.name=="serviceName" and .value=="kms"))
                and
                ([.subjects[].attributes[] | select(.name=="serviceInstance")] | length == 0)
                and
                ([.resources[].attributes[] | select(.name=="serviceInstance")] | length == 0)
              )
          ] | length')
  if [[ "${HAS_WILDCARD:-0}" -gt 0 ]]; then
    echo "      already authorised (account-wide wildcard policy exists)"
  else
    echo "      creating instance-scoped Reader policy"
    run ibmcloud iam authorization-policy-create cloud-object-storage kms Reader \
      --source-service-instance-id "${COS_GUID}" \
      --target-service-instance-id "${KP_GUID}" >/dev/null
  fi
fi

# ---------- 4. KP root keys (one per bucket) ----------
echo "[4/6] KP root keys..."

create_key_if_missing() {
  # Returns the key id on stdout (so callers can $() it). Log messages
  # go to stderr so they don't get captured into the variable.
  local KEY_NAME="$1"
  local KEY_ID
  KEY_ID=$(ibmcloud kp keys -i "${KP_GUID}" --output json \
    | jq -r --arg n "${KEY_NAME}" '.[] | select(.name==$n) | .id' | head -1)
  if [[ -z "${KEY_ID}" || "${KEY_ID}" == "null" ]]; then
    echo "      creating ${KEY_NAME}" >&2
    if (( DRY_RUN )); then
      echo "DRY: ibmcloud kp key create ${KEY_NAME} -i ${KP_GUID}" >&2
      KEY_ID="<dry-run-key-id>"
    else
      KEY_ID=$(ibmcloud kp key create "${KEY_NAME}" -i "${KP_GUID}" --output json \
        | jq -r '.id')
    fi
  else
    echo "      ${KEY_NAME} already exists (id=${KEY_ID})" >&2
  fi
  echo "${KEY_ID}"
}

IMAGES_KEY_ID=$(create_key_if_missing "${IMAGES_KEY}")
BACKUPS_VM_KEY_ID=$(create_key_if_missing "${BACKUPS_VM_KEY}")
BACKUPS_MGR_KEY_ID=$(create_key_if_missing "${BACKUPS_MGR_KEY}")

key_crn() { echo "${KP_CRN_BASE}:key:$1"; }

IMAGES_KEY_CRN=$(key_crn "${IMAGES_KEY_ID}")
BACKUPS_VM_KEY_CRN=$(key_crn "${BACKUPS_VM_KEY_ID}")
BACKUPS_MGR_KEY_CRN=$(key_crn "${BACKUPS_MGR_KEY_ID}")

# ---------- 5. Configure COS plugin + create buckets ----------
echo "[5/6] COS buckets..."
if ! (( DRY_RUN )); then
  ibmcloud cos config crn --crn "${COS_CRN}" --force >/dev/null
  ibmcloud cos config region --region "${VME_REGION}" >/dev/null
fi

create_bucket_if_missing() {
  local BUCKET="$1"
  local KEY_CRN="$2"
  if ibmcloud cos bucket-head --bucket "${BUCKET}" --region "${VME_REGION}" >/dev/null 2>&1; then
    echo "      ${BUCKET} already exists"
    return
  fi
  echo "      creating ${BUCKET} (class=${VME_COS_BUCKET_CLASS}, kp-encrypted)"
  run ibmcloud cos bucket-create \
    --bucket "${BUCKET}" \
    --class "${VME_COS_BUCKET_CLASS}" \
    --region "${VME_REGION}" \
    --kms-root-key-crn "${KEY_CRN}" \
    --kms-encryption-algorithm AES256 >/dev/null \
    || { echo "FATAL: bucket-create failed for ${BUCKET}" >&2; exit 4; }
}

create_bucket_if_missing "${IMAGES_BUCKET}"      "${IMAGES_KEY_CRN}"
create_bucket_if_missing "${BACKUPS_VM_BUCKET}"  "${BACKUPS_VM_KEY_CRN}"
create_bucket_if_missing "${BACKUPS_MGR_BUCKET}" "${BACKUPS_MGR_KEY_CRN}"

# ---------- 6. Service credential with HMAC + write to .env ----------
echo "[6/6] Service credential (HMAC) + .env update..."

KEY_NAME="vme-cos-hmac"
EXISTING_KEY=$(ibmcloud resource service-keys --instance-id "${COS_GUID}" --output json 2>/dev/null \
  | jq -r --arg n "${KEY_NAME}" 'if type=="array" then .[] | select(.name==$n) | .id else empty end' | head -1)

if [[ -z "${EXISTING_KEY}" || "${EXISTING_KEY}" == "null" ]]; then
  echo "      creating service credential '${KEY_NAME}'"
  if (( DRY_RUN )); then
    echo "DRY: ibmcloud resource service-key-create ${KEY_NAME} Writer --instance-id ${COS_GUID} --parameters {HMAC:true}"
    ACCESS_KEY="<dry-run-access-key>"
    SECRET_KEY="<dry-run-secret-key>"
  else
    CRED=$(ibmcloud resource service-key-create "${KEY_NAME}" Writer \
      --instance-id "${COS_GUID}" \
      --parameters '{"HMAC":true}' \
      --output json -f -q </dev/null)
    ACCESS_KEY=$(jq -r '.credentials.cos_hmac_keys.access_key_id' <<< "${CRED}")
    SECRET_KEY=$(jq -r '.credentials.cos_hmac_keys.secret_access_key' <<< "${CRED}")
  fi
else
  echo "      service credential '${KEY_NAME}' already exists; fetching"
  CRED=$(ibmcloud resource service-key "${KEY_NAME}" --output json)
  ACCESS_KEY=$(jq -r '.[0].credentials.cos_hmac_keys.access_key_id' <<< "${CRED}")
  SECRET_KEY=$(jq -r '.[0].credentials.cos_hmac_keys.secret_access_key' <<< "${CRED}")
fi

# Safe-append helper: only adds a var if not already present, preserves
# trailing newline. Uses `export KEY=value` per the project convention.
append_env() {
  local KEY="$1" VALUE="$2"
  if grep -q "^export ${KEY}=" "${ENV_FILE}"; then
    echo "      ${KEY} already in .env (leaving as-is; delete the line manually to refresh)"
    return
  fi
  [[ $(tail -c1 "${ENV_FILE}" | wc -l) -eq 0 ]] && printf "\n" >> "${ENV_FILE}"
  if (( DRY_RUN )); then
    echo "DRY: append to .env -> export ${KEY}=${VALUE}"
  else
    echo "export ${KEY}=${VALUE}" >> "${ENV_FILE}"
    echo "      added ${KEY} to .env"
  fi
}

append_env VME_COS_INSTANCE_GUID         "${COS_GUID}"
append_env VME_COS_S3_ENDPOINT           "${S3_ENDPOINT}"
append_env VME_COS_S3_ENDPOINT_PRIVATE   "${S3_ENDPOINT_PRIVATE}"
append_env VME_COS_S3_ENDPOINT_DIRECT    "${S3_ENDPOINT_DIRECT}"
append_env VME_COS_HMAC_ACCESS_KEY       "${ACCESS_KEY}"
append_env VME_COS_HMAC_SECRET_KEY  "${SECRET_KEY}"
append_env VME_COS_IMAGES_BUCKET      "${IMAGES_BUCKET}"
append_env VME_COS_BACKUPS_VM_BUCKET  "${BACKUPS_VM_BUCKET}"
append_env VME_COS_BACKUPS_MGR_BUCKET "${BACKUPS_MGR_BUCKET}"

echo
echo "Done. Re-source .env to pick up the new variables:"
echo "  set -a; source .env; set +a"
echo
echo "Next: scripts/register-storage-bucket.sh (requires capturing the UI POST first)."

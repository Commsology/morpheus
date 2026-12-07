#!/usr/bin/env bash
#
# Registers an external NSX-T Manager as a Network Service Server in the VME
# Manager (the Morpheus-derived management plane). NSX-T sits at a different
# abstraction from vCenter: vCenter is a *cloud* (POST /api/zones), NSX-T is
# a *network service* (POST /infrastructure/networks/servers). The two are
# linked together after registration via the cloud's network config — that
# wiring is intentionally a separate concern from this script.
#
# Unlike vCenter registration, NSX-T create only goes through the UI
# controller path with session-cookie auth (mirroring the captured curl from
# the 8.1.2 UI). The JSON API surface POST /api/network-servers exists but
# requires Morpheus Enterprise features that VME Essentials ships disabled
# in 8.1.2 — discovered via repeated 422 type-coercion errors. The session
# path is what the supported UI uses.
#
# License precheck and idempotency still go through the Bearer JSON API
# (read-only paths work on VME Essentials).
#
# The script is idempotent: re-running with the same NSX_NAME exits 0.
#
# Configuration via env vars (typically sourced from a secrets file kept out
# of source control — see scripts/nsx.env):
#
#   Manager auth
#     VME_MGR_IP             VME Manager IP (e.g. 10.10.0.20)
#     VME_UI_ADMIN_USER      Manager admin username
#     VME_MGR_ADMIN_PASS     Manager admin password
#
#   NSX-T target
#     NSX_NAME               Display name for the integration in Morpheus
#     NSX_URL                https://nsx-manager.example.com
#     NSX_USERNAME           NSX-T admin user (typically 'admin')
#     NSX_PASSWORD
#     NSX_SYSTEM_VERSION     0 = auto-detect (default), otherwise NSX-T major version
#
# Exit codes:
#   0  success (or already registered)
#   1  missing required env var, dependency, or auth failure
#   2  nsx-t network-server type not licensed in this VME instance
#   3  create request rejected by Manager
#   4  sync entered 'error' state
#   5  sync did not converge inside the wait window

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

for tool in curl jq grep sed awk mktemp; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

require() {
  if [[ -z "${!1:-}" ]]; then
    echo "FATAL: required env var $1 is unset" >&2
    exit 1
  fi
}
for v in VME_MGR_IP VME_UI_ADMIN_USER VME_MGR_ADMIN_PASS \
         NSX_NAME NSX_URL NSX_USERNAME NSX_PASSWORD; do
  require "$v"
done
: "${NSX_SYSTEM_VERSION:=0}"

API="https://${VME_MGR_IP}"
CURL=(curl -sS -k --max-time 30)

# ---------- 1. Bearer auth (for discovery + idempotency) ----------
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
# /api/networks/server-types lists the integration types available to this
# tenant (note the path: 'networks/server-types', NOT 'network-server-types'
# — the latter 404s in VME 8.1.2 even though it appears in some docs).
# Absent 'nsx-t' with creatable=true = either licence-gated or plugin not
# installed; the create POST will be rejected.
TYPES=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks/server-types")
NSX_TYPE_ID=$(echo "${TYPES}" \
  | jq -r '.networkServerTypes[]? | select(.code=="nsx-t" and .creatable==true) | .id')

if [[ -z "${NSX_TYPE_ID}" || "${NSX_TYPE_ID}" == "null" ]]; then
  cat >&2 <<EOF
FATAL: the 'nsx-t' network-server type is not present in this VME instance.

Most likely cause: VME Essentials (the default trial / base SKU) is licensed
for HVM only; SDN integrations like NSX-T require a broader Morpheus
Enterprise license.

To confirm, log into the Manager UI and check Infrastructure -> Networks ->
Integrations -> Add: if 'NSX-T' is absent from the Type dropdown, it is a
license issue, not a build problem.
EOF
  exit 2
fi
echo "License OK: nsx-t network-server type present (id=${NSX_TYPE_ID})."

# ---------- 3. Idempotency: skip if a server with this name exists ----------
EXISTING_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks/servers" \
  | jq -r --arg name "${NSX_NAME}" \
    '.networkServers[]? | select(.name==$name) | .id' | head -1)

if [[ -n "${EXISTING_ID}" && "${EXISTING_ID}" != "null" ]]; then
  echo "NSX integration '${NSX_NAME}' already registered (id=${EXISTING_ID}). Nothing to do."
  exit 0
fi

# ---------- 4. Session-cookie login ----------
# The create endpoint /infrastructure/networks/servers requires JSESSIONID
# + X-XSRF-TOKEN session auth (the UI controller path), NOT the Bearer
# token used above. Same flow as scripts/add-hvm-host.sh.
JAR=$(mktemp)
LOGIN_HTML=$(mktemp)
trap 'rm -f "${JAR}" "${LOGIN_HTML}"' EXIT

"${CURL[@]}" -c "${JAR}" -b "${JAR}" \
  -o "${LOGIN_HTML}" "${API}/login/auth"

CSRF=$(grep -oE 'name="_csrf"[^>]*value="[^"]*"' "${LOGIN_HTML}" \
  | grep -oE 'value="[^"]*"' | sed 's/value="//;s/"//' | head -1)

if [[ -z "${CSRF}" ]]; then
  echo "FATAL: could not extract _csrf token from ${API}/login/auth" >&2
  exit 1
fi

"${CURL[@]}" -c "${JAR}" -b "${JAR}" -o /dev/null \
  -H "Content-Type: application/x-www-form-urlencoded" \
  --data-urlencode "_csrf=${CSRF}" \
  --data-urlencode "accountId=" \
  --data-urlencode "accountSubDomain=" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" \
  "${API}/login/process"

if ! grep -q "accountId" "${JAR}"; then
  echo "FATAL: session login did not set accountId cookie — credentials may be wrong" >&2
  exit 1
fi

XSRF=$(awk '/XSRF-TOKEN/{print $7}' "${JAR}")
if [[ -z "${XSRF}" ]]; then
  echo "FATAL: XSRF-TOKEN cookie not found after login" >&2
  exit 1
fi

# ---------- 5. Build the form-encoded payload ----------
# Field set captured from Safari Web Inspector -> "Copy as cURL" on the
# Add Integration submit in Morpheus 8.1.2. The chromeUsername /
# chromPassword duplicates are browser autofill noise and are dropped.
# Empty fields are kept because the controller validates field presence,
# not value.
BODY_FILE=$(mktemp)
trap 'rm -f "${JAR}" "${LOGIN_HTML}" "${BODY_FILE}"' EXIT

{
  printf 'networkServer.type=%s&' "nsx-t"
  printf 'networkServer.name=%s&'         "$(jq -rn --arg v "${NSX_NAME}"     '$v|@uri')"
  printf 'networkServer.visibility=%s&'   "private"
  printf 'networkServer.serviceUrl=%s&'   "$(jq -rn --arg v "${NSX_URL}"      '$v|@uri')"
  printf 'credential.type=%s&'            "username-password"
  printf 'credential.integration.id=&'
  printf 'credential.username=%s&'        "$(jq -rn --arg v "${NSX_USERNAME}" '$v|@uri')"
  printf 'credential.password=%s&'        "$(jq -rn --arg v "${NSX_PASSWORD}" '$v|@uri')"
  printf 'networkServer.serviceUsername=&'
  printf 'networkServer.servicePassword=&'
  printf 'config.systemVersion=%s&'       "${NSX_SYSTEM_VERSION}"
  printf 'config._applyVmTags=&'
  printf 'accounts-typeahead=&'
  printf 'tenantPermissions.accounts=&'
  printf '_csrf=%s'                       "${XSRF}"
} > "${BODY_FILE}"

if (( DRY_RUN )); then
  echo "DRY RUN: would POST ${API}/infrastructure/networks/servers"
  echo "Body (password redacted):"
  sed "s/credential.password=[^&]*/credential.password=***REDACTED***/" "${BODY_FILE}"
  echo
  exit 0
fi

# ---------- 6. POST to /infrastructure/networks/servers ----------
RESP=$("${CURL[@]}" -X POST \
  -c "${JAR}" -b "${JAR}" \
  -H "Content-Type: application/x-www-form-urlencoded; charset=UTF-8" \
  -H "Accept: application/json" \
  -H "X-Requested-With: XMLHttpRequest" \
  -H "X-XSRF-TOKEN: ${XSRF}" \
  -H "Referer: ${API}/infrastructure/networks/services" \
  -H "Origin: ${API}" \
  --data "@${BODY_FILE}" \
  -w "\n__HTTP_STATUS__:%{http_code}" \
  "${API}/infrastructure/networks/servers?networkServerType=nsx-t&accountIntegrationType=nsx-t")

HTTP=$(grep -oE '__HTTP_STATUS__:[0-9]+' <<< "${RESP}" | cut -d: -f2)
BODY=${RESP%__HTTP_STATUS__:*}

# The /infrastructure/networks/servers controller returns HTML, not JSON,
# regardless of outcome. Two failure shapes seen in practice:
#   - HTTP 4xx with <div class="alert alert-danger">CAUSE</div> in body
#   - HTTP 200 but no record persisted (e.g. silently rejected validation)
# The reliable success signal is "the JSON API now lists a server with this
# name" — so probe /api/networks/servers below as the source of truth.
ALERT=$(grep -oE '<div class="alert alert-danger"[^>]*>[^<]*</div>' <<< "${BODY}" \
  | sed -E 's/<[^>]+>//g' | sed -E 's/^ +| +$//g' | head -1)

if [[ "${HTTP}" != "200" || -n "${ALERT}" ]]; then
  echo "FATAL: NSX integration create rejected. HTTP ${HTTP}." >&2
  if [[ -n "${ALERT}" ]]; then
    echo "Manager reports: ${ALERT}" >&2
    case "${ALERT}" in
      *"not reachable"*|*"unreachable"*|*"connection refused"*|*"timed out"*)
        echo "Hint: confirm the Manager VM can resolve and reach ${NSX_URL}." >&2
        echo "      Check from the Manager: 'getent hosts <fqdn> && curl -kI ${NSX_URL}/api/v1/cluster'." >&2
        echo "      If DNS fails, the vme-vpc DNS Services Custom Resolver needs a forwarding" >&2
        echo "      rule for the NSX FQDN's zone; see docs/build-1-vpc-network-and-dns.md Step 3.6." >&2
        ;;
    esac
  else
    echo "Response (first 600 bytes):" >&2
    echo "${BODY:0:600}" >&2
  fi
  exit 3
fi

# Rediscover the id via the JSON API — authoritative success signal.
SERVER_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks/servers" \
  | jq -r --arg name "${NSX_NAME}" \
    '.networkServers[]? | select(.name==$name) | .id' | head -1)

if [[ -z "${SERVER_ID}" || "${SERVER_ID}" == "null" ]]; then
  echo "FATAL: POST returned 200 but no network-server with name '${NSX_NAME}' is listed." >&2
  echo "       The controller likely rejected validation silently. Inspect the Manager UI." >&2
  exit 3
fi
echo "Created NSX-T integration '${NSX_NAME}' (id=${SERVER_ID})."

# ---------- 7. Surface status without blocking on cloud association ----------
# A freshly-created NSX integration sits in status=error with statusMessage
# "No associated cloud. Edit the integration, select the appropriate cloud,
# and re-save" until a VMware vCenter zone is registered AND has its
# networkServer field updated to point at this integration. That linkage is
# a separate step (handled by associate-nsx-to-cloud.sh or via the UI on
# the cloud edit page), so this script does not poll waiting for an 'ok'
# state — it would never converge on its own.
REC=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/networks/servers/${SERVER_ID}")
STATE=$(echo "${REC}" | jq -r '.networkServer.status // ""')
STATE_MSG=$(echo "${REC}" | jq -r '.networkServer.statusMessage // ""')
printf "Initial state:  status=%s  %s\n" "${STATE:-unknown}" "${STATE_MSG}"

case "${STATE}" in
  ok|available|syncSuccess)
    echo "NSX-T sync complete." ;;
  error|syncFailed)
    case "${STATE_MSG}" in
      *"No associated cloud"*)
        echo "NOTE: expected on first create. Bind this integration to a vCenter cloud:" ;;
      *)
        echo "WARN: integration created but sync reported an error. Investigate before binding." >&2
        echo "      ${STATE_MSG}" >&2 ;;
    esac ;;
  *)
    echo "NOTE: sync in progress (${STATE}). Re-check via /api/networks/servers/${SERVER_ID}." ;;
esac

cat <<EOF

Next step — associate this integration with a VMware vCenter cloud:
  1. Register vCenter via scripts/register-vcenter.sh (creates zone in Morpheus).
  2. Edit the vCenter cloud and set its Network Service to '${NSX_NAME}', or
     PATCH /api/zones/<zoneId> with cloud.networkServer.id=${SERVER_ID}.
Once linked, Morpheus's vCenter sync pass will move the NSX integration to
status=ok.

EOF
exit 0

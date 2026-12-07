#!/usr/bin/env bash
#
# Read-only probe of the Morpheus Manager to discover the (undocumented)
# VMware-to-VME migration API surface. Mirrors the pattern of the existing
# probe-cluster-create-*.sh scripts: GET candidates, report status + shape,
# never POST.
#
# apidocs.morpheusdata.com does NOT document migration endpoints, but the
# Manager UI's Tools > Migrations page clearly drives the migration through
# some HTTP surface. This probe is the back-stop for operators who can't
# capture the calls in browser DevTools — it tries the candidate paths
# Morpheus naming conventions suggest and writes findings into
# scripts/migration-api-notes.md.
#
# Configuration (env, auto-sourced from repo-root .env if present):
#   Required: VME_MGR_IP, VME_MGR_ADMIN_PASS
#   Optional: VME_UI_ADMIN_USER (default admin)
#             VCENTER_CLOUD_NAME (default vcsvsan — the registered vCenter zone)
#             PROBE_INSTANCE_ID (a Morpheus instance id on the vCenter cloud
#                                to use when probing instance-scoped endpoints;
#                                if unset, the probe picks the first one it
#                                finds and reports the choice)
#
# Exit codes:
#   0  probe completed (regardless of which endpoints answered)
#   1  missing env var / dependency
#   2  auth failed
#   3  no vCenter cloud found — register one first (scripts/register-vcenter.sh)

set -uo pipefail

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF

Usage: $0 [--instance-id <id>] [--no-notes]
  --instance-id <id>   Use this Morpheus instance id when probing instance-
                       scoped endpoints (overrides auto-pick).
  --no-notes           Skip writing scripts/migration-api-notes.md.
EOF
}

INSTANCE_ID_OVERRIDE=""
WRITE_NOTES=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)        usage; exit 0 ;;
    --instance-id)    INSTANCE_ID_OVERRIDE="$2"; shift 2 ;;
    --no-notes)       WRITE_NOTES=0; shift ;;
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

API="https://${VME_MGR_IP}"
CURL=(curl -sS -k --max-time 30)

TOKEN=$("${CURL[@]}" -X POST \
  --data-urlencode "grant_type=password" \
  --data-urlencode "scope=write" \
  --data-urlencode "client_id=morph-api" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" \
  "${API}/oauth/token" | jq -r '.access_token // empty')
[[ -n "${TOKEN}" ]] || { echo "FATAL: auth failed" >&2; exit 2; }
AUTH=(-H "Authorization: Bearer ${TOKEN}")
echo "Authenticated to ${API} as '${VME_UI_ADMIN_USER}'."
echo

# Capture Manager appliance version (recorded in the notes so future-us can
# tell which build the discovered endpoints came from).
MGR_VERSION=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/setup/check" \
  | jq -r '.applianceInfo.buildVersion // .buildVersion // ""' 2>/dev/null)
[[ -z "${MGR_VERSION}" ]] && MGR_VERSION=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/appliance-settings" \
  | jq -r '.applianceSettings.buildVersion // ""' 2>/dev/null)
echo "Manager build: ${MGR_VERSION:-unknown}"

# Resolve the vCenter cloud id (zone.zoneType.code == vmware).
VCENTER_ZONE_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "name=${VCENTER_CLOUD_NAME}" -G "${API}/api/zones" \
  | jq -r --arg n "${VCENTER_CLOUD_NAME}" \
      '.zones[]? | select(.name==$n and (.zoneType.code // "")=="vmware") | .id' | head -1)
if [[ -z "${VCENTER_ZONE_ID}" || "${VCENTER_ZONE_ID}" == "null" ]]; then
  echo "FATAL: no registered vCenter cloud named '${VCENTER_CLOUD_NAME}'." >&2
  echo "       Run scripts/register-vcenter.sh first." >&2
  exit 3
fi
echo "vCenter cloud: name=${VCENTER_CLOUD_NAME} id=${VCENTER_ZONE_ID}"

# Pick a sample instance on that cloud for instance-scoped probes.
INSTANCE_ID="${INSTANCE_ID_OVERRIDE}"
if [[ -z "${INSTANCE_ID}" ]]; then
  INSTANCE_ID=$("${CURL[@]}" "${AUTH[@]}" \
    --data-urlencode "cloudId=${VCENTER_ZONE_ID}" -G "${API}/api/instances?max=1" \
    | jq -r '.instances[0]?.id // empty')
fi
if [[ -n "${INSTANCE_ID}" ]]; then
  echo "Probe instance: id=${INSTANCE_ID} (vCenter cloud)"
else
  echo "NOTE: no instances found on the vCenter cloud yet — instance-scoped probes will skip."
fi
echo

# ---------------------------------------------------------------------------
# probe()  — GET <path>, print "<status>  <path>", capture body for shape report
# ---------------------------------------------------------------------------
RESULTS_FILE=$(mktemp -t migration-probe.XXXXXX)
trap 'rm -f "${RESULTS_FILE}"' EXIT

probe() {
  local path="$1"
  local label="${2:-}"
  local url="${API}${path}"
  local resp http body
  resp=$("${CURL[@]}" "${AUTH[@]}" -w "\n__HTTP:%{http_code}" "${url}" 2>/dev/null)
  http=$(grep -oE '__HTTP:[0-9]+' <<< "${resp}" | tail -1 | cut -d: -f2)
  body=${resp%__HTTP:*}
  case "${http}" in
    200) shape=$(jq -r 'if type=="object" then (keys|join(",")) else "(non-object: \(type))" end' <<< "${body}" 2>/dev/null | head -c 200) ;;
    404) shape="not-found" ;;
    401|403) shape="auth/forbidden" ;;
    500|502|503) shape="server-error" ;;
    "") shape="no-response" ;;
    *) shape=$(jq -r '.msg // .errors // .error // ""' <<< "${body}" 2>/dev/null | head -c 200) ;;
  esac
  printf "  [%s] %-55s %s\n" "${http:-???}" "${path}" "${shape}"
  printf "%s\t%s\t%s\t%s\n" "${http:-???}" "${path}" "${label}" "${shape}" >> "${RESULTS_FILE}"
}

echo "=== Swagger / OpenAPI sniff ==="
probe "/api/api-docs"            "swagger-docs"
probe "/api/swagger.json"        "swagger-json"
probe "/openapi.json"            "openapi-json"
probe "/swagger"                 "swagger-ui"
probe "/api/setup/check"         "manager-info"
echo

echo "=== Collection-level migration endpoints ==="
probe "/api/migrations"          "migrations-list"
probe "/api/migrations?max=5"    "migrations-list-paged"
probe "/api/migration-plans"     "migration-plans-list"
probe "/api/migration-plans?max=5" "migration-plans-list-paged"
probe "/api/migrate"             "migrate-collection"
probe "/api/server-migrations"   "server-migrations"
probe "/api/instance-migrations" "instance-migrations"
echo

echo "=== Cloud-scoped migration endpoints (vCenter zone=${VCENTER_ZONE_ID}) ==="
probe "/api/zones/${VCENTER_ZONE_ID}/migrations"       "zone-migrations"
probe "/api/zones/${VCENTER_ZONE_ID}/migration-plans"  "zone-migration-plans"
probe "/api/clouds/${VCENTER_ZONE_ID}/migrations"      "cloud-migrations"
echo

if [[ -n "${INSTANCE_ID}" ]]; then
  echo "=== Instance-scoped probes (sample instance=${INSTANCE_ID}) ==="
  probe "/api/instances/${INSTANCE_ID}"                 "instance-detail"
  probe "/api/instances/${INSTANCE_ID}/actions"         "instance-actions"
  probe "/api/instances/${INSTANCE_ID}/migration-plans" "instance-migration-plans"
  probe "/api/instances/${INSTANCE_ID}/migrations"      "instance-migrations"
  probe "/api/instances/${INSTANCE_ID}/clone"           "instance-clone-info"

  SERVER_ID=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/instances/${INSTANCE_ID}" \
    | jq -r '.instance.servers[0]? // empty')
  if [[ -n "${SERVER_ID}" ]]; then
    echo
    echo "=== Server-scoped probes (server=${SERVER_ID}) ==="
    probe "/api/servers/${SERVER_ID}"                "server-detail"
    probe "/api/servers/${SERVER_ID}/actions"        "server-actions"
    probe "/api/servers/${SERVER_ID}/migration"      "server-migration"
    probe "/api/servers/${SERVER_ID}/migrations"     "server-migrations-list"
    probe "/api/servers/${SERVER_ID}/migrate-server" "migrate-server"
  fi
fi
echo

# ---------------------------------------------------------------------------
# Summary + notes template
# ---------------------------------------------------------------------------
HITS=$(awk -F'\t' '$1 ~ /^(200|201|202)$/' "${RESULTS_FILE}")
echo "=== Summary ==="
if [[ -n "${HITS}" ]]; then
  echo "Endpoints that returned 2xx (most likely candidates for migration API):"
  awk -F'\t' '$1 ~ /^(200|201|202)$/ {printf "  [%s] %-55s %s\n", $1, $2, $4}' "${RESULTS_FILE}"
else
  echo "No 2xx responses on any probed migration path."
  echo "Likely paths next: capture HAR from Tools > Migrations in browser DevTools."
fi
echo
echo "405 (Method Not Allowed) responses indicate the path EXISTS but rejected GET —"
echo "those are strong POST/PUT candidates worth a closer look:"
awk -F'\t' '$1 == "405" {printf "  [%s] %-55s %s\n", $1, $2, $4}' "${RESULTS_FILE}" \
  || echo "  (none)"
echo

if (( WRITE_NOTES )); then
  NOTES="${REPO_ROOT}/scripts/migration-api-notes.md"
  if [[ ! -f "${NOTES}" ]]; then
    cat > "${NOTES}" <<EOF
# Morpheus Migration API — Discovery Notes

> **Warning.** \`apidocs.morpheusdata.com\` does not document the migration
> API. The endpoints recorded here were observed empirically, against a
> single Manager build, on a single date. They can change between releases.
> Re-run \`scripts/probe-migration-api.sh\` (and refresh the DevTools HAR)
> before relying on this file for a new build.

| Field            | Value                                                    |
|------------------|----------------------------------------------------------|
| Manager build    | ${MGR_VERSION:-unknown}                                  |
| Probe run on     | $(date -u +%Y-%m-%dT%H:%M:%SZ)                           |
| vCenter cloud    | ${VCENTER_CLOUD_NAME} (id=${VCENTER_ZONE_ID})            |
| Sample instance  | ${INSTANCE_ID:-<none>}                                   |

## Endpoints observed (raw probe output)

\`\`\`
EOF
    awk -F'\t' '{printf "[%s] %-55s %s\n", $1, $2, $4}' "${RESULTS_FILE}" >> "${NOTES}"
    cat >> "${NOTES}" <<'EOF'
```

## Verified migration endpoints

> Fill in after confirming via DevTools HAR (Tools > Migrations) or with a
> targeted curl. List the HTTP method, path, request body shape, and the
> response shape Morpheus returns. Anything in this section is treated as
> ground truth by `scripts/migrate-vm.sh`.

- `POST <path>` — create migration plan
  - Request:
    ```json
    {}
    ```
  - Response:
    ```json
    {}
    ```
- `POST <path>` — execute migration plan
- `GET  <path>` — poll migration plan status

## Field mapping (source → target)

| Concept        | vCenter / source                 | HVM / target                                 |
|----------------|----------------------------------|----------------------------------------------|
| Cloud          |                                  | `vme-hvm-cloud` (zone id from `/api/zones`)  |
| Network        | vSphere portgroup                | `Compute VLAN 100/200/300` (`/api/networks`) |
| Datastore      | vSphere datastore                | `vme-datastore` (`/api/clusters/<id>/datastores`) |
| Service plan   | (n/a)                            | KVM plan from `/api/service-plans?provisionType.code=kvm` |

## Rollback path

> Verify whether the Manager's "Convert back to source" / rollback control
> calls an API and document it here. If it doesn't, document the manual
> recovery procedure (power source back on, delete HVM instance record,
> clear NFS volumes) and remove the rollback section from docs/migrate.md.

EOF
    echo "Wrote notes template: ${NOTES}"
  else
    echo "Notes file exists, leaving in place: ${NOTES}"
    echo "(Re-run with --no-notes to suppress this check, or delete the file to regenerate.)"
  fi
fi

exit 0

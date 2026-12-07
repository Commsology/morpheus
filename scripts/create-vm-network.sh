#!/usr/bin/env bash
#
# Creates a Morpheus Network record on the HVM cloud.
#
# Default type: OVS Bridge (id=36). This is the ONLY network type the
# Provisioning wizard's zoneNetworkOptions endpoint surfaces for KVM/HVM
# provisioning on VME 8.1.2 — even though the UI's "+ Add Network" form
# offers `host` (id=1) and `ovsPortGroup` (id=37) instead. The two UI-offered
# types both create successfully but stay invisible to the provisioning
# wizard:
#
#   host         creates fine but Provisioning's network list filters it out
#                for KVM-family provisionTypes.
#   ovsPortGroup creation requires switchId=<router id>; even with that, the
#                form-controller rejects with a generic "error saving
#                network" — the create path is essentially vCenter-only.
#   ovsBridge    JSON-API only (the UI's + Add doesn't expose it). Needs
#                zonePool.id set. After create, the record stays absent
#                from zoneNetworkOptions until a subsequent PUT touches it
#                — undocumented sync quirk in 8.1.2.
#
# Uses the documented JSON API end-to-end:
#
#   POST  /api/networks                    create
#   PUT   /api/networks/{id}               post-create sync trigger
#   GET   /api/networks?phrase=…&zoneId=…  idempotency check
#   GET   /api/network-types?max=200       --list-types
#
# The previous form-controller implementation was based on a wrong assumption
# that /api/networks rejected HVM network creates. /api/networks works fine
# for the ovsBridge type with the right body shape. See
# docs/glossary.md → "Official API docs" and the Group↔Cloud callout there.
#
# vlanId is silently dropped on the create POST for ovsBridge — but a
# follow-up PUT update persists it (probed 2026-05). This script does the
# POST then PUTs vlanId in the same call as the visibility-sync PUT, so the
# field survives. --vlan also folds into description as bookkeeping (read-
# only label of operator intent; the actual VLAN tag at the data plane is
# carried by the VPC subnet / VLAN child VNI created at VM provision time).
#
# Configuration via env vars:
#
#   Required
#     VME_MGR_IP             VME Manager IP, e.g. 10.10.0.20
#     VME_MGR_ADMIN_PASS     Master admin password
#
#   Optional, with sensible defaults
#     VME_UI_ADMIN_USER      Default: admin
#     VME_CLOUD_ID           Default: 1    (our VME cloud / zone id)
#     VME_NETWORK_TYPE_ID    Default: 36   (OVS Bridge — see header)
#     VME_NETWORK_SITE       Default: shared
#     VME_NETWORK_DOMAIN_ID  Default: 1    (vme.lab)
#     VME_BRIDGE_NAME        Default: br-vm (matches the OVS Router config;
#                            recorded on the network record for operator
#                            reference even though ovsBridge type may not
#                            persist the field via the API)
#     VME_CLUSTER_NAME       Default: vme-cluster
#     VME_ZONE_POOL_NAME     Default: ${VME_CLUSTER_NAME} — Morpheus auto-
#                            creates a ComputeZonePool of the same name
#                            when the cluster is registered. Networks must
#                            reference its id to appear in the VM
#                            provisioning Resource Pool's network dropdown.
#
# Arguments:
#   --name <name>            Network name, e.g. net-prod              (required)
#   --cidr <cidr>            IPv4 CIDR, e.g. 10.20.0.0/24              (required)
#   --gateway <ip>           IPv4 gateway, e.g. 10.20.0.1              (required)
#   --vlan <id>              VLAN id, recorded in description           (optional)
#   --description <text>     Free-form description                      (optional)
#   --label <label>          Morpheus label string                      (optional)
#   --dns-primary <ip>       Primary DNS                                (optional)
#   --dns-secondary <ip>     Secondary DNS                              (optional)
#   --no-dhcp                Set dhcpServer=false (default: true)
#   --list-types             Dump network types relevant to HVM and exit
#   --dry-run                Print the JSON body without POSTing
#
# Exit codes:
#   0  network created (or already present)
#   1  missing arg, env, or dependency
#   2  authentication or API error
#   3  ComputeZonePool not found
#   4  create POST rejected

set -uo pipefail

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF

Example:
  $0 --name net-prod --vlan 100 --cidr 10.20.0.0/24 --gateway 10.20.0.1 \\
     --description "Production VM VLAN"
EOF
}

NAME=""
VLAN=""
CIDR=""
GATEWAY=""
DESCRIPTION=""
LABEL=""
DNS_PRIMARY=""
DNS_SECONDARY=""
DHCP_SERVER="true"
LIST_TYPES=0
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)         usage; exit 0 ;;
    --name)            NAME="$2"; shift 2 ;;
    --vlan)            VLAN="$2"; shift 2 ;;
    --cidr)            CIDR="$2"; shift 2 ;;
    --gateway)         GATEWAY="$2"; shift 2 ;;
    --description)     DESCRIPTION="$2"; shift 2 ;;
    --label)           LABEL="$2"; shift 2 ;;
    --dns-primary)     DNS_PRIMARY="$2"; shift 2 ;;
    --dns-secondary)   DNS_SECONDARY="$2"; shift 2 ;;
    --no-dhcp)         DHCP_SERVER="false"; shift ;;
    --list-types)      LIST_TYPES=1; shift ;;
    --dry-run)         DRY_RUN=1; shift ;;
    *)                 echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

for tool in curl jq; do
  command -v "$tool" >/dev/null || { echo "FATAL: $tool not on PATH" >&2; exit 1; }
done

require_var() { [ -n "${!1:-}" ] || { echo "FATAL: $1 must be set${2:+ ($2)}" >&2; exit 1; }; }
require_var VME_MGR_IP
require_var VME_MGR_ADMIN_PASS
: "${VME_UI_ADMIN_USER:=admin}"
: "${VME_CLOUD_ID:=1}"
: "${VME_NETWORK_TYPE_ID:=36}"
: "${VME_NETWORK_SITE:=shared}"
: "${VME_NETWORK_DOMAIN_ID:=1}"
: "${VME_CLUSTER_NAME:=vme-cluster}"
: "${VME_ZONE_POOL_NAME:=${VME_CLUSTER_NAME}}"
: "${VME_BRIDGE_NAME:=br-vm}"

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
  echo "FATAL: bearer-token auth failed — check VME_UI_ADMIN_USER/PASS" >&2
  exit 2
fi
AUTH=(-H "Authorization: Bearer ${TOKEN}")

# ---------- 2. --list-types ----------
if (( LIST_TYPES )); then
  ALL=$("${CURL[@]}" "${AUTH[@]}" "${API}/api/network-types?max=200")
  echo "Network types relevant to HVM clouds:"
  echo "${ALL}" | jq -r '.networkTypes[]?
    | select(.code == "host" or .code == "ovsPortGroup" or .code == "ovsBridge")
    | "  id=\(.id)  code=\(.code)  name=\(.name)"'
  echo
  echo "Use id=36 (OVS Bridge) — the default. It's the ONLY type the Provisioning"
  echo "wizard's zoneNetworkOptions endpoint surfaces for KVM/HVM provisioning."
  echo "The UI's + Add Network form hides ovsBridge and offers host/ovsPortGroup"
  echo "instead, both of which create successfully but never appear in the wizard."
  echo "This script uses the JSON API directly to create ovsBridge records."
  exit 0
fi

# Required args for actual creation. VLAN is optional; when provided, it's
# folded into description AND persisted on the network record via the
# post-create PUT (ovsBridge drops vlanId on the initial POST but accepts
# it on update).
for v in NAME CIDR GATEWAY; do
  if [[ -z "${!v}" ]]; then
    echo "FATAL: --${v,,} is required" >&2
    usage >&2
    exit 1
  fi
done

# ---------- 3. Resolve ComputeZonePool id ----------
# Morpheus's options API doesn't expose ComputeZonePools directly; discover
# by inspecting any auto-created network (Management/test/etc.) that's
# already attached to the pool of interest.
POOL_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "zoneId=${VME_CLOUD_ID}" -G "${API}/api/networks?max=100" \
  | jq -r --arg n "${VME_ZONE_POOL_NAME}" \
      '.networks[]? | select(.zonePool.name==$n) | .zonePool.id' | head -1)

if [[ -z "${POOL_ID}" || "${POOL_ID}" == "null" ]]; then
  echo "FATAL: ComputeZonePool '${VME_ZONE_POOL_NAME}' not found on zone ${VME_CLOUD_ID}." >&2
  echo "       The pool is auto-created when the cluster is registered. Confirm the" >&2
  echo "       cluster exists and at least one auto-discovered network references it." >&2
  exit 3
fi

# ---------- 4. Idempotency: skip if network exists in this zone ----------
EXISTING_ID=$("${CURL[@]}" "${AUTH[@]}" \
  --data-urlencode "phrase=${NAME}" \
  --data-urlencode "zoneId=${VME_CLOUD_ID}" \
  -G "${API}/api/networks" \
  | jq -r --arg n "${NAME}" '.networks[]? | select(.name==$n) | .id' | head -1)

if [[ -n "${EXISTING_ID}" && "${EXISTING_ID}" != "null" ]]; then
  echo "Network '${NAME}' already exists (id=${EXISTING_ID}). Nothing to do."
  exit 0
fi

# ---------- 5. Build JSON body ----------
# Fold --vlan into description as human-readable bookkeeping. The actual
# vlanId field is persisted via the post-create PUT (see step 7); ovsBridge
# accepts it on update but not on the initial POST.
FULL_DESCRIPTION="${DESCRIPTION}"
if [[ -n "${VLAN}" ]]; then
  FULL_DESCRIPTION="${DESCRIPTION:+${DESCRIPTION} | }VLAN ${VLAN}"
fi

PAYLOAD=$(jq -nc \
  --arg     name      "${NAME}" \
  --arg     site      "${VME_NETWORK_SITE}" \
  --argjson typeId    "${VME_NETWORK_TYPE_ID}" \
  --argjson zoneId    "${VME_CLOUD_ID}" \
  --arg     bridge    "${VME_BRIDGE_NAME}" \
  --arg     cidr      "${CIDR}" \
  --arg     gateway   "${GATEWAY}" \
  --argjson domainId  "${VME_NETWORK_DOMAIN_ID}" \
  --argjson poolId    "${POOL_ID}" \
  --arg     desc      "${FULL_DESCRIPTION}" \
  --arg     label     "${LABEL}" \
  --arg     dnsP      "${DNS_PRIMARY}" \
  --arg     dnsS      "${DNS_SECONDARY}" \
  --argjson dhcp      "${DHCP_SERVER}" \
  '{
    network: {
      name:          $name,
      displayName:   $name,
      site:          { id: $site },
      type:          { id: $typeId },
      zone:          { id: $zoneId },
      zonePool:      { id: $poolId },
      bridgeName:    $bridge,
      cidr:          $cidr,
      gateway:       $gateway,
      networkDomain: { id: $domainId },
      active:        true,
      ipv4Enabled:   true,
      ipv6Enabled:   false,
      dhcpServer:    $dhcp,
      description:   $desc,
      labelString:   $label,
      dnsPrimary:    $dnsP,
      dnsSecondary:  $dnsS,
      resourcePermissions: {
        all:      true,
        allPlans: true,
        sites:    [],
        plans:    []
      }
    }
  }')

echo "Creating network: name=${NAME} cidr=${CIDR} gw=${GATEWAY}${VLAN:+ vlan=${VLAN}}"
echo "  cloud_id=${VME_CLOUD_ID}  type_id=${VME_NETWORK_TYPE_ID}  pool=${VME_ZONE_POOL_NAME} (id=${POOL_ID})"

if (( DRY_RUN )); then
  echo
  echo "DRY RUN: would POST ${API}/api/networks"
  jq '.' <<< "${PAYLOAD}"
  exit 0
fi

# ---------- 6. POST /api/networks ----------
RESP=$("${CURL[@]}" "${AUTH[@]}" -X POST \
  -H "Content-Type: application/json" \
  -d "${PAYLOAD}" \
  -w "\n__HTTP:%{http_code}" \
  "${API}/api/networks")

HTTP=$(grep -oE '__HTTP:[0-9]+' <<< "${RESP}" | cut -d: -f2)
BODY=${RESP%__HTTP:*}
SUCCESS=$(jq -r '.success // false' <<< "${BODY}" 2>/dev/null)

if [[ "${HTTP}" != "200" || "${SUCCESS}" != "true" ]]; then
  echo "FATAL: network create rejected. HTTP ${HTTP}." >&2
  jq '.' <<< "${BODY}" >&2 2>/dev/null || echo "${BODY:0:1500}" >&2
  exit 4
fi

NEW=$(jq '.network' <<< "${BODY}")
NEW_ID=$(jq -r '.id' <<< "${NEW}")
NEW_TYPE=$(jq -r '.type.code' <<< "${NEW}")
echo "Created:        id=${NEW_ID} name=${NAME} type=${NEW_TYPE}"

# ---------- 7. Persist vlanId + trigger the visibility sync ----------
# Two undocumented quirks handled in one PUT:
#  (a) ovsBridge silently drops vlanId on the initial POST; sending it on a
#      follow-up PUT update persists it (probed 2026-05).
#  (b) VME 8.1.2: a freshly-created ovsBridge network stays invisible to
#      /api/options/zoneNetworkOptions (the Provisioning wizard's network
#      list) until any subsequent PUT touches it. Re-writing description is
#      enough; bundling vlanId here gets both fixes in one round-trip.
SYNC_BODY=$(jq -nc \
  --arg     d    "${FULL_DESCRIPTION}" \
  --argjson v    "${VLAN:-null}" \
  '{network: ({description: $d} + (if $v == null then {} else {vlanId: $v} end))}')

SYNC=$("${CURL[@]}" "${AUTH[@]}" -X PUT \
  -H "Content-Type: application/json" \
  -d "${SYNC_BODY}" \
  "${API}/api/networks/${NEW_ID}")
SYNC_OK=$(jq -r '.success // false' <<< "${SYNC}")

if [[ "${SYNC_OK}" != "true" ]]; then
  echo "WARN: post-create sync PUT failed:" >&2
  jq '.' <<< "${SYNC}" >&2
  echo "      Network exists (id=${NEW_ID}) but may not appear in the wizard." >&2
  echo "      Run: curl … PUT /api/networks/${NEW_ID} -d '{\"network\":{}}'" >&2
  exit 0
fi

# ---------- 8. Verify wizard visibility ----------
# The PUT-triggered sync propagates asynchronously (typically <5 s). Poll
# briefly so the script doesn't false-warn before the network surfaces.
VISIBLE=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  VISIBLE=$("${CURL[@]}" "${AUTH[@]}" \
    "${API}/api/options/zoneNetworkOptions?groupId=1&zoneId=${VME_CLOUD_ID}&provisionTypeId=22" \
    | jq -r --argjson nid "${NEW_ID}" \
        '.data.networks[]? | select(.id == "network-\($nid)") | .id' | head -1)
  [[ -n "${VISIBLE}" ]] && break
  sleep 1
done

if [[ -n "${VISIBLE}" ]]; then
  echo "Wizard:         ${VISIBLE} (exposed by zoneNetworkOptions)"
else
  echo "WARN: ${NAME} not visible in zoneNetworkOptions after 10s." >&2
  echo "      Re-PUT the record or wait for the next agent reconcile." >&2
fi

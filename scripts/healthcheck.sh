#!/usr/bin/env bash
#
# Cluster health check before Step 11 (VME install).
#
# Runs read-only checks against IBM Cloud (VPC, TGW, DNS Services, Key Protect,
# File Storage) and against each bare metal host over SSH. Verifies that every
# resource the build pipeline created exists, is in its expected state, and
# matches the design (SGs, encryption, route table, NFS mount, OVS bridge).
#
# Output: one line per check.
#   [ PASS ]  expected and verified
#   [ FAIL ]  missing or wrong, blocks Step 11
#   [ WARN ]  surprising but not blocking
#
# Exit codes:
#   0  all checks passed
#   1  at least one FAIL
#   2  prerequisites missing (CLI not authenticated, env vars unset)
#
# Configuration:
#   Resource targeting comes from env vars, defaulted to the docs/build.md values.
#   Override at invocation, e.g. VME_BM_COUNT=3 ./healthcheck.sh
#
#   VME_PREFIX        (default: vme)         resource-name prefix
#   VME_RG            (default: vme-lab-rg)  resource group
#   VME_REGION        (default: eu-de)       IBM Cloud region
#   VME_ZONE          (default: eu-de-2)     zone
#   VME_BM_COUNT      (default: 2)           number of bare metals expected
#   VME_TGW_NAME      (default: tgw-de)      transit gateway name
#   VME_DNS_ZONE      (default: vme.lab)     private DNS zone name
#   VME_SHARE_NAME    (default: vme-datastore)
#   VME_MGR_HOSTNAME  (default: vme-mgr-01)  Manager VM A-record (no host yet — checks DNS only)
#   SSH_KEY           (default: ~/.ssh/vme_ed25519)

set -uo pipefail

# ---------- environment ----------
: "${VME_PREFIX:=vme}"
: "${VME_RG:=vme-lab-rg}"
: "${VME_REGION:=eu-de}"
: "${VME_ZONE:=eu-de-2}"
: "${VME_BM_COUNT:=2}"
: "${VME_TGW_NAME:=tgw-de}"
: "${VME_DNS_ZONE:=vme.lab}"
: "${VME_SHARE_NAME:=${VME_PREFIX}-datastore}"
: "${VME_MGR_HOSTNAME:=vme-mgr-01}"
: "${SSH_KEY:=$HOME/.ssh/vme_ed25519}"

PASS_COUNT=0
FAIL_COUNT=0
WARN_COUNT=0

# ANSI colour only if stdout is a tty (so CI/log captures stay clean)
if [[ -t 1 ]]; then
  GREEN=$'\033[32m'; RED=$'\033[31m'; YELLOW=$'\033[33m'; DIM=$'\033[2m'; RESET=$'\033[0m'
else
  GREEN=""; RED=""; YELLOW=""; DIM=""; RESET=""
fi

pass() { printf "[ %sPASS%s ] %s\n" "${GREEN}" "${RESET}" "$1"; PASS_COUNT=$((PASS_COUNT+1)); }
fail() { printf "[ %sFAIL%s ] %s%s\n" "${RED}"   "${RESET}" "$1" "${2:+ — $2}"; FAIL_COUNT=$((FAIL_COUNT+1)); }
warn() { printf "[ %sWARN%s ] %s%s\n" "${YELLOW}" "${RESET}" "$1" "${2:+ — $2}"; WARN_COUNT=$((WARN_COUNT+1)); }
hdr()  { printf "\n%s== %s ==%s\n" "${DIM}" "$1" "${RESET}"; }

# ---------- prereqs ----------
hdr "Prerequisites"
command -v ibmcloud >/dev/null || { fail "ibmcloud CLI" "not on PATH"; exit 2; }
command -v jq       >/dev/null || { fail "jq"            "not on PATH"; exit 2; }
command -v ssh      >/dev/null || { fail "ssh"           "not on PATH"; exit 2; }
pass "CLI tools present (ibmcloud, jq, ssh)"

if ! ibmcloud target --output JSON >/dev/null 2>&1; then
  fail "ibmcloud session" "not logged in (run: ibmcloud login --sso)"
  exit 2
fi
ACCOUNT=$(ibmcloud target --output JSON | jq -r '.account.name')
pass "ibmcloud authenticated (account: ${ACCOUNT})"

# Re-target defensively — see memory note feedback-ibmcloud-target-drifts-between-bash-calls
ibmcloud target -r "${VME_REGION}" -g "${VME_RG}" >/dev/null 2>&1 || {
  fail "ibmcloud target" "could not target region=${VME_REGION} rg=${VME_RG}"
  exit 2
}
pass "Targeted region=${VME_REGION} rg=${VME_RG}"

[[ -f "${SSH_KEY}" ]] && pass "SSH key file ${SSH_KEY}" || warn "SSH key file ${SSH_KEY}" "not present; per-host checks will fail"

# ---------- VPC fabric ----------
hdr "VPC fabric"
VPC_JSON=$(ibmcloud is vpcs --output JSON | jq ".[] | select(.name==\"${VME_PREFIX}-vpc\")")
if [[ -z "${VPC_JSON}" ]]; then
  fail "VPC ${VME_PREFIX}-vpc exists"
  echo; echo "Refusing to continue — no VPC, no rest of the check."
  exit 1
fi
VPC_ID=$(jq -r '.id'  <<< "${VPC_JSON}")
VPC_HEALTH=$(jq -r '.health_state' <<< "${VPC_JSON}")
pass "VPC ${VME_PREFIX}-vpc exists (id=${VPC_ID})"
[[ "${VPC_HEALTH}" == "ok" ]] && pass "VPC health: ok" || fail "VPC health" "${VPC_HEALTH}"

# Default ACL/RT/SG renamed (no IBM-auto-generated default names should remain)
for prop in default_network_acl default_routing_table default_security_group; do
  NAME=$(jq -r ".${prop}.name" <<< "${VPC_JSON}")
  if [[ "${NAME}" =~ ^${VME_PREFIX}- ]]; then
    pass "${prop} renamed (${NAME})"
  else
    warn "${prop} not vme-prefixed" "currently '${NAME}'"
  fi
done

# Subnets
EXPECTED_SUBNETS=(mgmt migration workload storage)
for net in "${EXPECTED_SUBNETS[@]}"; do
  S=$(ibmcloud is subnets --vpc "${VPC_ID}" --output JSON | jq ".[] | select(.name==\"${VME_PREFIX}-subnet-${net}\")")
  if [[ -n "$S" ]]; then
    CIDR=$(jq -r '.ipv4_cidr_block' <<< "$S")
    pass "subnet ${VME_PREFIX}-subnet-${net} (${CIDR})"
  else
    fail "subnet ${VME_PREFIX}-subnet-${net}" "missing"
  fi
done

# Security groups
for sg in mgmt migration workload storage; do
  ibmcloud is security-groups --output JSON | jq -e ".[] | select(.name==\"${VME_PREFIX}-sg-${sg}\")" >/dev/null \
    && pass "SG ${VME_PREFIX}-sg-${sg}" \
    || fail "SG ${VME_PREFIX}-sg-${sg}" "missing"
done

# TGW attachment
TGW_ID=$(ibmcloud tg gateways --output JSON | jq -r ".[] | select(.name==\"${VME_TGW_NAME}\") | .id")
if [[ -z "${TGW_ID}" || "${TGW_ID}" == "null" ]]; then
  fail "TGW ${VME_TGW_NAME}" "not found"
else
  CONN_STATUS=$(ibmcloud tg connections "${TGW_ID}" --output JSON | \
    jq -r ".[] | select(.name==\"${VME_PREFIX}-vpc-conn\") | .status")
  [[ "${CONN_STATUS}" == "attached" ]] \
    && pass "TGW connection ${VME_PREFIX}-vpc-conn (status=attached)" \
    || fail "TGW connection ${VME_PREFIX}-vpc-conn" "status=${CONN_STATUS:-missing}"
fi

# ---------- DNS Services ----------
hdr "DNS Services"
DNS_GUID=$(ibmcloud resource service-instances --output JSON 2>/dev/null | \
  jq -r ".[] | select(.name==\"${VME_PREFIX}-dns\") | .guid" | head -1)
if [[ -z "${DNS_GUID}" ]]; then
  fail "DNS instance ${VME_PREFIX}-dns" "not provisioned"
else
  pass "DNS instance ${VME_PREFIX}-dns (guid=${DNS_GUID})"

  # Zone exists + ACTIVE
  ZONES=$(ibmcloud dns zones -i "${DNS_GUID}" --output JSON 2>/dev/null)
  ZONE_ID=$(jq -r ".[]? | select(.name==\"${VME_DNS_ZONE}\") | .id" <<< "${ZONES}")
  ZONE_STATE=$(jq -r ".[]? | select(.name==\"${VME_DNS_ZONE}\") | .state" <<< "${ZONES}")
  if [[ -n "${ZONE_ID}" ]]; then
    pass "DNS zone ${VME_DNS_ZONE} (state=${ZONE_STATE})"

    # VPC bound as permitted network
    PERMITTED=$(ibmcloud dns permitted-networks "${ZONE_ID}" -i "${DNS_GUID}" --output JSON 2>/dev/null | \
      jq -r ".[]? | select(.permitted_network.vpc_crn==\"$(jq -r .crn <<< "${VPC_JSON}")\") | .state")
    [[ "${PERMITTED}" == "ACTIVE" ]] \
      && pass "VPC bound to zone (permitted-network state=ACTIVE)" \
      || fail "VPC bound to zone" "permitted-network state=${PERMITTED:-missing}"

    # Required A records (resource-records returns {resource_records: [...]}, not a top-level array)
    A_RECORDS=$(ibmcloud dns resource-records "${ZONE_ID}" -i "${DNS_GUID}" --output JSON 2>/dev/null | \
      jq -r '.resource_records[]? | select(.type=="A") | "\(.name)\t\(.rdata.ip)"')
    expect_a() {
      local fqdn="$1.${VME_DNS_ZONE}" ip="$2"
      grep -qE "^${fqdn}\.?\s${ip}$" <<< "${A_RECORDS}" \
        && pass "A record ${fqdn} → ${ip}" \
        || fail "A record ${fqdn} → ${ip}" "missing or wrong"
    }
    for i in $(seq 1 "${VME_BM_COUNT}"); do
      expect_a "$(printf "%s-bm-%02d" "${VME_PREFIX}" "$i")" "10.10.0.$((3+i))"
    done
    expect_a "${VME_MGR_HOSTNAME}" "10.10.0.20"
  else
    fail "DNS zone ${VME_DNS_ZONE}" "not present in ${VME_PREFIX}-dns"
  fi
fi

# ---------- Key Protect ----------
hdr "Key Protect (NFS BYOK)"
KP_GUID=$(ibmcloud resource service-instances --output JSON 2>/dev/null | \
  jq -r ".[] | select(.name==\"${VME_PREFIX}-kp\") | .guid" | head -1)
if [[ -z "${KP_GUID}" ]]; then
  fail "Key Protect instance ${VME_PREFIX}-kp" "not provisioned"
else
  pass "Key Protect instance ${VME_PREFIX}-kp (guid=${KP_GUID})"
  KEY_CRN=$(ibmcloud kp keys -i "${KP_GUID}" --output JSON 2>/dev/null | \
    jq -r ".[] | select(.name==\"${VME_PREFIX}-share-rootkey\") | .crn")
  if [[ -n "${KEY_CRN}" && "${KEY_CRN}" != "null" ]]; then
    pass "Root key ${VME_PREFIX}-share-rootkey present"
  else
    fail "Root key ${VME_PREFIX}-share-rootkey" "missing"
  fi

  # IAM service-to-service authorization (is/share → kms Reader).
  # Output is a top-level array, not {policies: []}.
  AUTH=$(ibmcloud iam authorization-policies --output JSON 2>/dev/null | \
    jq -r ".[]? | select(
      (.subjects[0].attributes[]? | select(.name==\"serviceName\" and .value==\"is\")) and
      (.resources[0].attributes[]? | select(.name==\"serviceName\" and .value==\"kms\")) and
      (.subjects[0].attributes[]? | select(.name==\"resourceType\" and .value==\"share\"))
    ) | .id" | head -1)
  if [[ -n "${AUTH}" ]]; then
    pass "IAM auth policy is/share → kms (id=${AUTH})"
  else
    warn "IAM auth policy is/share → kms" "not found — share encrypt access may not work"
  fi
fi

# ---------- NFS share ----------
hdr "NFS share (File Storage for VPC)"
SHARE_JSON=$(ibmcloud is shares --output JSON | jq ".[] | select(.name==\"${VME_SHARE_NAME}\")")
if [[ -z "${SHARE_JSON}" ]]; then
  fail "Share ${VME_SHARE_NAME}" "missing"
else
  SHARE_ID=$(jq -r '.id' <<< "${SHARE_JSON}")
  SHARE_STATE=$(jq -r '.lifecycle_state' <<< "${SHARE_JSON}")
  SHARE_ENC=$(jq -r '.encryption' <<< "${SHARE_JSON}")
  [[ "${SHARE_STATE}" == "stable" ]] \
    && pass "Share ${VME_SHARE_NAME} (lifecycle=stable)" \
    || fail "Share ${VME_SHARE_NAME}" "lifecycle=${SHARE_STATE}"
  [[ "${SHARE_ENC}" == "user_managed" ]] \
    && pass "Share encryption: user_managed (BYOK)" \
    || warn "Share encryption" "${SHARE_ENC} — expected user_managed"

  # Mount target
  MT_JSON=$(ibmcloud is share-mount-targets "${SHARE_ID}" --output JSON | jq '.[0]')
  MT_STATE=$(jq -r '.lifecycle_state' <<< "${MT_JSON}")
  [[ "${MT_STATE}" == "stable" ]] \
    && pass "Mount target lifecycle=stable" \
    || fail "Mount target lifecycle" "${MT_STATE}"

  # Mount target VNI SG — must be vme-sg-storage, not vme-sg-vpc-baseline (docs/build-2-observability-hosts-and-storage.md Step 9 recovery)
  MT_VNI_ID=$(jq -r '.virtual_network_interface.id' <<< "${MT_JSON}")
  MT_SG_NAMES=$(ibmcloud is virtual-network-interface "${MT_VNI_ID}" --output JSON | \
    jq -r '[.security_groups[].name] | join(",")')
  if [[ "${MT_SG_NAMES}" == "${VME_PREFIX}-sg-storage" ]]; then
    pass "Mount target VNI SG = ${VME_PREFIX}-sg-storage"
  else
    fail "Mount target VNI SG" "currently '${MT_SG_NAMES}' — see docs/build-2-observability-hosts-and-storage.md Step 9 recovery"
  fi
fi

# ---------- Object Storage (COS) ----------
# Verifies the Step 8.6 buckets exist and each has KP envelope encryption.
# Skip silently if no COS instance is provisioned yet — this section is
# optional until Step 8.6 is run.
hdr "Object Storage (COS)"
COS_NAME="${VME_COS_INSTANCE_NAME:-vme-cos}"
COS_INST_JSON=$(ibmcloud resource service-instances --service-name cloud-object-storage --output JSON 2>/dev/null \
  | jq ".[] | select(.name==\"${COS_NAME}\")")

if [[ -z "${COS_INST_JSON}" ]]; then
  warn "COS instance ${COS_NAME}" "not provisioned yet — see docs/build-2-observability-hosts-and-storage.md Step 8.6"
else
  COS_GUID=$(jq -r '.guid' <<< "${COS_INST_JSON}")
  COS_CRN=$(jq -r '.crn' <<< "${COS_INST_JSON}")
  pass "COS instance ${COS_NAME} (guid=${COS_GUID})"

  # IAM authorisation: COS → KP (Reader). Required for KP-encrypted buckets.
  if [[ -n "${KP_GUID:-}" ]]; then
    COS_KP_AUTH=$(ibmcloud iam authorization-policies --output JSON 2>/dev/null \
      | jq -r --arg cos "${COS_GUID}" --arg kp "${KP_GUID}" '
          .[]
          | select(
              (.subjects[].attributes[]? | select(.name=="serviceInstance" and .value==$cos))
              and
              (.resources[].attributes[]? | select(.name=="serviceInstance" and .value==$kp))
            )
          | .id' | head -1)
    # Fall back to account-wide wildcard COS → KMS policy
    if [[ -z "${COS_KP_AUTH}" ]]; then
      COS_KP_AUTH=$(ibmcloud iam authorization-policies --output JSON 2>/dev/null \
        | jq -r '.[]
            | select(
                (.subjects[].attributes[]? | select(.name=="serviceName" and .value=="cloud-object-storage"))
                and
                (.resources[].attributes[]? | select(.name=="serviceName" and .value=="kms"))
              )
            | .id' | head -1)
    fi
    if [[ -n "${COS_KP_AUTH}" ]]; then
      pass "IAM auth policy cloud-object-storage → kms (id=${COS_KP_AUTH})"
    else
      fail "IAM auth policy cloud-object-storage → kms" "missing — KP-encrypted bucket reads will 403"
    fi
  fi

  # KP root keys for the 3 buckets
  if [[ -n "${KP_GUID:-}" ]]; then
    KP_KEYS=$(ibmcloud kp keys -i "${KP_GUID}" --output JSON 2>/dev/null)
    for KN in vme-cos-images-rootkey vme-cos-backups-vm-rootkey vme-cos-backups-mgr-rootkey; do
      if jq -e --arg n "${KN}" '.[] | select(.name==$n)' <<< "${KP_KEYS}" >/dev/null; then
        pass "KP root key ${KN} present"
      else
        warn "KP root key ${KN}" "missing — see docs/build-2-observability-hosts-and-storage.md Step 8.6"
      fi
    done
  fi

  # Buckets. Use the COS CRN so we don't depend on prior `ibmcloud cos config crn`.
  COS_BUCKET_LIST=$(ibmcloud cos buckets --ibm-service-instance-id "${COS_GUID}" --output json 2>/dev/null)
  : "${VME_COS_SUFFIX:=3cfdf229}"
  for ROLE in images backups-vm backups-mgr; do
    BN="vme-${ROLE}-${VME_COS_SUFFIX}"
    if jq -e --arg b "${BN}" '.Buckets[]? | select(.Name==$b)' <<< "${COS_BUCKET_LIST}" >/dev/null 2>&1; then
      pass "COS bucket ${BN} present"
    else
      warn "COS bucket ${BN}" "not found — see docs/build-2-observability-hosts-and-storage.md Step 8.6"
    fi
  done
fi

# ---------- Bare metal hosts ----------
hdr "Bare metal hosts (control plane)"
for i in $(seq 1 "${VME_BM_COUNT}"); do
  HOST=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$i")
  BM=$(ibmcloud is bare-metal-server "${HOST}" --output JSON 2>/dev/null)
  if [[ -z "$BM" || $(jq -r .status <<< "$BM") == "null" ]]; then
    fail "${HOST}" "not found"
    continue
  fi
  STATUS=$(jq -r .status <<< "$BM")
  LIFECYCLE=$(jq -r .lifecycle_state <<< "$BM")
  [[ "${STATUS}" == "running" && "${LIFECYCLE}" == "stable" ]] \
    && pass "${HOST} status=running lifecycle=stable" \
    || fail "${HOST}" "status=${STATUS} lifecycle=${LIFECYCLE}"

  # Each host must have exactly 4 PCI attachments (VLAN child attachments are counted separately)
  NACS=$(ibmcloud is bare-metal-server-network-attachments "${HOST}" --output JSON)
  PCI_COUNT=$(jq '[.[] | select(.interface_type=="pci")] | length' <<< "${NACS}")
  VLAN_COUNT=$(jq '[.[] | select(.interface_type=="vlan")] | length' <<< "${NACS}")
  [[ "${PCI_COUNT}" == "4" ]] \
    && pass "${HOST} has 4 PCI attachments (plus ${VLAN_COUNT} VLAN children)" \
    || fail "${HOST} PCI attachment count" "${PCI_COUNT} (expected 4)"

  # Mgmt PARENT VNI SG = vme-sg-mgmt (Step 4.2 fix). Filter by interface_type=pci so
  # VLAN child attachments on the mgmt subnet (e.g. the Manager VM's VLAN VNI) are
  # ignored — those are checked elsewhere with their own expectations.
  MGMT_VNI=$(jq -r '.[] | select(.subnet.name=="'${VME_PREFIX}'-subnet-mgmt" and .interface_type=="pci") | .virtual_network_interface.id' <<< "${NACS}")
  MGMT_SG=$(ibmcloud is virtual-network-interface "${MGMT_VNI}" --output JSON | \
    jq -r '[.security_groups[].name] | join(",")')
  if [[ "${MGMT_SG}" == "${VME_PREFIX}-sg-mgmt" ]]; then
    pass "${HOST} mgmt parent VNI SG = ${VME_PREFIX}-sg-mgmt"
  else
    fail "${HOST} mgmt parent VNI SG" "currently '${MGMT_SG}' — see docs/build-2-observability-hosts-and-storage.md Step 4.2"
  fi

  # Mgmt PARENT VNI allow_ip_spoofing must be false (Step 4.2 fix).
  # IBM Cloud's default for --pnac-vni-* is true; explicit flip required.
  MGMT_SPOOF=$(ibmcloud is virtual-network-interface "${MGMT_VNI}" --output JSON | jq -r '.allow_ip_spoofing')
  if [[ "${MGMT_SPOOF}" == "false" ]]; then
    pass "${HOST} mgmt parent VNI allow_ip_spoofing=false"
  else
    fail "${HOST} mgmt parent VNI spoofing" "currently '${MGMT_SPOOF}' — see docs/build-2-observability-hosts-and-storage.md Step 4.2"
  fi
done

# ---------- Per-host OS checks (over SSH) ----------
hdr "Per-host OS"
ssh_check() {
  local host_ip="$1"; local cmd="$2"
  ssh -o ConnectTimeout=6 -o StrictHostKeyChecking=no -o BatchMode=yes \
      -o LogLevel=ERROR -i "${SSH_KEY}" "root@${host_ip}" "$cmd" 2>/dev/null
}

for i in $(seq 1 "${VME_BM_COUNT}"); do
  HOST=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$i")
  HOST_IP="10.10.0.$((3+i))"

  if ! ssh_check "${HOST_IP}" 'true'; then
    fail "${HOST} (${HOST_IP}) SSH from operator"
    continue
  fi
  pass "${HOST} (${HOST_IP}) SSH from operator"

  # Exactly one default route, via mgmt
  DEFAULTS=$(ssh_check "${HOST_IP}" 'ip route show default | wc -l')
  MGMT_DEFAULT=$(ssh_check "${HOST_IP}" 'ip route show default | head -1')
  if [[ "${DEFAULTS}" == "1" ]] && [[ "${MGMT_DEFAULT}" == *"10.10.0.1"* ]]; then
    pass "${HOST} default route count=1 via mgmt"
  else
    fail "${HOST} default route" "count=${DEFAULTS}, first='${MGMT_DEFAULT}' — see docs/build-2-observability-hosts-and-storage.md Step 10.2"
  fi

  # NFS mount + sec=sys (docs/build-2-observability-hosts-and-storage.md Step 10.5)
  MOUNT_LINE=$(ssh_check "${HOST_IP}" 'mount | grep vme-datastore || echo NONE')
  if [[ "${MOUNT_LINE}" == *"sec=sys"* ]]; then
    pass "${HOST} NFS share mounted (sec=sys)"
  elif [[ "${MOUNT_LINE}" == *"vme-datastore"* ]]; then
    fail "${HOST} NFS share mount auth" "no sec=sys in mount options — see docs/build-2-observability-hosts-and-storage.md Step 10.5"
  else
    fail "${HOST} NFS share" "not mounted"
  fi

  # fstab persistence
  FSTAB_OK=$(ssh_check "${HOST_IP}" 'grep -q "vme-datastore.*sec=sys" /etc/fstab && echo yes || echo no')
  [[ "${FSTAB_OK}" == "yes" ]] \
    && pass "${HOST} NFS in /etc/fstab" \
    || warn "${HOST} NFS in /etc/fstab" "missing or no sec=sys — mount will not survive reboot"

  # OVS bridge
  OVS_OK=$(ssh_check "${HOST_IP}" 'ovs-vsctl br-exists br-vm && echo yes || echo no')
  [[ "${OVS_OK}" == "yes" ]] \
    && pass "${HOST} OVS br-vm bridge exists" \
    || fail "${HOST} OVS br-vm" "missing"

  # Netplan covers the rogue-default-route fix. Originally we wrote
  # /etc/netplan/60-vme-no-default-routes.yaml ourselves. When Morpheus added
  # the host to the cluster, it took over netplan management — replacing our
  # file with /etc/netplan/01-base.yaml (which contains the same use-routes:
  # false overrides on mig/stor/wkld DHCP) and /etc/netplan/60-mvm-mgmt.yaml
  # (which sets up the VLAN 10 + mgmt OVS bridge). Both flavours are valid;
  # check for either, and prefer the Morpheus-managed pair when present
  # because that's the post-Step-13 steady state.
  NETPLAN_STATE=$(ssh_check "${HOST_IP}" '
    if [[ -f /etc/netplan/01-base.yaml ]] && [[ -f /etc/netplan/60-mvm-mgmt.yaml ]]; then echo "morpheus-managed"
    elif [[ -f /etc/netplan/60-vme-no-default-routes.yaml ]]; then echo "pre-cluster-additive"
    else echo "missing"
    fi')
  case "${NETPLAN_STATE}" in
    morpheus-managed)    pass "${HOST} netplan: Morpheus-managed (01-base.yaml + 60-mvm-mgmt.yaml)" ;;
    pre-cluster-additive) pass "${HOST} netplan: pre-cluster additive (60-vme-no-default-routes.yaml)" ;;
    *)                   fail "${HOST} netplan" "no rogue-default-route fix file present — rogue defaults will return on reboot" ;;
  esac
done

# ---------- Cross-host ----------
hdr "Cross-host"
if [[ "${VME_BM_COUNT}" -ge 2 ]]; then
  # bm-01 → bm-02 SSH (intra-VPC, validates the migration subnet's mesh reachability path)
  CROSS=$(ssh_check 10.10.0.4 'ssh -o ConnectTimeout=4 -o StrictHostKeyChecking=no -o BatchMode=yes -o LogLevel=ERROR -i /root/.ssh/id_rsa root@10.10.0.5 hostname 2>/dev/null || timeout 3 bash -c "echo > /dev/tcp/10.10.0.5/22" 2>&1 && echo OK || echo FAIL')
  [[ "${CROSS}" == *"OK"* || "${CROSS}" == *"vme-bm-02"* ]] \
    && pass "bm-01 → bm-02 TCP/22 reachable (intra-VPC)" \
    || warn "bm-01 → bm-02 TCP/22" "could not verify (host SSH key not preinstalled is normal)"

  # Cross-host NFS file visibility — write from bm-01, read from bm-02
  STAMP="hc-$$-$(date +%s)"
  ssh_check 10.10.0.4 "echo ${STAMP} > /mnt/vme-datastore/.healthcheck"
  SEEN=$(ssh_check 10.10.0.5 'cat /mnt/vme-datastore/.healthcheck 2>/dev/null')
  [[ "${SEEN}" == "${STAMP}" ]] \
    && pass "NFS share shows the same content on both hosts" \
    || fail "NFS cross-host visibility" "bm-02 read '${SEEN}', expected '${STAMP}'"
  ssh_check 10.10.0.4 'rm -f /mnt/vme-datastore/.healthcheck' >/dev/null
fi

# ---------- VME Manager (Morpheus side) ----------
hdr "VME Manager"

: "${VME_MGR_IP:=10.10.0.20}"
: "${VME_MGR_FQDN:=vme-mgr-01.vme.lab}"
: "${VME_UI_ADMIN_USER:=admin}"
: "${VME_CLUSTER_NAME:=vme-cluster}"
: "${VME_CLOUD_NAME:=vme-hvm-cloud}"
: "${VME_DATASTORE_NAME:=vme-datastore}"

MGR_API="https://${VME_MGR_IP}"
MGR_CURL=(curl -sS -k --max-time 10)

# Reachability on :443
MGR_HTTP=$("${MGR_CURL[@]}" -o /dev/null -w '%{http_code}' "${MGR_API}/") || MGR_HTTP="000"
case "${MGR_HTTP}" in
  200|302) pass "VME Manager reachable at ${MGR_API}/ (HTTP ${MGR_HTTP})" ;;
  *)       fail "VME Manager reachable" "${MGR_API}/ returned HTTP ${MGR_HTTP} — Manager may be down" ;;
esac

# Cert SAN includes the FQDN (Step 12.6)
CERT_SANS=$(echo "" | openssl s_client -servername "${VME_MGR_FQDN}" -connect "${VME_MGR_IP}:443" 2>/dev/null \
  | openssl x509 -noout -ext subjectAltName 2>/dev/null)
if grep -q "DNS:${VME_MGR_FQDN}" <<< "${CERT_SANS}"; then
  pass "Manager SSL cert SAN includes ${VME_MGR_FQDN}"
else
  warn "Manager SSL cert SAN" "missing ${VME_MGR_FQDN} — Step 12.6 cert upload not done"
fi

# Bearer auth — only if Manager is up
if [[ -n "${VME_MGR_ADMIN_PASS:-}" ]] && [[ "${MGR_HTTP}" =~ ^(200|302)$ ]]; then
  MGR_TOKEN=$("${MGR_CURL[@]}" -X POST \
    --data-urlencode "grant_type=password" \
    --data-urlencode "scope=write" \
    --data-urlencode "client_id=morph-api" \
    --data-urlencode "username=${VME_UI_ADMIN_USER}" \
    --data-urlencode "password=${VME_MGR_ADMIN_PASS}" \
    "${MGR_API}/oauth/token" | jq -r '.access_token // empty')

  if [[ -n "${MGR_TOKEN}" ]]; then
    pass "VME Manager API auth (user=${VME_UI_ADMIN_USER})"
    MGR_AUTH=(-H "Authorization: Bearer ${MGR_TOKEN}")

    # Setup complete?
    SETUP_NEEDED=$("${MGR_CURL[@]}" "${MGR_API}/api/setup/check" | jq -r '.setupNeeded // false')
    [[ "${SETUP_NEEDED}" == "false" ]] \
      && pass "Manager first-run setup completed" \
      || fail "Manager first-run setup" "setupNeeded=${SETUP_NEEDED} — run scripts/morpheus-setup.sh"

    # HVM cluster registered
    CLUSTER_JSON=$("${MGR_CURL[@]}" "${MGR_AUTH[@]}" \
      --data-urlencode "name=${VME_CLUSTER_NAME}" -G "${MGR_API}/api/clusters" \
      | jq -r '.clusters[]? | select(.name=="'"${VME_CLUSTER_NAME}"'")')
    if [[ -n "${CLUSTER_JSON}" ]]; then
      CL_ID=$(jq -r .id <<< "${CLUSTER_JSON}")
      CL_STATUS=$(jq -r .status <<< "${CLUSTER_JSON}")
      pass "Cluster '${VME_CLUSTER_NAME}' registered (id=${CL_ID}, status=${CL_STATUS})"

      # Hosts in cluster match VME_BM_COUNT.
      # In Morpheus the cluster is internally a "serverGroup" — servers reference it via
      # .serverGroup.id (not .cluster.id, which is null on the server record).
      HOSTS_OK=$("${MGR_CURL[@]}" "${MGR_AUTH[@]}" "${MGR_API}/api/servers" | \
        jq --argjson cid "${CL_ID}" '[.servers[]? | select(.serverGroup.id==$cid)] | length')
      [[ "${HOSTS_OK}" == "${VME_BM_COUNT}" ]] \
        && pass "Cluster has ${HOSTS_OK} hosts (expected ${VME_BM_COUNT})" \
        || fail "Cluster host count" "${HOSTS_OK} (expected ${VME_BM_COUNT}) — see scripts/add-hvm-host.sh"

      # Each host status — provisioned or active is acceptable
      BAD_HOSTS=$("${MGR_CURL[@]}" "${MGR_AUTH[@]}" "${MGR_API}/api/servers" | \
        jq -r --argjson cid "${CL_ID}" \
          '.servers[]? | select(.serverGroup.id==$cid) | select((.status // "") | test("(?i)provisioned|running|active") | not) | "\(.name) status=\(.status)"')
      if [[ -z "${BAD_HOSTS}" ]]; then
        pass "All cluster hosts are provisioned/active"
      else
        warn "Some cluster hosts not yet provisioned" "${BAD_HOSTS}"
      fi
    else
      fail "Cluster '${VME_CLUSTER_NAME}' registered" "not found in /api/clusters — run scripts/register-hvm-cluster.sh"
    fi

    # HVM cloud (zone)
    CLOUD_ID=$("${MGR_CURL[@]}" "${MGR_AUTH[@]}" "${MGR_API}/api/zones" | \
      jq -r '.zones[]? | select(.name=="'"${VME_CLOUD_NAME}"'") | .id' | head -1)
    [[ -n "${CLOUD_ID}" ]] \
      && pass "HVM cloud '${VME_CLOUD_NAME}' registered (id=${CLOUD_ID})" \
      || fail "HVM cloud '${VME_CLOUD_NAME}'" "not found in /api/zones"

    # Datastores. The right endpoint is /api/clusters/{id}/datastores — NOT
    # /api/zones/{cloud_id}/datastores, which always returns empty for
    # cluster-attached datastores. (Discovered the hard way; the UI's
    # Storage → Data Stores page lists them, the zone endpoint does not.)
    if [[ -n "${CL_ID}" ]]; then
      DS_LIST=$("${MGR_CURL[@]}" "${MGR_AUTH[@]}" "${MGR_API}/api/clusters/${CL_ID}/datastores")
      DS_COUNT=$(jq '[.datastores[]?] | length' <<< "${DS_LIST}")
      pass "Cluster has ${DS_COUNT} datastore(s) registered"

      # Auto-discovered Morpheus directory pools (local, morpheus-cloud-init,
      # morpheus-images) appear once the HVM agent is running on each host.
      for expected in local morpheus-cloud-init morpheus-images; do
        if jq -e --arg n "${expected}" '.datastores[]? | select(.name==$n)' <<< "${DS_LIST}" >/dev/null; then
          pass "Auto-discovered datastore '${expected}' present"
        else
          warn "Auto-discovered datastore '${expected}'" "missing — hosts may still be agent-installing"
        fi
      done

      # Duplicate-name guard. The Morpheus 8.1 datastore subsystem can hold
      # multiple records with the same display name across different scopes
      # (cloud vs cluster) — and a wrong-endpoint POST in the past has left
      # orphan records the API can't see/delete. The UI is the authoritative
      # view, but it's manual. We can still spot the *symptom* via the
      # cluster-scope list: an unexpected count of records named alike.
      DUPES=$("${MGR_CURL[@]}" "${MGR_AUTH[@]}" "${MGR_API}/api/clusters/${CL_ID}/datastores" | \
        jq -r '[.datastores[]? | .name] | group_by(.) | map(select(length>1) | .[0]) | join(", ")')
      if [[ -n "${DUPES}" ]]; then
        warn "Duplicate datastore name(s) at cluster scope" "${DUPES} — clean up via UI"
      fi

      # vme-datastore — registered as libvirt-dir at cluster scope, pointing at
      # /mnt/vme-datastore (NFS mount on each host from Step 10.5). Morpheus
      # doesn't manage the NFS connection itself; the hosts mount via fstab
      # and Morpheus tracks it as a directory pool. Capacity reflects the
      # underlying NFS share's size.
      DS_JSON=$(jq --arg n "${VME_DATASTORE_NAME}" '.datastores[]? | select(.name==$n)' <<< "${DS_LIST}")
      if [[ -n "${DS_JSON}" ]]; then
        DS_TYPE=$(jq -r '.datastoreType.code // .type // "?"' <<< "${DS_JSON}")
        DS_PATH=$(jq -r '.externalPath // .config.targetPath // "?"' <<< "${DS_JSON}")
        DS_ONLINE=$(jq -r '.online // false' <<< "${DS_JSON}")
        DS_SIZE_GB=$(jq -r '(.storageSize // 0) / (1024*1024*1024) | floor' <<< "${DS_JSON}")
        pass "Datastore '${VME_DATASTORE_NAME}' registered (type=${DS_TYPE}, path=${DS_PATH}, ${DS_SIZE_GB} GB)"
        [[ "${DS_ONLINE}" == "true" ]] \
          && pass "Datastore '${VME_DATASTORE_NAME}' online" \
          || fail "Datastore '${VME_DATASTORE_NAME}' online" "online=false — agents may not have scanned the path yet"
      else
        fail "Datastore '${VME_DATASTORE_NAME}'" "not found — see Step 14 / scripts/register-datastore.sh"
      fi
    fi

    # OVS Router (Step 14.5). Required as the zonePool reference for any
    # OVS Port Group networks (Step 15). One per cluster, type openVSwitch,
    # bound to the workload bridge br-vm, present in .locations[] for every
    # host in the cluster.
    : "${VME_OVS_ROUTER_NAME:=vme-ovs-router}"
    ROUTERS_JSON=$("${MGR_CURL[@]}" "${MGR_AUTH[@]}" "${MGR_API}/api/networks/routers?max=100")
    R_ID=$(jq -r --arg n "${VME_OVS_ROUTER_NAME}" '.networkRouters[]? | select(.name==$n) | .id' <<< "${ROUTERS_JSON}" | head -1)
    if [[ -n "${R_ID}" && "${R_ID}" != "null" ]]; then
      # The list view omits .config — fetch the detail for accurate bridge info.
      ROUTER_JSON=$("${MGR_CURL[@]}" "${MGR_AUTH[@]}" "${MGR_API}/api/networks/routers/${R_ID}" \
        | jq '.networkRouter')
      R_TYPE=$(jq -r '.type.code' <<< "${ROUTER_JSON}")
      R_STATUS=$(jq -r '.status' <<< "${ROUTER_JSON}")
      pass "OVS Router '${VME_OVS_ROUTER_NAME}' present (id=${R_ID}, type=${R_TYPE}, status=${R_STATUS})"

      R_BRIDGE=$(jq -r '.config.bridgeName // "?"' <<< "${ROUTER_JSON}")
      if [[ "${R_BRIDGE}" == "br-vm" ]]; then
        pass "OVS Router bridge=br-vm"
      else
        warn "OVS Router bridge" "expected br-vm, got '${R_BRIDGE}'"
      fi

      R_LOC_COUNT=$(jq '[.locations[]?] | length' <<< "${ROUTER_JSON}")
      if [[ "${R_LOC_COUNT}" -eq "${VME_BM_COUNT}" ]]; then
        pass "OVS Router wired to ${R_LOC_COUNT}/${VME_BM_COUNT} hosts"
      else
        warn "OVS Router host count" "wired to ${R_LOC_COUNT}/${VME_BM_COUNT} hosts — agent may still be discovering"
      fi
    else
      # Soft warn — an openVSwitch router may exist under a different name
      # (e.g. the legacy 'test' record from a manual UI capture)
      OTHER=$(jq -r '.networkRouters[]? | select(.type.code=="openVSwitch") | .name' <<< "${ROUTERS_JSON}" | head -3 | paste -sd, -)
      if [[ -n "${OTHER}" ]]; then
        warn "OVS Router '${VME_OVS_ROUTER_NAME}'" "missing — but openVSwitch router(s) exist: ${OTHER}. Rename or recreate via scripts/create-ovs-router.sh"
      else
        warn "OVS Router '${VME_OVS_ROUTER_NAME}'" "missing — run scripts/create-ovs-router.sh (Step 14.5)"
      fi
      R_ID=""
    fi

    # Storage Buckets (Step 14.7). Three records expected, each pointing at a
    # COS bucket via S3-compatible endpoint. The role-default flags tell
    # Morpheus what each is used for.
    SB_JSON=$("${MGR_CURL[@]}" "${MGR_AUTH[@]}" "${MGR_API}/api/storage-buckets?max=100")
    for SB_NAME in vme-cos-images vme-cos-backups-vm vme-cos-backups-mgr; do
      SB=$(jq --arg n "${SB_NAME}" '.storageBuckets[]? | select(.name==$n)' <<< "${SB_JSON}")
      if [[ -n "${SB}" ]]; then
        SB_ID=$(jq -r '.id' <<< "${SB}")
        SB_BUCKET=$(jq -r '.bucketName' <<< "${SB}")
        SB_FLAGS=$(jq -r '"backup=\(.defaultBackupTarget) deploy=\(.defaultDeploymentTarget) virtualImage=\(.defaultVirtualImageTarget)"' <<< "${SB}")
        pass "Storage Bucket '${SB_NAME}' (id=${SB_ID}, bucket=${SB_BUCKET}, ${SB_FLAGS})"
      else
        warn "Storage Bucket '${SB_NAME}'" "missing — run scripts/register-storage-bucket.sh (Step 14.7)"
      fi
    done

    # Role-default invariants: exactly one Storage Bucket should hold each
    # role flag. Multiple "true"s means the last write didn't switch the
    # previous owner off — manually fix via Manager UI or re-run the script.
    for ROLE_FIELD in defaultBackupTarget defaultDeploymentTarget defaultVirtualImageTarget; do
      COUNT=$(jq --arg f "${ROLE_FIELD}" '[.storageBuckets[]? | select(.[$f]==true)] | length' <<< "${SB_JSON}")
      if [[ "${COUNT}" -eq 1 ]]; then
        OWNER=$(jq -r --arg f "${ROLE_FIELD}" '.storageBuckets[]? | select(.[$f]==true) | .name' <<< "${SB_JSON}")
        pass "Storage Bucket default '${ROLE_FIELD}' owned by '${OWNER}'"
      elif [[ "${COUNT}" -eq 0 ]]; then
        warn "Storage Bucket default '${ROLE_FIELD}'" "no owner — Morpheus will fall back to local"
      else
        warn "Storage Bucket default '${ROLE_FIELD}'" "${COUNT} owners (expected 1) — re-run scripts/register-storage-bucket.sh to normalize"
      fi
    done
  else
    warn "VME Manager API auth" "oauth/token failed — check VME_UI_ADMIN_USER + VME_MGR_ADMIN_PASS"
  fi
else
  warn "VME Manager API checks skipped" "VME_MGR_ADMIN_PASS unset or Manager unreachable"
fi

# ---------- Summary ----------
hdr "Summary"
printf "PASS=%d  FAIL=%d  WARN=%d\n" "${PASS_COUNT}" "${FAIL_COUNT}" "${WARN_COUNT}"
if [[ "${FAIL_COUNT}" -gt 0 ]]; then
  printf "%sBlocking failures — do not proceed to Step 11 until resolved.%s\n" "${RED}" "${RESET}"
  exit 1
fi
printf "%sCluster is healthy. Safe to proceed to Step 11.%s\n" "${GREEN}" "${RESET}"
exit 0

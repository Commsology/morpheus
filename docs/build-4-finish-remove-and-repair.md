# Finish, remove and repair a Morpheus VME build, part 4

Add vCenter and NSX-T integrations, record the deployed state, set an SCC baseline, then tear down the build or fix a failed build, VM or host.

![Part 4: integrations, baseline, teardown and recovery. Flow: The finished VME build to vCenter and NSX-T (integrated with); The finished VME build to DEPLOYED.md record (recorded in); SCC compliance to The finished VME build (scans); Teardown, in to The finished VME build (removes); Troubleshooting to The finished VME build (diagnoses); Recovery to The finished VME build (restores). Numbered items: 1-3, Integrations, record, compliance (steps 30 to 32); 4-6, Teardown, troubleshooting, recovery.](../images/build-4.drawio.svg)

[Download the diagram](../images/build-4.drawio.svg) to open and edit it in draw.io. Bold labels are the resources this part removes. Layout file: [build-4.json](../diagrams/pages/build-4.json).

- 1-3: vCenter and NSX-T integrations, deployed-state record and SCC baseline (steps 30 to 32)
- 4-6: troubleshooting tables, recovery procedures and teardown in reverse order


## Before you begin

This is part 4 of the [build guide](build.md). Use the teardown only when the lab is finished; the troubleshooting tables and recovery procedures apply at any point. The commands use the `VME_*` variables from [part 1](build-1-vpc-network-and-dns.md); set them again in each new shell.

## Terms used in this page

The terms of the build guide are defined on [the build guide index](build.md#terms-used-in-this-tutorial). Terms specific to this part:

- **Integration:** a Manager record that links an outside system, such as a vCenter or NSX-T.
- **Baseline scan:** a Security and Compliance Center scan of the resource group against a named profile.
- **Teardown:** the ordered deletion of every resource that the build created.

## Step 30: Register an external vCenter and NSX-T (optional)

The HVM cluster is complete. This step adds two external integrations against an existing VMware on IBM Cloud (Classic) deployment, next to the HVM cloud: NSX-T as a network service, which gives Morpheus the logical network model (segments, T0 and T1 routers, security groups), and vCenter as a managed cloud, linked to NSX-T for network discovery. Afterwards the console shows the HVM cloud and the vCenter cloud, and the NSX integration under **Infrastructure > Networks > Integrations**. The migration page, [Migrate a VMware VM to VME](migrate.md), uses these integrations.

What you need first:

- **DNS.** The Manager and hosts resolve the zone that holds the vCenter and NSX-T host names (step 8 in part 1). Check from a host; empty output means the forwarding rule is missing or stale, and the integration calls fail with `Nsx-t not reachable` or `Unable to connect to vCenter`.

```bash
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} \
  "getent hosts <nsx-host> && getent hosts <vcenter-host>"
```

- **Network access.** The transit gateway carries the Classic range into `vme-vpc`. Check TCP port 443 to both managers from a host.

```bash
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} \
  "timeout 3 bash -c '</dev/tcp/<vcenter-ip>/443' && echo vc-ok; \
   timeout 3 bash -c '</dev/tcp/<nsx-ip>/443' && echo nsx-ok"
```

- **Licence tier.** These integrations need Morpheus Enterprise features that VME Essentials does not enable by default. The scripts read `/api/zone-types` and `/api/networks/server-types` first, and exit with code 2 and a message if `vmware` or `nsx-t` is missing or not `creatable`. In the console, check that **Infrastructure > Clouds > Add** lists vCenter and **Networks > Integrations > Add** lists NSX-T.
- **Credentials.** Administrator-level access to vSphere and NSX. The integrations register read-write and the first sync touches the whole inventory.

The NSX-T script registers the integration through the console's form-encoded path `/infrastructure/networks/servers`. The vCenter script creates the cloud with a JSON `POST /api/zones`.

### Register NSX-T

Download [`register-nsx.sh`](../scripts/register-nsx.sh) and [`nsx.env.example`](../scripts/nsx.env.example) from this page into the `scripts` folder. Copy the template, fill in `NSX_URL`, `NSX_PASSWORD` and `VME_MGR_ADMIN_PASS`, run a dry run to check the licence and the body, then run the script. Do not commit `scripts/nsx.env`.

```bash
# Populate scripts/nsx.env from .env once — never commit.
cp scripts/nsx.env.example scripts/nsx.env
$EDITOR scripts/nsx.env   # fill in NSX_URL, NSX_PASSWORD, VME_MGR_ADMIN_PASS

# Dry-run first to confirm license + body shape
set -a; source scripts/nsx.env; set +a
scripts/register-nsx.sh --dry-run

# Real run
scripts/register-nsx.sh
```


The first run prints:

```text
License OK: nsx-t network-server type present (id=4).
Created NSX-T integration 'NSX' (id=3).
Initial state:  status=error  No associated cloud. Edit the integration, select the appropriate cloud, and re-save
NOTE: expected on first create. Bind this integration to a vCenter cloud:
```


The `status=error` and "No associated cloud" is the expected state until the next sub-step. Morpheus stores the link on the cloud side (`zone.config.networkServer.id`) and does not fill in the integration's own `zoneId`. The vCenter script sets it as its last action. A second run prints `NSX integration 'NSX' already registered (id=3). Nothing to do.`

### Register vCenter as a managed cloud linked to NSX-T

Download [`register-vcenter.sh`](../scripts/register-vcenter.sh) and [`vcenter.env.example`](../scripts/vcenter.env.example) from this page into the `scripts` folder. Copy the template, fill in the `VCENTER_*` values and `VME_MGR_ADMIN_PASS`, and set `VCENTER_NETWORK_SERVER_NAME=NSX` so that the cloud is created already linked.

```bash
cp scripts/vcenter.env.example scripts/vcenter.env
$EDITOR scripts/vcenter.env   # fill in VCENTER_*, VME_MGR_ADMIN_PASS, and set
                              # VCENTER_NETWORK_SERVER_NAME=NSX to link at create

set -a; source scripts/vcenter.env; set +a
scripts/register-vcenter.sh --dry-run
scripts/register-vcenter.sh
```


The script runs these actions:

1. It checks `/api/zone-types` and exits with 2 if `vmware` is licence-gated.
2. It looks up the NSX-T network server ID by name and puts it in the create payload as `config.networkServer.id`.
3. It sends `POST /api/zones` with the vCenter URL (the script adds `/sdk` when missing). This replaces the console's two discovery calls and the final save.
4. It polls `/api/zones/{id}` until `status=ok`. The first sync reads the datacenter (clusters, hosts, datastores, networks, VMs) and the NSX-T objects in parallel, in 2 to 5 minutes for a small inventory.
5. It sets the back-reference on the NSX integration (`PUT /api/networks/servers/{id}` with `zoneId`) and triggers `/refresh`. Without it the integration shows "No associated cloud" indefinitely, which is cosmetic and confusing.

On success it prints:

```text
License OK: vmware zone type present (id=3).
Will link cloud to network server 'NSX' (id=3).
Created vCenter cloud 'vcenter-prod' (zone id=5).
Waiting for initial vCenter sync to complete...
[ 1] status=syncing
[ 2] status=syncing
[ 3] status=ok
vCenter sync complete.
Setting back-reference: networkServer 3.zoneId = 5
NSX integration status -> ok
```


The cloud name in the output is the value of `VCENTER_NAME` in `scripts/vcenter.env`. Check both objects through the API.

```bash
TOKEN=$(curl -ks -X POST \
  --data-urlencode "grant_type=password" --data-urlencode "scope=write" \
  --data-urlencode "client_id=morph-api" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" \
  "https://${VME_MGR_IP}/oauth/token" | jq -r '.access_token')

# Both clouds present and OK
curl -ks -H "Authorization: Bearer ${TOKEN}" "https://${VME_MGR_IP}/api/zones" \
  | jq '.zones[] | {id, name, type: .zoneType.code, status, networkServer: (.networkServer.name // "-")}'

# NSX integration now linked and healthy
curl -ks -H "Authorization: Bearer ${TOKEN}" "https://${VME_MGR_IP}/api/networks/servers" \
  | jq '.networkServers[] | {id, name, type: .type.code, status, statusMessage}'
```


The vCenter cloud shows `networkServer: "NSX"`, and both records show `status: "ok"`.

To remove the integrations, delete the cloud first and the integration second. The cloud delete cascades into VMs, instances and datastores, so the console is safer, because the API asks for force flags when child resources exist. The commands look up the IDs by the cloud type and the integration name `NSX` that the scripts use.

```bash
ZONE_ID=$(curl -ks -H "Authorization: Bearer ${TOKEN}" "https://${VME_MGR_IP}/api/zones" \
  | jq -r '.zones[] | select(.zoneType.code=="vmware") | .id' | head -1)
SERVER_ID=$(curl -ks -H "Authorization: Bearer ${TOKEN}" "https://${VME_MGR_IP}/api/networks/servers" \
  | jq -r '.networkServers[] | select(.name=="NSX") | .id' | head -1)

# 1. Delete the vCenter cloud (UI is safer; the API delete asks for force flags
#    when child resources exist).
curl -ksXDELETE -H "Authorization: Bearer ${TOKEN}" \
  "https://${VME_MGR_IP}/api/zones/${ZONE_ID}?removeResources=on"

# 2. Delete the NSX integration once no cloud references it.
curl -ksXDELETE -H "Authorization: Bearer ${TOKEN}" \
  "https://${VME_MGR_IP}/api/networks/servers/${SERVER_ID}"
```


## Step 31: Record the deployed state

Capture the deployed state into a `DEPLOYED.md` file, grouped by build step, so that a later run can target one subsystem.

```bash
set -a; source .env; set +a
exec > >(tee DEPLOYED.md)      # print and save everything below
echo "# Deployed state — $(date +%Y-%m-%d)"

echo; echo "## Steps 1 to 8: VPC fabric"
ibmcloud is vpc "${VME_VPC_NAME}"
ibmcloud is subnets --vpc "${VME_VPC_ID}"
ibmcloud is security-groups --vpc "${VME_VPC_ID}"
ibmcloud is bare-metal-servers --output json | jq '.[] | {name, id, status, primary_ip: .primary_network_interface.primary_ip.address}'
ibmcloud is shares --output json | jq ".[] | select(.name==\"${VME_SHARE_NAME}\")"
ibmcloud is floating-ips --output json | jq '.[] | select(.name | startswith("'"${VME_PREFIX}"'"))'

# TGW connection state
ibmcloud tg connections "${VME_TGW_ID}" --output json | \
  jq ".[] | select(.name==\"${VME_PREFIX}-vpc-conn\") | {name, status, network_id}"

echo; echo "## Step 11 in part 2: Key Protect"
ibmcloud kp keys -i "${VME_KP_GUID}" --output json \
  | jq '.[] | {name, id, state, type:(if .extractable then "standard" else "root" end)}'

echo; echo "## Step 12 in part 2: Cloud Object Storage"
echo "COS instance:     ${VME_COS_INSTANCE_NAME:-vme-cos} (guid ${VME_COS_INSTANCE_GUID})"
echo "COS S3 endpoints: direct=${VME_COS_S3_ENDPOINT_DIRECT}, public=${VME_COS_S3_ENDPOINT}"
echo "COS buckets:      ${VME_COS_IMAGES_BUCKET}, ${VME_COS_BACKUPS_VM_BUCKET}, ${VME_COS_BACKUPS_MGR_BUCKET}"
ibmcloud cos buckets --ibm-service-instance-id "${VME_COS_INSTANCE_GUID}" --output json \
  | jq '.Buckets[]? | {Name, CreationDate}'

echo; echo "## Step 21 in part 3: Manager VLAN child VNI, OVS bridges"
ibmcloud is virtual-network-interfaces --output json \
  | jq '.[] | select(.name | startswith("vme")) | {name, vlan, ip:.primary_ip.address, parent:.target.name}'

echo; echo "## Step 25 in part 3: HVM cluster + hosts (Morpheus side)"
TOKEN=$(curl -ks -X POST --data-urlencode "grant_type=password" \
  --data-urlencode "scope=write" --data-urlencode "client_id=morph-api" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" \
  "https://${VME_MGR_IP}/oauth/token" | jq -r '.access_token')
MGR_AUTH=(-H "Authorization: Bearer ${TOKEN}")

curl -ks "${MGR_AUTH[@]}" "https://${VME_MGR_IP}/api/clusters" \
  | jq '.clusters[] | {id, name, status, layout:.layout.name}'
curl -ks "${MGR_AUTH[@]}" "https://${VME_MGR_IP}/api/servers?max=20" \
  | jq '.servers[]? | select(.serverType=="ComputeServer") | {id, name, status, sshHost}'

echo; echo "## Step 26 in part 3: NFS datastore"
curl -ks "${MGR_AUTH[@]}" "https://${VME_MGR_IP}/api/clusters/${CL_ID:-1}/datastores" \
  | jq '.datastores[] | {id, name, type:.datastoreType.code, online, storageSizeGB:((.storageSize//0)/1024/1024/1024 | floor)}'

echo; echo "## Step 26 in part 3: OVS Router"
curl -ks "${MGR_AUTH[@]}" "https://${VME_MGR_IP}/api/networks/routers" \
  | jq '.networkRouters[] | {id, name, type:.type.code, status, bridge:.config.bridgeName, locations:[.locations[].refId]}'

echo; echo "## Step 27 in part 3: Morpheus Storage Buckets"
curl -ks "${MGR_AUTH[@]}" "https://${VME_MGR_IP}/api/storage-buckets" \
  | jq '.storageBuckets[] | {id, name, bucketName, endpoint:.config.endpoint, defaultBackupTarget, defaultDeploymentTarget, defaultVirtualImageTarget}'

echo; echo "## VME Manager"
echo "VME Manager URL (over VPN):  https://vme-mgr-01.vme.lab  (IP 10.10.0.20)"
echo "Trial license: expires $(date -d '+60 days' +%Y-%m-%d)"

echo; echo "## Observability surfaces"
echo "IBM Cloud Logs UI:       https://${VME_LOGS_GUID}.dashboards.${VME_REGION}.logs.cloud.ibm.com"
echo "IBM Cloud Monitoring UI: https://cloud.ibm.com/observe/monitoring/${VME_MONITORING_GUID}"

echo; echo "## Day-2 added tiers (if any — see operations.md → Workload network tiers)"
ibmcloud is subnets --vpc "${VME_VPC_ID}" --output json \
  | jq '.[] | select(.name | test("^vme-subnet-(prod|dev|dmz|tier)")) | {name, ipv4_cidr_block}'
curl -ks "${MGR_AUTH[@]}" "https://${VME_MGR_IP}/api/networks?phrase=net-" \
  | jq '.networks[]? | select(.type.code=="ovsPortGroup") | {id, name, vlanId, cidr}'
```

The `exec` line at the top of the block sends everything the block prints to `DEPLOYED.md` as well as to the screen. Each `echo` line that starts with `##` is the heading of a section. The `date -d` option in the licence line is GNU-only: on macOS that line prints an error and leaves the date empty.


## Step 32: Create the compliance baseline in Security and Compliance Center

Run this after the cluster is built and the smoke-test VM is up. SCC evaluates the live resource group, so a scan taken earlier does not describe the deployment. The commands create the SCC instance, authorize it to read every service in the resource group, look up the CIS profile by name, create a scope for the resource group, attach the profile (daily schedule), start a scan and wait for the first report (5 to 15 minutes). The `ibmcloud scc` command line changed across the v3, v4 and current rewrites. Capture `ibmcloud scc --help` once. If a subcommand differs, the help output is authoritative.

```bash
# 32.1 — Provision the SCC instance (regional)
ibmcloud resource service-instance-create "${VME_SCC_NAME}" compliance \
  "${VME_SCC_PLAN}" "${VME_REGION}" -g "${VME_RG}"

while true; do
  STATE=$(ibmcloud resource service-instance "${VME_SCC_NAME}" --output JSON | jq -r '.[0].state')
  echo "${VME_SCC_NAME}: ${STATE}"
  [[ "${STATE}" == "active" ]] && break
  sleep 10
done

export VME_SCC_GUID=$(ibmcloud resource service-instance "${VME_SCC_NAME}" --output JSON | jq -r '.[0].guid')
export VME_SCC_CRN=$(ibmcloud resource service-instance  "${VME_SCC_NAME}" --output JSON | jq -r '.[0].crn')

# Install the SCC CLI plugin once on the operator workstation if not present.
ibmcloud plugin install scc -f 2>/dev/null || true

# 32.2 — Service-to-service authorization: SCC needs Reader on the services it evaluates.
# Granting at the resource-group level covers VPC, Key Protect, File Storage,
# Logs, Monitoring, DNS — every service this build provisions into vme-lab-rg.
ibmcloud iam authorization-policy-create \
  compliance all-resources Reader \
  --source-service-instance-id "${VME_SCC_GUID}" \
  --target-resource-group-id "$(ibmcloud resource group "${VME_RG}" --output JSON | jq -r '.[0].id')"

# 32.3 — Look up the profile ID for the named CIS profile
export VME_SCC_PROFILE_ID=$(ibmcloud scc profile list \
  --instance-id "${VME_SCC_GUID}" --output JSON | \
  jq -r --arg n "${VME_SCC_PROFILE_NAME}" '.profiles[] | select(.profile_name==$n) | .id')

[[ -z "${VME_SCC_PROFILE_ID}" ]] && {
  echo "Profile not found by exact name. List available and adjust VME_SCC_PROFILE_NAME:"
  ibmcloud scc profile list --instance-id "${VME_SCC_GUID}" --output JSON | \
    jq -r '.profiles[] | "\(.profile_name)\t\(.profile_version)\t\(.id)"' | column -t -s $'\t'
  exit 1
}
echo "Profile ID: ${VME_SCC_PROFILE_ID}"

# 32.4 — Create the scope (the resource group is the unit of evaluation)
export VME_RG_ID=$(ibmcloud resource group "${VME_RG}" --output JSON | jq -r '.[0].id')

ibmcloud scc scope create \
  --instance-id "${VME_SCC_GUID}" \
  --name "${VME_PREFIX}-rg-scope" \
  --description "vme-lab-rg resource group" \
  --environment ibm-cloud \
  --properties "[{\"name\":\"scope_id\",\"value\":\"${VME_RG_ID}\"},{\"name\":\"scope_type\",\"value\":\"account.resource_group\"}]"

export VME_SCC_SCOPE_ID=$(ibmcloud scc scope list --instance-id "${VME_SCC_GUID}" --output JSON | \
  jq -r ".scopes[] | select(.name==\"${VME_PREFIX}-rg-scope\") | .id")

# 32.5 — Attach the profile to the scope. The attachment is what produces evaluations.
ibmcloud scc profile-attachment create \
  --instance-id "${VME_SCC_GUID}" \
  --profile-id "${VME_SCC_PROFILE_ID}" \
  --name "${VME_PREFIX}-cis-attachment" \
  --description "CIS Foundations evaluation of ${VME_RG}" \
  --scope "[{\"id\":\"${VME_SCC_SCOPE_ID}\",\"environment\":\"ibm-cloud\"}]" \
  --schedule daily \
  --status enabled

export VME_SCC_ATTACHMENT_ID=$(ibmcloud scc profile-attachment list \
  --instance-id "${VME_SCC_GUID}" --profile-id "${VME_SCC_PROFILE_ID}" --output JSON | \
  jq -r ".attachments[] | select(.name==\"${VME_PREFIX}-cis-attachment\") | .id")

# 32.6 — Trigger an immediate scan (don't wait for the daily schedule)
ibmcloud scc scan create \
  --instance-id "${VME_SCC_GUID}" \
  --attachment-id "${VME_SCC_ATTACHMENT_ID}"

# 32.7 — Poll until the first report appears; typically 5–15 minutes
while true; do
  LATEST=$(ibmcloud scc report list \
    --instance-id "${VME_SCC_GUID}" \
    --attachment-id "${VME_SCC_ATTACHMENT_ID}" --output JSON | \
    jq -r '.reports[0] | "\(.id)\t\(.status)\t\(.controls_summary.status)"')
  echo "Latest report: ${LATEST}"
  REPORT_STATUS=$(echo "${LATEST}" | cut -f2)
  [[ "${REPORT_STATUS}" == "complete" ]] && break
  sleep 60
done

export VME_SCC_REPORT_ID=$(ibmcloud scc report list \
  --instance-id "${VME_SCC_GUID}" \
  --attachment-id "${VME_SCC_ATTACHMENT_ID}" --output JSON | \
  jq -r '.reports[0].id')

# 32.8 — Summarise the findings to stdout, then to DEPLOYED.md
ibmcloud scc report summary "${VME_SCC_REPORT_ID}" \
  --instance-id "${VME_SCC_GUID}"

ibmcloud scc report controls "${VME_SCC_REPORT_ID}" \
  --instance-id "${VME_SCC_GUID}" --status failed --output JSON | \
  jq -r '.controls[] | "\(.control_id)\t\(.control_name)\t\(.status)"' | \
  column -t -s $'\t'

echo "SCC report ID:        ${VME_SCC_REPORT_ID}"
echo "SCC report UI:        https://cloud.ibm.com/security-compliance/reports/${VME_SCC_REPORT_ID}?instance_id=${VME_SCC_GUID}"
```


The loop ends when the report status is `complete`. The summary and the failed controls print, with a link to the report in the console.

Each failed control in the expected day-one set (see [Architecture](architecture.md)) needs a written exemption, so the next report does not show the same accepted risk again. An exemption is scoped to a control and a scope, with a justification and a review date. The review date makes the exemption a prompt to look again, and not a way to bury a risk.

```bash
# Example: exempt the operator-CIDR-too-wide finding for 30 days
ibmcloud scc rule-attachment create \
  --instance-id "${VME_SCC_GUID}" \
  --profile-id "${VME_SCC_PROFILE_ID}" \
  --rule-id "<control-id-from-failed-controls-list>" \
  --action exempt \
  --justification "Lab build; operator CIDR pending VPN confirmation. Review by $(date -d '+30 days' +%Y-%m-%d)."
```


Repeat for each accepted finding in the table in [Architecture](architecture.md).

## Fix problems with hosts, network and storage

Three tables list symptoms and fixes: this one for hosts, network and storage, then logging, monitoring and compliance, then provisioning and the Manager.

| Symptom | Likely cause | Fix |
|---|---|---|
| VM cannot reach network | IP spoofing not enabled on pci3 | Verify `allow_ip_spoofing: true` on the workload PCI interface |
| NFS performance terrible | MTU mismatch on storage plane | `ping -M do -s 8972` to mount target; align MTU on PCI interface, Linux interface, and File Storage share |
| Live migration slow / falls back to TCP segment size | MTU mismatch on migration plane | `ping -M do -s 8972 -I <migration-interface>` peer-to-peer; align MTU on the PCI interface and its netplan entry |
| Cluster fails to form | SSH between hosts blocked | Check sg-mgmt and sg-migration rules; verify SSH keys distributed |
| Live migration fails entirely | Migration ports blocked or migration interface down | Verify sg-migration TCP 49152-49215; check the migration interface is up with IP and MTU 9000 |
| VME Manager unreachable from VPN | TGW connection not `attached`, or SG missing | `ibmcloud tg connections ${VME_TGW_ID}` shows `vme-vpc-conn` attached; confirm sg-mgmt allows 443 from VPN egress CIDR |
| VME Manager unreachable, no VPN | Floating IP not attached, or HTTPS rule missing | Verify FIP on vme-bm-01 primary NIC (step 16 in part 2b optional path); confirm sg-mgmt allows 443 from operator CIDR |
| New VPC CIDR collides with existing fabric | Used `--address-prefix-management auto` | Re-create the VPC with `manual` prefixes; `auto` allocates `10.243.x/18` per zone in eu-de, which overlaps existing TGW-attached VPCs |
| `bare-metal-server-network-interface-create` fails | CLI version flag mismatch | Run `--help`; flag names occasionally differ across plugin versions |
| Host won't add a 4th PCI interface | Host not stopped | PCI interfaces require the host to be stopped before add/remove |
| Host reachable intra-VPC but not from VPN/TGW after reboot | Multiple DHCP default routes — cloud-init put one on every secondary PCI | `ip route show default` shows only `via 10.10.0.1` on the management interface. If extra defaults exist, fix permanently with the netplan file of step 17 in part 2b (DHCP with `use-routes: false` on the secondary interfaces, and `50-cloud-init.yaml` removed). Immediate cleanup: `for iface in $MIG_IF $STOR_IF $WKLD_IF; do gw=$(ip route show default dev $iface \| awk '{print $3}'); [[ -n "$gw" ]] && ip route del default via $gw dev $iface; done` |
| `--vni-rip <name>` fails dumping CLI help | `ibmcloud is bare-metal-server-network-attachment-create` v2.43 has flaky name-resolution for the reserved-IP flag | Resolve RIP name → ID first via `ibmcloud is subnet-reserved-ips <subnet> --output JSON \| jq -r ".[] \| select(.name==\"<rip-name>\") \| .id"` and pass `--vni-rip <id>` |
| 7th PCI interface fails | Hit the per-host PCI cap | Maximum is 8 PCI interfaces per bare metal server; this design uses 5 (mgmt, migration, workload, storage, overlay) |


## Fix problems with logging, monitoring and compliance

| Symptom | Likely cause | Fix |
|---|---|---|
| Logs Agent stuck at "401 Unauthorized" | Wrong ingestion key, or service-ID has no `Sender` policy on the Logs instance | `journalctl -u logs-router-agent`; re-check `ibmcloud iam service-policies vme-logs-sender` includes the `Sender` role scoped to `${VME_LOGS_GUID}`; rotate the key if the file copy is corrupted |
| Logs Agent connects but no events in UI | Endpoint typo or wrong region | The endpoint must be `<GUID>.ingress.private.<region>.logs.cloud.ibm.com`, the private form that step 9 sets. A mismatched region silently routes to a non-existent regional ingress |
| Activity Tracker events missing from Logs | atracker route disabled, or `locations` filter excluded the build region | `ibmcloud atracker routes --output JSON` — verify route `enabled: true` and that `locations` includes both `${VME_REGION}` and `global` |
| Sysdig agent install fails apt-key step | Modern Ubuntu deprecates apt-key | The IBM-published installer handles this on 22.04+; if you pinned an older script, switch to the redirector (`ibm.biz/install-sysdig-agent`) which always points at the current installer |
| No per-VM metrics in IBM Cloud Monitoring | libvirt connector not enabled in dragent.yaml, or libvirtd not yet running when agent started | Step 20 in part 2b adds the `app_checks.libvirt` block; if absent, append it and `systemctl restart dragent`. Per-VM rows only appear once at least one guest is running (run smoke-test VM first) |
| Platform metrics (File Storage IOPS, TGW throughput) missing | `metrics-router` target/route not created | Re-run the step 10 in part 2 metrics-router block; verify with `ibmcloud metrics-router routes --output JSON` |
| SCC scan fails with "no readable resources" | Resource-group Reader auth missing or scoped wrong | Re-run the `ibmcloud iam authorization-policy-create compliance all-resources Reader` from step 32; confirm the target is the `vme-lab-rg` ID, not the name |
| SCC report stays in `pending` indefinitely | Profile attachment created but no `Status: enabled`, or first scan never triggered | `ibmcloud scc profile-attachment get` shows `status: enabled`; trigger a manual scan with `ibmcloud scc scan create` (step 32) |


## Fix problems with provisioning and the Manager

| Symptom | Likely cause | Fix |
|---|---|---|
| Instance create returns `Error running vm` with no detail in the API | The API's `statusMessage` is always the last frame; the real cause is in `/var/log/morpheus/morpheus-ui/current` on the Manager VM as a Java stack trace | SSH to the Manager (step 23 in part 3) and `sudo -n /usr/bin/grep -B200 -A2 "Error running vm" /var/log/morpheus/morpheus-ui/current`. Two common roots: `applyDiskConfig` NPE on `volume.datastore.serverGroup` when the volume's datastore came back null (caused by `datastoreId: "auto"` not resolving to a real datastore — fix: pin to `vme-datastore` by name lookup in `provision-vm.sh`); and `applyDiskConfig` NPE on a stale `StorageVolume` left over from a prior cluster build — fix: `DELETE /api/storage-volumes/{id}` and clear the matching qcow2 from `/var/morpheus/kvm/images/` on the host |
| Provision returns 200 but in-guest authorized_keys only has the Morpheus appliance's own RSA key, not the operator's | `instance.keyPair.id`, `instance.sshKey`, `config.sshKey` and `config.sshKeyId` are all dropped on the HVM provision path; the actual switch is the operator user's `linuxKeyPairId` | One-time: `PUT /api/users/<id>` with `{"user": {"linuxKeyPairId": <key-pair id>}}`. The instance body just needs `config.createUser: true`. `scripts/create-hvm-cluster.sh` sets this idempotently for the operator user after uploading the key-pair |
| Morpheus DNS POST to `/api/networks/domains/1/records` returns HTTP 404 | Quirk on VME 8.1.2 — the default Network Domain id=1 isn't exposed via that path (cause unknown, not directly affecting reachability) | Non-fatal. `scripts/provision-vm.sh` swallows the 404 and proceeds. VPC DNS Services (step 8 in part 1) carries the authoritative A/PTR records; in-VPC and operator-side resolution work from there |
| Tenant VM boots, gets IP, but is unreachable from anywhere — VM ARPs for off-link addresses | `Compute VLAN <N>` Morpheus network record has `cidr/gateway/netmask/dnsPrimary` all `null`. Morpheus auto-creates the records from `config.computeVlans` but doesn't populate metadata, so cloud-init's network-config v2 has the IP but no gateway and no DNS | `scripts/create-hvm-cluster.sh` populates the tier table after cluster-create (`VME_TIER_DEFS`), and `scripts/provision-vm.sh` re-populates lazily on first use. If hitting this on an older cluster: `PUT /api/networks/<id>` with `{"network":{"cidr":"...","gateway":"...","dnsPrimary":"161.26.0.10","dnsSecondary":"161.26.0.11"}}` |
| Operator can't SSH to tenant VM even after VM is `running` | VLAN child VNI on the host's pci3 inherited `vme-sg-vpc-baseline` (default) — only admits intra-baseline traffic, blocking the operator CIDR | `scripts/provision-vm.sh` passes `--vni-sgs vme-sg-workload` at attachment-create. On a VM created without that flag: `ibmcloud is security-group-target-add vme-sg-workload <vni-id>; ibmcloud is security-group-target-remove vme-sg-vpc-baseline <vni-id> --force`. `vme-sg-workload` itself must admit operator CIDR on 22/ICMP and subnet-mgmt on 443 for Manager callback (step 5 in part 1 sets this) |
| Host's morpheus-node agent install fails as "Failed to install morpheus agent" | The morpheus-ws-node package was previously installed and the morpheus-node Linux user was later deleted (e.g. by a teardown helper). apt sees the package as installed and skips post-install user-creation hooks | `apt purge -y morpheus-ws-node && rm -rf /etc/morpheus /opt/morpheus-node /var/log/morpheus*` on each affected host, then re-run host-add |
| Workload OVS bridge has no PCI uplink (`cmpt` exists internal-only) | Pre-existing `br-vm` from a legacy build owns `enp180s0np0`. Morpheus's `netplan-ovs-cmpt.service` fails with `"--may-exist add-port cmpt enp180s0np0" but enp180s0np0 is actually attached to bridge br-vm` | `ovs-vsctl --if-exists del-br br-vm && systemctl reset-failed netplan-ovs-cmpt.service && systemctl restart netplan-ovs-cmpt.service` per host. `cmpt` then claims the NIC; `Compute VLAN <N>` networks become usable |
| VM has a Morpheus-owned `ssh-rsa morpheus-vme-lab` key in `authorized_keys` you don't have the private half of | Cloud-init platform default — Morpheus injects the appliance's own host key into every guest's authorized_keys for the Morpheus user, regardless of `linuxKeyPairId` setup. Used by Morpheus for in-guest scripting / power actions via SSH | Leave it alone — it's how Morpheus reaches the guest. If you remove it, in-guest Morpheus features (scripted tasks, agent reinstall, etc.) lose their console |


## Recover from a partial failure

Each reset is safe to repeat. The order matters, because Morpheus deletes cascade only from the top (cluster, server, volumes, location records).

### Clean up a failed cluster build

Delete the cluster. Morpheus then deletes the cluster's server records and the networks it created (`Compute`, `Compute VLAN N`, `Management`, which are `ovsBridge` records that a direct DELETE rejects). `removeResources=off` is right because the hosts were not yet provisioned, and `force=on` is needed because Morpheus does not delete a cluster that still has servers.

```bash
# Delete the cluster — Morpheus cascades to the cluster's server records and the auto-created
# Compute / Compute VLAN N / Management network records (the ovsBridge ones that PUT-delete reject
# directly). removeResources=off because the hosts haven't been provisioned yet; force=on because
# Morpheus normally won't delete a cluster that has any servers attached.
curl -sk -X DELETE -H "Authorization: Bearer ${TOKEN}" \
  "https://${VME_MGR_IP}/api/clusters/${CID}?removeResources=off&force=on"

# Delete the OVS router if it survived the cluster delete (rare; cluster-delete normally cascades)
curl -sk -X DELETE -H "Authorization: Bearer ${TOKEN}" \
  "https://${VME_MGR_IP}/api/networks/routers/${ROUTER_ID}"
```


### Clean up a failed VM provision

Delete the instance with `force=true` and `removeResources=on`, so that Morpheus also removes the libvirt domain and the storage volume records. If a volume survives (the instance failed before Morpheus linked the volume), delete it directly. Remove a cached qcow2 that later provisions keep picking up by name. The VLAN child interface of a VM has `--vni-auto-delete true`, so it usually goes when Morpheus removes the attachment, and a leftover one is deleted by ID.

```bash
# Cluster-side: delete the instance. force=true + removeResources=on tells Morpheus to also reap
# the libvirt domain and the StorageVolume records.
curl -sk -X DELETE -H "Authorization: Bearer ${TOKEN}" \
  "https://${VME_MGR_IP}/api/instances/${IID}?force=true&removeResources=on"

# If a StorageVolume survives (happens when the instance-create failed BEFORE Morpheus linked the
# volume to the instance — orphan), delete it explicitly:
curl -sk -X DELETE -H "Authorization: Bearer ${TOKEN}" \
  "https://${VME_MGR_IP}/api/storage-volumes/${VID}"

# Host-side: clear the cached qcow2 if a subsequent provision keeps picking it up via name match.
ssh root@<host> 'rm -f /var/morpheus/kvm/images/<uuid-filename>'

# VPC side: provision-vm.sh's VPC VLAN child VNI has --vni-auto-delete true, so the VNI usually
# goes away when the BM network attachment is removed (which Morpheus does on instance delete).
# If the VNI survives (rare — usually because the attachment didn't auto-delete): delete by id.
ibmcloud is virtual-network-interface-delete <vni-id> --force
```


### Reset a host's Morpheus agent

Use this when host-add fails with "Failed to install morpheus agent" because `morpheus-node` was deleted while the package shows as installed (`ii`). Afterwards, run `scripts/create-hvm-cluster.sh` again. The agent installs cleanly because the post-install hooks run.

```bash
ssh root@<host> '
  systemctl stop morpheus-node-runsvdir 2>&1 | tail -2 || true
  DEBIAN_FRONTEND=noninteractive apt-get purge -y morpheus-ws-node
  rm -rf /etc/morpheus /opt/morpheus-node /opt/morpheus-ws-node /var/log/morpheus*
  rm -f  /etc/systemd/system/morpheus-* /usr/lib/systemd/system/morpheus-*
  systemctl daemon-reload
'
```


### Run a command in a VM without SSH

Use the qemu guest agent when your SSH key did not reach the VM, the network is wrong, or the guest is stuck where you cannot sign in. The agent runs inside the VM and takes JSON commands from `virsh` on the host. It must be installed in the image; the Ubuntu, CentOS and Rocky qcow2 files of the stock catalogue include it. `capture-output` returns stdout and stderr through `guest-exec-status`.

```bash
# On the host that runs the VM (vme-bm-01 in this example), run a one-shot command in the guest as root.
# <vm-domain> is the VM's name in `virsh list` on that host.
# The guest agent must be installed in the image (Morpheus's stock catalogue Ubuntu / CentOS /
# Rocky qcow2s all include it). Capture-output:true returns stdout/stderr via guest-exec-status.
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} \
  'virsh qemu-agent-command <vm-domain> \
     "{\"execute\":\"guest-exec\",\
       \"arguments\":{\"path\":\"/bin/sh\",\
                      \"arg\":[\"-c\",\"ip route add default via 10.10.40.1 dev eth0\"],\
                      \"capture-output\":true}}"'
# Returns {"return":{"pid":N}}. Then poll for completion:
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} \
  'virsh qemu-agent-command <vm-domain> \
     "{\"execute\":\"guest-exec-status\",\"arguments\":{\"pid\":N}}"'
```


## Clean up

Delete the lab when you finish, so it does not keep billing. Bare metal servers bill by the hour from provisioning to deletion. File Storage bills for capacity as long as the share exists. The commands delete in reverse order of creation, in four groups.

### Delete the integrations and the compliance scan

Delete the vCenter cloud before the NSX-T integration, because the integration delete is rejected while a cloud still refers to it. Detach the SCC attachment and scope before the SCC instance, because deleting the instance recursively does not remove attachments cleanly.

```bash
# 1. Power off VMs and delete the cluster in VME

# 1aa. Delete the external Morpheus integrations from step 30 (cloud first,
#      then NSX-T network service — the cloud delete cascades dependent
#      instances; the integration delete is rejected if any cloud still
#      references it).
if [[ -n "${VME_MGR_IP:-}" && -n "${VME_MGR_ADMIN_PASS:-}" ]]; then
  TOKEN=$(curl -ks -X POST \
    --data-urlencode grant_type=password --data-urlencode scope=write \
    --data-urlencode client_id=morph-api \
    --data-urlencode "username=${VME_UI_ADMIN_USER:-admin}" \
    --data-urlencode "password=${VME_MGR_ADMIN_PASS}" \
    "https://${VME_MGR_IP}/oauth/token" | jq -r '.access_token')
  VCENTER_ZONE_ID=$(curl -ks -H "Authorization: Bearer ${TOKEN}" \
    "https://${VME_MGR_IP}/api/zones" \
    | jq -r --arg n "${VCENTER_NAME:-}" \
      '.zones[]? | select(.name==$n) | .id' | head -1)
  NSX_SERVER_ID=$(curl -ks -H "Authorization: Bearer ${TOKEN}" \
    "https://${VME_MGR_IP}/api/networks/servers" \
    | jq -r --arg n "${NSX_NAME:-NSX}" \
      '.networkServers[]? | select(.name==$n) | .id' | head -1)
  [[ -n "${VCENTER_ZONE_ID}" ]] && curl -ksXDELETE -H "Authorization: Bearer ${TOKEN}" \
    "https://${VME_MGR_IP}/api/zones/${VCENTER_ZONE_ID}?removeResources=on"
  [[ -n "${NSX_SERVER_ID}" ]] && curl -ksXDELETE -H "Authorization: Bearer ${TOKEN}" \
    "https://${VME_MGR_IP}/api/networks/servers/${NSX_SERVER_ID}"
fi

# 1a. Delete the SCC profile attachment, scope, then instance.
#     Attachments must go before the instance; recursive delete on the
#     resource service-instance does NOT cascade attachments cleanly.
if [[ -n "${VME_SCC_GUID:-}" ]]; then
  ibmcloud scc profile-attachment delete \
    --instance-id "${VME_SCC_GUID}" \
    --profile-id "${VME_SCC_PROFILE_ID}" \
    --attachment-id "${VME_SCC_ATTACHMENT_ID}" -f 2>/dev/null || true
  ibmcloud scc scope delete \
    --instance-id "${VME_SCC_GUID}" \
    --scope-id "${VME_SCC_SCOPE_ID}" -f 2>/dev/null || true
fi
ibmcloud resource service-instance-delete "${VME_SCC_NAME}" -f --recursive 2>/dev/null || true

# Remove SCC's resource-group-wide Reader grant
SCC_AUTH_ID=$(ibmcloud iam authorization-policies --output json | \
  jq -r --arg sid "${VME_SCC_GUID:-}" \
    '.[] | select(
       (.subjects[]?.attributes[]? | select(.name=="serviceInstance") | .value)==$sid
       and (.subjects[]?.attributes[]? | select(.name=="serviceName") | .value)=="compliance"
     ) | .id' 2>/dev/null)
[[ -n "${SCC_AUTH_ID}" ]] && ibmcloud iam authorization-policy-delete "${SCC_AUTH_ID}" -f

```


### Delete Monitoring and Logs

Delete routes before targets, and targets before the instance they point to.

```bash
# 1b. Delete the IBM Cloud Monitoring instance and the metrics-router target/route
ibmcloud metrics-router route-delete   "${VME_PREFIX}-mr-route"  -f 2>/dev/null || true
ibmcloud metrics-router target-delete  "${VME_PREFIX}-mr-target" -f 2>/dev/null || true
ibmcloud resource service-instance-delete "${VME_MONITORING_NAME}" -f --recursive 2>/dev/null || true

# 1c. Delete the IBM Cloud Logs instance and the atracker target/route.
#     Routes go before targets; targets go before the instance the target points at.
ibmcloud atracker route-delete   "${VME_PREFIX}-at-route"        -f 2>/dev/null || true
ibmcloud atracker target-delete  "${VME_PREFIX}-at-target-logs"  -f 2>/dev/null || true
ibmcloud resource service-instance-delete "${VME_LOGS_NAME}" -f --recursive 2>/dev/null || true

# Delete the Logs ingestion service ID + API key
ibmcloud iam service-api-key-delete  "${VME_PREFIX}-logs-ingest-key" "${VME_PREFIX}-logs-sender" -f 2>/dev/null || true
ibmcloud iam service-id-delete       "${VME_PREFIX}-logs-sender" -f 2>/dev/null || true
rm -f ~/.vme-logs-ingest-key.json ~/.vme-monitoring-keys.json

```


### Delete the transit gateway connection, the share and the buckets

Empty and delete the buckets before the Key Protect root keys, because bucket encryption references keep the keys alive.

```bash
# 2. Detach the VPC from tgw-de
TGW_CONN_ID=$(ibmcloud tg connections "${VME_TGW_ID}" --output json | \
  jq -r ".[] | select(.name==\"${VME_PREFIX}-vpc-conn\") | .id")
ibmcloud tg connection-delete "${VME_TGW_ID}" "${TGW_CONN_ID}" -f

# 3. Delete the file share mount target then the share
ibmcloud is share-mount-target-delete "${VME_SHARE_ID}" $(ibmcloud is share-mount-targets "${VME_SHARE_ID}" --output json | jq -r '.[0].id') -f
ibmcloud is share-delete "${VME_SHARE_ID}" -f

# 3a. Empty + delete COS buckets, the COS instance, and the COS→KP authorization
#     policy. Must happen before the KP root-key deletes below — bucket BYOK
#     references hold the keys alive.
VME_COS_GUID="${VME_COS_INSTANCE_GUID:-$(ibmcloud resource service-instance vme-cos --output JSON 2>/dev/null | jq -r '.[0].guid')}"
if [[ -n "${VME_COS_GUID}" && "${VME_COS_GUID}" != "null" ]]; then
  for bucket in $(ibmcloud cos buckets --ibm-service-instance-id "${VME_COS_GUID}" --output json 2>/dev/null | jq -r '.Buckets[]?.Name'); do
    # Empty the bucket (object-delete is per-key; loop until empty)
    while true; do
      keys=$(ibmcloud cos objects --bucket "${bucket}" --output json 2>/dev/null | jq -r '.Contents[]?.Key')
      [[ -z "${keys}" ]] && break
      while IFS= read -r k; do
        ibmcloud cos object-delete --bucket "${bucket}" --key "${k}" --force 2>/dev/null || true
      done <<< "${keys}"
    done
    ibmcloud cos bucket-delete --bucket "${bucket}" --force 2>/dev/null || true
  done
  ibmcloud resource service-instance-delete vme-cos -f --recursive 2>/dev/null || true

  # Delete the COS→KP instance-scoped authorization policy (leaves any
  # account-wide cloud-object-storage→kms wildcard untouched).
  VME_KP_GUID_FOR_COS="${VME_KP_GUID:-$(ibmcloud resource service-instance vme-kp --output JSON 2>/dev/null | jq -r '.[0].guid')}"
  for AUTH_ID in $(ibmcloud iam authorization-policies --output json | jq -r \
    --arg kp "${VME_KP_GUID_FOR_COS}" --arg cos "${VME_COS_GUID}" \
    '.[] | select(
       (.resources[]?.attributes[]? | select(.name=="serviceInstance") | .value)==$kp
       and (.subjects[]?.attributes[]? | select(.name=="serviceInstance") | .value)==$cos
     ) | .id'); do
    ibmcloud iam authorization-policy-delete "${AUTH_ID}" -f
  done
fi

```


### Delete the hosts, the network, DNS and the keys

Key Protect refuses to delete an instance with a key left in it (HTTP 422), so the commands delete every key first. Delete the resource group only if it is empty and you no longer need it.

```bash
# 4. Release floating IPs (only if step 16 in part 2b reserved one)
ibmcloud is floating-ip-release "${VME_PREFIX}-fip-bm01" -f 2>/dev/null || true

# 5. Delete bare metal servers
for i in $(seq 1 ${VME_BM_COUNT:-2}); do
  HOST_NAME=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$i")
  ibmcloud is bare-metal-server-delete "${HOST_NAME}" -f
done

# 6a. Detach the public gateway from each attached subnet, then release it.
# subnet-update --pgw "" detaches; the PGW itself must then be deleted explicitly.
for s in mgmt workload; do
  SUBNET_ID=$(ibmcloud is subnets --output JSON | \
    jq -r ".[] | select(.name==\"${VME_PREFIX}-subnet-${s}\") | .id")
  [[ -n "${SUBNET_ID}" ]] && \
    ibmcloud is subnet-update "${SUBNET_ID}" --pgw "" 2>/dev/null || true
done
ibmcloud is public-gateway-delete "${VME_PGW_NAME}" -f 2>/dev/null || true

# 6. Delete subnets
for s in mgmt migration workload storage dmz prod dev overlay; do
  ibmcloud is subnet-delete "${VME_PREFIX}-subnet-${s}" -f 2>/dev/null || true
done

# 7. Delete security groups (per-plane SGs; the renamed default vme-sg-vpc-baseline goes with the VPC)
for s in mgmt migration workload storage overlay; do
  ibmcloud is security-group-delete "${VME_PREFIX}-sg-${s}" -f 2>/dev/null || true
done

# 8. Delete the VPC (takes vme-acl-main, vme-rt-main, vme-sg-vpc-baseline, and all reserved IPs with it)
ibmcloud is vpc-delete "${VME_VPC_NAME}" -f

# 9. Delete DNS Services instance (zone + records + permitted networks all cascade)
ibmcloud resource service-instance-delete vme-dns -f --recursive

# 10. Delete the IAM authorization policy that lets is/share read keys in vme-kp
AUTH_ID=$(ibmcloud iam authorization-policies --output json | \
  jq -r --arg kp "${VME_KP_GUID:-$(ibmcloud resource service-instance vme-kp --output JSON | jq -r '.[0].guid')}" \
    '.[] | select(
       (.subjects[]?.attributes[]? | select(.name=="resourceType") | .value)=="share"
       and (.resources[]?.attributes[]? | select(.name=="serviceInstance") | .value)==$kp
     ) | .id')
[[ -n "${AUTH_ID}" ]] && ibmcloud iam authorization-policy-delete "${AUTH_ID}" -f

# 11. Delete root keys and Key Protect instance
# Drain the four named root keys (share + three per-bucket COS keys)…
for k in vme-share-rootkey vme-cos-images-rootkey vme-cos-backups-vm-rootkey vme-cos-backups-mgr-rootkey; do
  ibmcloud kp key delete "${k}" -i "${VME_KP_GUID}" -f 2>/dev/null || true
done
# …then sweep any remaining keys (orphans from partial runs, ODF-style extras).
# KP service-instance-delete fails with 422 if *any* key still exists.
for kid in $(ibmcloud kp keys --instance-id "${VME_KP_GUID}" --output json 2>/dev/null | jq -r '.[].id'); do
  ibmcloud kp key delete "${kid}" -i "${VME_KP_GUID}" -f 2>/dev/null || true
done
ibmcloud resource service-instance-delete vme-kp -f --recursive

# 12. Optionally delete the resource group (only if empty and you no longer need it)
# ibmcloud resource group-delete "${VME_RG}" -f
```



## Next steps

- [Migrate a VMware VM to VME](migrate.md) moves a VM from vSphere to this cluster, using the integrations from step 30.
- [Operate a VME cluster on IBM Cloud VPC bare metal](operations.md) covers patching, key rotation, scaling, licence management and drills.
- [VM networking on HVM and IBM Cloud VPC bare metal](network.md) explains the network planes in detail.
- [Glossary of VME, Morpheus and IBM Cloud terms](glossary.md) defines the Morpheus terms.

## Where these come from

- IBM Cloud VPC API, create a bare metal server: [https://cloud.ibm.com/apidocs/vpc#create-bare-metal-server](https://cloud.ibm.com/apidocs/vpc#create-bare-metal-server)
- HPE community, Unattended installation of HPE VM Essentials Manager: [https://community.hpe.com/t5/hpe-morpheus-vm-essentials/unattended-installation-of-hpe-vm-essentials-manager/m-p/7241060](https://community.hpe.com/t5/hpe-morpheus-vm-essentials/unattended-installation-of-hpe-vm-essentials-manager/m-p/7241060)


# Build logging, keys and storage for Morpheus VME, part 2

Create IBM Cloud Logs and Monitoring, the Key Protect root keys, the Object Storage buckets and the NFS share that the hosts mount, in steps 9 to 13.

![Part 2: the observability, hosts and storage the build creates. Flow: Two bare metal hosts to IBM Cloud Monitoring (metrics); Two bare metal hosts to IBM Cloud Logs and (logs); Key Protect root key to NFS share (root key); Key Protect root key to COS buckets (keys); Operator access to Two bare metal hosts (operator SSH); Two bare metal hosts to Host OS: netplan, OVS, (set up); Host OS: netplan, OVS, to NFS share (mounts). Numbered items: 1-2, IBM Cloud Logs and Monitoring; 3-4, Hosts and operator access; 5-7, Encryption keys, buckets, shared storage; 8, Host setup.](../images/build-2.drawio.svg)

[Download the diagram](../images/build-2.drawio.svg) to open and edit it in draw.io. Bold labels are the resources this part creates. Layout file: [build-2.json](../diagrams/pages/build-2.json).

- 1-2: IBM Cloud Logs and IBM Cloud Monitoring (steps 9 and 10)
- 5-7: Key Protect root key, COS buckets and the NFS share (steps 11 to 13)
- 3-4 and 8: the hosts, operator access and host set-up (steps 14 to 20) are in [part 2b](build-2b-hosts-and-host-setup.md).


## Before you begin

This is part 2 of the [build guide](build.md). Finish [Build the VPC network and DNS for Morpheus VME, part 1](build-1-vpc-network-and-dns.md) first. The commands use the `VME_*` variables from [part 1](build-1-vpc-network-and-dns.md); set them again in each new shell.

## Terms used in this page

The terms of the build guide are defined on [the build guide index](build.md#terms-used-in-this-tutorial). Terms specific to this part:

- **IBM Cloud Logs:** the IBM Cloud service that collects logs. A host agent sends the journal to it.
- **IBM Cloud Monitoring:** the IBM Cloud service that collects metrics, built on Sysdig.
- **Mount target:** the VPC object that exposes a file share to one subnet through a virtual network interface.

## Step 9: Create the IBM Cloud Logs instance and route Activity Tracker to it

Create the Logs instance before the hosts, so the agent install in step 19 has an ingestion endpoint. Activity Tracker events from Key Protect, File Storage, IAM and VPC then land next to host logs in one place. The ingestion endpoint is the private-backbone form, reachable from the VPC through `166.8.0.0/14` without a public gateway. The public form `<guid>.ingress.<region>.logs.cloud.ibm.com` exists and is not used, to keep all cluster planes off the public internet. The service ID needs only the `Sender` role to push log lines.

```bash
# Provision the Logs instance (Coralogix-based — successor to Log Analysis)
ibmcloud resource service-instance-create "${VME_LOGS_NAME}" logs \
  "${VME_LOGS_PLAN}" "${VME_REGION}" -g "${VME_RG}" \
  --parameters "{\"retention_period\": ${VME_LOGS_RETENTION_DAYS}}"

# Wait for active
while true; do
  STATE=$(ibmcloud resource service-instance "${VME_LOGS_NAME}" --output JSON | jq -r '.[0].state')
  echo "${VME_LOGS_NAME}: ${STATE}"
  [[ "${STATE}" == "active" ]] && break
  sleep 10
done

export VME_LOGS_GUID=$(ibmcloud resource service-instance "${VME_LOGS_NAME}" --output JSON | jq -r '.[0].guid')
export VME_LOGS_CRN=$(ibmcloud resource service-instance  "${VME_LOGS_NAME}" --output JSON | jq -r '.[0].crn')
# Private-backbone ingress (reachable from VPC via 166.8.0.0/14 — no public gateway required).
# The public form `<guid>.ingress.<region>.logs.cloud.ibm.com` exists but is intentionally NOT used:
# the build keeps all cluster planes off the public internet (see architecture.md → Security boundaries).
export VME_LOGS_INGEST_ENDPOINT="${VME_LOGS_GUID}.ingress.private.${VME_REGION}.logs.cloud.ibm.com"

# Service ID + API key the host agents authenticate with.
# Sender is the minimum role required to push log lines into the instance.
ibmcloud iam service-id-create "${VME_PREFIX}-logs-sender" \
  -d "Log ingestion for ${VME_LOGS_NAME}"
export VME_LOGS_SID=$(ibmcloud iam service-id "${VME_PREFIX}-logs-sender" --output JSON | jq -r '.id')

ibmcloud iam service-policy-create "${VME_LOGS_SID}" \
  --roles "Sender" \
  --service-name logs \
  --service-instance "${VME_LOGS_GUID}"

# Mint the API key (file-scoped 0600; never committed to the repo)
ibmcloud iam service-api-key-create "${VME_PREFIX}-logs-ingest-key" "${VME_LOGS_SID}" \
  --file ~/.vme-logs-ingest-key.json
chmod 600 ~/.vme-logs-ingest-key.json
export VME_LOGS_INGEST_KEY=$(jq -r '.apikey' ~/.vme-logs-ingest-key.json)

echo "vme-logs GUID:     ${VME_LOGS_GUID}"
echo "vme-logs endpoint: ${VME_LOGS_INGEST_ENDPOINT}"
```


The Logs instance is `active`, and the GUID and endpoint print at the end. The file `~/.vme-logs-ingest-key.json` holds the only copy of the key that IBM Cloud returned at creation. Store it in a secrets manager, because a lost key cannot be recovered: you would create a new key and rotate it on each host.

Route Activity Tracker events into the same instance.

```bash
# Atracker target pointing at the Logs CRN
ibmcloud atracker target-create \
  --name "${VME_PREFIX}-at-target-logs" \
  --type cloud_logs \
  --cloud-logs-endpoint "https://${VME_LOGS_INGEST_ENDPOINT}" \
  --cloud-logs-instance-crn "${VME_LOGS_CRN}" \
  --region "${VME_REGION}"

export VME_AT_TARGET_ID=$(ibmcloud atracker targets --output JSON | \
  jq -r ".targets[] | select(.name==\"${VME_PREFIX}-at-target-logs\") | .id")

# Route both the build region and global-scope events into that target
ibmcloud atracker route-create \
  --name "${VME_PREFIX}-at-route" \
  --rules "[{\"target_ids\":[\"${VME_AT_TARGET_ID}\"],\"locations\":[\"${VME_REGION}\",\"global\"]}]"

# Verify
ibmcloud atracker routes --output JSON | jq ".routes[] | select(.name==\"${VME_PREFIX}-at-route\")"
```


The route listing shows `vme-at-route` for the region and `global`. The flags of `atracker target-create` changed with the move to IBM Cloud Logs; older `--type logdna` forms appear in outdated documents. Run `ibmcloud atracker target-create --help` once. If the flags differ from the command here, the CLI's current form is authoritative.

## Step 10: Create the IBM Cloud Monitoring instance

Create the Monitoring (Sysdig) instance and fetch its access key. Install the plugin once with `ibmcloud plugin install cloud-monitoring -f`. The ingestion endpoint is the private form, as for Logs.

```bash
# Monitoring instance (Sysdig)
ibmcloud resource service-instance-create "${VME_MONITORING_NAME}" sysdig-monitor \
  "${VME_MONITORING_PLAN}" "${VME_REGION}" -g "${VME_RG}"

while true; do
  STATE=$(ibmcloud resource service-instance "${VME_MONITORING_NAME}" --output JSON | jq -r '.[0].state')
  echo "${VME_MONITORING_NAME}: ${STATE}"
  [[ "${STATE}" == "active" ]] && break
  sleep 10
done

export VME_MONITORING_GUID=$(ibmcloud resource service-instance "${VME_MONITORING_NAME}" --output JSON | jq -r '.[0].guid')
export VME_MONITORING_CRN=$(ibmcloud resource service-instance  "${VME_MONITORING_NAME}" --output JSON | jq -r '.[0].crn')
# Private-backbone ingress (no public gateway required). Matches the posture used for vme-logs above.
export VME_MONITORING_INGEST_ENDPOINT="ingest.private.${VME_REGION}.monitoring.cloud.ibm.com"

# Fetch the Sysdig access key. The IBM Cloud Monitoring (Sysdig) plugin must
# be installed once on the operator workstation:
#   ibmcloud plugin install cloud-monitoring -f
ibmcloud monitoring keys --instance-name "${VME_MONITORING_NAME}" --output JSON > ~/.vme-monitoring-keys.json
chmod 600 ~/.vme-monitoring-keys.json
export VME_MONITORING_ACCESS_KEY=$(jq -r '.[0].key' ~/.vme-monitoring-keys.json)

echo "vme-monitoring GUID:     ${VME_MONITORING_GUID}"
echo "vme-monitoring endpoint: ${VME_MONITORING_INGEST_ENDPOINT}"
```


The instance is `active` and the key is in `~/.vme-monitoring-keys.json`. Then send IBM Cloud platform metrics (File Storage IOPS, transit gateway throughput, VPC interface counters) to the instance. This is one set-up for the account and is safe to repeat.

```bash
ibmcloud metrics-router target-create \
  --name "${VME_PREFIX}-mr-target" \
  --destination-crn "${VME_MONITORING_CRN}" \
  --region "${VME_REGION}" 2>/dev/null || true

export VME_MR_TARGET_ID=$(ibmcloud metrics-router targets --output JSON | \
  jq -r ".targets[] | select(.name==\"${VME_PREFIX}-mr-target\") | .id")

ibmcloud metrics-router route-create \
  --name "${VME_PREFIX}-mr-route" \
  --rules "[{\"action\":\"send\",\"targets\":[{\"id\":\"${VME_MR_TARGET_ID}\"}],\"inclusion_filters\":[{\"operand\":\"location\",\"operator\":\"is\",\"values\":[\"${VME_REGION}\",\"global\"]}]}]" 2>/dev/null || true
```


The `metrics-router` command line changed between plugin versions, and its route JSON schema has had incompatible revisions. Run `ibmcloud metrics-router target-create --help` before you rely on the command. Verify with `ibmcloud metrics-router routes --output JSON`.

## Step 11: Create the Key Protect instance and root key for the share

Create a Key Protect instance, authorize File Storage for VPC to read its keys, and create the root key. This comes before the share because `share-create` takes the key at creation and you cannot add your own key to an existing share. The authorization source is the service `is` with resource type `share`; `is.share` is not a valid service name and is rejected with `invalid_body`. Without the authorization, `share-create` with `--encryption-key` fails with a 403 from Key Protect. The root key is a 256-bit AES key that Key Protect generates and never exports.

```bash
# Standard plan (tiered-pricing); regional eu-de — Key Protect is regionally scoped
ibmcloud resource service-instance-create vme-kp kms tiered-pricing "${VME_REGION}" \
  -g "${VME_RG}"

export VME_KP_GUID=$(ibmcloud resource service-instance vme-kp --output JSON | jq -r '.[0].guid')
export VME_KP_CRN=$(ibmcloud resource service-instance vme-kp --output JSON | jq -r '.[0].crn')
echo "Key Protect GUID: ${VME_KP_GUID}"

# Authorize the File Storage for VPC service to read keys in vme-kp.
# Without this, share-create with --encryption-key fails with a 403 from Key Protect.
# Note: source service is "is" (Infrastructure Services) + resource-type "share";
# "is.share" is NOT a valid service name and will be rejected with "invalid_body".
ibmcloud iam authorization-policy-create \
  is kms Reader \
  --source-resource-type share \
  --target-service-instance-id "${VME_KP_GUID}"

# Create the root key (256-bit AES, generated and held by Key Protect — never exportable)
ibmcloud kp key create vme-share-rootkey -i "${VME_KP_GUID}" --standard-key=false

export VME_KP_KEY_CRN=$(ibmcloud kp keys -i "${VME_KP_GUID}" --output json | \
  jq -r '.[] | select(.name=="vme-share-rootkey") | .crn')
echo "Root key CRN: ${VME_KP_KEY_CRN}"
```


The CRN of `vme-share-rootkey` prints. If the key is later disabled or destroyed, the share is inaccessible until the key is restored. Do not disable it while the cluster is running.

## Step 12: Create the Object Storage instance and three encrypted buckets

Create one Object Storage instance with three buckets, each encrypted with its own Key Protect root key so that you can rotate one without re-wrapping the others. Key creation is free; the cost is tracking three CRNs. Bucket names are global, so each carries a suffix that defaults to the first 8 characters of the account ID.

| Bucket | Role | Root key |
|---|---|---|
| `vme-images-<suffix>` | Morpheus library virtual images and operator-built qcow2 staging | `vme-cos-images-rootkey` |
| `vme-backups-vm-<suffix>` | Morpheus instance backups, per VM | `vme-cos-backups-vm-rootkey` |
| `vme-backups-mgr-<suffix>` | Manager VM appliance backups | `vme-cos-backups-mgr-rootkey` |

All three use the `standard` class. `vme-backups-mgr` suits the `vault` class later (weekly access, 90-day minimum retention). Set `VME_COS_BUCKET_CLASS` to `vault` to change it at creation. Download [`create-cos.sh`](../scripts/create-cos.sh) from this page and keep it in a `scripts` folder next to your `.env` file. Run the script as a dry run first, then for real. It can be run again after a partial failure and skips whatever exists. It also authorizes Object Storage to read keys in `vme-kp` with the Reader role, and skips that policy when an instance-scoped or account-wide one already exists.

```bash
scripts/create-cos.sh --dry-run   # inspect what would happen
scripts/create-cos.sh             # apply
```


The script adds these variables to `.env`:

```bash
export VME_COS_INSTANCE_GUID=…
export VME_COS_S3_ENDPOINT=s3.eu-de.cloud-object-storage.appdomain.cloud
export VME_COS_HMAC_ACCESS_KEY=…
export VME_COS_HMAC_SECRET_KEY=…
export VME_COS_IMAGES_BUCKET=vme-images-<suffix>
export VME_COS_BACKUPS_VM_BUCKET=vme-backups-vm-<suffix>
export VME_COS_BACKUPS_MGR_BUCKET=vme-backups-mgr-<suffix>
```

Load them with `set -a; source .env; set +a`. Then list the buckets.

```bash
source .env
ibmcloud cos buckets --ibm-service-instance-id "${VME_COS_INSTANCE_GUID}" | grep vme-
```


Three buckets starting with `vme-` are listed.

## Step 13: Create the NFS share and its mount target

Create one File Storage for VPC share in the `dp2` profile, encrypted with `vme-share-rootkey`, and a mount target on the storage subnet. All hosts mount this share. `dp2` is the current general-purpose profile (check with `ibmcloud is share-profiles`), and IOPS scale with the tier times the size. The mount target is created with an explicit virtual network interface block so that its interface and reserved IP get `vme-` names, and so that it carries `vme-sg-storage`. Created with only `--subnet`, the interface lands on the default baseline group, and NFS connections on port 2049 time out.

```bash
ibmcloud is share-create \
  --name "${VME_SHARE_NAME}" \
  --zone "${VME_ZONE}" \
  --profile "dp2" \
  --size "${VME_SHARE_SIZE_GB}" \
  --iops "$((VME_SHARE_SIZE_GB * VME_SHARE_IOPS_TIER))" \
  --encryption-key "${VME_KP_KEY_CRN}" \
  --resource-group-name "${VME_RG}"

export VME_SHARE_ID=$(ibmcloud is shares --output json | \
  jq -r ".[] | select(.name==\"${VME_SHARE_NAME}\") | .id")

# Create a mount target on the storage subnet.
# Pass an explicit virtual_network_interface block so the underlying VNI and
# reserved IP get vme-prefixed names — without this, IBM auto-generates names
# like `salads-bark-dormice-hybrid`, violating the no-default-names rule.
ibmcloud is share-mount-target-create "${VME_SHARE_ID}" \
  --name "${VME_PREFIX}-mt-storage" \
  --vpc "${VME_VPC_ID}" \
  --virtual-network-interface "{
    \"name\": \"${VME_PREFIX}-mt-storage-vni\",
    \"subnet\": {\"id\": \"${VME_SUBNET_STORAGE_ID}\"},
    \"primary_ip\": {
      \"name\": \"${VME_PREFIX}-mt-storage-rip\",
      \"auto_delete\": true
    },
    \"security_groups\": [{\"id\": \"${VME_SG_STORAGE_ID}\"}],
    \"resource_group\": {\"name\": \"${VME_RG}\"}
  }"

# Wait for mount target stable
while true; do
  STATUS=$(ibmcloud is share-mount-targets "${VME_SHARE_ID}" --output json | jq -r '.[0].lifecycle_state')
  [[ "${STATUS}" == "stable" ]] && break
  sleep 20
done

export VME_SHARE_MOUNT_PATH=$(ibmcloud is share-mount-targets "${VME_SHARE_ID}" --output json | \
  jq -r '.[0].mount_path')

echo "NFS mount path: ${VME_SHARE_MOUNT_PATH}"
```


The command prints the NFS mount path. If a mount target created the older way already exists, move it to the right group and rename its interface and reserved IP:

```bash
MT_JSON=$(ibmcloud is share-mount-targets "${VME_SHARE_ID}" --output json | jq '.[0]')
VNI_ID=$(echo "$MT_JSON" | jq -r '.virtual_network_interface.id')
RIP_ID=$(echo "$MT_JSON" | jq -r '.primary_ip.id')
SUBNET_ID=$(echo "$MT_JSON" | jq -r '.subnet.id')
SG_STORAGE_ID=$(ibmcloud is security-groups --output JSON | jq -r '.[] | select(.name=="vme-sg-storage") | .id')
SG_BASELINE_ID=$(ibmcloud is security-groups --output JSON | jq -r '.[] | select(.name=="vme-sg-vpc-baseline") | .id')
ibmcloud is security-group-target-add    "${SG_STORAGE_ID}"  "${VNI_ID}"
ibmcloud is security-group-target-remove "${SG_BASELINE_ID}" "${VNI_ID}" --force
ibmcloud is virtual-network-interface-update "${VNI_ID}" --name "${VME_PREFIX}-mt-storage-vni"
ibmcloud is subnet-reserved-ip-update      "${SUBNET_ID}" "${RIP_ID}" --name "${VME_PREFIX}-mt-storage-rip"
```

## Next steps

- Continue with [Create and set up the VME bare metal hosts, part 2b](build-2b-hosts-and-host-setup.md). It starts with step 14 and creates the two hosts.
- Clean up: [part 4 of the build guide](build-4-finish-remove-and-repair.md) lists every resource of the build and the order to delete them. The build bills by the hour while it exists, so delete it the day the work ends.

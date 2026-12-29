# Operate a VME cluster on IBM Cloud VPC bare metal

Day-2 tasks for a VME cluster on IBM Cloud VPC bare metal: patching, key rotation, scaling, licences, Manager backup, alert response and failure recovery.

This page assumes the cluster is running as built in [Build HPE Morpheus VM Essentials on IBM Cloud VPC bare metal](build.md). That page sets the cluster up once. This page lists what to do on a schedule and in response to alerts. The examples read the management addresses of the hosts from VPC, or use `VME_BM01_MGMT_IP` and `VME_BM02_MGMT_IP`, which step 16 of [part 2b of the build guide](build-2b-hosts-and-host-setup.md) sets. Where the two overlap, the build page is authoritative and this page points to it. Design background is in [architecture.md](architecture.md).

![What keeps a VME cluster healthy. Flow: Operator to HVM hosts; Operator to VME Manager; VME Manager to COS bucket; SCC scan (daily) to HVM hosts; Monitoring and Logs to HVM hosts; Key Protect root key to HVM hosts. Numbered items: 1, Operator; 2, Ubuntu host patch window; 3, Manager configuration export; 4, Compliance scan; 5, Ingestion; 6, Rotation; 7, Backup target.](../images/operations.drawio.svg)

[Download the diagram](../images/operations.drawio.svg) to open and edit it in draw.io. Bold labels are the parts this page describes; grey labels are existing context. Layout file: [operations.json](../diagrams/pages/operations.json).

- 1: Operator
- 2: Ubuntu host patch window
- 3: Manager configuration export
- 4: Compliance scan
- 5: Ingestion
- 6: Rotation
- 7: Backup target

## Terms used in this page

- **VME and HVM:** HPE Morpheus VM Essentials and its KVM-based hypervisor runtime. Hosts are the HVM nodes.
- **VME Manager:** the management appliance VM (`vme-mgr-01`) that holds cluster, Cloud, user, network, image and Plan configuration.
- **Maintenance mode:** a host state set in the Manager that moves VMs to the surviving hosts before work on the host.
- **Key Protect root key:** the key `vme-share-rootkey` in IBM Cloud Key Protect. It wraps the encryption key of the File Storage share.
- **SCC:** IBM Cloud Security and Compliance Center. A daily scan checks the resource group against the CIS profile.
- **Exemption:** an SCC record that accepts a failed control, with a justification and a review date.
- **VPG:** Zerto Virtual Protection Group, the VMs that replicate and recover together.
- **Service Plan:** the vCPU, memory and disk size that a VM is provisioned with.

## Schedule of recurring tasks

| Cadence | Activity | Section |
|---|---|---|
| Daily (automatic) | SCC scan against the CIS profile | [Review SCC drift](#review-scc-drift) |
| Daily (automatic) | Logs and Monitoring ingestion | [Respond to monitoring alerts](#respond-to-monitoring-alerts) |
| Weekly | Review the failed-control list in SCC; renew or close exemptions | [Review SCC drift](#review-scc-drift) |
| Monthly | Ubuntu host OS patch window | [Patch hosts and the Manager](#patch-hosts-and-the-manager) |
| Monthly | Manager configuration export to COS | [Back up the VME Manager](#back-up-the-vme-manager) |
| Quarterly | DR drill (Zerto failover test if Zerto is deployed) | [Run DR drills](#run-dr-drills) |
| Quarterly | Sysdig and Logs agent version review | [Patch hosts and the Manager](#patch-hosts-and-the-manager) |
| Every 90 days | Rotate the Key Protect root key | [Rotate keys and passwords](#rotate-keys-and-passwords) |
| Every 90 days | Rotate the Logs ingestion API key | [Rotate keys and passwords](#rotate-keys-and-passwords) |
| Every 90 days | Rotate the Sysdig access key | [Rotate keys and passwords](#rotate-keys-and-passwords) |
| Day 50 of 60 of the trial | Decide trial to paid licence | [Manage the licence](#manage-the-licence) |
| As needed | HVM Manager point-release upgrade | [Patch hosts and the Manager](#patch-hosts-and-the-manager) |
| As needed | Add an HVM node | [Scale the cluster](#scale-the-cluster) |

Table 1. Recurring operations tasks.

## Patch hosts and the Manager

### Patch the Ubuntu host OS

Unattended-upgrades is disabled on the HVM hosts, as set in the operating model of [architecture.md](architecture.md), so that hosts never reboot without notice. Patching runs in a planned window, one host at a time, with the host in VME maintenance mode first.

```bash
# Operator workstation — patch one host at a time, with VME maintenance mode applied first
for HOST_NAME in $(ibmcloud is bare-metal-servers --output json | jq -r ".[] | select(.name | startswith(\"${VME_PREFIX}-bm-\")) | .name" | sort); do
  HOST_IP=$(ibmcloud is bare-metal-server "${HOST_NAME}" --output json | jq -r '.primary_network_interface.primary_ip.address')

  echo "=== ${HOST_NAME}: enter VME maintenance mode (UI) ==="
  echo "    Infrastructure → Clusters → vme-cluster → ${HOST_NAME} → Actions → Maintenance"
  read -p "    Press ENTER once VMs have evacuated to surviving hosts..."

  ssh -i ~/.ssh/vme_ed25519 root@${HOST_IP} bash -s <<'REMOTE'
set -euo pipefail
apt update
apt list --upgradable
apt upgrade -y
if [[ -f /var/run/reboot-required ]]; then
  echo "Reboot required after kernel/lib update — scheduling now"
  systemctl reboot
fi
REMOTE

  echo "=== ${HOST_NAME}: wait for reboot + SSH back up ==="
  until ssh -i ~/.ssh/vme_ed25519 -o ConnectTimeout=5 root@${HOST_IP} 'uptime' 2>/dev/null; do
    sleep 15
  done

  echo "=== ${HOST_NAME}: exit VME maintenance mode (UI) ==="
  read -p "    Press ENTER once the host is showing 'available' in the Manager..."
done
```

With `HVM_NODES=2`, the second host is the only place VMs can run while the first is in maintenance. The window does not start if the second host is unhealthy. The Manager refuses maintenance mode when no surviving capacity exists.

### Upgrade the HVM host package

The `hpe-vm` `.deb` ships with VME minor releases. A new `.deb` comes from a new ISO (for example `HPE_VM_Essentials_SW_image_v8.1.3_*.iso` when 8.1.3 ships) or from the `HPE_HVM_Upgrade_Bundle_*.zip` in the My HPE Software Center. The bundle is the third artifact listed in [architecture.md](architecture.md). Its README is authoritative and HPE may add or remove pre and post steps between versions.

```bash
# 1. Download the new package to the operator workstation, verify SHA against HPE's published value
# 2. scp to vme-bm-01, then distribute to the other hosts (same pattern as step 22 in part 3 of the build guide)
# 3. Enter maintenance mode for each host in turn (as above)
# 4. On each host: apt install -f -y /root/hpe-vm_<newver>_amd64.deb
# 5. Verify: dpkg -s hpe-vm | grep Version; systemctl is-active libvirtd openvswitch-switch
#    (hpe-vm is a command-line tool and has no systemd unit); check Cluster Layout still 1.2 in Manager UI
# 6. Exit maintenance mode
```

### Upgrade the VME Manager

The Manager upgrades through the UI (`Administration → Health → Upgrade`) or by replacing the appliance qcow2, which is offline and has longer downtime. The UI path is the default and the qcow2 replacement is the fallback if the in-place upgrade fails. A snapshot at the HVM layer before the upgrade makes the rollback one command. After the upgrade is applied, the Manager restarts itself, and the restart and post-upgrade migrations take about 10 to 15 minutes.

```bash
# Pre-upgrade: snapshot the Manager VM at the HVM layer so a rollback is one command
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} \
  'virsh snapshot-create-as vme-mgr-01 mgr-pre-upgrade-$(date +%Y%m%d)'

# Then in the Manager UI: Administration → Health → Upgrade
# Apply the upgrade bundle; the Manager restarts itself.
# Allow ~10-15 minutes for restart + post-upgrade migrations.

# Post-upgrade verification
curl -ks "https://${VME_MGR_IP}/api/whoami" -H "Authorization: Bearer ${TOKEN}" | jq '.user.username'
# Returns "admin"
```

The call to `/api/whoami` returns `admin`. To roll back, revert the snapshot:

```bash
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} \
  'virsh snapshot-revert vme-mgr-01 mgr-pre-upgrade-$(date +%Y%m%d)'
```

### Upgrade the Logs and Sysdig agents

IBM updates both agent installers independently of the OS and of VME. A quarterly check compares the current installer with the pinned copy.

On 28 December 2026 the host name `logs-router.cloud.ibm.com` in the download command below did not resolve in public DNS, so check the current installer location in IBM Cloud Logs documentation.

```bash
# Operator workstation — re-resolve and re-pin the current installers
cd ~/vme-artifacts

curl -fsSL https://logs-router.cloud.ibm.com/installer/install-logs-router-agent.sh \
  -o install-logs-router-agent.sh.new
sha256sum install-logs-router-agent.sh.new > install-logs-router-agent.sh.new.sha256

# Compare SHA against the pinned file; if different, redistribute per step 19 in part 2b of the build guide
diff install-logs-router-agent.sh.sha256 install-logs-router-agent.sh.new.sha256
```

If the SHA differs, the installer has changed, and running it again on each host installs the new agent binary. The installer is idempotent. The Sysdig installer (`https://ibm.biz/install-sysdig-agent`, see step 20 in [part 2b of the build guide](build-2b-hosts-and-host-setup.md)) follows the same procedure.

## Rotate keys and passwords

Each secret has its own rotation surface, and none of them rotate together.

### Rotate the Key Protect root key

Root-key rotation does not interrupt the File Storage share, because Key Protect re-wraps the data-encryption key transparently. The key rotates every 90 days. The key is never disabled while the share is in use.

```bash
ibmcloud kp key rotate vme-share-rootkey -i "${VME_KP_GUID}"

# Verify the share is still readable
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} 'ls /mnt/vme-datastore/'
```

A rotation policy on the key automates this (`ibmcloud kp key policies-update --rotation-interval-month 3`). It also closes an SCC finding, which the next daily scan confirms.

### Rotate the IBM Cloud Logs ingestion API key

This is the key that the Logs Agent on each host posts with.

```bash
# 1. Mint a new key for the existing service ID
ibmcloud iam service-api-key-create "${VME_PREFIX}-logs-ingest-key-$(date +%Y%m%d)" "${VME_LOGS_SID}" \
  --file ~/.vme-logs-ingest-key-new.json
chmod 600 ~/.vme-logs-ingest-key-new.json
NEW_KEY=$(jq -r '.apikey' ~/.vme-logs-ingest-key-new.json)

# 2. Push the new key to each host's agent config and reload
for HOST_IP in "${VME_BM01_MGMT_IP}" "${VME_BM02_MGMT_IP}"; do
  ssh -i ~/.ssh/vme_ed25519 root@${HOST_IP} \
    "sed -i 's/ingestion_key=.*/ingestion_key=${NEW_KEY}/' /etc/logs-router-agent/agent.conf && \
     systemctl restart logs-router-agent"
done

# 3. Confirm logs still flow in the IBM Cloud Logs UI (~2 min lag)

# 4. Revoke the old key
ibmcloud iam service-api-key-delete "${VME_PREFIX}-logs-ingest-key" "${VME_PREFIX}-logs-sender" -f

# 5. Rename the new key file to the canonical name and update inventory
mv ~/.vme-logs-ingest-key-new.json ~/.vme-logs-ingest-key.json
```

### Rotate the Sysdig (IBM Cloud Monitoring) access key

Monitoring keeps both keys active until the old one is disabled.

```bash
# Generate a new access key for the existing Monitoring instance
ibmcloud monitoring keys-create --instance-name "${VME_MONITORING_NAME}" --output JSON \
  > ~/.vme-monitoring-keys-new.json
NEW_KEY=$(jq -r '.[0].key' ~/.vme-monitoring-keys-new.json)

# Push to each host's dragent config and reload
for HOST_IP in "${VME_BM01_MGMT_IP}" "${VME_BM02_MGMT_IP}"; do
  ssh -i ~/.ssh/vme_ed25519 root@${HOST_IP} \
    "sed -i 's/^customerid:.*/customerid: ${NEW_KEY}/' /etc/sysdig/dragent.yaml && \
     systemctl restart dragent"
done

# Verify metrics resume in the IBM Cloud Monitoring UI

# Disable the old key (Monitoring keeps both active until disabled)
OLD_KEY_ID=$(jq -r '.[0].id' ~/.vme-monitoring-keys.json)
ibmcloud monitoring keys-disable --instance-name "${VME_MONITORING_NAME}" --key-id "${OLD_KEY_ID}"

mv ~/.vme-monitoring-keys-new.json ~/.vme-monitoring-keys.json
```

### Rotate the VME Manager admin password

The Manager UI rotates it: `Administration → Users → admin → Edit`, then set the new password. No script rotates the Manager admin user. The new password is updated wherever the old one is stored: the operator's password manager, `scripts/vcenter.env` and CI secrets.

### Rotate the SSH keys on the hosts

The `vme-key` VPC SSH key was uploaded at provisioning time. To rotate it:

1. Generate a new ed25519 key pair locally.
2. Upload the public half to VPC as `vme-key-NEW`.
3. Distribute the new public key to `/root/.ssh/authorized_keys` on every host.
4. Validate SSH with the new key.
5. Remove the old key from `authorized_keys` and from VPC.

## Scale the cluster

### Add an HVM node

A third or Nth node adds capacity, and a third node adds production-style fencing to a cluster that starts with `HVM_NODES=2`.

1. Update `VME_BM_COUNT`, the variable that sets the number of hosts (`HVM_NODES` in the design pages), to the new value.
2. Run step 4 of [part 1 of the build guide](build-1-vpc-network-and-dns.md) for the new host octet only (for example `i=3` for `vme-bm-03`). It creates the new management, migration and storage reserved IPs.
3. Run Step 8 for the new A record only (`vme-bm-03.vme.lab` with the management address that the host receives).
4. Run Step 14 for the new host only.
5. Wait for the status `running`, connect with SSH and run Steps 17 to 20 against the new host.
6. Install the `hpe-vm` `.deb` on the new host (Step 22).
7. Add the host to the HVM cluster in the Manager UI (`Infrastructure → Clusters → vme-cluster → Add Host`).
8. Verify that the host joins, accepts workloads and is a live migration target.

Each node adds 2 sockets, so at `HVM_NODES=3` the socket count is 6, which equals the trial limit. A fourth node needs a paid licence.

### Resize the NFS share

File Storage for VPC expands online. IOPS scale with size at the chosen tier (10 IOPS/GB).

```bash
# Online expand — File Storage for VPC supports live capacity increase
ibmcloud is share-update "${VME_SHARE_ID}" --size <new-size-gb>

# IOPS scale with size at the chosen tier (10 IOPS/GB)
```

The hosts pick up the new capacity on their own. `df -h /mnt/vme-datastore` shows the new size after the next NFS re-stat.

### Resize a Service Plan

A Service Plan cannot change after VMs are deployed against it. To offer larger sizes:

1. Create a new Plan, for example `vme-lab-large` with 16 GB, 8 vCPU and 160 GB.
2. Add it to the allowed Plans of the Layout.
3. Existing VMs stay on their original Plan. New provisioning can pick the larger Plan.

An existing VM resizes with the per-VM resize action in the Manager, independent of the Plan it was provisioned from.

## Add and remove workload network tiers

The build provides the network platform: the OVS bridge, the OVS Router and the parent VNI on the workload subnet. Each VLAN-tagged workload tier is added on day 2, because the tiers and their CIDRs are workload decisions that change over time.

### Add a tier

A tier needs two things: a VPC subnet named `vme-subnet-<tier>` for its range, and the Morpheus network record `Compute VLAN <N>` for its VLAN. Morpheus creates the `Compute VLAN <N>` record when the cluster is created, from the VLAN list `VME_COMPUTE_VLANS` (100, 200 and 300 by default). `scripts/provision-vm.sh` knows three tiers: `prod` (VLAN 100, `10.10.40.0/24`), `dev` (VLAN 200, `10.10.50.0/24`) and `dmz` (VLAN 300, `10.10.60.0/24`). Create the VPC subnet for a tier with:

```bash
ibmcloud is subnet-create vme-subnet-<tier> "${VME_VPC_ID}" --ipv4-cidr-block <cidr> --zone "${VME_ZONE}" --resource-group-name "${VME_RG}"
```

Tier CIDRs follow the `10.10.X.0/24` pattern of the build (`VME_VPC_CIDR=10.10.0.0/16`). The build subnets use the first four /24 ranges (.0, .10, .20 and .30). Tiers start at .40. Morpheus creates the `Compute VLAN <N>` records with an empty CIDR, gateway and DNS. On first use, `provision-vm.sh` fills them in from its tier table, so that cloud-init gives the guest a default route and DNS.

`scripts/create-vm-network.sh` registers one more kind of record: a Morpheus network of type `ovsBridge` on any bridge that exists on the hosts, such as the overlay bridge `vxln` in [Connect two VMs on the HVM overlay network](tutorial-overlay-vms.md). The script does three things:

1. It sends `POST /api/networks` with `type.id=36` (ovsBridge), `zonePool.id=<cluster pool>` and `resourcePermissions.allPlans=true`. ovsBridge is the only network type that the HVM Provisioning wizard shows (see the network-type terms in [glossary.md](glossary.md)).
2. It sends a no-op `PUT /api/networks/{id}`. This triggers an undocumented sync that makes the record visible to `zoneNetworkOptions`.
3. It polls `zoneNetworkOptions` for up to 10 seconds to confirm that the wizard lists the network.

The script creates no VPC subnet and no VLAN child VNIs. `provision-vm.sh` does not attach VMs to the records that `create-vm-network.sh` makes; it uses the `Compute VLAN <N>` records. Run `scripts/create-vm-network.sh --dry-run` with your own values to print the JSON payload. The Morpheus side is idempotent: a re-run finds the existing record by name and exits 0.

### Provision a VM on a tier

VPC has no per-VM concept at tier creation. `scripts/provision-vm.sh --name <vm> --tier <prod|dev|dmz> --plan <plan> --disk <gb> --image <image>` gives each VM its own VLAN child VNI in the tier's VPC subnet. Step 29 in [part 3 of the build guide](build-3-install-and-cluster.md) lists what the script does. The VNI has `allow_to_float=true` (it follows the VM during live migration) and `allow_ip_spoofing=false` (VPC delivers by tag and IP, so each VM has a strict identity). VPC allocates a reserved IP and a MAC for the VNI, and the script captures both from the create response and provisions the VM on that address. Matching the captured MAC is optional. VPC delivers by tag and IP regardless of MAC, and matching keeps the model strict.

When the VM live-migrates from `bm-01` to `bm-02`, the VNI floats with it through `allow_to_float=true`. There is no re-IP and no security group re-attach. The Manager VM uses the same pattern on the management VLAN (step 21 in [part 3 of the build guide](build-3-install-and-cluster.md)).

### Remove a tier

Removal is manual:

```bash
# 1. Confirm zero VMs use the tier (UI: Provisioning → Instances, filter by network)
# 2. Delete the VPC subnet (will fail if any VNIs remain — clean those up first)
ibmcloud is subnet-delete vme-subnet-<tier>
```

A network record that `create-vm-network.sh` made is removed in the Manager UI under Infrastructure → Network → Networks, after the instances that use it are deleted. `DELETE /api/networks/{id}` returns `"This network type is not removable by the user."` for ovsBridge records, with or without `?force=true` and at any scope. Instances that reference the network are deleted first, and the network is then removed in the Manager UI. The OVS Router and the parent workload VNI stay, because all tiers share them.

## Manage the licence

The trial licence lasts 60 days from the first Manager activation and covers up to 6 sockets. With `HVM_NODES=2` and `mx2-metal-96x768` (2 sockets per host), 4 of 6 sockets are used.

### Track expiry

The expiry date is under `Administration → Licensing` in the Manager UI, or in the API:

```bash
# From the Manager UI: Administration → Licensing → expiry date
# Or via API
curl -ks -H "Authorization: Bearer ${TOKEN}" "https://${VME_MGR_IP}/api/license" \
  | jq '{ expires: .license.endDate, sockets_used: .license.usedCapacity, sockets_max: .license.maxCapacity }'
```

Days 50 to 55 of the trial are the decision window. At day 60 the Manager changes to a restricted mode: no new provisioning, existing VMs keep running, and the UI asks for a licence on every action.

### Convert the trial to a paid licence

1. Buy a paid HPE VME licence for `HVM_NODES × 2` sockets, or more to allow growth.
2. In the Manager UI, open `Administration → Licensing → + ADD LICENSE` and paste the key.
3. The paid licence replaces the trial licence, and the cluster continues without interruption.

### Audit the socket count

Before each licence renewal, compare the sockets in use with the entitlement. Over-deployment shows up as a billing surprise at audit time.

```bash
curl -ks -H "Authorization: Bearer ${TOKEN}" "https://${VME_MGR_IP}/api/clusters" \
  | jq '.clusters[] | { name, hostCount, sockets: (.hostCount * 2) }'
```

## Back up the VME Manager

The Manager VM holds all cluster, Cloud, user, RBAC, network, image and Plan configuration. Without a backup, a lost Manager is rebuilt by hand. The Manager runs on `vme-bm-01` as an ordinary HVM VM and is backed up like other VMs.

### Export the configuration monthly

The Manager has a built-in export under `Administration → Settings → Backup → Export Configuration`. It produces a JSON bundle. The bundle is stored off the cluster, for example in an immutable COS bucket.

```bash
# Operator workstation, after pulling the export
ibmcloud cos object-put --bucket "${VME_PREFIX}-mgr-backups" \
  --key "mgr-config-$(date +%Y%m%d).json" \
  --body /path/to/exported-config.json
```

### Back up the Manager VM as an image

If Veeam for VME is deployed (see [migration-dr-backup.md](migration-dr-backup.md)), `vme-mgr-01` goes in a backup job with its own retention policy, longer than for workload VMs, because the Manager holds the keys to the cluster.

Without Veeam, a periodic libvirt-level snapshot protects the Manager. The snapshot delta is copied off the cluster, to COS or a peer VPC.

```bash
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} \
  'virsh snapshot-create-as vme-mgr-01 mgr-monthly-$(date +%Y%m%d) --disk-only --atomic'

# Copy the snapshot delta off the cluster (COS, or a peer VPC)
```

### Restore the Manager

1. If the original `vme-mgr-01` VM is recoverable, revert to the libvirt snapshot or restore from Veeam.
2. If it is not, deploy a new Manager from the qcow2 in the original ISO (step 23 in [part 3 of the build guide](build-3-install-and-cluster.md)) and import the exported JSON configuration in the Manager UI.
3. Re-pair the HVM cluster. The cluster is already running, and the new Manager discovers it through cluster-agent heartbeats.

The HVM cluster keeps running while the Manager is down. Provisioning and lifecycle actions pause, and the VMs continue.

## Respond to monitoring alerts

The day-one alerts are defined in the observability section of [architecture.md](architecture.md) and configured at operator hand-off.

### Host unreachable for more than 2 minutes

1. Check the IBM Cloud console. If the bare metal server is `failed`, open an IBM Cloud support case, because this is a hardware fault.
2. If the server is `running` but unreachable, connect with SSH from a peer host on the management subnet (`ssh root@<host-management-ip>`). A host that answers the peer but not the operator indicates a VPN or TGW path issue.
3. If the peer cannot reach it either, the host has lost `mgmt0` networking. The Manager triggers a best-effort VME HA restart of its VMs on the surviving hosts.
4. After the VMs restart on the survivors, investigate the failed host through a console session, IBM Cloud support or a forced reboot (`ibmcloud is bare-metal-server-restart`).

### NFS mount I/O error rate above zero

1. Check the IBM Cloud console. The `vme-datastore` lifecycle state is `stable` when the share is healthy.
2. On any HVM host, run `dmesg | grep -i nfs` for errors and `df -h /mnt/vme-datastore` to confirm the mount.
3. If the errors are on one host, the storage security group, the jumbo MTU or that host's mount configuration has drifted. Verify against steps 17 and 18 of [part 2b of the build guide](build-2b-hosts-and-host-setup.md).
4. If the errors are on all hosts, File Storage for VPC has an issue. Open an IBM Cloud support case at once, because workload VM disks are at risk.

### Live migration stuck for more than 10 minutes

1. In the Manager UI, open `Provisioning → Migrations` to see the VM, the source host and the destination host.
2. Cancel the migration if it has stalled, typically idle for many minutes with no progress. The VM stays on the source host and no data is lost.
3. Check the `mig0` interface on both hosts with `ip a show mig0` and `ip route get <peer mig0 IP>`.
4. Run the migration-plane jumbo test (step 17 of [part 2b of the build guide](build-2b-hosts-and-host-setup.md)). A failure means the MTU has become misaligned.

### Root filesystem above 80% on a host

1. Connect with SSH and run `df -h /`.
2. Common causes are `/var/log/journal` (drop with `journalctl --vacuum-time=7d`), `/var/cache/apt` (clear with `apt clean`) and libvirt VM snapshots on the host's local disk (delete with `virsh snapshot-delete` when no longer needed).
3. If VME wrote VM data to the local disk, open a case with HPE VME support. HVM is meant to use the NFS datastore for VM disks, so a full local disk indicates a misconfigured datastore.

### KVM guest killed for running out of memory

1. The OOM event has already happened, so recovery follows it.
2. Identify the VM from the Sysdig event correlation.
3. Resize the VM (Manager, VM, Edit, increase memory), or resize the host if many VMs hit OOM.

## Review SCC drift

The SCC attachment created in step 32 of [part 4 of the build guide](build-4-finish-remove-and-repair.md) scans daily. A weekly review of the report turns the scan into a control.

```bash
# Pull latest report summary
LATEST_REPORT=$(ibmcloud scc report list \
  --instance-id "${VME_SCC_GUID}" \
  --attachment-id "${VME_SCC_ATTACHMENT_ID}" --output JSON | \
  jq -r '.reports[0].id')

ibmcloud scc report summary "${LATEST_REPORT}" --instance-id "${VME_SCC_GUID}"

# Find newly failed controls (compare against your prior week's snapshot in your operational notes)
ibmcloud scc report controls "${LATEST_REPORT}" \
  --instance-id "${VME_SCC_GUID}" --status failed --output JSON | \
  jq -r '.controls[] | "\(.control_id)\t\(.control_name)"'
```

Compare the failed controls with the snapshot from the prior week. For each newly failed control:

1. Investigate the resource change. Activity Tracker in IBM Cloud Logs is the audit trail.
2. If the change is intentional and acceptable, add an SCC exemption with a justification and a review date (step 32 of [part 4 of the build guide](build-4-finish-remove-and-repair.md)).
3. If the change is unintentional, revert it.

For each exemption within 14 days of its review date, either close it (the underlying issue is fixed) or renew it with a new justification and review date.

## Run DR drills

The drill runs quarterly when Zerto is deployed, and the procedure varies with the RPO and RTO commitment. The basic sequence:

1. Pick a VPG that represents production workloads.
2. Start a failover test in the Zerto UI. The recovered VMs come up in the test network, isolated from production.
3. Validate the recovered VMs: SSH in, application health checks and simulated user interaction.
4. Record the time from test start to VMs running in the test network, the time from VMs running to application health green, and every error during recovery (network mapping issues, missing folders, IP collisions).
5. Tear down the test. Zerto reclaims the test-network resources.
6. File the drill report and track the metrics over time. A growing recovery time is the early warning.

Without Zerto, the drill is a Veeam restore drill: restore a backed-up VM to an alternate location, validate it and delete the restored copy.

## Recover from failures

### A single HVM host fails

VME HA restarts the affected VMs on the surviving hosts within minutes.

1. The Manager shows the host as `unreachable`, then triggers HA after the heartbeat timeout of about 2 minutes.
2. The affected VMs restart on the survivors. Disk state is kept because the NFS datastore is shared. RAM state is lost, because this is a restart and not a live migration.
3. Investigate the failed host (see [Host unreachable for more than 2 minutes](#host-unreachable-for-more-than-2-minutes)).
4. After recovery, re-add the host to the cluster in the Manager UI. VMs can move back manually if the balance has shifted.

With `HVM_NODES=2`, one host failure leaves one survivor, which must have the capacity to run the whole VM estate. If both hosts fail together, VMs are unavailable until at least one host recovers.

### The NFS share is unavailable

VME HA cannot help, because no host can run the VMs without the datastore. Only restoring the File Storage share recovers them.

1. Run `ibmcloud is shares` and check that the share lifecycle is `stable`. If it is `failed`, the incident is on the IBM side, and a high-severity support case is the next step.
2. If the share is stable and the mount targets are broken, recreate the mount target (step 13 of [part 2 of the build guide](build-2-observability-hosts-and-storage.md)).
3. If the cause is authorisation, because the Key Protect key is disabled, re-enable the key. The mount-target re-wrap completes within minutes.
4. After the mount returns, VMs may need a restart to recover from the I/O stall.

### The VME Manager VM is lost

The HVM cluster keeps running VMs without the Manager. There is no new provisioning and no UI access to existing VMs, and workloads continue.

1. Restore from a libvirt snapshot or a Veeam backup of the Manager VM.
2. If no backup exists, deploy a new Manager from the original ISO (step 23 of [part 3 of the build guide](build-3-install-and-cluster.md)), import the latest configuration export and re-pair the cluster.
3. While the Manager is down, the cluster is read-only for practical purposes. Host reboots are avoided: VME HA decisions still rest on the host agents, but operational visibility is reduced.

### The Key Protect root key is disabled or destroyed

Disabling the key makes the File Storage share inaccessible the next time the wrap is re-evaluated, typically within minutes. Destroying the key is permanent.

1. A disabled key is recoverable. Re-enable it in Key Protect and share access resumes.
2. A destroyed key is catastrophic, and the share is unrecoverable. VM disks are restored from the Veeam backup to a new share created with a new root key. This is the BYOK trust boundary described in the storage encryption section of [architecture.md](architecture.md).
3. IAM separation prevents it: the operators who run cluster operations are a different, larger group than the few who can disable or destroy keys.

## Hand the cluster to a new operator

A new or replacement operator has each of the following:

- [ ] IBM Cloud IAM access to `vme-lab-rg` with at least the `Operator` role
- [ ] The SSH private key for `vme-key`, or a rotation to their own key (see Rotate the SSH keys on the hosts)
- [ ] The VME Manager admin password, and a personal account in the Manager UI
- [ ] Access to `~/.vme-logs-ingest-key.json` and `~/.vme-monitoring-keys.json` on the operator workstation, or a rotation of both
- [ ] Access to the most recent `DEPLOYED.md` produced by step 31 of [part 4 of the build guide](build-4-finish-remove-and-repair.md)
- [ ] A reading of [README.md](../README.md), [architecture.md](architecture.md), this page and the relevant parts of [build.md](build.md)
- [ ] The location of the SCC report (the link is in `DEPLOYED.md`) and the open exemption list
- [ ] The My HPE Software Center login, or the name of the person who has it, for future ISOs and upgrade bundles
- [ ] A calendar entry for the trial-licence decision day (day 50)
- [ ] The support paths for IBM Cloud (Bare Metal, File Storage), HPE VME, Veeam (if deployed) and Zerto (if deployed)

## Next steps

- [Migrate, back up and recover VMs on VME in IBM Cloud VPC](migration-dr-backup.md)
- Clean up: [part 4 of the build guide](build-4-finish-remove-and-repair.md) lists every resource of the build and the order in which to delete them.

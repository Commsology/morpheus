# Check whether HPE Morpheus VME can migrate VMware VMs

<!-- evidence: blocked reason="a migration needs a Manager with a licence tier that turns migrations on; the lab Manager had core" -->

Check the licence tier, register a vCenter and probe the migration API of an HPE Morpheus VM Essentials Manager, and see what the default tier does.

The migration of a VM from vCenter to the HVM cluster was not completed. The Manager had the default `core` licence tier, which turns the migration and discovery features off. This page records the three checks that were run on that Manager and what they showed. It then lists what to check on a Manager that has a licence tier with migrations.

![How a VM moves from vCenter to the VME HVM cluster. Flow: vCenter to VME Manager (1 register, sync); Source VM to VME Manager (3 disks read); VME Manager to HVM host (3 disks written); HVM host to vme-datastore; HVM host to New VM (4 start). Numbered items: 1, Register the vCenter as a Morpheus cloud and sync its inventory; 2, The Manager licence must report migrations and discovery as true; 3, A migration plan copies the disks of the powered-off source VM with virt-v2v; 4, The new VM starts on the HVM cluster on a Compute VLAN and the vme-datastore.](../images/migrate.drawio.svg)

[Download the diagram](../images/migrate.drawio.svg) to open and edit it in draw.io. The diagram shows the intended move. This page covers items 1 and 2 only; items 3 and 4 need a licence tier that turns migrations on. Bold labels are the parts this page covers; grey labels are the parts it does not. Layout file: [migrate.json](../diagrams/pages/migrate.json).

Key to the diagram:

1. Register the vCenter as a Morpheus cloud and sync its inventory.
2. The Manager licence must report migrations and discovery as true.
3. A migration plan copies the disks of the powered-off source VM with virt-v2v to an HVM host.
4. The new VM starts on the HVM cluster on a Compute VLAN, with its disks on the `vme-datastore`.

## Terms used in this page

- **Morpheus cloud:** a managed infrastructure source in the Manager, such as a vCenter or an HVM cluster. It is not the IBM Cloud platform.
- **HVM:** the KVM-based hypervisor layer of VME.
- **Licence tier:** the level of the Morpheus licence. The tier decides which feature flags are on. The lab Manager had the tier `core`.
- **Migration plan:** the Manager's record of one migration: source cloud, target cloud, target pool and the lists `servers`, `networks` and `datastores`.
- **`inventoryLevel`:** a setting on a vCenter cloud that decides how much the Manager reads from the vCenter. `off` reads no VMs; `basic` and `full` read them.
- **Deep sync:** the Manager's full read of a vCenter's inventory.
- **HAR file:** a browser recording of the HTTP calls that a page makes.

## Before you begin

- The cluster from [Build HPE Morpheus VM Essentials on IBM Cloud VPC bare metal](build.md) is running, and the HVM cluster is registered in the Manager as the cloud `vme-hvm-cloud`.
- The scripts that the steps use: [`register-vcenter.sh`](../scripts/register-vcenter.sh), [`probe-migration-api.sh`](../scripts/probe-migration-api.sh) and [`migrate-vm.sh`](../scripts/migrate-vm.sh). Download them from this page and keep them in a `scripts` folder, with [`vcenter.env.example`](../scripts/vcenter.env.example) copied to `vcenter.env`.
- The `.env` file in your working folder holds `VME_MGR_IP`, `VME_UI_ADMIN_USER`, `VME_MGR_ADMIN_PASS` and the vCenter credentials. [Get started with VME on IBM Cloud VPC Bare Metal](getting-started.md) explains the file. `curl` and `jq` are on your path.
- A vCenter that the HVM hosts reach on port 443, and the name that you give its cloud in `scripts/vcenter.env`.
- The checks ran on Manager 8.1.2.

Load the environment once, then get a bearer token for the API calls. `morph-api` is the client ID of the Manager's API.

```bash
set -a; source .env; set +a
TOKEN=$(curl -sk -X POST --data-urlencode "grant_type=password" --data-urlencode "scope=write" \
  --data-urlencode "client_id=morph-api" --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" "https://${VME_MGR_IP}/oauth/token" | jq -r '.access_token')
```

## Step 1: Check the licence tier

Read the licence flags of the Manager.

```bash
curl -sk -H "Authorization: Bearer ${TOKEN}" "https://${VME_MGR_IP}/api/license" | jq '.license | {productTier, features: {migrations: .features.migrations, discovery: .features.discovery}}'
```

On the lab Manager the output showed `productTier` `core` with `migrations` false and `discovery` false. With either flag false, the migration API answers but the Manager never lists source VMs. `scripts/migrate-vm.sh` runs the same check and exits with code 2 when either flag is false. Check that both flags read `true` on your Manager before you plan a migration. <!-- ev: license-gate -->

## Step 2: Register the vCenter as a cloud

Register the vCenter. The script is safe to run again: on a vCenter that is already registered it changes nothing.

```bash
source scripts/vcenter.env
scripts/register-vcenter.sh
```

The script prints `Cloud '<name>' already registered (id=...)` or `vCenter sync complete.`. Read the cloud back. `${VCENTER_NAME}` is the cloud's name in the Manager, set in `scripts/vcenter.env`:

```bash
curl -sk -H "Authorization: Bearer ${TOKEN}" "https://${VME_MGR_IP}/api/zones?name=${VCENTER_NAME}" \
  | jq '.zones[0] | {id, name, status, inventoryLevel, statusMessage, stats: .stats.serverCounts}'
```

On the lab Manager the deep sync finished in about 2 seconds. It read 4 ESXi hosts and 0 VMs, although the vCenter held 19 VMs. Check `status` is `ok`, `inventoryLevel` is `basic` or `full`, and the VM count in `stats.serverCounts` is the number of VMs in your vCenter. A VM count of 0 with a correct vCenter means the Manager does not ingest VMs, which is what the `core` tier does. <!-- ev: license-gate -->

## Step 3: Probe the migration API

The migration API is not documented on `apidocs.morpheusdata.com`. Probe it read-only:

```bash
scripts/probe-migration-api.sh
```

The probe sends `GET` to candidate paths and prints the HTTP status of each. On the lab Manager `GET /api/migrations` and `GET /api/migrations/{id}` answered `200`, and the paths `/api/migration-plans`, `/api/migrate` and `/api/server-migrations` answered `404`. The first run writes `scripts/migration-api-notes.md` with the Manager build, the date and the raw output. <!-- ev: api-probe -->

`POST /api/migrations` with `sourceCloud.id`, `targetCloud.id` and `targetPool.id` created a migration plan whose `servers`, `networks` and `datastores` lists were empty. A plan with an empty `servers` list cannot hold a VM. The shape of a `servers[]` entry was not captured, because the Manager had no VMs to select. <!-- ev: api-schema -->

## Check these on a Manager with a migration tier

Nothing in this section was run. Check each point against your Manager and HPE's documentation for your version before you rely on it.

- **Paths.** Record the calls that the Manager UI makes under **Tools > Migrations** in a browser HAR file, and compare them with the paths in `scripts/migrate-vm.sh`. The script's paths are `/api/migrations`, `/api/migrations/{id}` and `/api/migrations/{id}/execute`.
- **Plan body.** Create one plan in the UI without executing it. Read it with `GET /api/migrations` and compare its `servers[]`, `networks[]` and `datastores[]` with what `scripts/migrate-vm.sh --dry-run` prints.
- **Source VM.** The script stops when the source VM has an ISO attached, and warns when it is not running.
- **Targets.** `scripts/migrate-vm.sh --list-networks`, `--list-target-plans` and `--list-source-vms` list the Compute VLANs, the service plans and the VMs that the vCenter cloud holds.
- **Limits.** The notes in the repository record that a plan holds at most 20 VMs, that the migration is cold, that the VM takes a new IP address and that NICs on an NSX-T overlay are out of scope. No vendor page is cited for them.
- **Rollback.** The Manager API had no documented rollback endpoint. The manual way back is to power the source VM on in vCenter and delete the new HVM instance with `DELETE /api/instances/{id}`.

## Next steps

- Clean up: the plan that Step 3 created is empty. Delete it with `DELETE /api/migrations/{id}` and delete the vCenter cloud in the Manager UI if you do not use it.
- [Migrate, back up and recover VMs on VME on IBM Cloud VPC](migration-dr-backup.md) compares the migration tool, Veeam backup and Zerto recovery with their VMware equivalents.

## Where these come from

- Morpheus API reference, which has no migration section: [https://apidocs.morpheusdata.com](https://apidocs.morpheusdata.com)
- The behaviour of the licence gate and the endpoints comes from Steps 1 to 3, recorded in `scripts/migration-api-notes.md`.

# Prepare to deploy HPE Morpheus VM Essentials on IBM Cloud

Prepare your workstation, IBM Cloud account and HPE download for the VME build: tools, API key, resource group, SSH key, VPN path and the `.env` file.

By the end of this tutorial you will have:

- the command-line tools installed on your workstation;
- an IBM Cloud API key, a resource group, a Transit Gateway and a VPC SSH key that the build can use;
- the VME ISO downloaded, or your HPE Software Center account requested;
- a populated `.env` file and a shell that holds the admin password;
- a choice between the full build and the smallest proof-of-concept path.

This tutorial creates no billable resource. The [build guide](build.md) does, from step 1.

The result of the full build is a two-node HPE Morpheus VM Essentials (VME) cluster on IBM Cloud VPC Bare Metal with shared NFS storage. It is a KVM hypervisor cluster inside your VPC, reachable over your existing Transit Gateway (TGW) and VPN. The configuration is for a lab or proof of concept only. The hardware combination is not on HPE's Compatibility List (HCL), so it is not an HPE-supported configuration. It was built and tested in a lab. That is the author's finding, not a statement of HPE policy. The configuration runs cleanly for demonstrations, evaluation, customer-facing proofs of concept and internal validation, and it does not host a customer's real workloads. [Architecture](architecture.md) gives the reasons for the design and its details.

![What to have ready before you start the VME build. Flow: IBM Cloud API key to Operator workstation (in .env); Operator workstation to Transit gateway tgw-de (4 VPN); Transit gateway tgw-de to VME Manager; VME Manager to HVM host; HVM host to HVM host; HVM host to NFS share. Numbered items: 1, Operator workstation with the .env file, the VME ISO and the tools; 2, IBM Cloud API key in IBMCLOUD_API_KEY; 3, Existing resources: resource group, transit gateway tgw-de, VPC SSH key vme-key; 4, VPN or Direct Link that ends on the transit gateway.](../images/getting-started.drawio.svg)

[Download the diagram](../images/getting-started.drawio.svg) to open and edit it in draw.io. Bold labels are what you prepare. Grey labels are what the build guide creates later. Layout file: [getting-started.json](../diagrams/pages/getting-started.json).

Key to the diagram:

1. The operator workstation holds the `.env` file, the VME ISO and the tools.
2. The IBM Cloud API key goes into `IBMCLOUD_API_KEY` in `.env`.
3. The resource group, the transit gateway `tgw-de` and the VPC SSH key `vme-key` must exist before the build.
4. A VPN or Direct Link that ends on the transit gateway lets the workstation reach the VPC.

## Before you begin

- You can use IBM Cloud VPC: VPCs, subnets, security groups, public gateways, transit gateways and VPC bare metal.
- You can use a Linux shell: bash, ssh, scp and environment variables. You can troubleshoot cloud-init, netplan and systemd-networkd. KVM and libvirt knowledge helps, and Morpheus hides most of it. If KVM is new to you, allow an extra day for the host operating system configuration in step 17 of [part 2b of the build guide](build-2b-hosts-and-host-setup.md).
- No Morpheus or VME knowledge is assumed. [Glossary](glossary.md) defines the terms as they appear.
- You use bash on macOS or Linux. In zsh, the `read -s -p` command of step 7 fails, so work in a bash shell. The scripts are not tested in native Windows PowerShell. Use WSL2 on Windows.
- You have a VPN or DirectLink that ends on the Transit Gateway `tgw-de`. The bare metal hosts have no public IPs by default, so without the VPN you cannot connect to them with ssh.
- You have the time and money for the full build.

| | Estimate |
|---|---|
| Focused work to a one-VM smoke test | ~1 day (6-8 hours attended, plus 2-3 hours of unattended bare metal provisioning) |
| Daily IBM Cloud cost while running | ~$260-$300/day with the default 2-node cluster |
| Monthly run rate | **~$8,000-$9,100/month** |
| Teardown | Your responsibility; see "Next steps" |

Table 1. Time and cost of the build.

The bare metal hosts alone cost about $3,500 to $4,100 a month each, depending on region. Every price on this page is an approximate IBM Cloud list price estimate at the time of writing, before any discount. Check the current price in the IBM Cloud catalog. A lab that nobody tears down is the most expensive mistake in this build.

## Terms used in this tutorial

- **HVM host:** a bare metal server that runs the KVM hypervisor. The build provisions two. The design pages call the number of hosts `HVM_NODES`, and the variable that sets it is `VME_BM_COUNT`. HVM is HPE's name for the hypervisor runtime: KVM, QEMU, libvirt and HPE's cluster agent.
- **VME Manager:** a separate appliance VM that runs the Morpheus management UI, RBAC, the provisioning catalog and lifecycle orchestration. It runs on the first HVM host. You set its host name (`VME_MGR_HOSTNAME`), management IP (`VME_MGR_IP`) and admin password during the install. Every page here calls it the Morpheus UI.
- **TGW (Transit Gateway):** the IBM Cloud router that connects VPCs. The new VPC attaches to your existing one so that your VPN reaches the VPC on `10.10.0.0/16`.
- **Resource group:** the IBM Cloud account folder that holds every resource of the build. The default name is `vme-lab-rg`.
- **VPC SSH key:** a public key registered in VPC. The build puts it on the bare metal hosts. The private half stays on your workstation.
- **`.env` file:** a file next to your `scripts` folder that holds the build's variables. You load it into the shell, and the scripts read the variables from there.
- **`VME_OPERATOR_CIDR`:** the address range that the management security group lets ssh through from. You set it to your workstation's public IP as a `/32`.
- **HCL:** HPE's Compatibility List of supported hardware.

## Step 1: Request your HPE Software Center account and download the VME ISO

The build installs VME from an ISO of about 7 GB. HPE publishes it in the Software Center. HPE reviews sign-ups by hand and a sign-up can take 24 to 48 hours, so do this first and prepare the other items while you wait.

Sign in at `https://myenterpriselicense.hpe.com`, open **Software Center**, then **HPE Morpheus VM Essentials**, and download the ISO. Save it where you can give its absolute path to `VME_ISO_PATH` in step 6.

The ISO file is on your workstation. The build also needs a TLS certificate and key for the Manager. Generate them later, in step 24 of [part 3 of the build guide](build-3-install-and-cluster.md). A self-signed certificate is enough for a lab. Part 3 stores them in `~/vme-artifacts/certs/`. The key is a secret, so keep it out of version control.

## Step 2: Install the workstation tools

The scripts call the IBM Cloud CLI and parse its JSON output with `jq`. Install these tools:

| Tool | Version and notes |
|---|---|
| `ibmcloud` CLI | Current 2.x. Installer: `https://cloud.ibm.com/docs/cli` |
| `ibmcloud` plugins | `is` (VPC infrastructure), `tg` (transit gateway), `kp` (Key Protect), `cos` (Object Storage), `scc` (compliance), `cloud-dns-services` (DNS Services), `atracker` (Activity Tracker routing), `metrics-router` (platform metrics) |
| `jq` | 1.6 or later |
| `curl` | any recent version |
| `ssh` and `scp` | the OpenSSH client |
| An editor and git | to edit `.env` and read the pages |

Install each plugin with the CLI:

```bash
ibmcloud plugin install is
```

Repeat the command for `tg`, `kp`, `cos` and `scc`. The build pages also run `ibmcloud dns`, `ibmcloud atracker` and `ibmcloud metrics-router`, so the `cloud-dns-services`, `atracker` and `metrics-router` plugins are needed too. Run `ibmcloud plugin list` and check that all eight plugins appear.

## Step 3: Check your account access and create an API key

The build creates a VPC, bare metal servers, file storage and service instances, so your account needs access to those services. Your IBM Cloud account needs these services available in your target region: VPC Infrastructure Services, Transit Gateway, Key Protect, Cloud Object Storage, DNS Services, IBM Cloud Logs, IBM Cloud Monitoring and Security and Compliance Center. Your IAM permissions must be enough to create the VPC, the bare metal servers, the file storage and the service instances. The account owner has them. A role with `Editor` on `IAM Identity Service`, `VPC Infrastructure Services`, `transit.gateway`, `kms` (Key Protect), `cloud-object-storage`, `dns-svcs`, `logs`, `sysdig-monitor` and `compliance` is sufficient.

Create the API key in the IBM Cloud console: **Manage**, **Access (IAM)**, **API keys**, **Create**. Copy the key. It goes into `IBMCLOUD_API_KEY` in step 6.

## Step 4: Create or confirm the resource group, the Transit Gateway and the SSH key

The build does not create these three resources, so they must exist first.

| Resource | Default name | Notes |
|---|---|---|
| Resource group | `vme-lab-rg` | Create it with the `resource group-create` command in this step if it does not exist |
| Transit gateway | `tgw-de` | Must already have your operator VPN or DirectLink attached, so that you can reach the new VPC on `10.10.0.0/16` once it attaches |
| SSH key in VPC | `vme-key` | Ed25519. Register the public half as a VPC SSH key. The private half stays on your workstation at `~/.ssh/vme_ed25519` |

```bash
ibmcloud resource group-create vme-lab-rg
```

The default names are the original lab's choices. They appear as defaults in the [part 1 of the build guide](build-1-vpc-network-and-dns.md) and in the scripts. Use your own names if they suit you better, and update the matching `VME_*` variables in `.env`. The build needs only that the resources exist, not their names.

Find the ID of your Transit Gateway. Step 6 needs it for `VME_TGW_ID`.

```bash
ibmcloud tg gateways --output json | jq -r '.[]|select(.name=="<name>")|.id'
```

`<name>` is the name of your Transit Gateway, `tgw-de` by default. The command prints one ID.

## Step 5: Find your workstation's public IP

The management security group admits ssh only from `VME_OPERATOR_CIDR` and from the VPN endpoint. Seed the variable with your workstation's public IP.

```bash
curl ifconfig.me
```

The command prints your public IPv4 address. Write it as a `/32` in step 6. Never use `0.0.0.0/0`, even in a lab. That value opens the management security group to ssh from the whole internet.

## Step 6: Create the `.env` file

The scripts read their settings from the shell. Keep the settings in a file named `.env`, next to your `scripts` folder, with one `export NAME="value"` line for each value in Table 2.

```bash
$EDITOR .env
```

Fill in these required values. They have no default.

| Variable | What it is | Where it comes from |
|---|---|---|
| `IBMCLOUD_API_KEY` | Account authentication for the `ibmcloud` CLI | The key from step 3 |
| `IC_API_KEY` | The same key, under the name that the scripts read | The key from step 3 |
| `VME_RG` | Resource group name | The group from step 4 |
| `VME_REGION` | IBM Cloud region | `eu-de` for the default lab |
| `VME_ZONE` | Zone in the region | `eu-de-2` for the default lab |
| `VME_TGW_NAME` | Name of the existing transit gateway | Your transit gateway |
| `VME_TGW_ID` | ID of the existing transit gateway | The command in step 4 |
| `VME_SSH_KEY_NAME` | VPC SSH key name | The key from step 4 |
| `VME_ISO_PATH` | Local path to the VME ISO | The absolute path on your workstation, from step 1 |
| `VME_OPERATOR_CIDR` | Your public IP as a `/32` | The address from step 5 |

Table 2. Required `.env` values.

Every other value, such as `VME_VPC_NAME`, `VME_VPC_CIDR`, the five subnet CIDRs, the bare metal profile, the VLANs, the share size, the observability plans and the SCC profile, has a default in the "Set the variables" section of [part 1 of the build guide](build-1-vpc-network-and-dns.md). Each override raises the chance that your build differs from the documented path, so override only for a reason.

The `curl` commands in parts 3 and 4 of the build guide also read `VME_UI_ADMIN_USER`, the name of the Manager admin user that you create in step 24. Add it to `.env`. Most scripts use `admin` if it is not set. `register-nsx.sh`, `register-vcenter.sh` and the `curl` commands have no default.

Every resource the build creates is named `${VME_PREFIX}-<role>`. With the default `VME_PREFIX="vme"` the names are `vme-vpc`, `vme-subnet-mgmt`, `vme-pgw`, `vme-bm-01`, `vme-mgr-01` and so on. Change `VME_PREFIX` if you share the resource group with other workloads.

Never commit `.env`. If the folder is a git repository, add `.env` to `.gitignore` and run `git check-ignore -v .env` before you commit. The command prints the rule that matches `.env`. Then load the file before any `ibmcloud` or `scripts/*.sh` command:

```bash
source .env
```

## Step 7: Set the admin password in the shell

The Morpheus admin password is chosen at install time. Keep it out of `.env`. Read it into the shell when you need it.

```bash
read -s -p "VME admin password: " VME_MGR_ADMIN_PASS; export VME_MGR_ADMIN_PASS
```

The password is set during the install and cannot be recovered. A forgotten password means a rebuild. Pick one you can remember.

## Step 8: Choose the full build or the smallest path

The full [build guide](build.md) includes observability, encryption, compliance and external integrations. A proof of concept that only needs to show that the hypervisor boots and provisions one VM can skip some steps without changing the core build.

| Skip | What you lose |
|---|---|
| Steps 9, 10, 19 and 20 | IBM Cloud Logs and Monitoring and their agents on the hosts (no observability) |
| Step 12 | The COS buckets (no COS-backed image library) |
| Step 27 | Morpheus Storage Buckets backed by COS (you cannot keep images in COS) |
| Step 28, datastore mode | OS image ingestion through NFS staging. Use URL mode instead, which needs no COS |
| Step 30 | External vSphere and NSX-T registration (no VMware migration path on this Manager) |
| Step 31 | The DEPLOYED.md state snapshot |
| Step 32 | The Security and Compliance Center scan |

Table 3. Steps the smoke test can skip.

The smoke test needs these steps, in this order:

| Step | What it does |
|---|---|
| 1 | Check that the planned VPC CIDR does not overlap anything on your TGW |
| 2 | Create the VPC and rename its auto-created defaults |
| 3 and 4 | Create the five subnets and reserve per-host IPs |
| 5 and 6 | Create the security groups and the public gateway |
| 7 | Attach the VPC to your TGW |
| 8 | Create the private DNS zone and the host A-records |
| 11 | Create the Key Protect root key that encrypts the share |
| 13 | Create the NFS share that backs the shared datastore |
| 14 and 15 | Provision the two bare metal hosts with five VNICs each, and set the management security group |
| 16 | Set up your operator SSH path to the hosts |
| 17 and 18 | Configure the host operating system: network, packages, mounts |
| 21 to 23 | Prepare the Manager network, install the VME packages and bring up the Manager VM |
| 24 | Set up the Manager on first login: license, admin password, certificate |
| 25 | Register the two HVM hosts as a cluster in the Manager |
| 26 | Register the NFS share as a Morpheus datastore, and the OVS router |
| 28 | Pull a guest OS image into the Library in URL-ingest mode, which needs no COS |
| 29 | Create at least one VM-facing VLAN network, provision a test VM end to end and tear it down |

Table 4. Steps the smoke test needs.

The smoke test takes about 6 to 8 hours of attended work plus about 2 to 3 hours of waiting for bare metal provisioning. Steps 14 and 23 are the slow ones.

Before you start the build, know these six behaviours:

1. **CIDR overlap with `tgw-de`.** Step 1 of [part 1 of the build guide](build-1-vpc-network-and-dns.md) checks the planned CIDR against the live route report. If it reports an overlap, choose a `VME_VPC_CIDR` other than `10.10.0.0/16` and update all five subnet CIDRs.
2. **The TGW attachment is asynchronous.** After step 7, allow up to 5 minutes before you treat the VPC as reachable from your VPN. Test with `ping 10.10.0.1`, the VPC gateway.
3. **Linux interface names differ between hosts.** VPC gives the NIC roles different `enp*` device names on different hosts. The build scripts detect the mapping when they run, so do not hardcode interface names. [architecture.md](architecture.md) describes this in "Linux interface naming".
4. **The `hpe-vm` installer hash changes.** HPE replaces the installer binary without changing its version string. Step 22 of [part 3 of the build guide](build-3-install-and-cluster.md) records a SHA on the first install. Record it again on each fresh run.
5. **The first command that matters is step 1.** Its CIDR overlap check passes before you commit. Every later step costs money to undo.
6. **The Manager admin password cannot be recovered.** See step 7.

## Next steps

Open the [build guide](build.md) and start at step 1 of [part 1 of the build guide](build-1-vpc-network-and-dns.md) with `.env` populated and loaded. Read [architecture.md](architecture.md) first if you want the design reasons: the full page takes about 45 minutes, and the section headers plus the four PCI plane callouts take about 15.

If you stop before the build, nothing needs clean-up. After a build, remove every resource. A lab that nobody removes turns into a bill of about $90,000 a year. That figure is two bare metal hosts at list price, about $3,500 to $4,100 a month each, over 12 months (about $84,000 to $98,000), before any discount. Check the current price in the IBM Cloud catalog. Use one of these paths:

| Path | When |
|---|---|
| "Clean up" in [part 4 of the build guide](build-4-finish-remove-and-repair.md) | Orderly removal of every resource that the build provisioned |
| `ibmcloud resource group-delete vme-lab-rg --force` | Only after the clean-up above has emptied the group. IBM Cloud deletes a resource group only when it holds no resources, and `--force` only skips the confirmation prompt |

These resources keep billing after a careless teardown. The prices are approximate IBM Cloud list price estimates, before any discount. Check the current price in the IBM Cloud catalog.

- Bare metal servers, about $3,500 to $4,100 a month each.
- File Storage for VPC, $400-600/month for 2 TB.
- Cloud Object Storage, $0.02/GB/month. It is small and bills monthly.
- Floating IPs, $3/month each. They are small and easy to orphan.
- Public Gateways, $25/month each.
- Service instances (Logs, Monitoring, SCC, Key Protect, DNS). Each has its own monthly minimum.

After teardown, list the service instances and check that none belong to `vme-lab-rg`:

```bash
ibmcloud resource service-instances --output JSON | jq -r '.[]|"\(.name)\t\(.type)\t\(.resource_group_id)"'
```

Other pages by task:

| Task | Where |
|---|---|
| Understand the design before building | [architecture.md](architecture.md) |
| Decide whether VME on VPC is the right pattern | The Summary in [migration-dr-backup.md](migration-dr-backup.md) |
| Execute the build | [build.md](build.md) |
| Provision a VM after the cluster is up | `scripts/provision-vm.sh` |
| Pull an OS image into the VME library | `scripts/register-image.sh` |
| Add another bare metal node to the cluster | Step 4 of [part 1 of the build guide](build-1-vpc-network-and-dns.md) and `scripts/add-hvm-host.sh` |
| Register an existing vCenter as a Morpheus cloud | `scripts/register-vcenter.sh` and `scripts/vcenter.env.example` |
| Register NSX-T as a Morpheus network integration | `scripts/register-nsx.sh` and `scripts/nsx.env.example` |
| VM network capabilities | [network.md](network.md) |
| Day-2 patching, key rotation and alerts | [operations.md](operations.md) |
| Migrate a VM from vSphere (license-gated; read the blocker first) | [migrate.md](migrate.md) |
| Compare vSphere, NSX and OpenShift Virtualization | [platform-network-comparison.md](platform-network-comparison.md) |
| Terminology | [glossary.md](glossary.md) |
| Architecture diagrams | `images/` (SVG files that open in draw.io) |

## Where these come from

- IBM Cloud CLI installer: [https://cloud.ibm.com/docs/cli](https://cloud.ibm.com/docs/cli)
- HPE Software Center: [https://myenterpriselicense.hpe.com](https://myenterpriselicense.hpe.com)

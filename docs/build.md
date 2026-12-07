# Deploy HPE Morpheus VM Essentials on IBM Cloud Bare Metal

Build a two-host VME cluster on IBM Cloud bare metal with shared NFS storage, private DNS, logs, monitoring and a compliance scan, in five pages.

The result is a KVM hypervisor cluster inside your VPC. A Manager VM runs the web console and API. Both bare metal hosts mount one NFS share, so VMs can move between hosts. This is a lab configuration: the hardware is not on the HPE Compatibility List, so this is not an HPE-supported configuration. That is the author's lab finding, not a statement of HPE policy.

By the end of this tutorial you will have:

- a VPC `vme-vpc` with five subnets, five security groups, a public gateway and a transit gateway connection;
- a private DNS zone `vme.lab`, an IBM Cloud Logs instance, an IBM Cloud Monitoring instance and Activity Tracker routing;
- Key Protect root keys, three encrypted Object Storage buckets and a 2 TB File Storage for VPC share encrypted with your own key;
- two bare metal hosts `vme-bm-01` and `vme-bm-02`, each with five network attachments;
- the VME Manager VM `vme-mgr-01` at `10.10.0.20`, an HVM cluster, a shared datastore and a VM that passed a smoke test;
- a Security and Compliance Center baseline scan of the resource group.

![What the build guide creates, in order. Flow: VPC vme-vpc to Five subnets; Five subnets to Security groups; Security groups to Public gateway; Public gateway to Attach to tgw-de; Private DNS zone to Cloud Logs and Monitoring; Cloud Logs and Monitoring to Two bare metal hosts; Two bare metal hosts to NFS share; Key Protect root key to VME packages, Manager; VME packages, Manager to Smoke test and SCC baseline; Network  (1-5) to DNS, observability, hosts and storage  (6-9) (then); DNS, observability, hosts and storage  (6-9) to Encryption, VME and tests  (10-12) (then). Numbered items: 1-5, Network (steps 1 to 7); 6-7, DNS and observability (steps 8 to 10); 8-9, Hosts and storage (steps 11 to 20); 10-12, VME, cluster, tests, compliance (steps 21 to 32).](../images/build.drawio.svg)

[Download the diagram](../images/build.drawio.svg) to open and edit it in draw.io. Bold labels are the parts this page describes; grey labels are existing context. Layout file: [build.json](../diagrams/pages/build.json).

- 1-5: VPC, five subnets, reserved IPs, security groups, public gateway and transit gateway attachment (steps 1 to 7)
- 6-7: private DNS, IBM Cloud Logs and IBM Cloud Monitoring (steps 8 to 10)
- 8-9: Key Protect, COS buckets, NFS share, hosts and host setup (steps 11 to 20)
- 10-12: Manager VM, HVM cluster, datastore, image and smoke test (steps 21 to 29), then integrations and the SCC baseline (steps 30 to 32)


## Before you begin

- You have read [Getting started](getting-started.md) and set up the `.env` file it describes.
- You work from an operator workstation that has the `ibmcloud` CLI with the `is` (VPC infrastructure) and `tg` (transit gateway) plugins, `jq`, `ssh`, `scp` and `curl`. The `cloud-monitoring` and `scc` plugins are installed in steps 10 and 32.
- The CLI is signed in to the target account. The resource group is `vme-lab-rg`, the region is `eu-de` and the zone is `eu-de-2`.
- Download the scripts that the steps run from this page (`create-cos.sh`, `create-hvm-cluster.sh`, `register-datastore.sh`, `healthcheck.sh`, `register-storage-bucket.sh`, `create-vm-network.sh`, `provision-vm.sh`, `register-image.sh`, `register-nsx.sh`, `register-vcenter.sh`, plus `nsx.env.example` and `vcenter.env.example`) into a `scripts` folder next to your `.env` file. All of them are in one file, [scripts.tar.gz](../../scripts.tar.gz): unpack it next to your `.env` file and it makes the `scripts` folder. Each step names the script that it needs.
- The VME ISO is downloaded from the HPE Software Center to the workstation (version 8.1.2, 7 GB).
- An ed25519 SSH key named `vme-key` is uploaded to VPC. Its private half is `~/.ssh/vme_ed25519`.
- A VPN reaches the existing transit gateway `tgw-de` from the workstation. Once the VPC is attached to `tgw-de`, the workstation reaches the hosts on their internal `10.10.0.0/16` addresses.
- Variables in `${UPPER_SNAKE_CASE}` are replaced by the values in the variable block before each command runs. The commands change only what they name. A step that fails part way is cleaned up before it is run again, because the steps are not repeatable unless the step says so.
- [Architecture](architecture.md) explains why the design looks like this.

The default lab costs about $8,000 to $9,100 a month. That is an approximate IBM Cloud list price estimate, before any discount. The README lists each service and its price. Check the current price in the IBM Cloud catalog.

## Terms used in this tutorial

- **VME (HPE Morpheus VM Essentials):** HPE's KVM-based hypervisor product with a Morpheus-derived management console.
- **HVM:** the hypervisor runtime on each host: KVM, QEMU, libvirt, Open vSwitch integration and an HPE cluster agent, installed from a `.deb` package.
- **VME Manager:** an appliance VM that runs the web console, API, role-based access control and provisioning catalogue. It sends commands to HVM on each host.
- **Reserved IP:** an address that VPC holds for you in a subnet, so that a network interface gets a chosen address instead of the next one DHCP offers.
- **Virtual network interface (VNI):** the VPC object that holds an address, MAC address and security groups. Each bare metal network attachment uses one.
- **PCI attachment:** a network attachment of a bare metal server that maps to a physical network port. This build uses five, one for each network plane.
- **VLAN child attachment:** a network attachment that rides on a PCI attachment and carries one 802.1Q VLAN tag, with its own VNI and address.
- **Transit gateway (TGW):** the IBM Cloud router that joins VPCs, Classic and on-premises networks.
- **Open vSwitch (OVS):** the software switch that connects VMs to a host's network ports and applies VLAN tags.
- **Netplan:** the Ubuntu network configuration format that the hosts use.
- **Key Protect root key:** a key held in Key Protect that wraps the data key of a resource, so you control access to its data.
- **Libvirt directory pool:** how VME models storage. It is a directory on every host; for the shared datastore the directory is the NFS mount.
- **Security and Compliance Center (SCC):** the IBM Cloud service that scans resources against a profile such as CIS IBM Cloud Foundations and reports findings.

## Parts of the build guide

The build has 32 numbered steps. They are in five pages. Work through them in order.

| Part | Page | Steps |
|---|---|---|
| 1 | [Build the VPC network and DNS for Morpheus VME, part 1](build-1-vpc-network-and-dns.md) | 1 to 8: CIDR check, VPC, subnets, reserved IPs, security groups, public gateway, transit gateway, private DNS |
| 2 | [Build logging, keys and storage for Morpheus VME, part 2](build-2-observability-hosts-and-storage.md) | 9 to 13: IBM Cloud Logs, IBM Cloud Monitoring, Key Protect, COS, NFS share |
| 2b | [Create and set up the VME bare metal hosts, part 2b](build-2b-hosts-and-host-setup.md) | 14 to 20: bare metal hosts, operator access, host network, NFS mount, Logs and Monitoring agents |
| 3 | [Install Morpheus VME and create its cluster, part 3](build-3-install-and-cluster.md) | 21 to 29: VME install, Manager setup, HVM cluster, datastore, router, buckets, VM networks, guest image, smoke test |
| 4 | [Finish, remove and repair a Morpheus VME build, part 4](build-4-finish-remove-and-repair.md) | 30 to 32: integrations, deployed-state record, SCC baseline; then teardown, troubleshooting tables and recovery procedures |

## Next steps

- Start with [Build the VPC network and DNS for Morpheus VME, part 1](build-1-vpc-network-and-dns.md).
- Clean up: [part 4 of the build guide](build-4-finish-remove-and-repair.md) lists every resource of the build and the order in which to delete them.
- The build bills by the hour while it exists. Delete it the day the work ends.

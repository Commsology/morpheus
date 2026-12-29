# Connect two VMs on the HVM overlay network in VME

Place one VM on each of two VME hosts on the HVM native overlay, then show with ping, ARP and a packet capture that they reach each other through the tunnel.

By the end of this tutorial you will have:

- the overlay `vxln` registered in the VME Manager as the Network `Tutorial Overlay`;
- two Ubuntu VMs, `vme-overlay-vm-01` on host 1 and `vme-overlay-vm-02` on host 2, with static addresses on `192.168.50.0/24`;
- a ping and an `arping` between the VMs, both answered;
- a packet capture that shows VXLAN or Geneve traffic on the hosts' underlay interface during the test.

The overlay is layer 2 inside the bridge. The VMs have no VPC representation, no DNS records and no tier (`prod`, `dev` or `dmz`), and they get their addresses from cloud-init, not DHCP. The tutorial runs its own scripts and does not change `provision-vm.sh`, `create-vm-network.sh` or `create-hvm-cluster.sh`.

![Two VMs ping each other across the HVM overlay. Flow: VM-A to Host vme-bm-01; VM-B to Host vme-bm-02; Host vme-bm-01 to Host vme-bm-02 (4 tunnel); Tutorial Overlay network to Host vme-bm-01 (bound); Tutorial Overlay network to Host vme-bm-02 (bound). Numbered items: 1, The Tutorial Overlay network is bound to the vxln bridge on both hosts; 2, VM-A vme-overlay-vm-01, 192.168.50.10, on host vme-bm-01; 3, VM-B vme-overlay-vm-02, 192.168.50.11, on host vme-bm-02; 4, Ping, arping and tcpdump on the underlay NIC prove the traffic crosses the tunnel.](../images/tutorial-overlay-vms.drawio.svg)

[Download the diagram](../images/tutorial-overlay-vms.drawio.svg) to open and edit it in draw.io. Bold labels are what this tutorial creates. Grey labels are existing context. Layout file: [tutorial-overlay-vms.json](../diagrams/pages/tutorial-overlay-vms.json).

Key to the diagram:

1. The Tutorial Overlay network is bound to the `vxln` bridge on both hosts.
2. VM-A, `vme-overlay-vm-01`, has address 192.168.50.10 and runs on host `vme-bm-01`.
3. VM-B, `vme-overlay-vm-02`, has address 192.168.50.11 and runs on host `vme-bm-02`.
4. Ping, arping and tcpdump on the underlay NIC show that the traffic crosses the VXLAN or Geneve tunnel.

## Before you begin

- The HVM cluster was created with `scripts/create-hvm-cluster.sh`, and both hosts joined it. [Build HPE Morpheus VM Essentials on IBM Cloud VPC bare metal](build.md) builds it.
- Each host has the `vxln` bridge, which the cluster creation builds. Both commands print a line that contains `vxln`:

  ```bash
  ssh root@${VME_BM01_MGMT_IP} ovs-vsctl show | grep vxln
  ssh root@${VME_BM02_MGMT_IP} ovs-vsctl show | grep vxln
  ```

  `VME_BM01_MGMT_IP` and `VME_BM02_MGMT_IP` are the management addresses of the hosts, set in step 16 of [part 2b of the build guide](build-2b-hosts-and-host-setup.md).

- The `.env` file holds `IC_API_KEY`, `VME_MGR_IP` and `VME_UI_ADMIN_USER`, the shell holds `VME_MGR_ADMIN_PASS` ([Getting started](getting-started.md), step 7), and `.env` holds one value for this tutorial: `VME_OVERLAY_TUTORIAL_PASS`, a password that you choose for the `ubuntu` user inside the VMs. The shell also holds `VME_OVERLAY_INTERFACE`, the overlay interface name of your hosts (the interface with an address in `10.10.70.0/24`; `ip -br addr` on a host shows it). Run `source .env` before the scripts.
- The scripts that the tutorial runs are `setup-overlay-tunnels.sh`, `tutorial-overlay-network-create.sh`, `tutorial-overlay-vm-provision.sh`, `tutorial-overlay-verify.sh` and `tutorial-overlay-cleanup.sh`, and they call `create-vm-network.sh`. Download these five scripts, in the file [scripts.tar.gz](../../scripts.tar.gz) with all the other scripts of this guide, and [`create-vm-network.sh`](../scripts/create-vm-network.sh) from this page into a `scripts` folder next to your `.env` file.
- `expect` is installed on host 1. The verify script checks for it there and stops with the install command if it is missing. Install it with `apt install -y expect`.

## Terms used in this tutorial

- **HVM native overlay:** the layer 2 network that `create-hvm-cluster.sh` builds between the hosts from the fifth network plane. It appears on every host as the OVS bridge `vxln`, tunnelled over the interface set in `overlayInterfaceName` (here `<overlay-interface>`).
- **OVS bridge:** a virtual switch made by Open vSwitch. VMs attach to it.
- **VXLAN and Geneve:** tunnel formats that carry layer 2 frames inside UDP packets between hosts. VXLAN uses UDP port 4789 and Geneve uses UDP port 6081.
- **Underlay:** the physical or VPC network that carries the tunnel packets between the hosts. Here it is the interface `<overlay-interface>`.
- **Morpheus Network:** the Manager's record of a network. The provisioning API can attach a VM only to a network that has a record.
- **cloud-init:** the first-boot configuration the VM reads. Here it sets the `ubuntu` password and the static address.
- **netplan:** the Ubuntu network configuration. cloud-init writes `/etc/netplan/60-overlay.yaml`.
- **`virsh console`:** a serial console of a libvirt VM, opened from its host.
- **`arping`:** a test that sends ARP requests, which are layer 2 frames, and waits for replies.
- **`tcpdump`:** a packet capture tool.
- **State file:** `artifacts/tutorial-overlay-state.json`, which the provision script writes and the verify and clean-up scripts read.

## Why three checks

A ping proves layer 3 reachability. An `arping` proves that layer 2 frames cross between the hosts, which rules out a routing or masquerading side path. A capture on each host's underlay interface proves that the test traffic really crossed the tunnel and did not bypass it.

## Step 1: Add the VXLAN tunnels between the hosts

The cluster creation gives each host an empty OVS bridge `vxln`, with the overlay interface as its uplink. The interface has no address and the bridge has no tunnel ports, so hosts cannot yet exchange VXLAN packets. The script `setup-overlay-tunnels.sh` gives the bridge an address from the overlay subnet, sets the MAC address of its internal port to the MAC of the overlay interface (VPC drops frames from any other source MAC), and adds one VXLAN port per peer host with the key 5000. The script finds the hosts as `vme-bm-01` and `vme-bm-02` with the management addresses `10.10.0.4` and `10.10.0.5`, the addresses that the hosts received in step 14 of [part 2b of the build guide](build-2b-hosts-and-host-setup.md). It also needs `IC_API_KEY` and the rule that step 5 of part 1 adds to `vme-sg-overlay` (UDP 4789 from the group itself).

```bash
source .env
./scripts/setup-overlay-tunnels.sh
```

The script exits with 0 when the tunnels are in place and a ping across the hosts on the overlay addresses succeeds. Running it again on a correctly configured cluster changes nothing.

## Step 2: Register the overlay as a Morpheus Network

The `vxln` bridge exists on the hosts, but the Manager has no Network record bound to it, so the provisioning API cannot attach VMs. This step creates the record: type OVS Bridge (id 36), no VLAN, `bridgeName=vxln`.

```bash
./scripts/tutorial-overlay-network-create.sh
```

The script wraps `scripts/create-vm-network.sh` with `VME_BRIDGE_NAME=vxln`, the name `Tutorial Overlay`, the CIDR `192.168.50.0/24`, the gateway `192.168.50.1` and `--no-dhcp`. No router exists on the overlay; the Manager requires a gateway value on the record and does not use it for an overlay-only NIC. The underlying script handles two quirks of VME 8.1.2 for OVS Bridge records: a `PUT` after creation, so that the network appears in the provisioning wizard, and a poll until it does. Running the step again changes nothing once the record exists.

The Network `Tutorial Overlay` is in the Manager. If the script fails with "ComputeZonePool not found", the record needs `zonePool.id`, which the Manager creates when the cluster is registered. Check that the cluster is registered and that at least one discovered network refers to the pool.

## Step 3: Provision VM-A on host 1

The script creates the VM through `/api/instances` and pins it to host 1.

```bash
./scripts/tutorial-overlay-vm-provision.sh \
  --name vme-overlay-vm-01 --host vme-bm-01 --ip 192.168.50.10
```

The script looks up the Network `Tutorial Overlay`, the host (`vme-bm-01`, at its management address), the smallest active KVM service plan, the newest Ubuntu 24.04 stock-catalog image, the key pair `vme-key` and the shared datastore `vme-datastore`. It sends cloud-init user data that sets the `ubuntu` password from `VME_OVERLAY_TUTORIAL_PASS`, writes `/etc/netplan/60-overlay.yaml` with the static address (the file matches the first NIC with the glob `e*`, so `enp1s0` and `ens3` both work), enables `serial-getty@ttyS0` so `virsh console` shows a login prompt, and installs `iputils-arping` when it can. The request has one network interface on the overlay Network, `config.kvmHostId` for host 1 and `createUser: false`, because cloud-init manages the credentials. The script polls `/api/instances/{id}` until `status=running` and writes the state file.

The VM `vme-overlay-vm-01` reaches `status=running`. If an instance with the same name is already running, the script adds it to the state file and exits with code 0.

If the instance stays in `provisioning` past the boot timeout, read `.instance.statusMessage` in `/api/instances/{id}`. The usual causes are the image download (the first run with a stock-catalog image takes minutes), a KVM host out of memory and a datastore that is not mounted on the chosen host. Run the script again: it picks up the existing instance and keeps polling.

## Step 4: Provision VM-B on host 2

Run the same script with the second host and address.

```bash
./scripts/tutorial-overlay-vm-provision.sh \
  --name vme-overlay-vm-02 --host vme-bm-02 --ip 192.168.50.11
```

The VM `vme-overlay-vm-02` reaches `status=running` on host 2.

## Step 5: Verify the path between the VMs

The verify script runs the three checks and exits with a non-zero code if one fails.

```bash
./scripts/tutorial-overlay-verify.sh
```

The script reads the state file and finds the libvirt domain name of VM-A on host 1 with `virsh list --all --name`. It starts `tcpdump -i ${VME_OVERLAY_INTERFACE} -nn -c 200 'udp port 4789 or udp port 6081'` in the background on both hosts, writing to `/tmp/overlay-cap.txt` on each. It then connects to host 1 with `ssh -tt` and runs an `expect` script that opens `virsh console`, logs in as `ubuntu`, runs `ping -c 4` and `arping -c 4` against `192.168.50.11` and leaves the console with Ctrl+] (`\035`). It stops `tcpdump` on both hosts, copies the captures to `artifacts/overlay-cap-<host>.txt` and checks three conditions:

- `PING_EXIT=0` and at least one packet received.
- `ARPING_EXIT=0` and at least one reply line in the console transcript.
- At least one capture holds a VXLAN or Geneve packet from the test window.

On success the script prints one `[PASS]` line per check and a closing line:

```text
[PASS] ping vme-overlay-vm-01 -> 192.168.50.11  (4/4 received)
[PASS] arping vme-overlay-vm-01 -> 192.168.50.11  (4 reply line(s) seen)
[PASS] encap visible on vme-bm-02 <overlay-interface> (12 VXLAN/Geneve packets captured)
overlay tunnel verified — ping flowed through <overlay-interface> encap on cross-host path
```

A failed check prints `[FAIL]` with the exit code and counts. Four failures have known causes:

- **The ping passes and the capture check fails.** The two VMs are on the same host. The overlay crosses hosts only when the VMs are on different hosts, and traffic inside one host stays on `vxln`. The script stops earlier with a message when both VMs are on the same host. Check the instance's **Host** field under Provisioning in the Manager, or `host_name` for both VMs in the state file, then run the clean-up and provision again with different `--host` values.
- **`virsh console` shows no login prompt.** The serial console is not enabled yet: the cloud-init `runcmd` enables it on first boot, after the network is up. The kernel command line may also lack `console=ttyS0,115200`. The `expect` script sends a newline to wake the console. If it stays blank, open `virsh console <domain>` on the host by hand and run `dmesg | grep ttyS` in the guest.
- **`arping` reports "command not found".** The `apt-get install -y iputils-arping` in `runcmd` needs internet access, and the overlay may not have it. Bake `iputils-arping` into the image, or skip the arping check. The ping and the capture together still prove layer 2 reachability, because VXLAN carries layer 2 frames.
- **No `vxln` bridge on a host.** Add the host again with `scripts/add-hvm-host.sh`, and check that `create-hvm-cluster.sh` uses `VME_OVERLAY_INTERFACE=<overlay-interface>` (or your overlay NIC name) and that the NIC is present and up.

The overlay adds about 50 bytes of encapsulation. The script sets MTU 9000 on the `vxln` bridge, so full-size 1500-byte inner frames fit when the host's overlay NIC and VPC attachment also carry 9000, as the design intends. The 4-byte ICMP echoes in this test are far smaller than that, so the test did not check a full-size frame. Check one with `ping -M do -s 1472` from one VM to the other. If the underlay is only 1500, set the guest MTU to 1450 or lower in its netplan ethernet block instead.

## Step 6: Clean up

The clean-up script deletes both instances by ID, or by the name prefix `vme-overlay-vm-` when the state file is missing. It waits up to 180 seconds for them to leave `/api/instances`, deletes the `Tutorial Overlay` network record and removes the state file and the capture files.

```bash
./scripts/tutorial-overlay-cleanup.sh
```

Missing pieces are skipped, so the script can run again safely. All the scripts are idempotent against their own output, so the whole sequence can run twice in a row:

```bash
source .env
./scripts/setup-overlay-tunnels.sh
./scripts/tutorial-overlay-network-create.sh
./scripts/tutorial-overlay-vm-provision.sh --name vme-overlay-vm-01 --host vme-bm-01 --ip 192.168.50.10
./scripts/tutorial-overlay-vm-provision.sh --name vme-overlay-vm-02 --host vme-bm-02 --ip 192.168.50.11
./scripts/tutorial-overlay-verify.sh
./scripts/tutorial-overlay-cleanup.sh
```

## Next steps

Step 6 removed the VMs and the network record. The overlay bridge `vxln` stays on the hosts.

- [VM networking on HVM and IBM Cloud VPC](network.md) describes the network types a VM can use.

## Where these come from

- The behaviour of each step comes from the scripts `scripts/tutorial-overlay-*.sh` and `scripts/create-vm-network.sh`.
- VXLAN, RFC 7348: [https://www.rfc-editor.org/rfc/rfc7348](https://www.rfc-editor.org/rfc/rfc7348)
- Geneve, RFC 8926: [https://www.rfc-editor.org/rfc/rfc8926](https://www.rfc-editor.org/rfc/rfc8926)

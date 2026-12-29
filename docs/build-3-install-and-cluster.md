# Install Morpheus VME and create its cluster, part 3

Install the VME packages and Manager, create the HVM cluster, register storage and networks, add a guest image and run a smoke test, in steps 21 to 29.

![Part 3: the VME install, cluster and first VM. Flow: VME Manager VM to HVM cluster (step 25) (manages); OVS router to VM networks (carries); Guest image in to Smoke-test VM (boots from); Smoke-test VM to VM networks (attached to). Numbered items: 1-2, VME install and Manager setup; 3-6, Cluster, datastore, router, buckets; 7-9, Networks, image, first VM.](../images/build-3.drawio.svg)

[Download the diagram](../images/build-3.drawio.svg) to open and edit it in draw.io. Bold labels are the resources this part creates. Layout file: [build-3.json](../diagrams/pages/build-3.json).

- 1-2: VME packages, Manager VM and Manager setup (steps 21 to 24)
- 3-6: HVM cluster, NFS datastore, OVS router and storage buckets (steps 25 to 27)
- 7-9: VM networks, guest image and smoke-test VM (steps 28 and 29)


## Before you begin

This is part 3 of the [build guide](build.md). Finish [Build logging, hosts and storage for Morpheus VME, part 2](build-2-observability-hosts-and-storage.md) first. The commands use the `VME_*` variables from [part 1](build-1-vpc-network-and-dns.md); set them again in each new shell.

## Terms used in this page

The terms of the build guide are defined on [the build guide index](build.md#terms-used-in-this-tutorial). Terms specific to this part:

- **HVM cluster:** the group of hosts that the Manager schedules VMs on.
- **Datastore:** a Manager record that points a cluster at storage. Here it is the NFS mount on every host.
- **OVS router:** the Manager record that ties VM networks to the cluster's Open vSwitch bridge.
- **Guest image:** the disk image that a new VM boots from.

## Step 21: Give the Manager VM its own VPC address and management bridge

The Manager VM gets its own VPC endpoint through a VLAN child attachment on `pci1-mgmt` with VLAN 10. The child has its own VNI, its own MAC address and the reserved IP `10.10.0.20`. With `--allow-to-float true` the same attachment can move between the two hosts when the Manager live-migrates. The parent attachment needs VLAN 10 in `allowed_vlans`, or VPC drops the tagged frames. The Manager VM is a libvirt domain with an automatic MAC address (`52:54:00:...`). The VLAN child attachment forwards frames on the VLAN tag and the IP address without requiring that MAC to equal the VNI's MAC, and the VM stayed reachable with spoofing off on both parent and child. The VM's domain XML therefore needs no change. If a later VPC release enforces the MAC, set `<mac address="${CHILD_VNI_MAC}"/>` in `virsh dumpxml vme-mgr-01` before the first start.

```bash
# Pre-reqs assumed present: vme-mgr-mgmt-rip on vme-subnet-mgmt at 10.10.0.20,
# vme-sg-mgmt, both vme-bm-0N parent pci1-mgmt attachments existing.

VME_VLAN_MGR=10

# 1. Allow VLAN 10 on each host's parent pci1-mgmt. Live update — no BM stop required.
for i in $(seq 1 ${VME_BM_COUNT:-2}); do
  HOST_NAME=$(printf "%s-bm-%02d" "${VME_PREFIX}" "$i")
  ibmcloud is bare-metal-server-network-attachment-update \
    "${HOST_NAME}" pci1-mgmt --allowed-vlans "${VME_VLAN_MGR}"
done

# 2. Resolve IDs for the child create
VME_SUBNET_MGMT_ID=$(ibmcloud is subnets --output JSON   | jq -r '.[] | select(.name=="vme-subnet-mgmt") | .id')
VME_SG_MGMT_ID=$(   ibmcloud is security-groups --output JSON | jq -r '.[] | select(.name=="vme-sg-mgmt")     | .id')
VME_MGR_RIP_ID=$(   ibmcloud is subnet-reserved-ips "${VME_SUBNET_MGMT_ID}" --output JSON | \
                    jq -r '.[] | select(.name=="vme-mgr-mgmt-rip") | .id')

# 3. Create the VLAN child attachment on vme-bm-01 (Manager's initial home).
#    allow_to_float=true lets VPC move it to a peer if the VM live-migrates.
#    allow_ip_spoofing=false keeps the child strict; relying on tag+IP delivery.
ibmcloud is bare-metal-server-network-attachment-create vme-bm-01 \
  --interface-type vlan \
  --vlan "${VME_VLAN_MGR}" \
  --vni-subnet     "${VME_SUBNET_MGMT_ID}" \
  --vni-ais        false \
  --vni-ein        true \
  --vni-auto-delete false \
  --vni-rip        "${VME_MGR_RIP_ID}" \
  --vni-name       "${VME_PREFIX}-mgr-pci1-vni" \
  --vni-sgs        "${VME_SG_MGMT_ID}" \
  --allow-to-float true \
  --name           pci1-mgmt-vlan${VME_VLAN_MGR}-mgr

# Capture the child VNI's MAC for reference (informational only — VM does not need to match it today)
CHILD_VNI_ID=$(ibmcloud is bare-metal-server-network-attachments vme-bm-01 --output JSON | \
  jq -r '.[] | select(.name=="pci1-mgmt-vlan'"${VME_VLAN_MGR}"'-mgr") | .virtual_network_interface.id')
CHILD_VNI_MAC=$(ibmcloud is virtual-network-interface "${CHILD_VNI_ID}" --output JSON | jq -r '.mac_address')
echo "Manager VLAN child VNI MAC (informational): ${CHILD_VNI_MAC}"
```


The VM plugs into an OVS bridge named `mgmt`. Its uplink is a Linux VLAN sub-interface tagged 10, so frames leave as 802.1Q frames on the parent interface and VPC matches the tag to the child VNI. The host's own address stays on the untagged parent, so both traffic types share the physical port. Do this on both hosts, because the Manager can run on either.

```bash
# Per host, root via SSH:
VLAN=10                                      # match VME_VLAN_MGR above
PARENT_IF=$(ip -br addr | awk '$3 ~ /^10\.10\.0\./ {print $1; exit}')   # whichever enp* carries mgmt IP

# Linux VLAN sub-interface — untagged parent stays unaffected
ip link add link "${PARENT_IF}" name "${PARENT_IF}.${VLAN}" type vlan id "${VLAN}" 2>/dev/null || true
ip link set "${PARENT_IF}.${VLAN}" up

# OVS bridge mgmt — bridge name is what hpe-vm's -i flag expects
ovs-vsctl --may-exist add-br mgmt
ovs-vsctl --may-exist add-port mgmt "${PARENT_IF}.${VLAN}"
ip link set mgmt up

# Verify
ovs-vsctl show
ip -br addr | grep "${PARENT_IF}"        # mgmt IP must still be on the untagged parent
```


The runtime commands do not survive a reboot. Add a netplan file so that the VLAN and the bridge return after a reboot. Apply it first on the host without the Manager (`vme-bm-02`), so a mistake cannot take the Manager down. If something goes wrong, `rm /etc/netplan/62-vme-mgmt-vlan.yaml && netplan apply` reverts it, and the runtime state stays until the next reboot.

```bash
# Per host, root via SSH:
PARENT_IF=$(ip -br addr | awk '$3 ~ /^10\.10\.0\./ {print $1; exit}')
cat > /etc/netplan/62-vme-mgmt-vlan.yaml <<EOF
# Additive overlay — declares the VLAN 10 sub-interface and the OVS mgmt bridge
# that the VME Manager VM plugs into. The host's own mgmt IP stays on the
# untagged parent (managed by 01-base.yaml) and is untouched here.
network:
  version: 2
  vlans:
    ${PARENT_IF}.10:
      id: 10
      link: ${PARENT_IF}
  openvswitch: {}
  bridges:
    mgmt:
      interfaces: [${PARENT_IF}.10]
      openvswitch: {}
EOF
chmod 600 /etc/netplan/62-vme-mgmt-vlan.yaml

netplan generate    # validate syntax (the "Cannot find unique matching interface" notice on apply is benign)
netplan apply

# Verify: vlan + bridge under systemd-networkd, both 'configured'
networkctl --no-pager | grep -E "${PARENT_IF}\.10|mgmt "
ls /run/systemd/network/ | grep -E "vlan|mgmt|netplan-${PARENT_IF}"
```


`networkctl` shows the VLAN and the bridge as `configured`. The notice "Cannot find unique matching interface" is harmless.

## Step 22: Copy the ISO and install the HPE VM package

Copy the 7 GB ISO to `vme-bm-01`. That host installs from it and serves the package to the other host. Over a VPN the copy takes 10 to 20 minutes at about 70 MB a minute, so run it in the background. Mount the ISO at `/mnt/cd`.

```bash
# Operator workstation. VME_BM01_MGMT_IP and VME_BM02_MGMT_IP are the management
# addresses of the hosts that step 16 in part 2b set.
scp -i ~/.ssh/vme_ed25519 "${VME_ISO_PATH}" root@${VME_BM01_MGMT_IP}:/root/vme.iso

# vme-bm-01: mount the ISO at /mnt/cd (the path the README assumes)
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} '
  mkdir -p /mnt/cd
  mount -o loop,ro /root/vme.iso /mnt/cd
  ls /mnt/cd
'
# Expect: hpe-vm_*.deb, hpe-vm-essentials-*.qcow2.gz, README, SHA256.txt
# Capture the discovered filenames for later steps
VME_DEB_NAME=$(ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} 'find /mnt/cd -maxdepth 2 -name "hpe-vm*.deb" -printf "%f\n" | head -1')
VME_QCOW2_GZ_NAME=$(ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} 'find /mnt/cd -maxdepth 2 -name "*.qcow2.gz" -printf "%f\n" | head -1')
```


The ISO holds `hpe-vm_*.deb`, `hpe-vm-essentials-*.qcow2.gz`, a README and `SHA256.txt`. Install the package with `apt install -f`, not `dpkg -i`, so that dependencies resolve.

```bash
# vme-bm-01: install from the mounted ISO
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} \
  "apt install -f -y /mnt/cd/${VME_DEB_NAME}"

# vme-bm-02: stream just the .deb from vme-bm-01's mounted ISO through the workstation, then install
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} "cat /mnt/cd/${VME_DEB_NAME}" | \
  ssh -i ~/.ssh/vme_ed25519 root@${VME_BM02_MGMT_IP} "cat > /root/${VME_DEB_NAME}"
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM02_MGMT_IP} \
  "apt install -f -y /root/${VME_DEB_NAME}"
```


The package installs KVM, QEMU, libvirt and OVS, plus the `hpe-vm` command. `hpe-vm` is a command-line tool and has no systemd unit. Verify on each host.

```bash
hpe-vm --help | head -2          # confirms /usr/bin/hpe-vm installed
systemctl is-active libvirtd     # active
dpkg -l hpe-vm                   # version pin
```


## Step 23: Deploy the Manager VM

The install runs unattended, because `hpe-vm` accepts all fields of its interactive screen as flags. HPE staff gave the flag syntax in the community thread [Unattended installation of HPE VM Essentials Manager](https://community.hpe.com/t5/hpe-morpheus-vm-essentials/unattended-installation-of-hpe-vm-essentials-manager/m-p/7241060), written against VME 8.0.4. The flag list is not in the HPE documentation. Capture `hpe-vm --help` on the host to see the flags of your version.

```bash
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} 'hpe-vm --help' \
  | tee hpe-vm-help.txt
```


| Flag | Meaning | Value for this build |
|---|---|---|
| `--install` | Non-interactive install mode | none |
| `-a` | Manager VM static IP | `${VME_MGR_IP}` (10.10.0.20) |
| `-n` | Netmask | `${VME_MGR_NETMASK}` (255.255.255.0) |
| `-g` | Gateway | `${VME_MGR_GATEWAY}` (10.10.0.1) |
| `-D` | DNS, comma-separated | the addresses of `vme-vpc-resolver` from step 8 in part 1, typically `10.10.0.6,10.10.20.7`. The default private resolvers `161.26.0.7` and `.8` do not follow forwarding rules, so the Manager could not resolve Classic zones such as `<classic-zone>`. |
| `-H` | Manager hostname | `${VME_MGR_HOSTNAME}` (vme-mgr-01) |
| `-P` | Admin password | `${VME_MGR_ADMIN_PASS}` |
| `-q` | qcow2 URI | `file:///root/vme-mgr.qcow2` |
| `-u` | Manager appliance URL | `https://${VME_MGR_IP}` |
| `-U` | Admin user created inside the VM | `admin`. `hpe-vm` rejects `root` with `ERROR: Username 'root' is not allowed`. |
| `-i` | Host OVS bridge for the VM's management interface | `mgmt`, the bridge from step 21. It is not a physical interface. |
| `-c`, `-v` | Compute bridge and VLAN list | not used. The host-add agent creates the workload bridge `cmpt` in step 25. |
| `-d` | Debug output | not used |
| `-s` | Manager size: `S` (12 GB, 2 vCPU), `M` (16 GB, 4 vCPU), `L` (32 GB, 4 vCPU) | `L`. The default is `S`. On `mx2-metal-96x768`, `L` leaves headroom for plugins such as vCenter and NSX. |

Unpack the appliance image first, because the behaviour of `-q` with a `.qcow2.gz` file is not documented. The boot disk has room for the 10 to 15 GB image.

```bash
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} "
  gunzip -k -c /mnt/cd/${VME_QCOW2_GZ_NAME} > /root/vme-mgr.qcow2
  qemu-img info /root/vme-mgr.qcow2 | head -4
  # Expect: file format qcow2, virtual size 100 GiB
"
```


`qemu-img info` shows `file format: qcow2` and a virtual size of 100 GiB.

The Ubuntu images on IBM Cloud have no `AcceptEnv` line in `sshd_config`, so `SendEnv` does not pass the password. Write a one-shot install script with mode 0600 on the host, run it, and delete it. The password shows in `ps` only during the install and is readable by anyone with concurrent root access on `vme-bm-01`. Change it in the Manager after the first sign-in.

```bash
# Operator workstation — with VME_MGR_ADMIN_PASS set in the shell, source .env and write a
# one-shot install script to vme-bm-01 with the password baked in. Script is
# 0600, lives in /root, and is deleted immediately after the install completes.
set -a; source .env; set +a

# Re-discover the vme-vpc-resolver IPs in case step 8 in part 1 was run in a different
# shell session. The -D flag below requires this to be populated.
export VME_DNS_GUID=$(ibmcloud resource service-instance vme-dns --output JSON | jq -r '.[0].guid')
export VME_VPC_RESOLVER_ID=$(ibmcloud dns custom-resolvers -i "${VME_DNS_GUID}" --output JSON \
  | jq -r '.[] | select(.name=="'"${VME_PREFIX}"'-vpc-resolver") | .id')
export VME_VPC_RESOLVER_IPS=$(ibmcloud dns custom-resolver "${VME_VPC_RESOLVER_ID}" \
  -i "${VME_DNS_GUID}" --output JSON | jq -r '[.locations[].dns_server_ip] | join(",")')
echo "Using DNS resolver IPs for Manager install: ${VME_VPC_RESOLVER_IPS}"

ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} 'umask 077; cat > /root/.vme-install.sh' <<INSTALL
#!/usr/bin/env bash
set -euo pipefail
exec hpe-vm --install \
  -a 10.10.0.20 \
  -n 255.255.255.0 \
  -g 10.10.0.1 \
  -D ${VME_VPC_RESOLVER_IPS} \
  -H vme-mgr-01 \
  -P '${VME_MGR_ADMIN_PASS}' \
  -q file:///root/vme-mgr.qcow2 \
  -u https://10.10.0.20 \
  -U admin \
  -i mgmt \
  -s L
INSTALL

ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} 'chmod 600 /root/.vme-install.sh'

# Run + cleanup. Returns hpe-vm's exit code. Prints "Installation Complete" + the
# appliance URL on success after ~15-20 minutes (qcow boot + cloud-init).
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} \
  'bash /root/.vme-install.sh 2>&1; RC=$?; rm -f /root/.vme-install.sh; exit $RC'
```


The install prints "Installation Complete" and the appliance URL after 15 to 20 minutes (qcow2 boot and cloud-init). Then wait for the web tier.

```bash
# Operator workstation
for i in $(seq 1 60); do
  CODE=$(curl -ks -o /dev/null -w '%{http_code}' "https://${VME_MGR_IP}/")
  echo "[$(date +%H:%M:%S) attempt ${i}] HTTPS ${CODE}"
  [[ "${CODE}" == "200" || "${CODE}" == "302" ]] && break
  sleep 30
done
```


The loop ends on an HTTP status of 200 or 302.

### Add key-based SSH and read-only log access on the Manager

`hpe-vm --install` creates `admin` with password login only. The API and console show only the last line of an error such as `Error running vm`; the real stack trace is in `/var/log/morpheus/morpheus-ui/current`. Copy your public key to the Manager and allow `tail`, `grep`, `less` and `cat` through `sudo` without a password, so diagnostics need no general root access. The one-time `sudo -S` puts the password on a command line for a moment. Do not put it in a script you run again, or in shell history.

```bash
# Operator workstation — one-time setup. Requires sshpass for the initial pwd-based copy.
command -v sshpass >/dev/null || { echo "install sshpass (brew install hudochenkov/sshpass/sshpass)"; exit 1; }
: "${VME_MGR_ADMIN_PASS:?run: read -s -p 'VME admin password: ' VME_MGR_ADMIN_PASS; export VME_MGR_ADMIN_PASS}"

# 1. Copy the operator's public key into admin@10.10.0.20:~/.ssh/authorized_keys
sshpass -p "${VME_MGR_ADMIN_PASS}" \
  ssh-copy-id -i ~/.ssh/vme_ed25519.pub \
    -o StrictHostKeyChecking=no -o PreferredAuthentications=password \
    admin@"${VME_MGR_IP}"

# 2. Drop a scoped NOPASSWD sudoers rule for read-only log inspection.
#    Narrow to tail/grep/less/cat so a script error can't escalate to write access.
ssh -i ~/.ssh/vme_ed25519 admin@"${VME_MGR_IP}" \
  "echo '${VME_MGR_ADMIN_PASS}' | sudo -S bash -c \"
     printf 'admin ALL=(ALL) NOPASSWD: /usr/bin/tail, /usr/bin/grep, /usr/bin/less, /usr/bin/cat\\n' > /etc/sudoers.d/admin-readlogs
     chmod 0440 /etc/sudoers.d/admin-readlogs
     visudo -c -f /etc/sudoers.d/admin-readlogs
   \""

# 3. Verify both work
ssh -i ~/.ssh/vme_ed25519 admin@"${VME_MGR_IP}" \
  'whoami; sudo -n /usr/bin/tail -1 /var/log/morpheus/morpheus-ui/current 2>&1 | head -2'
# Expect: admin / a single log line (not "password required")
```


The check prints `admin` and one log line, and no password prompt.

## Step 24: Sign in to the Manager and install a certificate with the right names

With the VPN, open `https://10.10.0.20` directly. Without it, tunnel through the floating IP of `vme-bm-01` and open `https://localhost:8443`.

```bash
ssh -i ~/.ssh/vme_ed25519 -L 8443:${VME_MGR_IP}:443 root@${VME_BM01_FIP}
# Then browse to https://localhost:8443
```


The browser shows a certificate warning for the self-signed certificate. Then complete the first-run set-up:

1. Accept the EULA.
2. Create the master tenant and the admin user.
3. Set the appliance name and URL to the host name, `https://vme-mgr-01.vme.lab`. The URL is written into install scripts and callback URLs for the HVM agents, which resolve it through private DNS. An IP address here ties the Manager's identity to one address and is harder to rebuild.
4. Leave the licence field empty to activate the 60-day, 6-socket trial licence.
5. Complete the set-up.

The certificate that `hpe-vm --install` creates names only the IP address (`CN=10.10.0.20`), because the install gets the IP through `-a`. A browser or agent that uses `vme-mgr-01.vme.lab` gets a name mismatch. Create a self-signed certificate that lists the host name, the short name and the IP as subject alternative names.

```bash
mkdir -p ~/vme-artifacts/certs
cd       ~/vme-artifacts/certs

openssl req -x509 -newkey rsa:4096 -nodes \
  -keyout vme-mgr-01.key \
  -out    vme-mgr-01.crt \
  -days   730 \
  -subj   "/C=GB/O=VME Lab/CN=vme-mgr-01.vme.lab" \
  -addext "subjectAltName=DNS:vme-mgr-01.vme.lab,DNS:vme-mgr-01,IP:10.10.0.20"

chmod 600 vme-mgr-01.key vme-mgr-01.crt

# Sanity-check the SAN list
openssl x509 -in vme-mgr-01.crt -noout -subject -ext subjectAltName -dates
```


`openssl x509` prints the subject and three names. Upload it in the Manager console:

1. Open **Administration > Settings > Web**, section **SSL Configuration**.
2. Paste `vme-mgr-01.crt` into **SSL Certificate** and `vme-mgr-01.key` into **SSL Key File**.
3. Leave **SSL Key Password** empty, because `-nodes` left the key unencrypted.
4. Click **SAVE**.

The web tier restarts and is unavailable for 30 to 60 seconds. Use the console route and not SSH: the certificate paths on the appliance (`/var/opt/morpheus/...` or `/etc/morpheus/...`) differ between versions, and the console is stable across them.

```bash
echo "" | openssl s_client -servername vme-mgr-01.vme.lab -connect 10.10.0.20:443 2>/dev/null | \
  openssl x509 -noout -subject -ext subjectAltName -dates
# Expect: subject CN=vme-mgr-01.vme.lab, SAN includes both DNS and IP
```


The command prints the subject `CN=vme-mgr-01.vme.lab` with both the DNS names and the IP among the names. To use the host name from your browser, add it to `/etc/hosts`. The browser still warns about an untrusted issuer until you import `vme-mgr-01.crt`.

```bash
# /etc/hosts entry on the operator workstation
sudo sh -c 'echo "10.10.0.20  vme-mgr-01.vme.lab vme-mgr-01" >> /etc/hosts'
```


The agent install script on each host fetches a payload from `https://vme-mgr-01.vme.lab/...`. With a self-signed certificate its `curl` call needs `-k` (the Morpheus default install scripts use it), or the file `vme-mgr-01.crt` in `/etc/ssl/certs/` on each host followed by `update-ca-certificates`. A production build uses a certificate from a certificate authority, uploaded the same way with the chain bundle.


## Step 25: Create the HVM cluster and add the hosts

One script, two phases, both bearer-token REST calls to the Manager. Phase 1 creates the cluster record (`POST /api/clusters`). Phase 2 adds each host (`POST /api/clusters/{id}/servers`). Download [`create-hvm-cluster.sh`](../scripts/create-hvm-cluster.sh) from this page and keep it in the `scripts` folder next to your `.env` file. The script holds default interface names and host addresses from its author's hosts, so set your own first. Use the names that step 17 in part 2b found (`MGMT_IF`, `WKLD_IF` and `OVL_IF`) and the last octet of the management address of `vme-bm-01`. The script expects the management addresses of the hosts to be consecutive, for example `.4` and `.5`.

```bash
export VME_MGMT_IFACE="<management interface of the hosts>"
export VME_COMPUTE_INTERFACE="<workload interface of the hosts>"
export VME_OVERLAY_INTERFACE="<overlay interface of the hosts>"
export VME_FIRST_HOST_OCTET=4     # last octet of the management address of vme-bm-01
```

The script reads `VME_MGR_IP`, `VME_MGR_ADMIN_PASS` and the other `VME_*` values from the shell (load `.env` with `set -a; source .env; set +a`), and `VME_UI_ADMIN_USER`, which defaults to `admin`. The script signs in with the OAuth password grant, looks up the IDs it needs (cluster type `mvm-cluster`, layout `mvm-1.2-ubuntu-24.04-std-morpheus-amd64`, cloud, group, service plan and server type), uploads your SSH key (`~/.ssh/vme_ed25519` by default) and binds the group to the cloud.

```bash
scripts/create-hvm-cluster.sh
```


The cluster page lists both hosts, and `provisionComplete` becomes `true`. Each host passes through `provisionResources`, `provisionFinalize`, `executeScript` and `finalizeHost` over 5 to 10 minutes, while Morpheus installs its agent and configures the libvirt and OVS bridges. Running the script again on an existing cluster name exits with 0, and the group-to-cloud binding is additive.

What the script gets right, and what goes wrong if you call the API by hand:

- **Bind the group to the cloud.** `POST /api/clusters` with `cluster.group.id` and `cluster.cloud.id` registers the cluster in that group and cloud but does not write the group-zone association on the group (`PUT /api/groups/{id}/update-zones`). Without it, the provisioning wizard greys out every instance type for users in the group, although the cluster and library look healthy.
- **Add hosts in a second call.** `cluster.server.sshHosts` in the Morpheus API example for `POST /api/clusters` is silently dropped on Morpheus 8.x. The call returns 200 with a cluster ID, `sshHosts` reads back `null`, no `serverProvision` process is queued, and the cluster stays at `provisionComplete=false` and `hostsCount=0` with no error. Use `POST /api/clusters/{id}/servers` once per host, with `serverType.id` 18 for NFS-backed clusters (17 for HCI with Ceph), `sshHost` as a single IP and the same `network`, `domain`, `config` and `serverGroup` blocks.
- **Set `network.name`** in both phases to the management interface name (`VME_MGMT_IFACE`, the same on both hosts). Without it the API returns HTTP 400 with `"Failed to verify connectivity to hosts"`.
- **Keep the netplan keys equal to the OS device names**, as in step 17 in part 2b, or `build-ovs.py` stops with `KeyError: None`.
- **Set `cluster.server.serverGroup.applianceUrlProxyBypass` to `"on"`.** The agent on each host then bypasses any HTTP proxy when it calls the Manager. The hosts and the Manager are in the same VPC, so a proxy in the path would be wrong.
- **Clean a failed attempt on each host.** If an earlier attempt left the package `morpheus-ws-node` installed but the `morpheus-node` user deleted, the next host-add fails at `provisionFinalize` with "Failed to install morpheus agent". Run the purge in "Reset a host's Morpheus agent" in the recovery section and run the script again.

## Step 26: Register the shared NFS datastore

VME models HVM storage as libvirt directory pools (`datastoreType.code = "libvirt-dir"`). It does not model NFS: the hosts mount the share through fstab (step 18 in part 2b), and Morpheus registers a directory pool for the mount point. When each host's agent comes up in step 25, it registers three pools under `/var/morpheus/kvm/`, each on the host's boot disk (about 928 GB on `mx2-metal-96x768`):

| Name | Path | Used for |
|---|---|---|
| `local` | `/var/morpheus/kvm/local` | General-purpose VM disks |
| `morpheus-cloud-init` | `/var/morpheus/kvm/cloud-init` | Cloud-init ISO images |
| `morpheus-images` | `/var/morpheus/kvm/images` | Base qcow2 files for cloning |

Live migration needs a datastore that every host sees, so register the share as a cluster-wide pool. Keep it separate from `morpheus-images`, so that image syncs and VM disks do not interfere and you can resize or replace the share on its own. Download [`register-datastore.sh`](../scripts/register-datastore.sh) and [`healthcheck.sh`](../scripts/healthcheck.sh) from this page into the `scripts` folder. The defaults of `register-datastore.sh` match this build (`vme-datastore` at `/mnt/vme-datastore`). Set the variables to register more shared pools.

```bash
scripts/register-datastore.sh
```


Register at cluster scope only. `POST /api/zones/{cloud_id}/datastores` accepts the body but produces a record that `/api/clusters/{id}/datastores` does not show. On Morpheus 8.1, a zone-scope datastore cannot be removed: `DELETE /infrastructure/storage/data-stores/{id}` returns `success: true` with HTTP 200 and the record stays, even with `?force=true`. The UI's "NFS Pool" type (`libvirt-netfs-nfs`) registers only at zone scope and has the same problem, so use the cluster-scope `libvirt-dir` pool and describe the share in its description field. The required fields are `name`, `datastoreType: { code: "libvirt-dir" }` and `config.targetPath`. The response carries an `executionId` for the background job that scans the path on each host, and `online: true` follows in under 30 seconds for an empty share. Check:

```bash
scripts/healthcheck.sh | grep -i datastore
```


Four datastores are online: the three local pools and `vme-datastore` at 2 TB.

### Check the OVS router

When the host-add agent runs in step 25, it creates a `Compute` network router of type `openVSwitch` on the cluster, with a location for each host. You run no router script. Check that it exists.

```bash
source .env
TOKEN=$(curl -sSk -X POST \
  --data-urlencode grant_type=password --data-urlencode scope=write \
  --data-urlencode client_id=morph-api \
  --data-urlencode username=${VME_UI_ADMIN_USER} \
  --data-urlencode password=${VME_MGR_ADMIN_PASS} \
  https://${VME_MGR_IP}/oauth/token | jq -r .access_token)
curl -sSk -H "Authorization: Bearer ${TOKEN}" \
  https://${VME_MGR_IP}/api/networks/routers | \
  jq '.networkRouters[]? | select(.type.code=="openVSwitch")
       | {id, name, status, locations: (.locations|length)}'
```


The output shows `status: "ok"`, name `Compute` and `locations: 2`. The networks that the agent creates (`Compute VLAN N`, type `ovsPortGroup`) refer to the ID of the cluster's compute zone pool and not to the router ID. `/api/network-router-types` lists one creatable type for HVM, `openVSwitch` (`VM Network (OVS)`). The router type also has an overlay mode (`config.isOverlay=true`) that is not functional at the router-create endpoint: the POST succeeds, the status turns to `failed` within seconds and the agent does nothing. The overlay between hosts comes from the fifth attachment: the agent creates the OVS bridge `vxln` from `server.config.overlayInterfaceName` at cluster creation.

## Step 27: Register the Object Storage buckets in Morpheus

Register each of the three buckets from step 12 in part 2 as a Morpheus storage bucket, so the Manager can use them for images and backups. The script uses the direct Object Storage endpoint. The private endpoint times out from the VPC unless Cloud Service Endpoint routing is enabled on the VPC's default routing table, and the public endpoint works only through the public gateway and the internet.

| Endpoint | Address | Status |
|---|---|---|
| Direct | `s3.direct.eu-de.cloud-object-storage.appdomain.cloud` | Works, over the IBM Cloud backbone with no extra setup |
| Private | `s3.private.eu-de.cloud-object-storage.appdomain.cloud` | Times out until Cloud Service Endpoint routing is enabled |
| Public | `s3.eu-de.cloud-object-storage.appdomain.cloud` | Works through the public gateway; use it from a laptop |

Download [`register-storage-bucket.sh`](../scripts/register-storage-bucket.sh) from this page into the `scripts` folder. Run the script once per bucket.

```bash
set -a; source .env; set +a

scripts/register-storage-bucket.sh \
  --name vme-cos-images \
  --bucket "${VME_COS_IMAGES_BUCKET}" \
  --role images

scripts/register-storage-bucket.sh \
  --name vme-cos-backups-vm \
  --bucket "${VME_COS_BACKUPS_VM_BUCKET}" \
  --role vm-backups

scripts/register-storage-bucket.sh \
  --name vme-cos-backups-mgr \
  --bucket "${VME_COS_BACKUPS_MGR_BUCKET}" \
  --role mgr-backups
```


The `--role` sets the defaults of the bucket. Morpheus allows only one bucket as each kind of default, so running the three in this order replaces earlier defaults.

| Role | Default backup target | Default deployment target | Default virtual image target | Use |
|---|---|---|---|---|
| `images` | off | on | on | Library virtual images and deployment artifacts |
| `vm-backups` | on | off | off | Instance backups |
| `mgr-backups` | off | off | off | Reserved for a Manager VM appliance backup job; Morpheus does not target it |

The script finds existing records by name through `/api/storage-buckets` and updates them, so it is safe to run again after a partial failure, an HMAC key rotation, or to change role flags. In the console, **Infrastructure > Storage > Buckets** lists three green rows with the default chips. The API shows the same.

```bash
curl -sSk -H "Authorization: Bearer $(curl -sSk -X POST \
  --data-urlencode grant_type=password --data-urlencode scope=write \
  --data-urlencode client_id=morph-api \
  --data-urlencode username=${VME_UI_ADMIN_USER} \
  --data-urlencode password=${VME_MGR_ADMIN_PASS} \
  https://${VME_MGR_IP}/oauth/token | jq -r .access_token)" \
  https://${VME_MGR_IP}/api/storage-buckets \
  | jq '.storageBuckets[] | {name, bucketName, defaultBackupTarget, defaultDeploymentTarget, defaultVirtualImageTarget}'
```


If the HMAC secret was ever exposed in a chat, screenshot or shared command, rotate it: `ibmcloud resource service-key-delete vme-cos-hmac -f`, remove the `VME_COS_HMAC_*` lines from `.env`, run `scripts/create-cos.sh` again and repeat this step.

## Step 28: Add a guest image and a service plan

The VME ISO has no guest images, but Morpheus has a built-in catalogue. Each catalogue entry has `systemImage: true` and looks empty in the API (`storageProvider: null`, `remoteUri: null`, `locations: []`). The KVM provisioning flow downloads the qcow2 on first use to `/var/morpheus/kvm/images/<uuid>` on the chosen host, visible as a `.tmp` file during the transfer, and later VMs on that host reuse it. The catalogue includes AlmaLinux 9 and 10, CentOS Stream 7 to 10, Debian 9 to 13, openSUSE 15.1, Oracle Linux 7 to 9, Rocky 8 to 10 and Ubuntu 14.04 to 24.04, plus Digital Ocean Marketplace variants. No Object Storage dependency and no download on your side are needed.

List the stock images.

```bash
source .env
TOKEN=$(curl -ks -X POST "https://${VME_MGR_IP}/oauth/token" \
  --data-urlencode grant_type=password --data-urlencode scope=write \
  --data-urlencode client_id=morph-api \
  --data-urlencode username=${VME_UI_ADMIN_USER} \
  --data-urlencode password=${VME_MGR_ADMIN_PASS} | jq -r '.access_token')

curl -ks -H "Authorization: Bearer ${TOKEN}" \
  "https://${VME_MGR_IP}/api/virtual-images?max=500&filterType=All" | \
  jq -r '.virtualImages[]? | select(.systemImage==true and .imageType=="qcow2")
         | "\(.id)\t\(.name)\t\(.osType.code // "?")"' | sort -k2
```

Provisioning in step 29 uses one of these images by its name. The provisioning script matches both user-uploaded images with `status: "Active"` and stock entries. The next sections add your own image and a service plan; step 29 provisions the first VM.

Use the next two routes only for operating systems the catalogue lacks (hardened internal baselines, specific point releases), for a Manager that cannot reach the catalogue source, or for images that must live in your own bucket. Both give a virtual image that the provisioning script treats the same.

### Pull an image from a URL into the images bucket

This needs the `vme-cos-images` bucket from step 27. Check with `curl -ks -H "Authorization: Bearer ${TOKEN}" "https://${VME_MGR_IP}/api/storage-buckets" | jq '.storageBuckets[] | {name, providerType, bucketName}'`. The Manager streams the download into the bucket. The commands create the image record, start the download and poll.

```bash
set -a; source .env; set +a

TOKEN=$(curl -ks -X POST "https://${VME_MGR_IP}/oauth/token" \
  --data-urlencode "grant_type=password" \
  --data-urlencode "scope=write" \
  --data-urlencode "client_id=morph-api" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" | jq -r '.access_token')

# 28a.1 — Look up the Ubuntu 24.04 OS-type id (option-list lookup, no admin perms needed)
OS_TYPE_ID=$(curl -ks -H "Authorization: Bearer ${TOKEN}" \
  "https://${VME_MGR_IP}/api/options/osTypes?max=500" \
  | jq -r '.data[] | select(.name == "ubuntu 24.04 64-bit") | .value')
echo "OS_TYPE_ID=${OS_TYPE_ID}"   # expect a small integer (e.g. 18)

# 28a.2 — Create the Virtual Image metadata. No file yet; status starts as Saving.
VI_ID=$(curl -ks -H "Authorization: Bearer ${TOKEN}" -H "Content-Type: application/json" \
  -X POST "https://${VME_MGR_IP}/api/virtual-images" \
  -d "{ \"virtualImage\": {
        \"name\": \"ubuntu-24.04-cloud\",
        \"imageType\": \"qcow2\",
        \"osType\": {\"id\": ${OS_TYPE_ID}},
        \"isCloudInit\": true,
        \"virtioSupported\": true,
        \"trialVersion\": false,
        \"isSysprep\": false
      } }" | jq -r '.virtualImage.id')
echo "VI_ID=${VI_ID}"

# 28a.3 — Trigger the Manager-side URL fetch. The Manager streams the upstream URL
# into the storage bucket registered for virtual-image artifacts.
UBUNTU_URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
curl -ks -H "Authorization: Bearer ${TOKEN}" \
  -X POST "https://${VME_MGR_IP}/api/virtual-images/${VI_ID}/upload?filename=ubuntu-24.04-cloud.qcow2&url=${UBUNTU_URL}" \
  | jq .
# Expect: {"success": true}

# 28a.4 — Poll until Active. ~600 MB image; on a 1 Gbps Manager egress this is < 2 minutes.
for i in $(seq 1 12); do
  STATUS=$(curl -ks -H "Authorization: Bearer ${TOKEN}" \
    "https://${VME_MGR_IP}/api/virtual-images/${VI_ID}" \
    | jq -r '.virtualImage.status')
  echo "[$(date +%H:%M:%S)] status=${STATUS}"
  case "${STATUS}" in Active|Failed) break ;; esac
  sleep 20
done
```


The image moves from Downloading to Active (a 600 MB image takes under 2 minutes on a 1 Gbps Manager). The Manager writes the key `morpheus-virtual-images/<vi-id>/ubuntu-24.04-cloud.qcow2` in the `vme-images-<suffix>` bucket. On VME 8.1.2 the API fields `size`, `locations` and `files` of a bucket-backed image stay `null` after the file arrives, although the console shows the size. Check the bucket itself, as in "Check the image".

### Copy an image to the NFS share (Manager has no internet access)

Use this when the Manager cannot reach the public internet. Download and verify the image on the workstation, copy it to the share through `vme-bm-01` (the share is mounted on every host), and register it in the console.

```bash
# 28b.1 — Download and verify on the operator workstation
mkdir -p ~/vme-artifacts/images
cd       ~/vme-artifacts/images

UBUNTU_IMG="noble-server-cloudimg-amd64.img"
UBUNTU_BASE="https://cloud-images.ubuntu.com/noble/current"

curl -fSLO "${UBUNTU_BASE}/${UBUNTU_IMG}"
curl -fSL  "${UBUNTU_BASE}/SHA256SUMS" -o SHA256SUMS

grep " \*${UBUNTU_IMG}\$\| ${UBUNTU_IMG}\$" SHA256SUMS | sha256sum -c -
# Expect: noble-server-cloudimg-amd64.img: OK

# 28b.2 — Place on the NFS datastore via vme-bm-01.
# The NFS share at /mnt/vme-datastore is mounted on every HVM host (step 18 in part 2b),
# so writing it via one host makes it visible cluster-wide.
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} 'mkdir -p /mnt/vme-datastore/images'
scp -i ~/.ssh/vme_ed25519 \
    ~/vme-artifacts/images/noble-server-cloudimg-amd64.img \
    root@${VME_BM01_MGMT_IP}:/mnt/vme-datastore/images/ubuntu-24.04-cloud.qcow2
ssh -i ~/.ssh/vme_ed25519 root@${VME_BM01_MGMT_IP} \
    'ls -lh /mnt/vme-datastore/images/ubuntu-24.04-cloud.qcow2'
```


The check prints `noble-server-cloudimg-amd64.img: OK`. Ubuntu cloud images are qcow2 inside, whatever extension Ubuntu publishes, so the copy is renamed to `.qcow2`. Register the image in the console:

1. Open **Library > Virtual Images > + ADD**.
2. Set **Type** to `KVM (QCOW2)`, **Name** to `ubuntu-24.04-cloud` and **OS Type** to `Ubuntu 24.04 64-bit`.
3. Set **Image Source** to `Datastore`, **Datastore** to `vme-datastore` and **File** to `/images/ubuntu-24.04-cloud.qcow2`.
4. Turn **Cloud-Init Enabled** on. Without it Morpheus does not inject the SSH key, host name or first-boot network configuration, and the VM has no way to sign in.
5. Leave **Install Agent** off. The guest agent allows in-guest scripting from the Manager and can be turned on later.
6. Save.

The console labels follow Morpheus 8.0.x. If yours differ in wording, match on function.

### Create a service plan

A service plan sets the size. Create one for the lab: open **Provisioning > Plans > + ADD**, set **Provision Type** to `HVM`, **Name** to `vme-lab-small`, **Memory** to 4 GB, **CPU** to 2 and **Storage** to 40 GB, and save. A second plan `vme-lab-medium` (8 GB, 4 vCPU, 80 GB) is optional.

### Add a layout for an image that is not in the catalogue

Skip this for stock images. VME ships HVM layouts for its catalogue: layout `ubuntu-24.04-qcow` (id 247) binds the instance type `Ubuntu` (id 1) and works for any Ubuntu 24.04 image, stock or uploaded, and `centos-kvm-9-stream` (id 79) binds `centos` (id 33). The provisioning script resolves them at run time through `/api/options/layoutsForCloud?instanceTypeId=<id>&version=<os-version>`. For an image with no layout:

1. Open **Library > Blueprints > Instance Types > the OS > + ADD LAYOUT**.
2. Set a descriptive **Name** (for example `Hardened Ubuntu 24.04 on HVM`), the OS **Version**, **Technology** `HVM` and the **Virtual Image** from the previous routes.
3. Select the service plans, including `vme-lab-small`.
4. Leave **Cloud-Init Script** empty. Morpheus injects the SSH key, host name and NTP settings for a cloud-init image.
5. Save.

### Check the image


```bash
set -a; source .env; set +a

TOKEN=$(curl -ks -X POST "https://${VME_MGR_IP}/oauth/token" \
  --data-urlencode "grant_type=password" \
  --data-urlencode "scope=write" \
  --data-urlencode "client_id=morph-api" \
  --data-urlencode "username=${VME_UI_ADMIN_USER}" \
  --data-urlencode "password=${VME_MGR_ADMIN_PASS}" | jq -r '.access_token')

curl -ks -H "Authorization: Bearer ${TOKEN}" \
  "https://${VME_MGR_IP}/api/virtual-images" \
  | jq '.virtualImages[] | select(.name=="ubuntu-24.04-cloud") | {id, name, osType: .osType.name, imageType, isCloudInit, status, storageProvider: .storageProvider.name}'
```

The record shows `status: "Active"` and a non-null `osType`. For the URL route it also shows `storageProvider: "vme-cos-images"`. List the bucket to confirm the file, because the API fields can stay null.

```bash
ACCOUNT_ID=$(ibmcloud account show --output json | jq -r '.account_id')
COS_CRN="crn:v1:bluemix:public:cloud-object-storage:global:a/${ACCOUNT_ID}:${VME_COS_INSTANCE_GUID}::"
ibmcloud cos config crn          --crn "${COS_CRN}" --force      >/dev/null
ibmcloud cos config endpoint-url --url "${VME_COS_S3_ENDPOINT}"  >/dev/null

ibmcloud cos objects --bucket "${VME_COS_IMAGES_BUCKET}" \
                     --prefix morpheus-virtual-images/ --output json \
  | jq '.Contents[] | select(.Key | test("ubuntu-24.04-cloud")) | {Key, Size, LastModified, ETag}'
```


The listing shows the key `morpheus-virtual-images/<vi-id>/ubuntu-24.04-cloud.qcow2` with a size of about 600 MB. A multipart ETag (suffix `-N`) is normal. If the status is `Failed` or stuck: on the URL route, check the Manager's outbound access to `cloud-images.ubuntu.com` (**Administration > Settings > Web Proxy**) and that the HMAC keys on `vme-cos-images` can still write to the bucket. On the datastore route, check that the file exists at the same path from the Manager and matches the console entry.

## Step 29: Run a smoke test

Provision one VM and check five things: the image boots, the VM gets the address that VPC reserved for its VLAN child interface, live migration keeps its network, the shared NFS datastore backs its disk, and the OVS router carries VLAN-tagged frames between the hosts.

### Create the tier subnet

Workload networks are day-2 operations, outside the platform build. The build ends with the cluster, router, datastores and buckets. A network tier (prod, dev, dmz) is added when a workload needs it, so the build does not depend on workload decisions. The smoke test uses the `prod` tier, which is VLAN 100 and the range `10.10.40.0/24`. The provisioning script expects a VPC subnet named `vme-subnet-prod` for it, and the `Compute VLAN 100` network that Morpheus created when the cluster was created. Create the subnet:

```bash
ibmcloud is subnet-create "${VME_PREFIX}-subnet-prod" "${VME_VPC_ID}" \
  --zone "${VME_ZONE}" --ipv4-cidr-block 10.10.40.0/24 \
  --resource-group-name "${VME_RG}"
```

The subnet `vme-subnet-prod` exists in `vme-vpc`. The dev tier (VLAN 200, `10.10.50.0/24`, subnet `vme-subnet-dev`) and the dmz tier (VLAN 300, `10.10.60.0/24`, subnet `vme-subnet-dmz`) follow the same pattern. [Operations](operations.md) covers adding and removing tiers later.

### Provision the VM

The script runs the whole pipeline in one call.

Download [`provision-vm.sh`](../scripts/provision-vm.sh) from this page into the `scripts` folder. It reads `IC_API_KEY`, `VME_MGR_IP` and `VME_MGR_ADMIN_PASS` from the shell. `scripts/provision-vm.sh --list-plans` prints the service plans it can use, by name and code, and `--list-images` prints the images.

```bash
set -a; source .env; set +a

scripts/provision-vm.sh \
  --name vme-smoke-01 \
  --tier prod \
  --plan vme-lab-small \
  --disk 20 \
  --image ubuntu-24.04-cloud
```


1. It picks the least-loaded host (or the one named by `--host`).
2. It adds the VLAN ID to `allowed_vlans` of the `pci3-workload` attachment on every host, which live migration needs and which is safe to repeat.
3. It creates a VLAN child interface on the chosen host's `pci3-workload` in the tier's subnet with `--vni-sgs vme-sg-workload`.
4. It writes an A record in the Manager's internal DNS (best effort) and in VPC DNS Services for `<name>.vme.lab`.
5. It fills `cidr`, `gateway` and `dnsPrimary` on the `Compute VLAN <N>` record if blank, so cloud-init has a default route.
6. It resolves the operating system family, instance type and layout from the image's `osType` (`ubuntu` gives layout 247, `rocky` 218, `centos` 79).
7. It calls `POST /api/instances`, with the root volume pinned to `vme-datastore` and the host in `config.kvmHostId`. It names the datastore explicitly, because `datastoreId: "auto"` leaves the volume's `datastore` null and the HVM provisioning flow stops at `applyDiskConfig`.
8. It polls `/api/instances/{id}` until `status: running`, in 3 to 6 minutes for a cached image and 5 to 10 minutes when Morpheus fetches the qcow2 first.

Two warnings in the output are harmless. `WARN: Morpheus DNS POST returned HTTP 404 (non-fatal)` comes from the Manager's internal DNS endpoint (`POST /api/networks/domains/1/records`) on VME 8.1.2, and the records are written through VPC DNS Services in the same step. `WARN: VPC DNS reverse zone '10.10.in-addr.arpa' not found — skipping PTR (non-fatal)` appears because step 8 in part 1 creates only the forward zone. Create the reverse zone and a PTR sweep if your tools need reverse DNS.

### Verify

| Check | How |
|---|---|
| VM runs on the chosen host | Console: **Provisioning > Instances**, open the VM, expand "Server". |
| The address matches the VPC reserved IP | `ssh ubuntu@<ip>` works from the workstation over the VPN. |
| The datastore is the shared share | Console: instance, **Storage** tab, datastore `vme-datastore`. |
| Live migration | Console: instance, **Actions > Migrate**, choose the target host. A 4 GB VM takes under 10 seconds, and a running ping survives, with one lost packet at most at the bridge cutover. |
| VLAN trunking | After migration the VM keeps its IP. The VLAN child interface moves to the destination host: `ibmcloud is virtual-network-interface pci3-vlan100-vme-smoke-01` shows a `target` that now points at the new host. |

### Remove the test VM

Destroy the VM in the console, then delete its VLAN child interface.

```bash
# Morpheus UI: destroy the VM
# Then delete the VPC VLAN child interface that the script named after the VLAN and the VM
ibmcloud is virtual-network-interface-delete pci3-vlan100-vme-smoke-01 -f
```

The script created the interface with auto-delete on. If VPC refuses to delete it because it is still attached, delete the attachment instead with `ibmcloud is bare-metal-server-network-attachment-delete <host> pci3-vlan100-vme-smoke-01`, where `<host>` is the bare metal host that the VM ran on. That removes the interface with it.


The smoke test does not cover HA. Testing it stops a bare metal host mid-flight, which is destructive and slow to recover from, so it belongs to a planned exercise. See [Operations](operations.md).


## Next steps

Continue with [Finish, remove and repair a Morpheus VME build, part 4](build-4-finish-remove-and-repair.md). It starts with step 30 and adds the vCenter and NSX-T integrations.


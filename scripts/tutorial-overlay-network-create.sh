#!/usr/bin/env bash
#
# Tutorial step 1: register the HVM native overlay (vxln bridge) as a Morpheus
# Network record so VMs can attach to it from the provisioning API.
#
# Thin wrapper around create-vm-network.sh. The overlay surfaces on every host
# as an OVS bridge named `vxln`, configured by create-hvm-cluster.sh through
# overlayInterfaceName=enp181s0np0. Until a Morpheus Network record is bound
# to that bridge, /api/instances cannot attach VMs to it.
#
# Defaults match the tutorial subnet (192.168.50.0/24). The 192.168.50.1
# gateway is a placeholder — there is no router on the overlay; cross-host
# traffic is L2 inside vxln. Morpheus requires a non-empty gateway on the
# Network record but does not use it for an overlay-only NIC.
#
# Re-runs are idempotent: create-vm-network.sh exits 0 if the network already
# exists.
#
# Env vars (read from .env):
#   VME_MGR_IP, VME_MGR_ADMIN_PASS, VME_UI_ADMIN_USER (auth)
#   VME_CLOUD_ID, VME_CLUSTER_NAME, VME_NETWORK_DOMAIN_ID (cluster scope)
#
# Override defaults at the env:
#   VME_OVERLAY_NETWORK_NAME   Default: Tutorial Overlay
#   VME_OVERLAY_CIDR           Default: 192.168.50.0/24
#   VME_OVERLAY_GATEWAY        Default: 192.168.50.1  (placeholder, see note)
#   VME_OVERLAY_BRIDGE         Default: vxln          (the HVM-created bridge)

set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
CREATE_VM_NETWORK="${HERE}/create-vm-network.sh"

[[ -x "${CREATE_VM_NETWORK}" ]] || {
  echo "FATAL: ${CREATE_VM_NETWORK} not found or not executable" >&2; exit 1; }

: "${VME_OVERLAY_NETWORK_NAME:=Tutorial Overlay}"
: "${VME_OVERLAY_CIDR:=192.168.50.0/24}"
: "${VME_OVERLAY_GATEWAY:=192.168.50.1}"
: "${VME_OVERLAY_BRIDGE:=vxln}"

echo "Registering '${VME_OVERLAY_NETWORK_NAME}' bound to bridge='${VME_OVERLAY_BRIDGE}'"
echo "  cidr=${VME_OVERLAY_CIDR}  gw=${VME_OVERLAY_GATEWAY} (placeholder — no router on overlay)"
echo

VME_BRIDGE_NAME="${VME_OVERLAY_BRIDGE}" \
  "${CREATE_VM_NETWORK}" \
  --name "${VME_OVERLAY_NETWORK_NAME}" \
  --cidr "${VME_OVERLAY_CIDR}" \
  --gateway "${VME_OVERLAY_GATEWAY}" \
  --no-dhcp \
  --description "Tutorial: HVM native overlay (vxln bridge). No router; L2 inside bridge." \
  --label "tutorial-overlay"

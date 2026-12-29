# HPE Morpheus VM Essentials on IBM Cloud VPC

This repository holds a guide and a set of helper scripts for running HPE Morpheus VM Essentials (VME) on IBM Cloud VPC bare metal servers. VME is a KVM-based hypervisor with a Morpheus management plane. The guide covers the design, a step-by-step build, VM networking, migration from VMware, backup and disaster recovery, and day-2 operations. The shared datastore is an NFS share from IBM Cloud File Storage for VPC.

This is not an HPE product or an IBM product. It is not supported by HPE or by IBM. IBM Cloud VPC bare metal is not on HPE's compatibility list, so this is not an HPE-supported configuration.

## Status

The build was run end to end in one lab, in the `eu-de` region, as a proof of concept, up to early June 2026. The pages were rewritten in December 2026 without running the commands again. The migration step from VMware was not run to completion, because the default `core` licence tier blocks it. The pages say what was tested and what was not. The scripts are the ones the guide uses. They have not been through a formal test suite.

## What is here

- `README.md` and `docs/`: the guide. Start with `docs/getting-started.md`, then `docs/build.md`.
- `images/`: the architecture and flow diagrams, as draw.io SVG files you can open and edit in draw.io.
- `scripts/`: the scripts the build steps run, such as `create-cos.sh`, `create-hvm-cluster.sh`, `provision-vm.sh` and `healthcheck.sh`. Each script describes its settings in the comment at the top.

## Requirements

- An IBM Cloud account that can create VPC bare metal servers, a File Storage for VPC share, Object Storage and Key Protect.
- The IBM Cloud CLI with the `is`, `tg`, `kp`, `cos`, `scc`, `cloud-dns-services`, `atracker` and `metrics-router` plug-ins, plus `bash`, `curl` and `jq` on the machine you run the scripts from.
- A VME licence and the VME installer from HPE. The trial licence covers 6 sockets.

## Use

1. Read `docs/getting-started.md` for the prerequisites and the checks to make before the first command.
2. Follow `docs/build.md` and its numbered parts. Each part names the scripts it uses. Copy them from `scripts/`.
3. Set the variables that each script lists at the top. Put secrets in a `.env` file that you keep out of version control. Never commit it.
4. Use `docs/operations.md` for patching, key rotation, scaling and backup of the Manager.

There is nothing to compile.

## Read it on the web

The guide is on the commsology site: <https://www.commsology.com/platforms/morpheus/>.

## Licence and contributions

Apache License 2.0. See `LICENSE`.

This repository is published from a private source repository, and each publish replaces its files. Pull requests and issues are not accepted here. To contact the author, use the contact details on <https://www.commsology.com>.

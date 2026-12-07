# Read the VME on IBM Cloud VPC documents in order

Read these documents in order to understand, build and run HPE Morpheus VM Essentials (VME) on IBM Cloud VPC bare metal.

![Reading order for the VME on IBM Cloud documents. Flow: README to Getting started; Getting started to Architecture; Architecture to Network reference; Network reference to Build guide. Numbered items: 1, Orientation and glossary; 2, First path through the build; 3, Design and responsibilities; 4, VM networking on HVM and VPC; 5, Build steps; then operations and migration.](../images/docs-index.drawio.svg)

[Download the diagram](../images/docs-index.drawio.svg) to open and edit it in draw.io. Bold labels are the documents in this section. Layout file: [docs-index.json](../diagrams/pages/docs-index.json).

- 1: Orientation and glossary
- 2: First path through the build
- 3: Design and responsibilities
- 4: VM networking on HVM and VPC
- 5: Build steps; then operations and migration

## Reading order

1. [Run HPE Morpheus VM Essentials on IBM Cloud VPC bare metal](../README.md): the design in brief, the services it uses and a glossary.
2. [Getting started](getting-started.md): prerequisites and the smallest path to a running cluster.
3. [Review Morpheus VM Essentials architecture on IBM Cloud](architecture.md): hosts, five network planes, storage, security boundaries and who is responsible for what.
4. [Design VM networks for HVM on IBM Cloud VPC bare metal](network.md): which VM networks HVM can build and which VPC rules limit them.
5. [Compare VM networking on vSphere, NSX-T, OpenShift and VME](platform-network-comparison.md): the same capabilities mapped across four platforms.
6. [Build HPE Morpheus VM Essentials on IBM Cloud VPC bare metal](build.md): the index of the numbered build steps, in five pages:
    1. [Build the VPC network and DNS for Morpheus VME, part 1](build-1-vpc-network-and-dns.md): steps 1 to 8.
    2. [Build logging, keys and storage for Morpheus VME, part 2](build-2-observability-hosts-and-storage.md): steps 9 to 13.
    3. [Create and set up the VME bare metal hosts, part 2b](build-2b-hosts-and-host-setup.md): steps 14 to 20.
    4. [Install Morpheus VME and create its cluster, part 3](build-3-install-and-cluster.md): steps 21 to 29.
    5. [Finish, remove and repair a Morpheus VME build, part 4](build-4-finish-remove-and-repair.md): steps 30 to 32, teardown, troubleshooting and recovery.
7. [Operate a VME cluster on IBM Cloud VPC bare metal](operations.md): patching, key rotation, scaling and failure scenarios.
8. [Migrate, back up and recover VMs on VME in IBM Cloud VPC](migration-dr-backup.md): Morpheus migration, Veeam backup and Zerto recovery.
9. [Look up Morpheus VM Essentials terms used in this build](glossary.md): UI labels, API fields and the values this build uses.

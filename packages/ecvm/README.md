# ECVM

Import `ecvm.client` for interactive leases and `ecvm.profile` for cached package disks. The source root is `packages/ecvm/src`. The checkout, installed CLI and Nix package register this root. The Enchant hypervisor uses the Linux KVM bindings in `enchant-native/src/kvm_ec.rs`.

- `src/ecvm.ec` and `src/ecvm/` own the VM, disks, snapshots, transports and shared fleet.
- `src/ecvmd.ec` serves the fleet and lease API. Start it from the installed release’s `init` directory.
- `guest/` holds the Nix guest definition and interactive boot files. The default guest requires no Python interpreter.
- `scripts/stage-build` assembles the runtime layout and compiles the VMM image on Build. `scripts/deploy-build.sh` additionally changes the shared service. The installed `init/ecvm` path is a release interface used by existing clients.
- `test/ecvm/` runs without KVM. The [workspace example](../../examples/ecvm/) tests real VMs on Build.

Read the [lease protocol](LEASES.md) before implementing a client.

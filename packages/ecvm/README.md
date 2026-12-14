# ECVM

Import `ecvm.control.client` for interactive leases and `ecvm.guest.profile` for cached package disks. The source root is `packages/ecvm/src`. The checkout, installed CLI and Nix package register this root. The Enchant hypervisor uses the Linux KVM bindings in `packages/ecvm/native/kvm_ec.rs`.

- `src/ecvm.ec` and its siblings in `src/` own the VM, disks, snapshots, transports and shared fleet.
- `lib/ecvmd.ec` serves the fleet and lease API. Start it from the installed release’s `init` directory.
- `guest/` holds the Nix guest definition and interactive boot files. The default guest requires no Python interpreter.
- `scripts/stage-build` assembles the runtime layout and compiles the VMM image on Build. `scripts/deploy-build.sh` additionally changes the shared service. The installed `init/ecvm` path is a release interface used by existing clients.
- `tests/ecvm/` runs without KVM. The [workspace example](../../examples/ecvm/) tests real VMs on Build.

Read the [lease protocol](LEASES.md) before implementing a client.

## Interactive workspace

The client is importable as `ecvm.guest.workspace`. Supply the path of a private
session file in `ECVM_SESSION`. It contains the service URL and a bearer
token separated by a hash sign. Never print its contents. The workspace
server and guest assets live under `packages/ecvm/workspace`. The example
launcher and third-party clients can share the same service. Keep credentials
and project-specific approval logic on the caller's side.

`scripts/stage-build` includes the workspace files in a private release. Set
`ECVM_NATIVE_BIN` to an already built matching native binary or use the
checkout's release executable. Staging leaves the running service in place.

Set `ECVM_BUILD_HOST` to a trusted SSH alias and `ECVM_BUILD_RELEASE` to
the absolute staged path. Run `scripts/check-workspace` for the optional
real-guest test. To launch a client, use `scripts/with-workspace STAGE
COMMAND [ARG...]`. STAGE contains a project directory named `project` and
a file named `config.json`. The session ends when the client exits.

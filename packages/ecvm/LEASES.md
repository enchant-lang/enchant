# ECVM interactive guests

The Build service owns one fleet for one-shot jobs, the showcase and interactive guests. Stage a private release with `examples/ecvm/run --stage`. To replace the daemon use `packages/ecvm/scripts/deploy-build.sh` from the repository root. Check for active guests, pending launches, builders and jobs before restarting the service. A restart stops its guests. The deployed release includes the SDK, template helper and guest files.

## Template and disks

`$ECVM_RELEASE/init/ecvm/prepare-template GUEST_DIR ecinit ecwm note` prints a cache directory. The helper compiles the named guest images from the release or guest directory, builds a base disk with a native vsock bridge and diffutils and creates a snapshot. Supply a guest activation script called `activate` and any application-specific sources. The helper uses the kernel and BusyBox from the installed systemd unit.

The lower-level `ecvm template` command accepts `:guest DIR`, `:init FILE`, `:profile true` and `:cid N` independently. With the profile enabled, the guest sees the store on vda, work on vdb and packages on vdc. Restore accepts independent `work=PATH` and `profile=PATH` overrides. Existing templates and jobs retain the original work slot and default init.

## Lease protocol

Use the installed release as a module path with `enchant-native run -p "$ECVM_RELEASE/init" app.ec`. Create an `ecvm.control.client/machine`, call `restore!` with the snapshot, tree and profile paths, then use `exec!` and `connect`. Commands on one machine must be serialized. Call `renew!` every 20 seconds and `close!` in a finally block. The daemon expires leases after 90 seconds. Use `ecvm.guest.profile/registry` once per session and pass the pin to `ecvm.guest.profile/profile`.

The SDK posts JSON to `/api/lease` with the service credential in both `x-ecvm-key` and `x-ecvm-local`. The second header excludes requests forwarded by the showcase gateway. It is not a separate identity or a network boundary. Only trusted Build clients should have the service key. Never send it or the 256-bit lease token to a browser.

| Action | Additional fields | Behavior |
| --- | --- | --- |
| open | snap, work, profile, cmd | Queue a restore with the first console command |
| status | seq | Return the next result with runs, exit, output and cid, or a progress state |
| exec | seq, cmd | Accept one command against the last completed run number |
| renew | | Extend an active lease |
| close | | Cancel a queued request or stop its guest |

Mutations enqueue work. Poll status with the last completed run number, starting at zero. The SDK encodes the console payload and output with base64. A lost response must never cause a user command to run twice. The shared fleet view exposes only counts for interactive guests. The journal records lifecycle events without the lease token, command or output.

Run `./bin/ec test packages/ecvm/test/ecvm` for the in-memory tests. Run `examples/ecvm/run --verify` from Enchant for the integration test against Build.

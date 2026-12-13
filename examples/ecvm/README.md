# ECVM Workspaces

Launch a Linux VM with a project, a Nix package profile and a service supervised by ecinit. Everything shown in the browser walkthrough runs from this checkout.

## Start

Build the [native CLI](../../README.md) once. The launcher needs Bash, SSH, rsync, Git, jq, Nix and a route to Build over the tailnet. Build needs Linux KVM, vhost-vsock, a pinned nixpkgs registry, an existing lease-capable ecvmd service and access to the configured kernel and BusyBox. The default SSH alias is `beam-build-station`. Override it with `ECVM_BUILD_HOST`.

```sh
examples/ecvm/run --stage
examples/ecvm/run
```

Stage once after changing the runtime or SDK. This copies a private release and compiles the VMM image on Build without restarting the fleet. The launcher remembers the release per checkout and SSH host. Set `ECVM_BUILD_RELEASE` to override it. Each new release gets a fresh profile cache. The first desktop build can take a minute.

The printed URL contains a private session credential. Use `--no-browser` for a remote terminal. Ctrl-C ends the session and releases its guests.

## Follow the walkthrough

1. Select **Wayland · labwc**, add `galculator` to `jq ripgrep`, and click **Launch**. Open **Timeline** to inspect the cache result and PID 1.
2. In **Services**, restart the web service. Open **preview** to see Orbit.
3. Open **Desktop**. In Foot type `echo hello orbit > note.txt`. Enter `galculator` in **Open app** and click 7 × 6 =. Other installed native Wayland executables work here too. The guest uses software rendering and has no external network.
4. Read the note from **Terminal**, inspect **Changes**, and refresh the preview. **New sibling** starts with the original files. The Quick note option uses ECWM Delta instead of labwc and WayVNC.
5. Launch three workers with `echo "agent $ECVM_INDEX" > agent.txt; cat agent.txt`. Inspect their separate patches. **Destroy** releases one machine.

## Use another project

```sh
examples/ecvm/run examples/ecvm/project/ecvm.nix
examples/ecvm/run /path/to/project/ecvm.ec --worktree HEAD
examples/ecvm/run --swarm 3 --task 'echo "agent $ECVM_INDEX" > agent.txt' --results ./results
examples/ecvm/run --api '{"op":"list"}'
```

The [Enchant](project/ecvm.ec) and [Nix](project/ecvm.nix) examples describe the same inputs. Use a directory if it contains only one config. Without a config the project runs with defaults. A working directory stages current contents of tracked regular files. The launcher skips symlinks, untracked files, .env-prefixed files and .ecvm metadata. Check tracked content for secrets. The revision option uses a detached Git worktree. The results directory must be new. Workers share the original disk and write to independent overlays. Text patches are limited to 1 MB per file.

## Verify and record

```sh
examples/ecvm/run --verify
examples/ecvm/run --record --silent
examples/ecvm/run --record --capture-only
examples/ecvm/render --cached
```

Verification compares both configs with the output of `ec nix compile`, launches 16 guests and checks service isolation, crash recovery, patches and console framing. Browser capture needs Node, Playwright and Chromium. Rendering needs FFmpeg with drawtext and libass, plus ffprobe. Set ELEVENLABS_BASE_URL or SERVICE_GATEWAY to narrate a new recording with `--record`. Only narration text goes to the speech provider. Cached rendering requires existing voice clips. The MP4, subtitles, screenshots and manifest stay under the ignored recordings directory.

The example uses scripted browser actions, guest shell commands and wtype for desktop input. It does not start a model. The station HTTPS gateway, identity checks, Loom task windows and GitHub review policy belong to Workstation. The example uses its own session URL and the [ECVM lease API](../../packages/ecvm/LEASES.md).

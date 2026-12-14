# Foundry's job mechanism needs an independent runtime while the target SDK is
# being produced. Use the verified compiler cohort and immutable framework
# Source; this package neither depends on nor pretends to be the target SDK.
{ pkgs, compiler, dependencies, source, platform, sourceParts ? null, foundry ? import ./foundry-ledger.nix }:
let
  ledgerFiles = [
    "src/dev/build/jobs.ec"
    "src/dev/build/jobs/process.ec"
    "src/dev/build/jobs/runtime.ec"
    "src/dev/build/jobs/archive.ec"
    "src/dev/build/jobs/cli.ec"
    "src/dev/build/jobs/keyring.ec"
  ];
  ledger = pkgs.lib.fileset.toSource {
    root = foundry;
    fileset = pkgs.lib.fileset.unions (map (file: foundry + "/${file}") ledgerFiles);
  };
in pkgs.runCommand "beam-lisp-foundry-coordinator-runtime" {} ''
  mkdir -p "$out/bin" "$out/lib/beam_lisp-0.1.0/ebin" "$out/foundry"
  image="$out/lib/beam_lisp-0.1.0"
  prepared=$(readlink -f ${platform}/native-products)
  cp -a ${source}/priv "$image/priv"
  chmod -R u+w "$image/priv"
  # Pure syntax frames, never executable evidence. Readers still select the
  # exact generation and current content hash and check the bounded frame.
  ${if sourceParts == null then "" else ''
    mkdir -p "$image/priv/parts"
    cp -a ${sourceParts}/. "$image/priv/parts/"
  ''}
  rm -rf "$image/priv/bootstrap/seed"
  mkdir -p "$image/priv/bootstrap/seed" "$image/priv/native"
  cp -a ${compiler}/seed/. "$image/ebin/"
  cp -a ${compiler}/seed/. "$image/priv/bootstrap/seed/"
  cp ${source}/env.bl "$image/env.bl"
  for library in ${platform}/native-products/*.so; do
    ln -s "$library" "$image/priv/native/$(basename "$library")"
  done
  for dependency in ${dependencies}/ebin/*; do
    ln -s "$dependency" "$out/lib/$(basename "$dependency")"
  done
  ln -s lib/beam_lisp-0.1.0 "$out/image"
  # The pinned bootstrap host still expects its source extension.
  for file in ${builtins.concatStringsSep " " ledgerFiles}; do
    install -Dm644 "${ledger}/$file" "$out/foundry/''${file%.ec}.bl"
  done
  chmod -R u+w "$out/foundry"
  mkdir -p "$out/foundry/bin" "$out/foundry/src/build"
  cp ${../packages/dev/bootstrap/artifact-process.ec} "$out/foundry/src/artifact-process.bl"
  cp ${../packages/dev/bootstrap/build-environment.ec} "$out/foundry/src/build-environment.bl"
  cp ${./preparation-jobs.bl} "$out/foundry/bin/jobs.bl"
  cp ${./preparation-operation.bl} "$out/foundry/bin/preparation-operation.bl"
  mkdir -p "$out/foundry/bin/artifact"
  cp ${./artifact/preparation-progress.bl} "$out/foundry/bin/artifact/preparation-progress.bl"
  cat > "$out/foundry/env.bl" <<'PROJECT'
  {:name "foundry-artifact-coordinator"
   :paths ["src"]}
  PROJECT
  cat > "$out/boot.exs" <<EOF_BOOT
  for path <- Path.wildcard("$out/lib/*/ebin"), do: Code.prepend_path(path)
  Code.prepend_path("$out/image/ebin")
  :code.del_path(~c".")
  BeamLisp.Launcher.start_app!(System.argv(), %{})
  EOF_BOOT
  cat > "$out/bin/bl" <<EOF_BL
  #!${pkgs.runtimeShell}
  set -eu
  unset BL_INTERNAL_PRODUCER BL_SDK_PRODUCT BL_CHECKOUT_ROOT BL_CHECKOUT_COLD
  # Both dispatcher and isolated worker boot a pinned schema. Personal
  # development settings belong to the selected SDK, after preparation.
  export BL_NO_USER_ENV=1
  export BL_ROOT="$out/image" BEAM_LISP_DEV=0 BL_DAEMON=off
  export BL_BIN=${platform}/bin/drop-launcher
  export BL_ARTIFACT_PLATFORM=${platform}/artifact-platform
  export BL_PREPARED_NATIVES="$prepared"
  export PATH=${platform}/bin:\$PATH
  export FOUNDRY_ROOT="$out/foundry" FOUNDRY_BL="$out/bin/worker"
  export FOUNDRY_TOOL_PATH=${platform}/bin
  export BL_PREPARATION_COORDINATOR="$out"
  export BL_PREPARATION_PLATFORM="$(readlink -f ${platform}/artifact-platform)"
  export LANG=C.UTF-8 LC_ALL=C.UTF-8
  export ELIXIR_ERL_OPTIONS='+fnu +S 4:4 +SDcpu 2:2 +SDio 1:1'
  cd "$out/foundry"
  exec ${platform}/bin/elixir "$out/boot.exs" "\$@"
  EOF_BL
  cat > "$out/bin/worker" <<EOF_WORKER
  #!${pkgs.runtimeShell}
  set -eu
  job=
  previous=
  for argument do
    if [ "\$previous" = --id ]; then job=\$argument; fi
    previous=\$argument
  done
  case "\$job" in job_*) ;; *) echo 'worker job id required' >&2; exit 64 ;; esac
  case "\$job" in *[!A-Za-z0-9_]*) exit 64 ;; esac
  # Operator Nix policy crosses the manager boundary as runtime environment,
  # never as request data or a captured credential in this immutable product.
  manager_environment=()
  worker_environment=()
  for name in NIX_CONFIG NIX_SSHOPTS NIX_USER_CONF_FILES NIX_CONF_DIR SSH_AUTH_SOCK XDG_CONFIG_HOME; do
    if [[ -v \$name ]]; then
      manager_environment+=("--setenv=\$name")
      worker_environment+=("\$name=\''${!name}")
    fi
  done
  exec ${platform}/bin/systemd-run --user --quiet --collect --wait --pipe --expand-environment=no \\
    --working-directory="$out/foundry" --unit="foundry-artifact-\$job.service" \\
    --property=MemoryMax=4G --property=MemorySwapMax=0 \\
    --property=RuntimeMaxSec=3600 --property=KillMode=control-group \\
    "\''${manager_environment[@]}" \\
    -- ${pkgs.coreutils}/bin/env -i "HOME=\$HOME" "PATH=${platform}/bin:/usr/bin:/bin" \\
      "XDG_RUNTIME_DIR=\''${XDG_RUNTIME_DIR:-}" \\
      "DBUS_SESSION_BUS_ADDRESS=\''${DBUS_SESSION_BUS_ADDRESS:-}" \\
      "\''${worker_environment[@]}" \\
      "$out/bin/bl" --cold "\$@"
  EOF_WORKER
  chmod 555 "$out/bin/bl" "$out/bin/worker"
  printf '%s\n' '${builtins.toJSON {
    version = 1;
    kind = "artifact-coordinator-runtime";
    target = "x86_64-linux";
    compiler = toString compiler;
    dependencies = toString dependencies;
    source = toString source;
    platform = toString platform;
    foundry = toString ledger;
  }}' > "$out/artifact.json"
''

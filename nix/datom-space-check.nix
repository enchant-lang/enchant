# Exercise real filesystem ENOSPC only on a small disposable KVM guest disk.
{ pkgs, enchant }:
let
  bounded = import ./bounded-build.nix {
    inherit pkgs;
    memoryMiB = 1536;
    diskMiB = 1536;
    cpuCount = 2;
    trace = true;
  };
in bounded (pkgs.runCommand "datom-full-disk" {
  __structuredAttrs = true;
  outputChecks.out.allowedReferences = [];
} ''
  set -euo pipefail
  mkdir -p /build/project/bin /build/home /usr/bin
  test -e /usr/bin/env || ln -s ${pkgs.coreutils}/bin/env /usr/bin/env
  export HOME=/build/home ENCHANT_NATIVE_BIN=${enchant}/bin/enchant-native
  cd /build/project
  cp -r ${enchant}/share/enchant-native/. .
  chmod -R u+w .
  cp ${../env.ec} env.ec
  cp ${../bin/ec} bin/ec
  cp ${../test/scripts/durable/fixture.ec} fixture.ec
  chmod +x bin/ec
  ${pkgs.python3}/bin/python3 - <<'PY' | tee /tmp/xchg/disk-proof
  import errno, os, stat, subprocess, tempfile
  from pathlib import Path

  device = os.stat("/dev/vda")
  fs = os.statvfs("/build")
  if not (stat.S_ISBLK(device.st_mode) and os.stat("/build").st_dev == device.st_rdev
          and fs.f_blocks * fs.f_frsize <= 1536 * 2**20):
      raise SystemExit("requires a dedicated disposable guest disk")
  def run(path, layout, phase):
      return subprocess.run(["./bin/ec", "run", "fixture.ec"], timeout=30,
                            env=dict(os.environ, STORE_DIR=path, PHASE=phase,
                                     LAYOUT=layout, WAL_ONLY="no"),
                            check=phase in ("seed", "verify"), capture_output=True, text=True)

  for layout in ("ranges", "paged-ranges"):
      for phase in ("vacuum", "compact"):
          with tempfile.TemporaryDirectory(dir="/build") as path:
              run(path, layout, "seed")
              assert (Path(path) / "ec.snap").stat().st_size > 0
              os.sync()
              with tempfile.TemporaryFile(dir="/build") as filler:
                  # Reserve extents on the guest image without filling the host disk.
                  used = 0
                  for chunk in (64 * 2**20, 2**20, 65536, fs.f_frsize):
                      while True:
                          try:
                              os.posix_fallocate(filler.fileno(), used, chunk)
                              used += chunk
                          except OSError as err:
                              if err.errno != errno.ENOSPC:
                                  raise
                              break
                  result = run(path, layout, phase)
                  if result.returncode != 1 or "No space left on device" not in result.stderr:
                      raise RuntimeError((layout, phase, used, result))
              wal = Path(path) / "ec.wal"
              before = wal.stat().st_size
              run(path, layout, "verify")
              if wal.stat().st_size <= before:
                  raise RuntimeError("expected a new durable append after freeing space")
              print(layout, phase, used, "bytes reserved, ENOSPC and reopen passed", flush=True)
  PY
  cp /tmp/xchg/disk-proof "$out"
'')

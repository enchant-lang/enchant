# Cut guest power between durable acceptance and the caller's acknowledgement.
{ pkgs, enchant }:
let
  qemu = pkgs.writeShellScript "datom-publisher-qemu" ''
    exec ${pkgs.python3}/bin/python3 ${../scripts/datom-power-cut.py} \
      --qemu ${pkgs.qemu_kvm}/bin/qemu-system-x86_64 \
      --virtiofsd ${pkgs.virtiofsd}/bin/virtiofsd \
      --label DATOM-PUBLISHER --boundaries spend refresh replica handoff -- "$@"
  '';
  bounded = import ./bounded-build.nix {
    pkgs = pkgs // { vmTools = pkgs.vmTools.override { customQemu = qemu; }; };
    memoryMiB = 1536;
    diskMiB = 4096;
    cpuCount = 2;
    trace = true;
  };
in bounded (pkgs.runCommand "datom-publisher-power" {
  __structuredAttrs = true;
  outputChecks.out.allowedReferences = [];
  postVM = ''
    cp xchg/power-controller.json "$out/"
    for scenario in spend refresh replica handoff; do
      grep -qx "$scenario" "$out/$scenario"
    done
  '';
} ''
  set -euo pipefail
  # Clear vmTools' interactive debug sentinel before every cut.
  rm -f /.debug
  mkdir -p /build/project/bin /build/home /usr/bin
  test -e /usr/bin/env || ln -s ${pkgs.coreutils}/bin/env /usr/bin/env
  export HOME=/build/home ENCHANT_NATIVE_BIN=${enchant}/bin/enchant-native
  cd /build/project
  if ! test -f .installed; then
    cp -r ${enchant}/share/enchant-native/. .
    chmod -R u+w .
    cp ${../env.ec} env.ec
    cp ${../bin/ec} bin/ec
    cp ${../test/scripts/durable/consent.ec} consent.ec
    chmod +x bin/ec
    touch .installed
  fi
  read -r operation scenario < /tmp/xchg/power-stage
  export SCENARIO="$scenario" STORE_DIR="/build/$scenario" STORE_KIND=paged-ranges
  mkdir -p "$STORE_DIR"
  echo "guest $operation $scenario $STORE_DIR"
  # Flush the fixture before dispatch. Nothing here flushes application writes
  # between the acknowledgement and the host killing QEMU.
  cmp consent.ec ${../test/scripts/durable/consent.ec}
  sync -f /build
  if test "$operation" = prepare; then
    PHASE=dispatch ./bin/ec run consent.ec &
    victim=$!
    for attempt in $(seq 1 450); do
      if test -f "$STORE_DIR/sent"; then
        kill -STOP "$victim"
        printf '%s' "$scenario" >/tmp/xchg/ack.tmp
        mv /tmp/xchg/ack.tmp /tmp/xchg/power-ack
        wait "$victim"
        exit 1
      fi
      if ! kill -0 "$victim" 2>/dev/null; then
        ls -l "$STORE_DIR"
        wait "$victim"
        echo "guest exited before reaching $scenario" >&2
        exit 1
      fi
      sleep 0.1
    done
    exit 1
  fi
  test "$operation" = recover
  test -s "$STORE_DIR/store/ec.wal"
  if test "$scenario" = handoff; then
    test "$(head -c 4 "$STORE_DIR/store/ec.snap")" = ECR2
  fi
  test ! -e "$STORE_DIR/verified"
  PHASE=recover ./bin/ec run consent.ec
  grep -qx "$scenario" "$STORE_DIR/verified"
  mkdir -p "$out" /tmp/xchg/verified
  cp "$STORE_DIR/verified" "/tmp/xchg/verified/$scenario"
  cp /tmp/xchg/verified/* "$out/"
'')

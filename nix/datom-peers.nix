# Two isolated disks, two TLS identities and real Enchant wire frames.
{ pkgs, enchant }:
let
  run = pkgs.writeShellScriptBin "datom-fixture" ''
    set -eu
    export PATH=${pkgs.lib.makeBinPath [ pkgs.bash pkgs.coreutils ]}:$PATH
    export ENCHANT_NATIVE_BIN=${enchant}/bin/enchant-native
    export PHASE="$1" RELAY_DIR=/var/lib/relay
    cd /var/lib/project
    exec ./bin/ec run relay.ec
  '';
  prepare = pkgs.writeShellScriptBin "prepare-datom" ''
    set -eu
    umask 077
    mkdir -p /var/lib/project/bin /var/lib/relay
    cd /var/lib/project
    cp -r ${enchant}/share/enchant-native/. .
    chmod -R u+w .
    cp ${../env.ec} env.ec
    cp ${../bin/ec} bin/ec
    chmod +x bin/ec
    cp ${../test/scripts/durable/relay.ec} relay.ec
    cd /var/lib/relay
    for id in node other; do
      ${pkgs.openssl}/bin/openssl req -x509 -newkey ed25519 -noenc -days 2 \
        -subj "/CN=$1" -addext "subjectAltName=DNS:$1" \
        -keyout "$id.key" -out "$id.pem"
    done
  '';
  peer = pkgs.writeShellScriptBin "peer" ''
    cd /var/lib/relay
    exec ${pkgs.python3}/bin/python3 ${../test/scripts/durable/peer.py} "$@"
  '';
  node = { ... }: {
    virtualisation.memorySize = 1024;
    virtualisation.diskSize = 2048;
    environment.systemPackages = [ prepare run peer ];
  };
in pkgs.testers.runNixOSTest {
  name = "datom-peers";
  nodes.source = { ... }: {
    imports = [ node ];
    networking.firewall.allowedTCPPorts = [ 4040 4041 4042 ];
  };
  nodes.follower = node;
  testScript = ''
    from datetime import timedelta
    start_all()
    for machine in (source, follower):
        machine.wait_for_unit("multi-user.target")
        machine.succeed("prepare-datom " + machine.name)
    for sender, receiver in ((source, follower), (follower, source)):
        public = sender.succeed("base64 -w0 /var/lib/relay/node.pem")
        receiver.succeed(f"echo {public} | base64 -d > /var/lib/relay/peer.pem")
    source.succeed("datom-fixture source && grep -qx ok /var/lib/relay/verified-source")
    for mode, identity, port in (("serve", "node", 4040), ("serve", "other", 4041), ("truncate", "node", 4042)):
        source.succeed(f"systemd-run --unit=send-{port} $(which peer) {mode} {identity} {port}")
        source.wait_for_open_port(port)
    with subtest("reject untrusted publisher and follower and deny a different stream"):
        follower.succeed("peer reject node 4041 relay.1/0")
        follower.succeed("peer reject other 4040 relay.1/0")
        follower.succeed("peer deny node 4040 other/0")
        follower.succeed("peer partial node 4042 relay.1/0")
        follower.succeed("test ! -e /var/lib/relay/page-0 && test ! -e /var/lib/relay/page-0.tmp")
    for offset in (8, 0):
        follower.succeed(f"peer fetch node 4040 relay.1/{offset}")
    with subtest("crash the follower mid-page and deliver again"):
        follower.succeed("sync && systemd-run --unit=partial $(which datom-fixture) partial")
        follower.wait_for_file("/var/lib/relay/partial", timeout=timedelta(seconds=30))
        follower.crash()
        follower.start()
        follower.wait_for_unit("multi-user.target")
        follower.succeed("test -s /var/lib/relay/follower/ec.wal")
        follower.succeed("rm -f /var/lib/relay/page-*")
        for offset in (16, 0, 8):
            follower.succeed(f"peer fetch node 4040 relay.1/{offset}")
        follower.succeed("datom-fixture retry && grep -qx ok /var/lib/relay/verified-retry")
    with subtest("finish from verified frames after source loss"):
        source.crash()
        follower.succeed("datom-fixture finish && grep -qx ok /var/lib/relay/verified-finish")
  '';
}

# Three isolated guests with pinned TLS identities and real Enchant frames.
{ pkgs, enchant }:
let
  run = pkgs.writeShellScriptBin "datom-fixture" ''
    set -eu
    export PATH=${pkgs.lib.makeBinPath [ pkgs.bash pkgs.coreutils ]}:$PATH
    export ENCHANT_NATIVE_BIN=${enchant}/bin/enchant-native
    export PHASE="$1" RELAY_DIR=/var/lib/relay
    cd /var/lib/project
    if [[ "$PHASE" = shared-* ]]; then
      export DATOM_SHARED_PHASE="''${PHASE#shared-}"
      mkdir -p "$RELAY_DIR/shared"
      exec ./bin/ec run examples/datom-live/shared-peer.ec
    fi
    if [[ "$PHASE" = shard-* ]]; then
      export DATOM_SHARD_PHASE="''${PHASE#shard-}"
      exec ./bin/ec run examples/datom-live/shard-count.ec
    fi
    if [[ "$PHASE" = chosen-* ]]; then
      export DATOM_CHOSEN_PHASE="''${PHASE#chosen-}"
      exec ./bin/ec run examples/datom-live/quorum-counts.ec
    fi
    if [[ "$PHASE" = *-counts || "$PHASE" = window-* ]]; then
      export DATOM_QUERY_PHASE="$PHASE" DATOM_QUERY_DIR="$RELAY_DIR/counts" DATOM_WINDOW_DIR="$RELAY_DIR"
      exec ./bin/ec run examples/datom-live/recover-counts.ec
    fi
    if [[ "$PHASE" = group-* ]]; then
      export DATOM_GROUP_PHASE="''${PHASE#group-}" DATOM_GROUP_DIR="$RELAY_DIR/group" DATOM_GROUP_IDS="''${2:-}"
      exec ./bin/ec run examples/datom-live/group-commit.ec
    fi
    if [[ "$PHASE" = seal-* ]]; then
      export DATOM_SEAL_PHASE="''${PHASE#seal-}" DATOM_SEAL_DIR="$RELAY_DIR/sealed"
      exec ./bin/ec run examples/datom-live/sealed-wal.ec
    fi
    if [[ "$PHASE" = edit-* ]]; then
      export DATOM_QUERY_PHASE="''${PHASE#edit-}" DATOM_QUERY_DIR="$RELAY_DIR/edit" DATOM_EDIT_GUEST="$2"
      exec ./bin/ec run examples/datom-live/lost-reply.ec
    fi
    if [[ "$PHASE" = office-* ]]; then
      export DATOM_OFFICE_NODE="$2"
      exec ./bin/ec run examples/datom-live/office-peer.ec
    fi
    if [[ "$PHASE" = gw-* ]]; then
      export DATOM_QUERY_PHASE="''${PHASE#gw-}" DATOM_QUERY_DIR="$RELAY_DIR"
      export DATOM_GATEWAY_VM=1 DATOM_GATEWAY_FAIL=approved DATOM_BROWSER_TEST=1
      exec ./bin/ec run examples/datom-live/gateways.ec
    fi
    if [[ "$PHASE" = pub-* ]]; then
      export DATOM_PUBLICATION_PHASE="''${PHASE#pub-}"
      exec ./bin/ec run publication.ec
    fi
    if [[ "$PHASE" = hosts-* ]]; then
      export DATOM_HOST_PHASE="''${PHASE#hosts-}"
      exec ./bin/ec run separate-hosts.ec
    fi
    if [[ "$PHASE" = generation-* ]]; then
      export DATOM_GENERATION_DEMO="$PHASE"
      exec ./bin/ec run generation.ec
    fi
    if [[ "$PHASE" = mirror-* ]]; then
      export DATOM_MIRROR_DEMO="$PHASE"
      exec ./bin/ec run mirror.ec
    fi
    if [[ "$PHASE" = attributes ]]; then
      export NODE="$2" PHASE=live DATOM_VM_SESSION=chain
      exec ./bin/ec run attribute_peer.ec
    fi
    if [[ "$PHASE" = multi-* ]]; then exec ./bin/ec run concurrent_peer.ec; fi
    if [[ "$PHASE" = live-* ]]; then exec ./bin/ec run live_peer.ec; fi
    exec ./bin/ec run relay.ec
  '';
  prepare = pkgs.writeShellScriptBin "prepare-datom" ''
    set -eu
    umask 077
    mkdir -p /var/lib/project/bin /var/lib/relay
    cd /var/lib/project
    cp -r ${enchant}/share/enchant-native/. .
    chmod -R u+w .
    cp ${../bin/ec} bin/ec
    chmod +x bin/ec
    mkdir -p examples/datom-live
    cp ${../examples/datom-live/lost-reply.ec} examples/datom-live/lost-reply.ec
    cp ${../examples/datom-live/sealed-wal.ec} examples/datom-live/sealed-wal.ec
    cp ${../examples/datom-live/group-commit.ec} examples/datom-live/group-commit.ec
    cp ${../examples/datom-live/recover-counts.ec} examples/datom-live/recover-counts.ec
    cp ${../examples/datom-live/quorum-counts.ec} examples/datom-live/quorum-counts.ec
    cp ${../examples/datom-live/shared-peer.ec} examples/datom-live/shared-peer.ec
    cp ${../examples/datom-live/shared-desk.ec} examples/datom-live/shared-desk.ec
    cp ${../examples/datom-live/shard-count.ec} examples/datom-live/shard-count.ec
    cp ${../examples/datom-live/gateways.ec} examples/datom-live/gateways.ec
    mkdir -p tests/browser packages/datom/src/browser
    cp ${../tests/browser/chromium.cjs} tests/browser/chromium.cjs
    cp ${../examples/datom-live/counts.cjs} examples/datom-live/counts.cjs
    cp ${../packages/datom/src/browser/projection-worker.js} packages/datom/src/browser/projection-worker.js
    cp ${../packages/datom/src/browser/projection-view.mjs} packages/datom/src/browser/projection-view.mjs
    cp ${../examples/datom-live/office.ec} examples/datom-live/office.ec
    cp ${../examples/datom-live/office-peer.ec} examples/datom-live/office-peer.ec
    cp ${../examples/datom-live/desk.ec} examples/datom-live/desk.ec
    cp ${../examples/datom-live/mirror.ec} mirror.ec
    cp ${../examples/datom-live/publication.ec} publication.ec
    cp ${../examples/datom-live/separate-hosts.ec} separate-hosts.ec
    cp ${../examples/datom-live/generation.ec} generation.ec
    cp ${../tests/scripts/durable/relay.ec} relay.ec
    cp ${../tests/scripts/durable/concurrent_peer.ec} concurrent_peer.ec
    cp ${../tests/scripts/durable/attribute_peer.ec} attribute_peer.ec
    cp ${../tests/scripts/durable/live_peer.ec} live_peer.ec
    cd /var/lib/relay
    for id in node other; do
      ${pkgs.openssl}/bin/openssl req -x509 -newkey ed25519 -noenc -days 2 \
        -subj "/CN=$1" -addext "subjectAltName=DNS:$1" \
        -keyout "$id.key" -out "$id.pem"
    done
  '';
  peer = pkgs.writeShellScriptBin "peer" ''
    cd /var/lib/relay
    exec ${pkgs.python3}/bin/python3 ${../tests/scripts/durable/peer.py} "$@"
  '';
  node = { ... }: {
    virtualisation.memorySize = 1024;
    virtualisation.diskSize = 2048;
    environment.systemPackages = [ prepare run peer (import ./datom-relay.nix { inherit pkgs; }) ];
  };
in pkgs.testers.runNixOSTest {
  name = "datom-peers";
  nodes.source = { ... }: {
    imports = [ node ];
    networking.firewall.allowedTCPPorts = [ 4040 4041 4042 4043 4044 4045 4046 4048 4049 4057 4058 4059 4060 4061 4071 4075 ];
  };
  nodes.witness = { ... }: {
    imports = [ node ];
    networking.firewall.allowedTCPPorts = [ 4049 4050 4051 4052 4053 4054 4055 4062 4063 4064 4065 4066 4067 4068 4069 4070 4074 ];
    environment.systemPackages = [ pkgs.nodejs pkgs.chromium ];
    virtualisation.memorySize = pkgs.lib.mkForce 1792;
  };
  nodes.follower = { ... }: { imports = [ node ]; networking.firewall.allowedTCPPorts = [ 4044 4045 4047 4056 4058 4059 4072 4073 ]; };
  testScript = ''
    from datetime import timedelta
    # Stagger boot IO. All three guests run together for the quorum cases.
    def boot_peer(machine: QemuMachine) -> None:
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.succeed("prepare-datom " + machine.name)

    boot_peer(source)
    boot_peer(follower)
    for sender, receiver in ((source, follower), (follower, source)):
        public = sender.succeed("base64 -w0 /var/lib/relay/node.pem")
        receiver.succeed(f"echo {public} | base64 -d > /var/lib/relay/peer.pem")
    with subtest("resume two independently paged joins after a network break and power loss"):
        office_dir = "/var/lib/relay"

        def office_cmd(machine: QemuMachine, request: str) -> str:
            side = "east" if machine is source else "west"
            return machine.succeed(f"peer command {side} {request}").strip()

        def office_start(machine: QemuMachine, side: str) -> str:
            machine.succeed(
                f"rm -f {office_dir}/{side}.control {office_dir}/office-out {office_dir}/office-pull && "
                f"systemd-run --unit=office $(which datom-fixture) office-live {side}"
            )
            machine.wait_for_file(f"{office_dir}/{side}.control", timeout=timedelta(seconds=45))
            return office_cmd(machine, "endpoint")

        def office_link(machine: QemuMachine, local_key: str, other_key: str, remote: str) -> None:
            for mode, host, suffix, stream_id in (("serve", "0.0.0.0", "out", local_key),
                                                  ("pull", remote, "pull", other_key)):
                machine.succeed(
                    f"systemd-run --unit=office-{mode} $(which datom-relay) {mode} --attributes "
                    f"--stream {stream_id} --host {host} --port 4045 --socket {office_dir}/office-{suffix} "
                    f"--cert {office_dir}/node.pem --key {office_dir}/node.key --peer {office_dir}/peer.pem"
                )
            machine.wait_for_open_port(4045)
            machine.wait_for_file(f"{office_dir}/office-pull", timeout=timedelta(seconds=30))

        # Persist the deployment before testing Datom durability. No host
        # sync between the first submitted edit and the unexpected shutdown.
        follower.succeed("sync")
        east_endpoint = office_start(source, "east")
        west_endpoint = office_start(follower, "west")
        east_cut = office_cmd(source, "seed")
        west_cut = office_cmd(follower, "seed")
        assert east_cut != west_cut and len(east_cut) == len(west_cut) == 64
        office_link(source, east_endpoint, west_endpoint, "follower")
        office_link(follower, west_endpoint, east_endpoint, "source")
        assert office_cmd(source, "partial") == office_cmd(follower, "partial") == "8"
        follower.crash()
        assert office_cmd(source, "offline") == "offline"
        follower.start()
        follower.wait_for_unit("multi-user.target")
        assert office_start(follower, "west") == west_endpoint
        office_link(follower, west_endpoint, east_endpoint, "source")
        assert office_cmd(source, east_cut) == "10"
        assert office_cmd(follower, west_cut) == "10"
        for machine in (source, follower):
            assert office_cmd(machine, "settle") == "caught-up"
        for machine in (source, follower):
            machine.succeed("systemctl stop office-pull office-serve office")
        east_ids = source.succeed("datom-fixture office-check east").strip()
        west_ids = follower.succeed("datom-fixture office-check west").strip()
        assert len(east_ids) == 64 and east_ids == west_ids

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
    with subtest("pull from the active writer and rotate trust without restarting"):
        root = "/var/lib/relay"
        source.succeed("systemd-run --unit=writer $(which datom-fixture) live-source")
        source.wait_for_file(f"{root}/live.sock", timeout=timedelta(seconds=30))
        def bridge(machine: QemuMachine, role: str, host: str, path: str) -> None:
            machine.succeed(
                "systemd-run --unit=bridge -p RuntimeDirectory=datom-relay -p RuntimeDirectoryMode=0700 "
                f"$(which datom-relay) {role} --stream relay.1 --host {host} --port 4043 "
                f"--socket {path} --cert {root}/node.pem --key {root}/node.key --peer {root}/allowed.pem"
            )

        for machine in (source, follower):
            machine.succeed(f"cp {root}/peer.pem {root}/allowed.pem")
        local = "/run/datom-relay/pull.sock"
        bridge(source, "serve", "0.0.0.0", f"{root}/live.sock")
        source.wait_for_open_port(4043)
        bridge(follower, "pull", "source", local)
        follower.wait_for_file(local, timeout=timedelta(seconds=30))
        follower.succeed("datom-fixture live-first && grep -qx ok /var/lib/relay/verified-live-first")
        source.wait_for_file(f"{root}/verified-live-source", timeout=timedelta(seconds=30))
        for machine in (source, follower):
            machine.succeed(f"cp {root}/other.pem {root}/allowed.pem")
            follower.succeed(f"rm -f {root}/verified-live-deny && datom-fixture live-deny && grep -qx ok {root}/verified-live-deny")
            machine.succeed(f"cp {root}/peer.pem {root}/allowed.pem")
        # Replace both leaf identities and pins on the running bridges.
        for sender, receiver in ((source, follower), (follower, source)):
            public = sender.succeed(f"base64 -w0 {root}/other.pem")
            receiver.succeed(f"echo {public} | base64 -d > {root}/allowed.pem")
            sender.succeed(f"cd {root} && cp other.pem node.pem && cp other.key node.key")
        follower.succeed("sync && systemd-run --unit=interrupted $(which datom-fixture) live-crash")
        follower.wait_for_file(f"{root}/verified-live-crash", timeout=timedelta(seconds=30))
        follower.crash()
        follower.start()
        follower.wait_for_unit("multi-user.target")
        bridge(follower, "pull", "source", local)
        follower.wait_for_file(local, timeout=timedelta(seconds=30))
        follower.succeed("datom-fixture live-finish && grep -qx ok /var/lib/relay/verified-live-finish")
    with subtest("mirror a private subscription across the authenticated relay"):
        source.succeed("systemd-run --unit=counts $(which datom-fixture) mirror-source")
        source.wait_for_file(f"{root}/feed-id", timeout=timedelta(seconds=45))
        stream = source.succeed(f"cat {root}/feed-id").strip()
        ack_id = source.succeed(f"cat {root}/ack-id").strip()
        snapshot_id = source.succeed(f"cat {root}/snapshot-id").strip()
        assert len(snapshot_id) == 64 and snapshot_id.isalnum() and snapshot_id not in (stream, ack_id)
        assert len(ack_id) == 64 and ack_id.isalnum() and ack_id != stream
        assert len(stream) == 64 and stream.isalnum()
        for machine, role, host, sock, channel, port in (
            (source, "serve", "0.0.0.0", "feed.sock", stream, 4046),
            (follower, "pull", "source", "feed-in.sock", stream, 4046),
            (follower, "serve", "0.0.0.0", "ack.sock", ack_id, 4047),
            (source, "pull", "follower", "ack-in.sock", ack_id, 4047),
            (source, "serve", "0.0.0.0", "snap.sock", snapshot_id, 4048),
            (follower, "pull", "source", "snap-in.sock", snapshot_id, 4048),
        ):
            machine.succeed(
                f"systemd-run --unit=counts-{role}-{port} $(which datom-relay) {role} "
                f"--stream {channel} --host {host} --port {port} --socket {root}/{sock} "
                f"--cert {root}/node.pem --key {root}/node.key --peer {root}/allowed.pem"
            )
        source.wait_for_open_port(4046)
        follower.wait_for_file(f"{root}/feed-in.sock", timeout=timedelta(seconds=30))
        follower.wait_for_open_port(4047)
        source.wait_for_file(f"{root}/ack-in.sock", timeout=timedelta(seconds=30))
        follower.succeed("datom-fixture mirror-copy")
        source.wait_for_file(f"{root}/feed-tip", timeout=timedelta(seconds=30))
        saved = source.succeed(f"cat {root}/saved-prefix").strip()
        tip_hash = source.succeed(f"cat {root}/feed-tip").strip()
        assert all(len(s) == 64 and s.isalnum() for s in (saved, tip_hash))
        # Persist just the consumer cursor and the controller's reference
        # receipt. Leave all syncing of the Datom log to the store.
        follower.succeed(f"printf %s {saved} > {root}/saved-prefix && sync {root}/saved-prefix")
        assert follower.succeed(f"cat {root}/mirror-prefix").strip() == tip_hash
        follower.succeed(f"sync {root}/mirror-prefix")
    with subtest("seed a bounded window from a pinned snapshot and fetch the remaining outputs"):
        source.wait_for_open_port(4048)
        follower.wait_for_file(f"{root}/snap-in.sock", timeout=timedelta(seconds=30))
        follower.succeed("datom-fixture mirror-rotate")
    with subtest("independent edits, two-way merge and process takeover"):
        for machine, remote_name in ((source, "follower"), (follower, "source")):
            for role, host, path in (("serve", "0.0.0.0", "out"), ("pull", remote_name, "in")):
                machine.succeed(
                    f"systemd-run --unit=fact-{role} $(which datom-relay) {role} --concurrent "
                    f"--stream tasks.1 --host {host} --port 4044 --socket {root}/{path}.sock "
                    f"--cert {root}/node.pem --key {root}/node.key --peer {root}/allowed.pem"
                )
            machine.wait_for_open_port(4044)
            machine.wait_for_file(f"{root}/in.sock", timeout=timedelta(seconds=30))

        def launch(machine: QemuMachine, phase: str) -> None:
            machine.succeed(f"systemd-run --unit={phase} $(which datom-fixture) {phase}")
            machine.wait_for_file(f"{root}/{phase}", timeout=timedelta(seconds=45))

        launch(source, "multi-blue")
        launch(follower, "multi-green")
        source.succeed("systemctl kill -s KILL multi-blue.service")
        source.wait_until_succeeds("! systemctl is-active --quiet multi-blue.service")
        source.succeed(f"rm -f {root}/out.sock")
        launch(source, "multi-resolve")
        follower.succeed("systemctl kill -s KILL multi-green.service")
        follower.wait_until_succeeds("! systemctl is-active --quiet multi-green.service")
        follower.succeed("datom-fixture multi-takeover && grep -qx ok /var/lib/relay/multi-takeover")
    with subtest("finish from verified frames after source loss"):
        source.crash()
        assert follower.succeed(f"cat {root}/saved-prefix").strip() == saved
        assert follower.succeed(f"cat {root}/mirror-prefix").strip() == tip_hash
        follower.succeed("datom-fixture mirror-recover")
        follower.succeed("datom-fixture multi-alone && grep -qx ok /var/lib/relay/multi-alone")
        follower.succeed("datom-fixture finish && grep -qx ok /var/lib/relay/verified-finish")

    with subtest("attribute writers survive independent power loss and repair both ways"):
        source.start()
        source.wait_for_unit("multi-user.target")

        def attributes(machine: QemuMachine, node: str) -> str:
            machine.succeed(f"rm -f {root}/{node}.{{control,out,ready}}")
            machine.succeed(f"systemd-run --unit=attrs $(which datom-fixture) attributes {node}")
            machine.wait_for_file(f"{root}/{node}.ready", timeout=timedelta(seconds=45))
            return machine.succeed(f"cat {root}/{node}.ready").strip()

        def route(machine: QemuMachine, role: str, host: str, node: str, stream: str) -> None:
            path = f"{root}/{node}." + ("out" if role == "serve" else "pull")
            if role == "pull":
                machine.succeed(f"rm -f {path}")
            machine.succeed(
                f"systemd-run --unit=attrs-{role} $(which datom-relay) {role} --attributes "
                f"--stream {stream} --host {host} --port 4045 --socket {path} "
                f"--cert {root}/node.pem --key {root}/node.key --peer {root}/allowed.pem"
            )
            if role == "serve":
                machine.wait_for_open_port(4045)
            else:
                machine.wait_for_file(path, timeout=timedelta(seconds=30))

        def cmd(machine: QemuMachine, action: str) -> str:
            name = "A" if machine is source else "B"
            return machine.succeed(f"peer command {name} {action}").strip()

        def caught_up(check: str) -> str:
            quiet = False
            for _ in range(12):
                replies = [cmd(machine, "pull") for machine in (source, follower)]
                if quiet and replies == ["0", "0"]:
                    left = cmd(source, check)
                    assert len(left) == 64 and left == cmd(follower, check)
                    return left
                quiet = replies == ["0", "0"]
            raise AssertionError("attribute repair never settled")

        def start_voter(machine: QemuMachine, member: str) -> str:
            public = follower.succeed(f"base64 -w0 {root}/node.pem")
            machine.succeed(f"echo {public} | base64 -d > {root}/coordinator.pem")
            machine.succeed(f"systemd-run --unit=voter $(which datom-fixture) generation-{member}")
            machine.wait_for_file(f"{root}/switch-id", timeout=timedelta(seconds=45))
            key = machine.succeed(f"cat {root}/switch-id").strip()
            assert len(key) == 64 and key.isalnum()
            machine.succeed(
                f"systemd-run --unit=vote-serve $(which datom-relay) serve --ballots "
                f"--stream {key} --host 0.0.0.0 --port 4049 --socket {root}/switch-out.sock "
                f"--cert {root}/node.pem --key {root}/node.key --peer {root}/coordinator.pem"
            )
            machine.wait_for_open_port(4049)
            return key

        def connect_voter(machine: QemuMachine, member: str, key: str) -> None:
            public = machine.succeed(f"base64 -w0 {root}/node.pem")
            path = f"{root}/switch-{member}.sock"
            follower.succeed(f"echo {public} | base64 -d > {root}/{member}.pem && rm -f {path}")
            follower.succeed(
                f"systemd-run --unit=vote-{member} $(which datom-relay) pull --ballots "
                f"--stream {key} --host {machine.name} --port 4049 --socket {path} "
                f"--cert {root}/node.pem --key {root}/node.key --peer {root}/{member}.pem"
            )
            follower.wait_for_file(path, timeout=timedelta(seconds=30))

        boot_peer(witness)
        central = start_voter(witness, "central")
        east = start_voter(source, "east")
        assert central != east
        connect_voter(witness, "central", central)
        a = attributes(source, "A")
        b = attributes(follower, "B")
        route(source, "serve", "0.0.0.0", "A", a)
        route(follower, "pull", "source", "A", a)
        route(source, "pull", "follower", "B", b)
        cmd(source, "seed")
        assert cmd(follower, "pull") == "0"
        source.succeed("systemctl stop attrs-serve")
        for machine in (source, follower):
            assert cmd(machine, "offline") == "offline"
            cmd(machine, "branch")
        queued = cmd(follower, "queue")
        assert len(queued) == 64
        with subtest("cut power after retirement but before the route commits"):
            follower.succeed("systemd-run --unit=rotate $(which datom-fixture) generation-start")
            follower.wait_for_file(f"{root}/switch-cut", timeout=timedelta(seconds=45))
            follower.succeed("systemctl is-active --quiet rotate.service")
            follower.crash()
        assert cmd(source, "4") == "5"
        follower.start()
        follower.wait_for_unit("multi-user.target")
        assert follower.succeed(f"cat {root}/saved-prefix").strip() == saved
        assert follower.succeed(f"cat {root}/mirror-prefix").strip() == tip_hash
        follower.succeed("datom-fixture mirror-recover")
        with subtest("recover with a different voting pair and reject the old publisher"):
            connect_voter(witness, "central", central)
            connect_voter(source, "east", east)
            follower.succeed("datom-fixture generation-resume")
        assert attributes(follower, "B") == b
        assert cmd(follower, "read") == "2"
        assert cmd(follower, "pending") == "1"
        assert cmd(follower, "8") == "10"
        assert cmd(follower, "tip") == queued
        assert cmd(follower, "pending") == "0"
        assert cmd(follower, "8") == "10"
        route(follower, "serve", "0.0.0.0", "B", b)
        route(follower, "pull", "source", "A", a)
        route(source, "serve", "0.0.0.0", "A", a)
        cmd(source, "pull")
        cmd(follower, "pull")
        cmd(source, "16")
        cmd(follower, "32")
        caught_up("conflict")
        cmd(follower, "resolve")
        expected = caught_up("verified")
        tip = cmd(source, "tip")
        assert len(tip) == 64
        def start_witness(tag: str, base_port: int) -> None:
            witness.succeed(f"systemd-run --unit={tag}-witness $(which datom-fixture) {tag}-witness")
            witness.wait_for_file(f"{root}/{tag}-id", timeout=timedelta(seconds=45))
            endpoint = witness.succeed(f"cat {root}/{tag}-id").strip()
            assert len(endpoint) == 64 and endpoint.isalnum()
            cert = witness.succeed(f"base64 -w0 {root}/node.pem")
            for publisher, port in ((source, base_port), (follower, base_port + 1)):
                public = publisher.succeed(f"base64 -w0 {root}/node.pem")
                witness.succeed(f"echo {public} | base64 -d > {root}/{tag}-{port}.pem")
                witness.succeed(
                    f"systemd-run --unit={tag}-{port} $(which datom-relay) serve --ballots "
                    f"--stream {endpoint} --host 0.0.0.0 --port {port} --socket {root}/{tag}-voter.sock "
                    f"--cert {root}/node.pem --key {root}/node.key --peer {root}/{tag}-{port}.pem"
                )
                witness.wait_for_open_port(port)
                publisher.succeed(f"echo {cert} | base64 -d > {root}/{tag}-witness.pem")
                publisher.succeed(
                    f"systemd-run --unit={tag}-peer $(which datom-relay) pull --ballots "
                    f"--stream {endpoint} --host witness --port {port} --socket {root}/{tag}-peer.sock "
                    f"--cert {root}/node.pem --key {root}/node.key --peer {root}/{tag}-witness.pem"
                )
                publisher.wait_for_file(f"{root}/{tag}-peer.sock", timeout=timedelta(seconds=30))

        with subtest("reserve a confirmed prefix on a separate output host"):
            start_witness("hosts", 4050)
            source.succeed("datom-fixture hosts-offer")
            page = source.succeed(f"base64 -w0 {root}/hosts-page")
            follower.succeed(f"echo {page} | base64 -d > {root}/hosts-page")
            follower.succeed("datom-fixture hosts-reserve")
            source.succeed("datom-fixture hosts-retire")
        with subtest("power off after the output vote before any cache append"):
            start_witness("pub", 4052)
            source.succeed("systemd-run --unit=pub-old $(which datom-fixture) pub-old")
            source.wait_for_file(f"{root}/pub-cut", timeout=timedelta(seconds=45))
            source.succeed("systemctl is-active --quiet pub-old.service")
            source.crash()
            follower.succeed(f"test ! -e {root}/pub-old-out && datom-fixture pub-new")
        with subtest("recover the next output with the previous host powered off"):
            follower.succeed(f"test ! -e {root}/hosts-old-out && datom-fixture hosts-finish")
        assert cmd(follower, "read") == "63"
        with subtest("recover the selected publisher after losing the east voter"):
            follower.succeed("datom-fixture generation-check")
        source.start()
        source.wait_for_unit("multi-user.target")
        assert attributes(source, "A") == a
        assert cmd(source, "tip") == tip
        assert cmd(source, "verified") == expected

        with subtest("power off the dispatch gateway before its replacement takes ownership"):
            start_witness("gw", 4054)
            # Persist only provisioning, before opening the assignment and grant stores.
            source.succeed(f"sync {root}/gw-witness.pem {root}")
            pin = witness.succeed(f"base64 -w0 {root}/node.pem")
            source.succeed("systemd-run --unit=gw-east $(which datom-fixture) gw-east")
            source.wait_for_file(f"{root}/gw-active", timeout=timedelta(seconds=45))
            for machine, other in ((source, follower), (follower, source)):
                peer_cert = other.succeed(f"base64 -w0 {root}/node.pem")
                machine.succeed(f"echo {peer_cert} | base64 -d > {root}/gw-copy.pem")
            repair = source.succeed(f"cat {root}/gw-source-id").strip()
            assert len(repair) == 64 and repair.isalnum()
            source.succeed(
                f"systemd-run --unit=gw-repair $(which datom-relay) serve --attributes "
                f"--stream {repair} --host 0.0.0.0 --port 4057 --socket {root}/gw-source.sock "
                f"--cert {root}/node.pem --key {root}/node.key --peer {root}/gw-copy.pem"
            )
            source.wait_for_open_port(4057)
            print("Gateway peer addresses:", follower.succeed("getent ahosts source"))
            # Same stream and identity. A short timeout cannot consume
            # the confirmation or catch-up budget on the other relay.
            for poll_route, budget in (("repair", 1000), ("probe", 250)):
                follower.succeed(
                    f"systemd-run --unit=gw-pull-{poll_route} $(which datom-relay) pull --attributes "
                    f"--exchange-ms {budget} --stream {repair} --host source --port 4057 "
                    f"--socket {root}/gw-{poll_route}.sock --cert {root}/node.pem "
                    f"--key {root}/node.key --peer {root}/gw-copy.pem"
                )
                follower.wait_for_file(f"{root}/gw-{poll_route}.sock", timeout=timedelta(seconds=30))
            follower.succeed("systemd-run --unit=gw-west $(which datom-fixture) gw-west")
            follower.wait_for_file(f"{root}/gw-warm", timeout=timedelta(seconds=45))
            proof = follower.succeed(f"cat {root}/gw-coverage").strip()
            assert len(proof) == 64 and proof.isalnum()
            follower.succeed(
                f"systemd-run --unit=copy-reply $(which datom-relay) serve --attributes "
                f"--stream {proof} --host 0.0.0.0 --port 4056 --socket {root}/gw-receive.sock "
                f"--cert {root}/node.pem --key {root}/node.key --peer {root}/gw-copy.pem"
            )
            follower.wait_for_open_port(4056)
            source.succeed(
                f"systemd-run --unit=copy-check $(which datom-relay) pull --attributes "
                f"--stream {proof} --host follower --port 4056 --socket {root}/gw-proof.sock "
                f"--cert {root}/node.pem --key {root}/node.key --peer {root}/gw-copy.pem"
            )
            source.wait_for_file(f"{root}/gw-proof.sock", timeout=timedelta(seconds=30))
            # A reader on the third guest sees only the public count protocol.
            for site, name, host, budget in ((source, "east", "source", 2000),
                                             (follower, "west", "follower", 10000)):
                endpoint = site.succeed(f"cat {root}/gw-count-id").strip()
                assert len(endpoint) == 64 and endpoint.isalnum()
                site.succeed(
                    f"systemd-run --unit=count-serve $(which datom-relay) serve --counts "
                    f"--stream {endpoint} --host 0.0.0.0 --port 4059 --socket {root}/gw-{name}.sock "
                    f"--cert {root}/node.pem --key {root}/node.key --peer {root}/gw-witness.pem"
                )
                site.wait_for_open_port(4059)
                public = site.succeed(f"base64 -w0 {root}/node.pem")
                witness.succeed(
                    f"echo {public} | base64 -d > {root}/count-{name}.pem && "
                    f"systemd-run --unit=count-{name} $(which datom-relay) pull --counts "
                    f"--stream {endpoint} --host {host} --port 4059 --socket {root}/gw-{name}.sock "
                    f"--exchange-ms {budget} --cert {root}/node.pem --key {root}/node.key "
                    f"--peer {root}/count-{name}.pem"
                )
                witness.wait_for_file(f"{root}/gw-{name}.sock", timeout=timedelta(seconds=30))
            witness.succeed("systemd-run --unit=gw-reader $(which datom-fixture) gw-reader")
            witness.wait_for_file(f"{root}/gw-browser.sock", timeout=timedelta(seconds=30))
            witness.succeed(
                "systemd-run --unit=gw-browser --working-directory=/var/lib/project "
                "--setenv=DATOM_GATEWAY_FAIL=approved --setenv=DATOM_GATEWAY_EXPIRY=1 --setenv=HOME=/tmp "
                "--setenv=CHROME_BIN=$(which chromium) "
                f"$(which node) examples/datom-live/counts.cjs --live {root}/gw-browser.sock"
            )
            witness.wait_for_file(f"{root}/gw-browser-ready", timeout=timedelta(seconds=45))
            source.succeed(f"touch {root}/gw-warm")
            witness.succeed(f"touch {root}/gw-go")
            source.wait_for_file(f"{root}/gw-queued", timeout=timedelta(seconds=45))
            source.succeed("systemctl is-active --quiet gw-east.service")
            source.crash()
            # West must detect the lost repair source and win its own vote.
            follower.wait_for_file(f"{root}/gw-west-done", timeout=timedelta(seconds=60))
            follower.succeed("journalctl -u gw-west | grep 'under the original majority approval'")
            phases = follower.succeed(f"cat {root}/gw-recovery-ms").split()
            detection, promotion, delivery = map(int, phases)
            print(f"West recovery ms: detection={detection} promotion={promotion} delivery={delivery}")
            assert 0 <= detection < 10000 and promotion >= 0 and delivery >= 0

        with subtest("Chromium follows both gateways over TLS through power loss and withdrawal"):
            witness.wait_for_file(f"{root}/gw-reader-done", timeout=timedelta(seconds=30))
            witness.wait_until_succeeds("! systemctl is-active gw-browser", timeout=timedelta(seconds=30))
            witness.succeed("journalctl -u gw-browser | grep 'Chromium followed the handoff'")
            witness.succeed("journalctl -u gw-browser | grep 'Short view expired during handoff'")
            witness.succeed("journalctl -u gw-browser | grep 'Withdrawal cleared before storage'")
            print(witness.succeed("journalctl -u gw-browser -o cat | grep 'Chromium DOM milliseconds'"))
            reader_gap = int(witness.succeed(f"cat {root}/gw-reader-ms"))
            print("Reader route", witness.succeed(f"cat {root}/gw-reader-route"))
            print(f"Reader gap over pinned TLS in ms: {reader_gap}")
            assert 0 < reader_gap < 30000

        with subtest("reject stale local calendar approval after reboot and majority withdrawal"):
            source.start()
            source.wait_for_unit("multi-user.target")
            assert source.succeed(f"base64 -w0 {root}/gw-witness.pem") == pin
            endpoint = witness.succeed(f"cat {root}/gw-id").strip()
            source.succeed(
                f"rm -f {root}/gw-peer.sock && systemd-run --unit=gw-rejoin $(which datom-relay) pull --ballots "
                f"--stream {endpoint} --host witness --port 4054 --socket {root}/gw-peer.sock "
                f"--cert {root}/node.pem --key {root}/node.key --peer {root}/gw-witness.pem"
            )
            source.wait_for_file(f"{root}/gw-peer.sock", timeout=timedelta(seconds=30))
            assert "confirmed majority withdrawal" in source.succeed("datom-fixture gw-reopen")
    with subtest("cut both writable guests after durable acceptance before receipt"):
        edit_dir = f"{root}/edit"
        edit_timeout = timedelta(seconds=45)

        def edit_logs(machine: QemuMachine) -> str:
            # Read from the guest page cache. Never flush the guest for this check.
            report = machine.succeed(f"cd {edit_dir} && wc -c */ec.wal && sha256sum */ec.wal")
            assert report.count("/ec.wal") == 4
            print(machine.name, report)
            return report

        def edit_link(sender: QemuMachine, receiver: QemuMachine, phase: str) -> None:
            side = "west" if receiver is follower else "east"
            receiver.succeed(
                f"rm -f {edit_dir}/receiver.sock && "
                f"systemd-run --unit=edit-receive $(which datom-fixture) edit-{phase} {side}"
            )
            receiver.wait_for_file(f"{edit_dir}/{phase}", timeout=edit_timeout)
            key = receiver.succeed(f"cat {edit_dir}/{phase}").strip()
            assert len(key) == 64
            # The rotation drill above installed both new pins in allowed.pem.
            upstream = "hold" if phase == "hold" else "receiver"
            receiver.succeed(
                f"systemd-run --unit=edit-serve $(which datom-relay) serve --edits "
                f"--stream {key} --host 0.0.0.0 --port 4058 --socket {edit_dir}/{upstream}.sock "
                f"--cert {root}/node.pem --key {root}/node.key --peer {root}/allowed.pem"
            )
            receiver.wait_for_open_port(4058)
            sender.succeed(
                f"rm -f {edit_dir}/sender.sock && "
                f"systemd-run --unit=edit-pull $(which datom-relay) pull --edits "
                f"--stream {key} --host {receiver.name} --port 4058 --socket {edit_dir}/sender.sock "
                f"--cert {root}/node.pem --key {root}/node.key --peer {root}/allowed.pem"
            )
            sender.wait_for_file(f"{edit_dir}/sender.sock", timeout=edit_timeout)

        for machine, side in ((source, "east"), (follower, "west")):
            machine.succeed(f"mkdir -m700 {edit_dir} && sync && datom-fixture edit-seed {side}")
        # Provision just the agreed pins. All private input batches must
        # come from the source over the pinned projection relay.
        counts_dir = f"{root}/counts"
        source.succeed(f"mkdir -m700 {counts_dir} && datom-fixture seed-counts")
        count_pins = source.succeed(f"base64 -w0 {counts_dir}/pins")
        count_route = source.succeed(f"cat {counts_dir}/route").strip()
        assert len(count_route) == 64 and set(count_route) <= set("0123456789abcdef")

        def count_link(recovering: bool) -> None:
            for machine in (source, follower):
                machine.succeed(
                    f"mkdir -p -m700 {counts_dir} && rm -f {counts_dir}/*.sock && "
                    f"echo {count_pins} | base64 -d > {counts_dir}/pins"
                )
            count_options = (
                f"--stream {count_route} --port 4060 --cert {root}/node.pem "
                f"--key {root}/node.key --peer {root}/allowed.pem"
            )
            follower.succeed(
                f"systemd-run --unit=count-input $(which datom-relay) pull {count_options} "
                f"--host source --socket {counts_dir}/pull.sock"
            )
            follower.wait_for_file(f"{counts_dir}/pull.sock", timeout=edit_timeout)
            if recovering:
                assert "Retained batch 10" in follower.succeed("datom-fixture offline-counts")
            source.succeed("systemd-run --unit=count-source $(which datom-fixture) serve-counts")
            source.wait_for_file(f"{counts_dir}/source.sock", timeout=edit_timeout)
            source.succeed(
                f"systemd-run --unit=count-output $(which datom-relay) serve {count_options} "
                f"--host 0.0.0.0 --socket {counts_dir}/source.sock"
            )
            source.wait_for_open_port(4060)

        count_link(False)
        follower.succeed("systemd-run --unit=counts-cut $(which datom-fixture) copy-counts")
        follower.wait_for_file(f"{counts_dir}/synced", timeout=edit_timeout)
        follower.succeed("systemd-run --unit=group-cut $(which datom-fixture) group-cut")
        follower.wait_for_file(f"{root}/group/receipts", timeout=edit_timeout)
        receipt_ids = follower.succeed(f"cat {root}/group/receipts").strip()
        assert len(receipt_ids.split(",")) == 8
        assert all(len(x) == 64 and set(x) <= set("0123456789abcdef") for x in receipt_ids.split(","))
        edit_link(source, follower, "hold")
        follower.succeed("systemd-run --unit=seal-cut $(which datom-fixture) seal-power-cut")
        follower.wait_for_file(f"{root}/sealed/ready", timeout=edit_timeout)
        follower.succeed("systemctl is-active --quiet seal-cut")
        source.succeed("systemd-run --unit=edit-cut $(which datom-fixture) edit-cut east")
        follower.wait_for_file(f"{edit_dir}/withheld", timeout=edit_timeout)
        west_logs = edit_logs(follower)
        follower.succeed("systemctl is-active --quiet group-cut")
        follower.succeed("systemctl is-active --quiet counts-cut")
        follower.crash()
        source.wait_for_file(f"{edit_dir}/uncertain", timeout=edit_timeout)
        east_logs = edit_logs(source)
        source.crash()

        for machine in (source, follower):
            machine.start()
            machine.wait_for_unit("multi-user.target")
        recovered_west = edit_logs(follower)
        recovered_east = edit_logs(source)
        assert west_logs == recovered_west and east_logs == recovered_east
        with subtest("resume count replication over pinned TLS after both guests lose power"):
            count_link(True)
            recovered_counts = follower.succeed("datom-fixture recover-counts")
            print(recovered_counts)
            assert "caught up to 12 tasks and 12 matches" in recovered_counts
        with subtest("seed a fresh count window over a separate pinned checkpoint route"):
            # The driver transfers the approved descriptor, never the private payload.
            expected_counts = source.succeed(f"base64 -w0 {counts_dir}/expected")
            checkpoint_route = source.succeed(f"cat {counts_dir}/checkpoint-route").strip()
            assert len(checkpoint_route) == 64 and set(checkpoint_route) <= set("0123456789abcdef")
            assert checkpoint_route != count_route
            checkpoint_options = (
                f"--stream {checkpoint_route} --port 4061 --cert {root}/node.pem "
                f"--key {root}/node.key --peer {root}/allowed.pem"
            )
            source.succeed(
                f"systemd-run --unit=checkpoint-out $(which datom-relay) serve {checkpoint_options} "
                f"--host 0.0.0.0 --socket {counts_dir}/checkpoint.sock"
            )
            source.wait_for_open_port(4061)
            follower.succeed(
                f"echo {expected_counts} | base64 -d > {counts_dir}/expected && "
                f"systemd-run --unit=checkpoint-in $(which datom-relay) pull {checkpoint_options} "
                f"--host source --socket {counts_dir}/restore.sock"
            )
            follower.wait_for_file(f"{counts_dir}/restore.sock", timeout=edit_timeout)
            replaced = follower.succeed("datom-fixture replace-counts")
            print(replaced)
            assert "restored checkpoint 9 and applied batches 10 through 12" in replaced
        with subtest("recover concurrent receipts in commit order and rebuild the availability join"):
            print(follower.succeed(f"datom-fixture group-recover {receipt_ids}"))
        with subtest("drop the unpublished overwrite and resume from the sealed prefix"):
            print(follower.succeed("datom-fixture seal-recover"))
            print(follower.succeed("TMPDIR=/var/lib/relay DATOM_TIMINGS=1 datom-fixture seal-measure"))
        for sender, receiver, side in ((source, follower, "east"), (follower, source, "west")):
            edit_link(sender, receiver, "serve")
            sender.succeed(f"datom-fixture edit-send {side}")
            receiver.wait_for_file(f"{edit_dir}/accepted", timeout=edit_timeout)
            receiver.wait_until_succeeds("! systemctl is-active edit-receive", timeout=edit_timeout)
        histories = []
        for machine, side in ((source, "east"), (follower, "west")):
            report = machine.succeed(f"datom-fixture edit-verify {side}").strip()
            print(report)
            histories.append(report.split(":history ")[-1])
        assert len(histories[0]) == 64 and histories[0] == histories[1]
    with subtest("compare individual and shared publication on the guest disk"):
        print(follower.succeed("TMPDIR=/var/lib/relay DATOM_TIMINGS=1 datom-fixture group-measure"))
    with subtest("lose power after retiring a count window before its directory decision"):
        source.succeed("systemctl stop count-source")
        start_witness("window", 4062)
        source.succeed(f"sync {root}/window-witness.pem {counts_dir}/pins {root} && datom-fixture window-offer")
        follower.succeed("datom-fixture window-reserve")
        source.succeed("systemd-run --unit=retiring $(which datom-fixture) window-cut")
        source.wait_for_file(f"{root}/window-retired", timeout=edit_timeout)
        source.succeed("systemctl is-active --quiet retiring")
        source.crash()
        pending = follower.succeed("datom-fixture window-pending")
        print(pending)
        assert "refused promotion" in pending and "Served 12 confirmed matches" in pending
        source.start()
        source.wait_for_unit("multi-user.target")
        endpoint = witness.succeed(f"cat {root}/window-id").strip()
        assert len(endpoint) == 64 and endpoint.isalnum()
        source.succeed(
            f"rm -f {root}/window-peer.sock && systemd-run --unit=window-peer $(which datom-relay) pull --ballots "
            f"--stream {endpoint} --host witness --port 4062 --socket {root}/window-peer.sock "
            f"--cert {root}/node.pem --key {root}/node.key --peer {root}/window-witness.pem"
        )
        source.wait_for_file(f"{root}/window-peer.sock", timeout=edit_timeout)
        assert "East remains fenced" in source.succeed("datom-fixture window-retry")
    with subtest("confirm shared records before losing the publisher"):
        start_witness("shared", 4069)

        def connect_records(server: QemuMachine, client: QemuMachine, host: str, tag: str, port: int) -> None:
            server.wait_for_file(f"{root}/{tag}-id", timeout=edit_timeout)
            key = server.succeed(f"cat {root}/{tag}-id").strip()
            assert len(key) == 64 and key.isalnum()
            for node, other in ((server, client), (client, server)):
                cert = other.succeed(f"base64 -w0 {root}/node.pem")
                node.succeed(f"echo {cert} | base64 -d > {root}/{tag}.pem")
            for machine, mode, target, suffix in ((server, "serve", "0.0.0.0", "voter"),
                                                   (client, "pull", host, "peer")):
                machine.succeed(
                    f"systemd-run --unit=shared-{tag} $(which datom-relay) {mode} --attributes "
                    f"--stream {key} --host {target} --port {port} --socket {root}/{tag}-{suffix}.sock "
                    f"--cert {root}/node.pem --key {root}/node.key --peer {root}/{tag}.pem"
                )
                if mode == "serve":
                    server.wait_for_open_port(port)
            client.wait_for_file(f"{root}/{tag}-peer.sock", timeout=edit_timeout)

        source.succeed("systemd-run --unit=shared-seed -p RemainAfterExit=yes $(which datom-fixture) shared-seed")
        connect_records(source, follower, "source", "facts", 4071)
        follower.succeed("systemd-run --unit=shared-copy -p RemainAfterExit=yes $(which datom-fixture) shared-copy")
        connect_records(follower, source, "follower", "proof", 4072)
        source.wait_until_succeeds("test $(systemctl show shared-seed -p SubState --value) = exited", timeout=edit_timeout)
        source.succeed("systemd-run --unit=shared-east $(which datom-fixture) shared-east")
        source.wait_for_file(f"{root}/shared-cut", timeout=edit_timeout)
        follower.wait_until_succeeds("test $(systemctl show shared-copy -p SubState --value) = exited", timeout=edit_timeout)
        connect_records(source, follower, "source", "primary", 4075)
        source_absent = f"test ! -e {root}/shared/east && test ! -e {root}/shared/from"
        witness.succeed("systemd-run --unit=shared-spare -p RemainAfterExit=yes $(which datom-fixture) shared-spare")
        connect_records(witness, follower, "witness", "replacement", 4074)
        follower.succeed("systemd-run --unit=shared-west-voter $(which datom-fixture) shared-west-voter")
        follower.wait_for_file(f"{root}/observer-id", timeout=edit_timeout)
        follower.succeed(f"{source_absent} && systemd-run --unit=shared-recover -p RemainAfterExit=yes $(which datom-fixture) shared-recover")
        connect_records(follower, witness, "follower", "refill", 4073)
        follower.wait_for_file(f"{root}/shared-armed", timeout=edit_timeout)
        follower.succeed("systemd-run --unit=shared-observe -p RemainAfterExit=yes $(which datom-fixture) shared-observe")
        follower.wait_for_file(f"{root}/reader-ready", timeout=edit_timeout)
    with subtest("choose independent count factors before losing the east publisher"):
        start_witness("shard", 4067)
        follower.succeed("datom-fixture shard-west")
        source.succeed("systemd-run --unit=shard-east $(which datom-fixture) shard-east")
        source.wait_for_file(f"{root}/shard-cut", timeout=edit_timeout)
    with subtest("lose a count publisher permanently after a quorum vote before cache sync"):
        start_witness("chosen", 4064)
        witness.wait_for_file(f"{root}/chosen-next-id", timeout=edit_timeout)
        second = witness.succeed(f"cat {root}/chosen-next-id").strip()
        assert len(second) == 64 and second.isalnum()
        assert second != witness.succeed(f"cat {root}/chosen-id").strip()
        witness.succeed(
            f"systemd-run --unit=chosen-next $(which datom-relay) serve --ballots "
            f"--stream {second} --host 0.0.0.0 --port 4066 --socket {root}/chosen-next-voter.sock "
            f"--cert {root}/node.pem --key {root}/node.key --peer {root}/chosen-4065.pem"
        )
        witness.wait_for_open_port(4066)
        follower.succeed(
            f"systemd-run --unit=chosen-next $(which datom-relay) pull --ballots "
            f"--stream {second} --host witness --port 4066 --socket {root}/chosen-next-peer.sock "
            f"--cert {root}/node.pem --key {root}/node.key --peer {root}/chosen-witness.pem"
        )
        follower.wait_for_file(f"{root}/chosen-next-peer.sock", timeout=edit_timeout)
        follower.succeed("systemd-run --unit=chosen-west --property=RemainAfterExit=yes $(which datom-fixture) chosen-west")
        follower.wait_for_file(f"{root}/chosen-ready", timeout=edit_timeout)
        source.succeed("systemd-run --unit=chosen-east $(which datom-fixture) chosen-east")
        source.wait_for_file(f"{root}/chosen-cut", timeout=timedelta(seconds=45))
        source.succeed("systemctl is-active --quiet chosen-east")
        follower.succeed(f"test ! -e {root}/shared-detected && systemctl is-active --quiet shared-recover")
        source.succeed("systemctl is-active --quiet shard-east && systemctl is-active --quiet shared-east")
        source.crash()
        follower.succeed(f"touch {root}/reader-cut")
        follower.succeed(f"test ! -e {root}/chosen-east && test ! -e {root}/chosen-east-cache && touch {root}/chosen-down")
        follower.wait_until_succeeds("test $(systemctl show chosen-west --property=SubState --value) = exited", timeout=edit_timeout)
        recovered = follower.succeed("journalctl -u chosen-west -o cat")
        print(recovered)
        assert "Desk seven advanced while the first partition was offline" in recovered
        assert "Verified both partitions" in recovered
        follower.succeed("test $(systemctl show chosen-west --property=Result --value) = success")
        assert "West restored checkpoint 1 from voters" in recovered
        assert "West recovered four matches and published two without East. Desk two gained 96." in recovered
    with subtest("recover shared records with a competing local edit"):
        for restore_guest, unit in ((follower, "shared-recover"), (witness, "shared-spare"), (follower, "shared-observe")):
            restore_guest.wait_until_succeeds(f"test $(systemctl show {unit} -p SubState --value) = exited", timeout=edit_timeout)
            restore_guest.succeed(f"test $(systemctl show {unit} -p Result --value) = success")
        observed = follower.succeed("journalctl -u shared-observe -o cat")
        print(observed)
        assert "Private reader samples" in observed and "Reader milliseconds" in observed
        follower.succeed("systemctl stop shared-west-voter")
        answer = follower.succeed("journalctl -u shared-recover -o cat")
        print(answer)
        assert "West detected missed probes" in answer
        assert "Backup requests across three publication attempts" in answer
        assert "West recovered the disputed job and resolved it once" in answer
        assert "Spare recomputed all counts" in witness.succeed("datom-fixture shared-check")
    with subtest("resume a count product after losing a source and both query caches"):
        answer = follower.succeed(f"test ! -e {root}/shard-east && datom-fixture shard-recover")
        print(answer)
        assert "West recovered 262144 matches without East and added 512" in answer
    with subtest("resume the retired count window without its former host"):
        result = follower.succeed(f"test ! -e {counts_dir}/east && datom-fixture window-finish")
        print(result)
        assert "published batch 13 once" in result
  '';
}

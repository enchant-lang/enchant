#!/usr/bin/env bash
# Deploy ecvmd (the ecvm control plane) to the Build host.
#
#   enchant-native/init/ecvm/deploy-build.sh            # deploy the working tree
#   enchant-native/init/ecvm/deploy-build.sh rollback   # back to the previous release
#
# A release is a directory under ~/ecvm/releases on Build (binary + init tree);
# ~/ecvm/current points at the live one. ecvmd runs as the beam-build user's
# systemd unit `ecvmd`, on 127.0.0.1:8790 only. Work reaches it through
# `work serve ecvm` (an SSH tunnel behind the station's identity check).
set -euo pipefail
HOST=${ECVM_BUILD_HOST:-beam-build-station}
here="$(cd "$(dirname "$0")/../.." && pwd)"   # enchant-native/
repo="$(cd "$here/.." && pwd)"

if [ "${1:-}" = rollback ]; then
  ssh "$HOST" 'set -e; cd ~/ecvm/releases; prev=$(ls -1t | sed -n 2p); [ -n "$prev" ]; ln -sfn ~/ecvm/releases/$prev ~/ecvm/current; systemctl --user restart ecvmd; echo "rolled back to $prev"'
  exit 0
fi

bin="$here/target/release/enchant-native"
[ -x "$bin" ] || { echo "build enchant-native first (cargo build --release)" >&2; exit 1; }
rev="$(git -C "$repo" rev-parse --short HEAD)$(git -C "$repo" diff --quiet || echo -dirty)"
rel="$rev-$(date +%Y%m%d%H%M%S)"
guest="$(readlink -f "${ECVM_GUEST:-$HOME/.cache/ecvm/guest}")"
busybox="$(readlink -f "${ECVM_BUSYBOX_DIR:-$HOME/.cache/ecvm/guest-2}")"
deps="$(ldd "$bin" | awk '{print $3}' | grep /nix/store | sed -E 's|(/nix/store/[^/]+).*|\1|' | sort -u | tr '\n' ' ')"

# The guest kernel, busybox and the binary's libraries must exist on Build.
missing=$(printf '%s\n' "$guest" "$busybox" $deps | ssh "$HOST" 'while read p; do [ -e "$p" ] || echo "$p"; done')
[ -z "$missing" ] || { echo "missing on $HOST (build them there first): $missing" >&2; exit 1; }

# ecvm precompiled: pool members start in ~10 ms instead of compiling
img="$(mktemp -d)/ecvm.ecimg"
( cd "$here" && "$bin" image build init/ecvm.ec -I init -I ../priv/compat -I ../priv/lib -I ../priv/std \
    --core=../priv/boot/core.bl --keep-repl -o "$img" >/dev/null )
ssh "$HOST" "mkdir -p ~/ecvm/releases/$rel/bin ~/ecvm/releases/$rel/share/enchant-native ~/.local/share/ecvm ~/.config/systemd/user"
rsync -a "$bin" "$HOST:ecvm/releases/$rel/bin/"
rsync -a "$img" "$HOST:ecvm/releases/$rel/share/ecvm.ecimg"
# the standard library, where the binary looks for it (../share/enchant-native/priv)
prev=$(ssh "$HOST" 'readlink -f ~/ecvm/current 2>/dev/null || true')
rsync -a --exclude 'native/' ${prev:+--link-dest="$prev/share/enchant-native/priv"} "$repo/priv/" "$HOST:ecvm/releases/$rel/share/enchant-native/priv/"
rsync -a --exclude 'demos/*/frames' --exclude '.local' "$here/init/" "$HOST:ecvm/releases/$rel/init/"

# The shared key: ecvmd (bound to Build's tailnet address) refuses callers
# without it; Work's gate adds it. Mode 600 on both hosts, never on a command line.
keyf="$HOME/.config/ecvm/key"
if [ ! -s "$keyf" ]; then
  mkdir -p "$(dirname "$keyf")"; (umask 077; head -c 32 /dev/urandom | base64 > "$keyf")
fi
ssh "$HOST" 'mkdir -p ~/.config/ecvm && umask 077 && cat > ~/.config/ecvm/key' < "$keyf"
bind=$(ssh "$HOST" "ip -4 -o addr show tailscale0 | awk '{print \$4}' | cut -d/ -f1")
ssh "$HOST" "echo http://$bind:8790 > ~/.config/ecvm/url"   # for `work run --vm` on the station
mkdir -p "$HOME/.config/ecvm"; echo "http://$bind:8790" > "$HOME/.config/ecvm/url"   # and on this host, for ecctl vm

ssh "$HOST" "cat > ~/.config/systemd/user/ecvmd.service" <<UNIT
[Unit]
Description=ecvmd — Enchant-native VM control plane
After=network.target

[Service]
WorkingDirectory=%h/ecvm/current/init
ExecStart=%h/ecvm/current/bin/enchant-native run ecvmd.ec
Environment=HOST=$bind PORT=8790
Environment=ECVM_KEY_FILE=%h/.config/ecvm/key
Environment=ECVM_ENCHANT=%h/ecvm/current/bin/enchant-native
Environment=ECVM_IMAGE=%h/ecvm/current/share/ecvm.ecimg
Environment=ECVM_STATE=%h/.local/share/ecvm
Environment=ECVM_TEMPLATE_NAME=${ECVM_TEMPLATE_NAME:-showcase}
Environment=ECVM_POOL=${ECVM_POOL:-48}
Environment=ECVM_KERNEL=$guest/vmlinux
Environment=ECVM_BUSYBOX=$busybox/bin/busybox
Environment="ECVM_EC_DEPS=$deps"
Environment="ECVM_ALLOW=${ECVM_ALLOW:-example.com github.com *.github.com *.githubusercontent.com cache.nixos.org pypi.org files.pythonhosted.org crates.io static.crates.io index.crates.io}"
Restart=always
RestartSec=2
TasksMax=4096
LimitNOFILE=65536

[Install]
WantedBy=default.target
UNIT

ssh "$HOST" "ln -sfn ~/ecvm/releases/$rel ~/ecvm/current && systemctl --user daemon-reload && systemctl --user enable ecvmd >/dev/null 2>&1; systemctl --user restart ecvmd && sleep 3 && systemctl --user is-active ecvmd && curl -sf -H @<(printf 'x-ecvm-key: %s' \$(cat ~/.config/ecvm/key)) $bind:8790/api/fleet >/dev/null && echo 'ecvmd $rel is up on Build ($bind:8790)'"
# keep the last five releases
ssh "$HOST" 'cd ~/ecvm/releases && ls -1t | tail -n +6 | xargs -r rm -rf'

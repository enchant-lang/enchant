#!/usr/bin/env bash
# One origin for the review and the editor it embeds:
#   /editor, /__ec/*  → the editor's Web target, bound to a real file
#   everything else   → the bl-org-dossier kit rendering review.ec.org
# work serve gives PORT; the two backends take fixed loopback ports.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
PORT=${PORT:-4795}
EDIT_PORT=${EDIT_PORT:-4793}
DOC_PORT=${DOC_PORT:-4794}
FILE=${EDIT_FILE:-$ROOT/examples/enchant_edit/pricing.ec}
KIT=${DOSSIER_KIT:-$HOME/.claude/skills/bl-org-dossier/kit}
BL=${BL:-/etc/profiles/per-user/othman/bin/bl}
CADDY=${CADDY:-/nix/store/95hr3qbmspavzzkwmbc7bf6bmlxi1ncd-caddy-2.11.7/bin/caddy}

(cd "$ROOT" && exec ./bin/ec run examples/enchant_edit.ec -- --target web --port "$EDIT_PORT" --file "$FILE") &
(cd "$KIT" && PORT=$DOC_PORT HOST=127.0.0.1 exec "$BL" serve serve.bl -- "$HERE/review.ec.org") &

# Answer nothing until both backends listen: a readiness probe that meets a
# refused connection waits; one that meets a 502 gives up.
until (exec 3<>/dev/tcp/127.0.0.1/"$EDIT_PORT") 2>/dev/null && (exec 3<>/dev/tcp/127.0.0.1/"$DOC_PORT") 2>/dev/null; do
  sleep 1
done

export PORT EDIT_PORT DOC_PORT
exec "$CADDY" run --adapter caddyfile --config "$HERE/Caddyfile"

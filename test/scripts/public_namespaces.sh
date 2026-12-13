#!/usr/bin/env bash
# Exercise discovery outside the source tree, using the installed libraries.
set -euo pipefail
ec="$(realpath "${1:?installed prefix}")/bin/ec"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"
unset ENCHANT_NATIVE_BIN ENCHANT_CORE_BL ENCHANT_COMPAT_EC
export HOME="$dir"
mkdir src
echo '{:paths ["src"]}' >env.ec
echo '(ns example.local)' >src/example.ec
"$ec" ask modules --json >roots.json
"$ec" ask modules ec --json >ec.json
"$ec" ask modules ec.dev --json >dev.json
"$ec" ask modules ui --tree --json >ui.json
"$ec" ask modules --all --json >all.json
python3 - <<'PY'
import json
def modules(file):
    data = json.load(open(file + '.json'))
    assert not data['errors'], data['errors']
    return {r['name']:r for r in data['results']}
assert set(modules('roots')) == {'ec', 'ecvm', 'ui', 'datom', 'auth', 'formal', 'enchant', 'example'}
assert set(modules('ec')) == {'ec.'+n for n in 'lang data io runtime dev compute'.split()}
assert set(modules('dev')) == {'ec.dev.'+n for n in 'build source live check tools'.split()}
ui = modules('ui')
assert ui['ui.render.web']['visibility'] == 'advanced'
assert not any(k.startswith('ui.internal') for k in ui)
all_names = modules('all')
assert {'ui', 'ui.internal.host', 'ecvmd', 'ec.dev.build.nix.host', 'datom.wal', 'example.local', 'ec.dev.source.smell'} <= all_names.keys()
assert {'ec.datom','ui.core','ec.code.smell','ec.dev.nix','ec.display'}.isdisjoint(all_names)
PY

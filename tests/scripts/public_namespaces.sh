#!/usr/bin/env bash
# Exercise discovery outside the source tree, using the installed libraries.
set -euo pipefail
ec="$(realpath "${1:?installed prefix}")/bin/ec"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"
unset ENCHANT_NATIVE_BIN ENCHANT_CORE ENCHANT_CORE_BL ENCHANT_COMPAT_EC
export HOME="$dir"
mkdir src
echo '{:paths ["src"]}' >env.ec
mkdir -p src/example
echo '(ns example.local)' >src/example/local.ec
"$ec" ask modules --json >roots.json
"$ec" ask modules ec --json >ec.json
"$ec" ask modules dev --json >dev.json
"$ec" ask modules ui --tree --json >ui.json
"$ec" ask modules --all --json >all.json
python3 - <<'PY'
import json
def modules(file):
    data = json.load(open(file + '.json'))
    assert not data['errors'], data['errors']
    return {r['name']:r for r in data['results']}
assert set(modules('roots')) == {'ec', 'ecvm', 'ui', 'datom', 'auth', 'logic', 'apis', 'compiler', 'dev', 'compute', 'gen', 'scenario', 'browser', 'workbench', 'example'}
assert set(modules('ec')) == {'ec.'+n for n in 'core data io system'.split()}
assert set(modules('dev')) == {'dev.'+n for n in 'benchmark build cli cluster mcp migrate realm repair repl source test verify workspace'.split()}
ui = modules('ui')
assert ui['ui.render.web']['visibility'] == 'advanced'
assert not any(k.startswith('ui.internal') for k in ui)
all_names = modules('all')
assert {'ui', 'ui.internal.host', 'ecvmd', 'dev.build.nix.host', 'datom.wal', 'example.local', 'dev.migrate', 'gen.harness', 'gen.chat', 'browser.kernel', 'scenario.runner.app', 'workbench.editor'} <= all_names.keys()
assert {'ec.datom','ui.core','ec.code.smell','dev.agent','enchant.editor','dev.nix','ec.display'}.isdisjoint(all_names)
PY

# A file and a same-named directory may coexist. An index is an ordinary namespace.
mkdir -p src/example/local
echo '(ns example.local) (def answer 41)' > src/example/local.ec
echo '(ns example.local.index) (def delta 1)' > src/example/local/index.ec
"$ec" eval "(do (require 'example.local 'example.local.index) (assert (= 42 (+ example.local/answer example.local.index/delta))))"
"$ec" eval "(do (require 'datom 'datom.index 'ui.render) (assert (ui.render/resolve-asset \"packages/ui/assets/enchant-browser.wasm\")))"

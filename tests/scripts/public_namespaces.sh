#!/usr/bin/env bash
# Exercise discovery outside the source tree, using the installed libraries.
set -euo pipefail
ec="$(realpath "${1:?installed prefix}")/bin/ec"
review_test=$(realpath "$(dirname "$0")/review_cli.py")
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
for root in integrations gateway auth datom ecvm editor rig vc; do
  "$ec" ask modules "$root" --json >"$root.json"
done
"$ec" ask modules --all --json >all.json
python3 - <<'PY'
import json
def modules(file):
    data = json.load(open(file + '.json'))
    assert not data['errors'], data['errors']
    return {r['name']:r for r in data['results']}
assert set(modules('roots')) == {'ec', 'ecvm', 'ui', 'datom', 'auth', 'logic', 'integrations', 'gateway', 'compiler', 'dev', 'compute', 'gen', 'scenario', 'browser', 'editor', 'rig', 'vc', 'live', 'scene', 'example'}
assert set(modules('ec')) == {'ec.'+n for n in 'core data io protocol system'.split()}
assert set(modules('dev')) == {'dev.'+n for n in 'ask benchmark build cli cluster connections install math mcp mesh migrate notebook perf-smells prim-oracle realm repair repl review smell source test verify workspace'.split()}
assert {'gateway.client', 'gateway.catalog', 'gateway.policy'} <= set(modules('gateway'))
ui = modules('ui')
assert ui['ui.render.web']['visibility'] == 'advanced'
assert not any(k.startswith('ui.internal') for k in ui)
for root, children in {
    'integrations': 'domains operation preview provider providers sync',
    'auth': 'access audit biscuit boundary engine factor identity policy session',
    'datom': 'blob change codec conn db index inspect lease migrate offline query queue replica schema store time tx wal world',
    'ecvm': 'control device guest hypervisor network test',
    'editor': 'experiment notebook review view web workspace',
    'rig': 'core ecinit explore mesh podman sim store',
    'vc': 'bridge cli dag hub logic merge polyglot proto push repo schema store system worktree',
}.items():
    names = modules(root)
    assert set(names) == {root + '.' + part for part in children.split()}, names
    assert all(module['doc'] for module in names.values()), names
all_names = modules('all')
for internal in ['editor.internal.components', 'dev.review.internal.main', 'dev.review.internal.edit', 'dev.connections.cli', 'gateway.protocol', 'gateway.main', 'vc.internal.main', 'vc.internal.sha1']:
    assert all_names[internal]['visibility'] == 'internal'
assert {'integrations.gateway.client', 'integrations.gateway.protocol', 'integrations.catalog', 'apis.wire', 'workbench', 'workbench.editor.views', 'workbench.editor.view', 'auth.password',
        'ecvm.boot', 'datom.store-fjall'}.isdisjoint(all_names)
assert {'ui', 'ui.internal.host', 'ecvmd', 'dev.build.nix.host', 'datom.wal', 'example.local', 'dev.migrate', 'gen.harness', 'gen.harness.review', 'gen.chat', 'browser.kernel', 'scenario.runner.app', 'editor'} <= all_names.keys()
assert {'ec.datom','ui.core','ec.code.smell','dev.agent','enchant.editor','dev.nix','ec.display'}.isdisjoint(all_names)
PY

# A file and a same-named directory may coexist. An index is an ordinary namespace.
mkdir -p src/example/local
echo '(ns example.local) (def answer 41)' > src/example/local.ec
echo '(ns example.local.index) (def delta 1)' > src/example/local/index.ec
"$ec" eval "(do (require 'example.local 'example.local.index) (assert (= 42 (+ example.local/answer example.local.index/delta))))"
"$ec" eval "(do (require 'datom 'datom.index 'ui.render) (assert (ui.render/resolve-asset \"packages/ui/assets/enchant-browser.wasm\")))"

# Compact package roots keep their full namespace and do not leak short aliases.
"$ec" eval "(do
  (require 'ui.edit 'dev.workspace)
  (assert (= 0 (:revision (ui.edit/session {} (ui.edit/document \"note\" \"p\" \"Hello\")))))
  (assert (ends-with? (ec.sys/source-path \"ui.edit\") \"packages/ui/src/edit.ec\"))
  (assert (ends-with? (ec.sys/source-path \"dev.workspace\") \"packages/dev/src/workspace.ec\"))
  (assert (ends-with? (ec.sys/source-path \"dev.test\") \"packages/dev/src/test.ec\"))
  (assert (nil? (ec.sys/source-path \"workspace\")))
  (assert (nil? (ec.sys/source-path \"ui.ui\"))))"

# A downstream package may still use the conventional nested directory.
mkdir -p packages/old/src/old packages/short/src
echo '(ns old.example) (def result 7)' >packages/old/src/old/example.ec
echo '(ns short.example) (def result 8)' >packages/short/src/example.ec
cat >check.ec <<'EC'
(ns check (:require [old.example :as old] [short.example :as compact]))
(assert (= 15 (+ old/result compact/result)))
EC
"$ec" -p "$PWD/packages/old/src" -p "$PWD/packages/short/src" run check.ec

python3 "$review_test" "$ec"

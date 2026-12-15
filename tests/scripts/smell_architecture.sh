#!/usr/bin/env bash
# Exercise every rule with real Git history, including deletions and untracked files.
set -euo pipefail
ec=$(realpath "${1:?native ec binary}")
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"
export HOME="$dir" NO_COLOR=1
unset ENCHANT_CORE ENCHANT_CORE_BL ENCHANT_COMPAT_EC
git init -q
mkdir -p packages/{a,b}/src apps/demo/src/demo
echo '{:name "a" :paths ["src"]}' > packages/a/env.ec
echo '{:name "b" :paths ["src"]}' > packages/b/env.ec
printf '(ns a.api)\n(defn total [x y] (+ x y))\n' > packages/a/src/api.ec
echo '(ns b.core)' > packages/b/src/core.ec
echo '(ns demo.main)' > apps/demo/src/demo/main.ec
echo 'legacy' > README.md
git add .
git -c user.name=Test -c user.email=test@example.invalid commit -qm base
"$ec" smell --json > clean.json
"$ec" gate --json > gate.json
cmp clean.json gate.json
# Only concrete provider evidence counts. Strings, comments and mismatched
# bundle paths must leave the review visible.
mkdir -p runtime/src packages/a/src/compat
for n in packed loaded embedded stray; do echo "(ns a.$n)" >"packages/a/src/$n.ec"; done
echo '(ns a.compat.old)' > packages/a/src/compat/old.ec
cat > packages/a/src/test.bundle.ec <<'EC'
{:format "enchant.source-bundle/1" :sources {"a.packed" "packed.ec" "a.stray" "else.ec"}}
EC
cat > runtime/src/macro_eval.rs <<'RS'
// Native rationale: embedded module table
("a.embedded", include_bytes!("../../packages/a/src/embedded.ec").as_slice()),
// ("a.stray", include_bytes!("../../packages/a/src/stray.ec").as_slice()),
RS
cat >apps/demo/src/demo/main.ec <<'EC'
(ns demo.main)
(defn start [] (ec.sys/ensure-loaded "a.loaded"))
(comment (ec.sys/ensure-loaded "a.stray"))
(def label "a.stray")
EC
"$ec" smell --all --json > consumer.json
python3 - <<'PY'
import json
rows = json.load(open('consumer.json'))['findings']
unused = {r['file'] for r in rows if r['rule'] == 'unused'}
assert 'packages/a/src/stray.ec' in unused, rows
for n in ('packed', 'loaded', 'embedded'):
    assert f'packages/a/src/{n}.ec' not in unused, rows
assert any(r['file'].endswith('/compat/old.ec') and r['rule']=='compatibility' for r in rows)
PY

git restore apps
rm -r runtime packages/a/src/compat
rm packages/a/src/{packed,loaded,embedded,stray,test.bundle}.ec
echo '// Native rationale: platform interface' > allowed.rs
echo 'fn new_native() {}' > platform.rs
mkdir -p packages/a/src/long/name/with/many packages/b/src/internal
echo '(ns a.long.name.with.many.levels)' > packages/a/src/long/name/with/many/levels.ec
"$ec" smell > advice
grep -q 'PASS' advice
grep -q 'deep-name' advice
grep -q 'native' advice
echo '(ns b.internal.state)' > packages/b/src/internal/state.ec
cat >packages/a/src/api.ec <<'EC'
(ns a.api (:require [b.core] [b.internal.state] [demo.main]))
(defn total [x] x)
(defn- first-copy [x] (mapv (fn [v] (if (even? v) (inc v) (dec v))) (filter (fn [n] (and (pos? n) (< n 1000))) x)))
(defn- second-copy [y] (mapv (fn [v] (if (even? v) (inc v) (dec v))) (filter (fn [n] (and (pos? n) (< n 1000))) y)))
EC
for n in {1..41}; do echo "(def v$n $n)" >>packages/a/src/api.ec; done
echo '(ns b.core (:require [a.api]))' > packages/b/src/core.ec
echo '(ns a.api)' > packages/a/src/wrong.ec
echo '# New research' > new.md
mkdir -p packages/dev/src
echo '(ns dev.cli)' >packages/dev/src/cli.ec
for command in smell gate; do
  status=0
  "$ec" "$command" --git HEAD --json > "$command.json" || status=$?
  test "$status" = 1
done
cmp smell.json gate.json
python3 - <<'PY'
import json
report=json.load(open('smell.json'))
assert not report['ok']
expected={
    'error': {'namespace-path','duplicate-provider','cycle','undeclared-dependency','package-app','private-import','api-break','cli-drift','markdown'},
    'warning': {'similar','deep-name','wide-api'},
    'review': {'native','unused'},
}
for level,rules in expected.items():
    found={x['rule'] for x in report['findings'] if x['severity']==level}
    assert found==rules,(level,found^rules)
for x in report['findings']:
    assert x['file'] not in ('allowed.rs','README.md') and x['fix'] and x['line']>0
PY
git restore packages
rm packages/a/src/wrong.ec new.md packages/dev/src/cli.ec
rm packages/a/src/api.ec
if "$ec" smell >deleted; then exit 1; fi
grep -q api-break deleted
echo '(ns a.unreadable' >packages/a/src/bad.ec
if "$ec" smell >broken; then exit 1; fi
grep -q '\[source\]' broken
echo 'Smell checked errors, advisories, API deletions, malformed sources and gate parity.'

# A migrated namespace is valid when the replacement has compatible arities.
mkdir -p example/src/ui/edit example/src/live/edit
cd example
git init -q
echo '(ns live.edit.protocol) (defn digest [reg] reg)' >src/live/edit/protocol.ec
git add .
git -c user.name=Test -c user.email=test@example.invalid commit -qm old
rm src/live/edit/protocol.ec
cat > src/ui/edit/protocol.ec <<'EC'
(ns ui.edit.protocol)
(defn digest [reg] reg)
EC
"$ec" gate --json src/ui/edit/protocol.ec > report.json
python3 - <<'PY'
import json
r=json.load(open('report.json'))
assert r['ok'] and r['smell']['ok']
assert [s['stage'] for s in r['stages']]==['check','lint','verify']
PY
echo '(ns ui.edit.protocol) (defn digest [reg extra] extra)' >src/ui/edit/protocol.ec
if "$ec" smell >missing; then exit 1; fi
grep -q api-break missing
echo 'Smell validated a namespace migration, its signature and structured gate stages.'

# Safe, additive dependency edits share a rollback receipt with source fixes.
cd "$dir"
rm packages/a/src/bad.ec
cat > packages/a/src/api.ec <<'EC'
(ns a.api (:require [b.core :as b]))
(defn total [x y] (if (not x) y x))
(defsmell example :safe (if (not ?p) ?a ?b) => (if-not ?p ?a ?b))
EC
cp packages/a/src/api.ec before
cp packages/a/env.ec manifest
"$ec" smell --fix --json >preview.json
cmp before packages/a/src/api.ec
cmp manifest packages/a/env.ec
"$ec" smell --fix --apply --json >applied.json
receipt=$(python3 - <<'PY'
import json
preview, result = [json.load(open(f+'.json')) for f in ['preview','applied']]
assert preview['files']==result['files'] and result['changed']==2
print(result['receipt'])
PY
)
grep -q 'if-not x' packages/a/src/api.ec
grep -q 'if (not ?p)' packages/a/src/api.ec
grep -q 'b {:local/root "../b"}' packages/a/env.ec
"$ec" smell --fix --check
"$ec" smell --undo "$receipt" >/dev/null
cmp before packages/a/src/api.ec
cmp manifest packages/a/env.ec
echo '(ns b.core (:require [a.api]))' > packages/b/src/core.ec
"$ec" smell --fix --apply >/dev/null
cmp manifest packages/a/env.ec
echo 'Smell preview, pattern preservation, idempotence, undo and cycle protection passed.'

# The review boundary applies on a clean tree and to aliased imports,
# direct calls and re-exports. Quoted examples and comments are inert.
mkdir review
cd review
git init -q
mkdir -p packages/gen/src/harness packages/dev/src/review
echo '{:name "gen" :paths ["src"]}' >packages/gen/env.ec
echo '{:name "dev" :paths ["src"]}' >packages/dev/env.ec
cat >packages/gen/src/harness/review.ec <<'EC'
(ns gen.harness.review (:require [clojure.string :as str]))
(comment (ec.io.files/write "unused" "example"))
(defn- example [] '(dev.review/run! 0))
(defn propose! [ask goal menu] (ask (str/join " " [goal menu])))
EC
echo '(ns dev.review) (defn view [db id] nil)' >packages/dev/src/review.ec
"$ec" smell --json >safe.json
cat >packages/gen/src/harness/review.ec <<'EC'
(ns gen.harness.review (:require [dev.review :as r]))
(defn propose! [ask goal menu] (ec.io.files/read "outside"))
(def approve! r/answer!)
EC
echo '(ns dev.review) (defn view [db id] (gen.harness/chat! id))' >packages/dev/src/review.ec
echo '(ns dev.review.extra) (defn approve! [] true)' >packages/dev/src/review/extra.ec
git add packages
git -c user.name=Test -c user.email=test@example.invalid commit -qm "boundary violations"
if "$ec" smell --json >errors.json; then exit 1; fi
python3 - <<'PY'
import json
rows = json.load(open('errors.json'))['findings']
boundary = [r['evidence'] for r in rows if r['rule'] == 'review-boundary']
surface = [r['evidence'] for r in rows if r['rule'] == 'review-surface']
assert any('dev.review' in x and 'ec.io.files' in x for x in boundary), rows
assert any('gen.harness' in x and 'dev.review →' in x for x in boundary), rows
assert len(surface) == 2 and all('approve!' in x for x in surface), rows
PY
"$ec" smell --fix --apply >/dev/null
git diff --exit-code -- packages/gen/env.ec
echo 'Review ownership and API boundaries passed.'

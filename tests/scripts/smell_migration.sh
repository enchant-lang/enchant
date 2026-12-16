#!/usr/bin/env bash
# Exercise the installed CLI from a new literate project.
set -eu
unset ENCHANT_CORE_BL ENCHANT_NATIVE_BIN
ec="$(cd "${1:?expected installed prefix}" && pwd)/bin/ec"
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
cd "$d"
export HOME="$d"
mkdir src
echo '{:paths ["src"]}' >env.ec
cat >src/demo.ec.org <<'ORG'
* Keep ec.fs, deodorant and erlang/self in this literal prose
#+begin_src enchant
(ns demo (:require [ec.fs :as fs] [deodorant :as d] [loom.ui :as widgets] [ec.ui :as display] [onnx :as inference] [ui.motif :as patterns] [loom.motif.entry.read :as reader] [ui.kit :as kit] [ui.parts :as components] [loom.part :as part] [ec.datom :as wal] [ec.dev.nix :as nix] [ec.dev.nix.host :as nh]))
(def conn (wal/open "db"))
(wal/transact! conn [[:db/add :item :price 10]])
(wal/close conn)
(def reopened (wal/open "db"))
(assert (= 10 (:price (wal/entity (wal/db reopened) :item))))
(wal/close reopened)
(assert (= :button (first (kit/button "Save"))))
(assert (= :button (first (widgets/button "Save"))))
(assert (= :button (first (components/button "Save"))))
(assert (= "save" (part/text-of :save)))
(assert (fs/exists? "env.ec"))
(assert (= 3 (erlang/apply :erlang :length (list [1 2 3]))))
(assert (erlang/is_pid (erlang/self)))
(assert (= 9 (erlang/element 2 (erlang/list_to_tuple (list 1 9)))))
(assert (erlang/== 1 1.0))
(assert (not (erlang/=:= 1 1.0)))
(assert (= 42 (erlang/apply (fn [x] (+ x 1)) [41])))
(assert (= '(if-not x y z) (d/deodorize '(if (not x) y z))))
#+end_src
ORG
cp src/demo.ec.org original
"$ec" migrate --json >preview
cmp original src/demo.ec.org
"$ec" migrate --apply --json >applied
receipt=$(python3 -c 'import json;print(json.load(open("applied"))["receipt"])')
"$ec" migrate --check --json
grep -qF 'erlang/self in this literal prose' src/demo.ec.org
grep -qF "[ui.components.controls :as widgets] [ui.render :as display] [compute.model.onnx :as inference] [ui.patterns :as patterns] [ui.patterns.input.read :as reader]" src/demo.ec.org
grep -qF '[datom.wal :as wal] [dev.build.nix :as nix] [dev.build.nix.host :as nh]' src/demo.ec.org
grep -qF '(widgets/styled-button "Save")' src/demo.ec.org
grep -qF '[ui.components :as components] [ui.catalog :as part]' src/demo.ec.org
grep -qF '(ec.system.process/self)' src/demo.ec.org
"$ec" run src/demo.ec.org
"$ec" migrate --undo "$receipt" --json >undo
cmp original src/demo.ec.org
echo 'Downstream Org migration, execution and undo passed'

mv src/demo.ec.org restored.original
# Exercise the grouped APIs from a fresh downstream program and a second pass.
cat >src/groups.ec <<'EC'
(ns groups
  (:require [workbench.editor.view :as screen]
            [workbench.editor.views :as analysis]
            [workbench.settings :as settings] [workbench.notebook :as book]
            [workbench.workspace :as workspace] [workbench.mcp.notebook :as mcp]
            [live.edit.protocol :as changes] [live.edit.registry :as registry]
            [workbench.dashboard.terminal :as progress]
            [apis.wire :as wire]
            [integrations.gateway.client :as api]
            [integrations.catalog :as catalog]
            [split :as partition] [split.wire :as frames]
            [files :as fs] [msg :as mail]
            [connector.google.gmail :as gmail]
            [ecvm.kvm :as kvm]
            [datom.store-fjall :as fjall]
            [auth.password :as password]
            [datom.query.parse :as parser]))
(defn noop [state _] state)
(partition/defapp app {:intents {:noop {:params {} :apply noop}}})
(assert (= "app" (:name app)))
(assert (= "apis.wire" "apis.wire"))
EC
"$ec" migrate --apply src/groups.ec
grep -Fq "[ui]" src/groups.ec
for name in dev.connections dev.notebook dev.workspace.document dev.mcp.notebook ui.edit.protocol ui.edit.internal.registry ui.patterns.progress ui.internal.split.protocol integrations.domains.files integrations.domains.mail editor.view dev.source.analysis gateway.protocol gateway.client gateway.catalog \
    integrations.providers.google.gmail ecvm.hypervisor.kvm datom.store.fjall \
    auth.factor.password compiler.datalog.parse; do
  grep -Fq "[$name :as " src/groups.ec
done
grep -Fq '"apis.wire"' src/groups.ec
"$ec" migrate --check src/groups.ec
"$ec" run src/groups.ec

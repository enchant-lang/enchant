;; env.ec — Enchant project manifest & native task definitions.
;; Run tests directly via `./bin/ec test [subcommand]` (`./bin/ec test list`).

{:name "enchant"
 :distributions {:minimal ["ec"]
                 :standard ["dev" "gateway" "integrations" "ecvm" "gen" "browser" "scenario" "rig" "vc"]
                 :full ["dev" "gateway" "integrations" "ecvm" "gen" "browser" "scenario" "rig" "vc"]}
 :paths ["packages/ec/src"
         "packages/ec/lib"
         "packages/compute/src"
         "packages/compute/lib"
         "packages/compiler/src"
         "packages/compiler/lib"
         "packages/logic/src"
         "packages/logic/lib"
         "packages/datom/src"
         "packages/datom/lib"
         "packages/auth/src"
         "packages/auth/lib"
         "packages/integrations/src"
         "packages/ui/src"
         "packages/ui/lib"
         "packages/ecvm/src"
         "packages/ecvm/lib"
         "packages/dev/src"
         "packages/dev/lib"
         "packages/gen/src"
         "packages/gen/lib"
         "packages/browser/src"
         "packages/scenario/src"
         "packages/gateway/src"
         "packages/rig/src"
         "packages/vc/src"
         "packages/gaming/src"
         "apps/editor/src"
         "apps/design/src"
         "apps/noctiluca/src"
         "apps/calibre/src"
         "apps/enchantos/systools/src"
         "apps/remarkable/src"
         "runtime/bootstrap"]
 :aliases
 {:examples {:extra-paths ["examples"]}
  :compat {:extra-paths ["tests/fixtures/clojure-compat/clojure"
                         "tests/fixtures/clojure-compat/jank-cts"]}
  :test   {:extra-paths ["tests/ec"]}}
 :repl
 {:init-ns user
  :aliases [:test]
  :socket  ".enchant/realm.sock"}
 :tasks
 {:continuity
  {:doc "Open the native Continuity order desk"
   :shell ["./bin/ec" "run" "--path" "examples" "examples/continuity/run.ec" "--" "--target" "web" "--port" "4048"]}
  :test
  {:doc "Run Enchant-native Clojure compatibility and core suites"
   :shell "./bin/ec test compat core"}
  :memory
  {:doc "Gate atom cycles and terminal rendering with ec mem"
   :shell "./bin/ec --cold mem --probe tests/ec/runtime/retention_probe.ec --collect --samples 4 --iterations 300 --warmup 50 --max-growth live-atoms=0 --max-growth interned-names=0 --json && ./bin/ec --cold mem --probe tests/ec/ui/tui_retention_probe.ec --samples 5 --iterations 20 --warmup 100 --max-growth live-atoms=0 --max-growth interned-names=0 --max-growth atom-allocations=100 --json"}
  :hooks
  {:doc "Install Enchant git hooks (.githooks) for this repository"
   :shell "git config --local core.hooksPath .githooks"}
  :install
  {:doc "Build latest Enchant (enchant-native) and install standalone ec locally"
   :shell "./bin/ec install --self"}}}

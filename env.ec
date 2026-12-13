;; env.ec — Enchant project manifest & native task definitions.
;; Run tests directly via `./bin/ec test [subcommand]` (`./bin/ec test list`).

{:name "enchant"
 :distributions {:minimal ["ec"]
                 :standard ["ec" "compiler" "dev" "compute" "datom" "ui" "auth" "ecvm"]
                 :full ["ec" "compiler" "dev" "compute" "datom" "ui" "auth" "ecvm" "job-runner"]}
 :paths ["packages/ec/src" "packages/dev/src" "packages/compiler/src" "packages/compute/src" "packages/datom/src" "packages/auth/src" "packages/ui/src" "packages/ecvm/src" "packages/logic/src" "packages/apis/src" "packages/enchant/src" "runtime/bootstrap" "runtime/library" "runtime/support" "runtime/clojure-support" "runtime/compat"]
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
   :shell "cargo build --release --bin enchant-native --manifest-path runtime/Cargo.toml && ./bin/ec install --self --no-build"}}}

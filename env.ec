;; env.ec — Enchant project manifest & native task definitions.
;; Run tests directly via `./bin/ec test [subcommand]` (`./bin/ec test list`).

{:name "enchant"
 :paths ["src" "packages/datom/src" "packages/ui/src" "packages/auth/src" "packages/ecvm/src" "priv/boot" "priv/std" "priv/lib" "priv/enchant" "priv/compat"]
 :aliases
 {:examples {:extra-paths ["examples"]}
  :compat {:extra-paths ["test/fixtures/clojure-compat/clojure"
                         "test/fixtures/clojure-compat/jank-cts"]}
  :test   {:extra-paths ["test/ec"]}}
 :repl
 {:init-ns user
  :aliases [:test]
  :socket  ".enchant/realm.sock"}
 :tasks
 {:continuity
  {:doc "Open the native Continuity order desk"
   :shell ["./bin/ec" "run" "examples/continuity/run.ec" "--" "--target" "web" "--port" "4048"]}
  :test
  {:doc "Run Enchant-native Clojure compatibility and core suites"
   :shell "./bin/ec test compat core"}
  :memory
  {:doc "Gate atom cycles and terminal rendering with ec mem"
   :shell "./bin/ec --cold mem --probe test/ec/runtime/retention_probe.ec --collect --samples 4 --iterations 300 --warmup 50 --max-growth live-atoms=0 --max-growth interned-names=0 --json && ./bin/ec --cold mem --probe test/ec/ui/tui_retention_probe.ec --samples 5 --iterations 20 --warmup 100 --max-growth live-atoms=0 --max-growth interned-names=0 --max-growth atom-allocations=100 --json"}
  :hooks
  {:doc "Install Enchant git hooks (.githooks) for this repository"
   :shell "git config --local core.hooksPath .githooks"}
  :install
  {:doc "Build latest Enchant (enchant-native) and install standalone ec locally"
   :shell "cargo build --release --bin enchant-native --manifest-path enchant-native/Cargo.toml && ./bin/ec install --self --no-build"}}}

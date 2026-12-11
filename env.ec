;; env.ec — Enchant project manifest & native task definitions.
;; Run tests directly via `./bin/ec test [subcommand]` (`./bin/ec test list`).

{:name "enchant"
 :paths ["priv/boot" "priv/std" "priv/lib" "priv/enchant" "priv/compat" "examples"]
 :aliases
 {:compat {:extra-paths ["test/fixtures/clojure-compat/clojure"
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
  :hooks
  {:doc "Install Enchant git hooks (.githooks) for this repository"
   :shell "git config --local core.hooksPath .githooks"}
  :install
  {:doc "Build latest Enchant (enchant-native) and install standalone ec locally"
   :shell "cargo build --release --bin enchant-native --manifest-path enchant-native/Cargo.toml && ./bin/ec install --self --no-build"}}}

# `env.ec` — Enchant Project Manifest & Native Task Runner

`env.ec` (with automatic fallback to legacy `env.bl`) is Enchant's declarative project manifest. It combines Enchant's runtime declarations with the best ergonomics of Clojure's `deps.edn` (`:aliases`, map-keyed `:deps`) and Babashka/Jolt's `:tasks` (DAG `:depends`, inline Enchant `:task`, `:shell`, and `:inputs`/`:outputs` freshness skipping).

`ec` parses `env.ec` as **pure data** when listing or planning tasks — zero code is executed on read.

## Example `env.ec`

```clojure
{:name "my-app"
 :paths ["src"]
 :env {"APP_ENV" "dev"}

 ;; Map-keyed dependencies (`deps.edn` style; legacy vector `:deps` also supported)
 :deps {my/shared {:local/root "../shared"}}

 ;; Composable profiles activated with `ec -A:dev:test <cmd>` or `--alias dev,test`
 :aliases
 {:dev  {:extra-paths ["dev"]
         :env {"DEBUG" "1"}}
  :test {:extra-paths ["test"]
         :extra-deps {my/fixtures {:local/root "../fixtures"}}}}

 ;; Living project realm REPL configuration (used by `ec repl`, `ec realm serve`, and `ec mcp`)
 :repl
 {:init-ns my-app.dev
  :aliases [:dev]
  :preload [my-app.core]
  :socket  ".enchant/realm.sock"}

 ;; Native Enchant tasks (`ec tasks`, `ec task <name>`, or shorthand `ec <name>`)
 :tasks
 {;; Optional prelude evaluated once before inline/fn tasks
  :init (def app-name "my-app")

  ;; 1. Shell command with incremental :inputs / :outputs caching
  :build {:doc "Build native binary"
          :inputs  ["src/**/*.ec" "env.ec"]
          :outputs ["dist/app.ecimg"]
          :shell   "ec image build src/main.ec -o dist/app.ecimg"}

  ;; 2. Inline Enchant expression (`sh`, `shell`, `task-name`, `task-root`, `task-args` preloaded)
  :check {:doc "Check and lint sources"
          :task (do (shell "ec check src/")
                    (shell "ec lint src/"))}

  ;; 3. File runner (100% compatible with env.bl `:tasks`)
  :demo  {:doc "Run interactive demo"
          :run "examples/demo.ec"}

  ;; 4. Function entry point (auto-requires namespace, passes CLI args vector)
  :fmt   {:doc "Format sources"
          :fn  my.tools/format
          :aliases [:dev]}

  ;; 5. DAG composition (dependencies run once in topological order; cycles rejected)
  :ci    {:doc "Full local verification pipeline"
          :depends [:check :build]}

  ;; 6. Private helper (hidden from `ec tasks`, shown with `ec tasks --all`)
  :-clean-cache {:private true
                 :shell "rm -rf .enchant-cache"}}}
```

## CLI Usage

```sh
ec tasks                        # List public tasks and aliases
ec tasks --all --json           # Full machine-readable catalog for agents
ec task --plan ci               # Preview resolved DAG + skip/run decisions
ec task --plan --json ci        # JSON DAG plan
ec ci                           # Shorthand (when name doesn't shadow a built-in command)
ec task --force build           # Bypass :inputs/:outputs freshness cache
ec -A:dev:test run src/main.ec  # Activate composable :aliases
```

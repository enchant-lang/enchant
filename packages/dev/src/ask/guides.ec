(ns ^:native dev.ask.guides
  "Curated capability guides and runnable recipes for Enchant packages (UI,
   2D/3D graphics, shaders, LiveView, I/O, Datom, Rig, Logic, Browser).
   Designed for zero-codebase-access agent discoverability."
  (:require [clojure.string :as str]))

(def guides
  {"ui"
   {:title   "Enchant UI Components, Layouts & Optical Materials"
    :summary "Build portable desktop, terminal, browser, and Android apps with pure-Enchant components."
    :tags    ["ui" "button" "dialog" "modal" "table" "tabs" "glass" "glassmorphism" "material" "motion" "layout" "split" "forms" "desktop"]
    :modules [{:ns "ui" :doc "Entry point: ui/column, ui/row, ui/card, ui/button, ui/heading, ui/text, ui/defcomponent, ui/run!"}
              {:ns "ui.components" :doc "Compound overlays & data parts: dialog, drawer, tabs, table, toast, progress, facts, timeline"}
              {:ns "ui.components.controls" :doc "Atomic controls: buttons, fields, cards, badges, alerts"}
              {:ns "ui.layout" :doc "Row, column, stack, cluster, and grid layout combinators"}
              {:ns "ui.split" :doc "Split-pane desktop/app workspaces and resizable sidebars"}
              {:ns "ui.style.material" :doc "Optical glassmorphism/aero presets (:frosted-glass, :liquid-aero, :obsidian-veil, :pill-glass, :braun-matte)"}
              {:ns "ui.style.motion" :doc "Spring/easing transitions and motion wrappers (with-motion)"}
              {:ns "ui.style.tokens" :doc "Design tokens: shadows, spacing, radii, typography"}
              {:ns "ui.style.color" :doc "Color manipulation, CSS shadows, and tone palettes"}
              {:ns "ui.style.font" :doc "Dynamic font-face registry and typography stacks"}
              {:ns "ui.patterns.navigation.dock" :doc "Magnetic edge-snapping floating dock"}
              {:ns "ui.patterns.navigation.command" :doc "Command palette and keyboard-first navigation"}
              {:ns "ui.patterns.forms" :doc "Structured form editing and validation"}]
    :example "(ns my.app (:require [ui] [ui.components :as c] [ui.style.material :as mat]))\n(ui/run! {:title \"Demo\" :view (fn [s] (ui/column {:material (mat/resolve-material :frosted-glass)} (ui/heading \"Hello\") (c/dialog {:open? (:open? s)} (ui/text \"Confirmed\"))))})"}

   "graphics"
   {:title   "Enchant 2D Vector Graphics, 3D/HD-2D Scenes & GPU Shaders"
    :summary "Pure-Enchant 2D paths, triangulation, texture atlases, 3D cameras, diorama scenes, and GLES3/WebGL2/SPIR-V shaders."
    :tags    ["graphics" "2d" "3d" "canvas" "draw" "rect" "circle" "vector" "path" "polygon" "atlas" "shader" "glsl" "spirv" "opengl" "gpu" "bloom" "shadow" "camera" "diorama" "hd2d"]
    :modules [{:ns "scene.picture" :doc "2D vector scene graph primitives: group, rect, circle, path"}
              {:ns "ui.render.engine.geometry" :doc "Canonical 2D affine transforms, structured vector paths, chamfered polygons, ear-clipping triangulation, UV fit"}
              {:ns "ui.render.engine.atlas" :doc "2D shelf texture atlas packer for FreeType glyphs and sprites"}
              {:ns "ui.render.engine.gl" :doc "GLES3 / OpenGL UI rendering pipeline and optical glass draw calls"}
              {:ns "ui.render.engine.shader" :doc "SPIR-V 1.3 GPU UI rounded-quad and gradient compute shader compiler"}
              {:ns "compute.shader" :doc "SPIR-V GPU shader compiler (compile-ui-quad-spirv, emit-glsl-expr)"}
              {:ns "scene.camera" :doc "2D/3D camera tracking, pose, sampling, and projection matrices"}
              {:ns "scene.motion" :doc "Keyframe and spring motion sampling"}
              {:ns "scene.choreo" :doc "Multi-object camera and motion choreography"}
              {:ns "gaming.gpu" :doc "Pure-Enchant GPU shader suite (GLSL ES 3.00 + SPIR-V 1.3) & unified display list IR"}
              {:ns "gaming.scene" :doc "HD-2D diorama scene compilation (compile-diorama)"}
              {:ns "gaming.render.shaders" :doc "Lighting, shadow maps, bloom blur, and cel-shading GLSL shaders"}]
    :example "(ns my.gfx (:require [scene.picture :as pic] [ui.render.engine.geometry :as geom] [gaming.gpu :as gpu]))\n(pic/group {:transform (geom/translate 40 40)} [(pic/circle {:r 32 :fill \"#38bdf8\"}) (pic/rect {:w 80 :h 48 :rx 12})])"}

   "liveview"
   {:title   "Enchant LiveView, Reactive DOM & Monotone Datalog Watches"
    :summary "Server-driven reactive views with tracked DOM diffs, WebSockets, and provably monotone Datalog watches."
    :tags    ["live" "liveview" "reactive" "websocket" "socket" "dom" "diff" "hiccup" "watch" "monotone"]
    :modules [{:ns "live" :doc "Monotone live query registration (register-live!) with purity checks"}
              {:ns "live.reactive-view" :doc "Reactive memo lists and incremental DOM diff updates (diff-update)"}
              {:ns "live.socket" :doc "Live WebSocket transport and tracked rendering (render-tracked)"}
              {:ns "live.view-compiler" :doc "Hiccup template compiler splitting static/dynamic parts"}
              {:ns "ui.render.web.reactive" :doc "Browser reactive live DOM view bridge (live-dom-view)"}
              {:ns "live.epistemic" :doc "4-axis epistemic/bitemporal LiveView projection & devtools"}]
    :example "(ns my.live (:require [live.reactive-view :as rv] [live.socket :as sock]))"}

   "io"
   {:title   "Enchant I/O, HTTP, JSON, Files & Crypto"
    :summary "Standard library I/O primitives."
    :tags    ["io" "http" "https" "fetch" "url" "json" "files" "disk" "crypto" "sha256" "net" "socket" "slurp"]
    :modules [{:ns "ec.io.http" :doc "HTTP client and server primitives"}
              {:ns "ec.io.files" :doc "Read, write, and inspect files and directories"}
              {:ns "ec.io.slurp" :doc "Protocol-driven slurp/spit and URI codecs"}
              {:ns "ec.io.crypto" :doc "SHA-256 digests, key encoding, and random bytes"}
              {:ns "ec.data.json" :doc "Encode values as JSON and decode JSON text"}
              {:ns "ec.io.net" :doc "TCP, Unix sockets, and WebSockets"}]
    :example "(ns my.io (:require [ec.io.files :as f] [ec.data.json :as json]))\n(json/decode (f/read \"config.json\"))"}

   "datom"
   {:title   "Enchant Datom Immutable Bitemporal Database"
    :summary "Datalog queries, schema validation, durable WAL, and distributed mesh replication."
    :tags    ["datom" "database" "db" "tx" "transaction" "datalog" "query" "wal" "bitemporal" "replica" "mesh"]
    :modules [{:ns "datom.tx" :doc "Validate and apply database transactions"}
              {:ns "datom.query" :doc "Plan, explain, and execute Datalog queries"}
              {:ns "datom.wal" :doc "Bitemporal write-ahead log store"}
              {:ns "datom.replica" :doc "Replicate committed data across peers"}
              {:ns "datom.inspect" :doc "4-axis datafy/nav moldable inspection"}]
    :example "(ns my.db (:require [datom.tx :as tx] [datom.query :as q]))"}

   "rig"
   {:title   "Enchant Rig Blueprint Reconciliation & Distributed Mesh"
    :summary "Declarative blueprint reconciliation with deterministic simulation testing."
    :tags    ["rig" "blueprint" "reconcile" "mesh" "sim" "simulation" "fuzz" "process"]
    :modules [{:ns "rig.core" :doc "Pure blueprint validation, diffing, and reconciler step function"}
              {:ns "rig.store" :doc "Datom-backed blueprint world and history queries"}
              {:ns "rig.mesh" :doc "Developer-facing distributed Datom mesh API"}
              {:ns "rig.podman" :doc "Pure-Enchant Podman compatibility shim, :kind :podman, Plane B Unix-socket proxy, Biscuit gate, Z3 proofs & multi-world epistemic Datalog"}
              {:ns "rig.sim" :doc "Seeded fuzzing with reordered and lost messages"}]
    :example "(ns my.rig (:require [rig.core :as rig] [rig.podman :as rp] [rig.sim :as sim]))"}

   "podman"
   {:title   "Enchant × Podman Compatibility Shim, Epistemic Multi-World Ops & On-Ramp to ecvm"
    :summary "On-ramp & living showcase wrapping Podman with 1:1 CLI/socket fidelity, bitemporal Datom, three-valued epistemic views, Biscuit tokens, Z3 proofs, CL restarts, and one-command eject. Pure-Enchant apps privilege `ecvm` (hardware KVM microVMs + fibers) as the path to a distributed supercomputer."
    :tags    ["podman" "docker" "container" "containers" "oci" "compose" "ecpod" "systools" "epistemic" "blast-radius" "biscuit" "z3" "ecvm" "supercomputer" "socket" "proxy" "workbench" "datafy"]
    :modules [{:ns "rig.podman" :doc "Lossless CLI parser, :kind :podman compiler, durable Datom world, Plane B podman.sock HTTP/1.1 + hijack proxy, Biscuit gate, Z3 isolation prover, CL restarts, epistemic views & certified agent actions"}
              {:ns "rig" :doc "Unified live owner supervising :kind :podman alongside :kind :proc and :kind :value"}
              {:ns "dev.mesh.podman-workbench" :doc "Live OKLCH Browser & Loom TUI Moldable Podman Workbench (Fleet 4-Axis, Speculate, Epistemic Worlds, Biscuit & Z3, Restarts, 4-Rung Eject)"}
              {:ns "systools.podman" :doc "EnchantOS ecpod systool: drop-in Podman shim + top, web, proxy, sync, blast, prove, eject"}
              {:ns "datom.change.dbsp.epistemic" :doc "Three-valued (:present / :absent-complete / :unknown) incremental DBSP views with per-entity & per-host coverage"}
              {:ns "datom.world" :doc "Multi-world O(Δ) speculation (:advance-time-ms, :coverage-faults, :principal-diff, freeze-as-test)"}
              {:ns "rig.mesh.agent" :doc "Proof-carrying self-correcting durable container agents (commit-belief-step!, reconcile-beliefs!)"}]
    :example "(ns my.ops (:require [rig.podman :as rp]))\n(let [w (rp/open-world {:dir \"/tmp/ecpod\"})]\n  (rp/record-container! w {:name \"db\" :image \"postgres:16\" :host \"prod-us\" :status :running :ports [5432]})\n  (rp/speculate-multiworld w {:now 1000 :advance-time-ms 4500}))"}

   "logic"
   {:title   "Enchant Relational Logic, Proofs & Verification"
    :summary "uKanren relational search, constraint solving, and formal proof verification."
    :tags    ["logic" "kanren" "solver" "constraint" "proof" "prove" "verify"]
    :modules [{:ns "logic" :doc "Relational logic programming and search"}
              {:ns "logic.proof" :doc "Logical reasoning, solvers, and verification"}
              {:ns "ec.system.process" :doc "Lightweight processes, monitoring, and message passing"}
              {:ns "ec.system.concurrent.simulation" :doc "Deterministic concurrency simulation"}]
    :example "(ns my.logic (:require [logic] [logic.proof :as proof]))"}

   "browser"
   {:title   "Enchant Browser Automation & Multi-User Scenarios"
    :summary "Control browser pages, record films, and replay multi-user UX scenarios."
    :tags    ["browser" "page" "film" "kernel" "scenario" "ux" "replay" "playwright"]
    :modules [{:ns "browser.page" :doc "Navigate, interact with, and record a native browser page"}
              {:ns "browser.film" :doc "Replay actions in browser worlds"}
              {:ns "scenario" :doc "Describe multi-user histories, check outcomes, and replay demos"}
              {:ns "scenario.ux" :doc "UX auditing and DOM verification"}]
    :example "(ns my.e2e (:require [browser.page :as page] [scenario.ux :as ux]))"}

   "vc"
   {:title   "Enchant Datom-Native Version Control (`ec vc`)"
    :summary "Pure-Enchant SHA-256 version control with JJ workflows, polyglot structural merge, uKanren proofs, SSH/HTTP replication, and opt-in Git interop."
    :tags    ["vc" "vcs" "evc" "git" "jj" "jujutsu" "commit" "rebase" "merge" "branch" "bookmark" "diff" "log" "undo" "bisect" "evchub"]
    :modules [{:ns "vc" :doc "Public facade for opening, committing, rebasing, merging, querying, and replicating repositories"}
              {:ns "vc.repo" :doc "Core repository lifecycle: init, takeover, status, commit, rebase, merge, undo, workspaces, attestations"}
              {:ns "vc.merge" :doc "Algebraic conflict trees, patience line merge, structural Lisp merge, and recursive tree merge"}
              {:ns "vc.polyglot" :doc "Tree-sitter and pure-Enchant structural parser for TypeScript, JS, Rust, Python, Go, and JSON"}
              {:ns "vc.logic" :doc "uKanren DAG invariant verification, automated culprit bisect, and conflict-free merge planning"}
              {:ns "vc.proto" :doc "Native EVC1 Datom-to-Datom replication over local, SSH, and HTTP evchub transports"}
              {:ns "vc.hub" :doc "Hosted multi-repository evchub HTTP server"}
              {:ns "vc.bridge.git" :doc "Opt-in Git SHA-1 boundary import, export, and index stat-cache seeding"}]
    :example "(ns my.vc (:require [vc]))\n(let [r (:repo (vc/init! \"/tmp/demo\"))]\n  (vc/status! r))"}})

(def top-level-module-hints
  ["ui" "live" "scene" "gaming" "ec" "datom" "compute" "rig" "vc" "logic" "browser" "scenario" "dev" "gen" "auth" "integrations" "gateway" "compiler" "ecvm" "editor"])

(defn search-recipes
  "Match a natural-language query against curated capability guides and runnable recipes."
  [query]
  (let [toks (set (filter #(>= (count %) 2) (str/split (str/lower-case (str (or query ""))) #"[^a-z0-9]+")))]
    (->> guides
         (map (fn [[topic g]]
                (let [tag-hits (count (filter toks (:tags g)))
                      mod-hits (count (filter #(some (fn [t] (str/includes? (str/lower-case (:doc %)) t)) toks) (:modules g)))
                      score    (+ (* 2 tag-hits) mod-hits)]
                  {:topic topic :score score :title (:title g) :summary (:summary g)
                   :modules (:modules g) :example (:example g)})))
         (filter #(pos? (:score %)))
         (sort-by #(- (:score %)))
         vec)))

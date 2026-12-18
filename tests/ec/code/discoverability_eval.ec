(ns code.discoverability-eval
  "Golden natural-language discoverability benchmark for `ec ask`.
   Measures Hit@1, MRR@5, Recall@8, and Noise@8 across 36 realistic agent queries
   covering UI, 2D/3D graphics, shaders, styling, LiveView, HTTP/IO, Datom,
   logic/proofs, and orchestration — with zero codebase-path hints."
  (:require [ec.data.json :as json]
            [clojure.string :as str]))

(def benchmark-cases
  [;; ── UI Components & App Composition ──────────────────────────────────────
   {:category "ui"
    :query    "create a button card heading column row layout and run an app"
    :expect   ["ui/" "ui.components/" "ui.components.controls/" "ui.layout/"]}
   {:category "ui"
    :query    "show a popup confirmation dialog modal box to the user"
    :expect   ["ui.components/dialog" "ui.components/drawer" "ui.components/toast" "ui.components/"]}
   {:category "ui"
    :query    "compose tabs data table drawer and toast notifications"
    :expect   ["ui.components/"]}
   {:category "ui"
    :query    "build a desktop app window with a sidebar split pane and menu"
    :expect   ["ui/run!" "ui.split/" "ui.patterns.navigation" "ui.render.desktop"]}

   ;; ── 2D Vector Graphics & Canvas ──────────────────────────────────────────
   {:category "graphics-2d"
    :query    "draw rectangle circle or vector path on canvas"
    :expect   ["scene.picture/" "ui.render.engine.geometry/" "scene.geometry/"]}
   {:category "graphics-2d"
    :query    "draw vector shapes paths affine transforms and chamfered polygons"
    :expect   ["ui.render.engine.geometry/" "scene.geometry/" "scene.picture/"]}
   {:category "graphics-2d"
    :query    "pack glyph textures into a 2d shelf texture atlas"
    :expect   ["ui.render.engine.atlas/"]}
   {:category "graphics-2d"
    :query    "triangulate polygons and compute 2d bounding box union"
    :expect   ["ui.render.engine.geometry/" "scene.geometry/"]}

   ;; ── 3D, Shaders, Lighting & Visual Effects ───────────────────────────────
   {:category "graphics-3d"
    :query    "make a 3d scene with lighting shadows bloom and camera"
    :expect   ["gaming.render.shaders/" "gaming.scene/" "scene.camera/" "ui.render.engine.shader/"]}
   {:category "graphics-3d"
    :query    "custom opengl glsl fragment shader and gpu rendering pipeline"
    :expect   ["ui.render.engine.gl/" "ui.render.engine.shader/" "gaming.render.shaders/" "gaming.gpu/" "compute.shader/"]}
   {:category "graphics-3d"
    :query    "compile spirv shader for gpu ui quad rendering"
    :expect   ["compute.shader/" "ui.render.engine.shader/" "gaming.gpu/"]}
   {:category "graphics-3d"
    :query    "hd2d diorama scene camera tracking and choreography"
    :expect   ["gaming.scene/" "gaming.hd2d" "scene.camera/" "scene.choreo/"]}

   ;; ── Styling, Glassmorphism, Themes & Motion ──────────────────────────────
   {:category "styling"
    :query    "gradient glassmorphism frosted glass blur optical material styling"
    :expect   ["ui.style.material/"]}
   {:category "styling"
    :query    "drop shadow rounded corners color tokens and theme palette"
    :expect   ["ui.style.tokens/" "ui.style.color/" "ui.style.theme/" "ui.style.systems/"]}
   {:category "styling"
    :query    "animation spring easing transition and motion choreography"
    :expect   ["ui.style.motion/" "scene.motion/" "scene.choreo/"]}
   {:category "styling"
    :query    "font family typography scale and dynamic font face registry"
    :expect   ["ui.style.font/"]}

   ;; ── LiveView, Reactive UI & Real-Time Web ────────────────────────────────
   {:category "live"
    :query    "live view reactive websocket server and dom diff updates"
    :expect   ["live.reactive-view/" "live.socket/" "ui.render.web.reactive/" "live.dual-view/"]}
   {:category "live"
    :query    "register a monotone live datalog query watch"
    :expect   ["live/" "datom.change"]}
   {:category "live"
    :query    "render hiccup template and track reactive dependencies"
    :expect   ["live.view-compiler/" "live.reactive-view/" "ui.render.web"]}
   {:category "live"
    :query    "floating magnetic dock and command palette navigation"
    :expect   ["ui.patterns.navigation.dock/" "ui.patterns.navigation.command/"]}

   ;; ── HTTP, Networking, Files & JSON ───────────────────────────────────────
   {:category "io"
    :query    "fetch data from a remote http url get request"
    :expect   ["ec.io.http/" "integrations.providers.http/" "ec.io.slurp/"]}
   {:category "io"
    :query    "encode and decode json strings"
    :expect   ["ec.data.json/"]}
   {:category "io"
    :query    "read write files and inspect directories on disk"
    :expect   ["ec.io.files/" "ec.io.slurp/"]}
   {:category "io"
    :query    "compute sha256 cryptographic digest and random bytes"
    :expect   ["ec.io.crypto/"]}

   ;; ── Datom Database & Bitemporal Queries ──────────────────────────────────
   {:category "datom"
    :query    "validate and apply database transactions"
    :expect   ["datom.tx/"]}
   {:category "datom"
    :query    "plan explain and execute datalog queries"
    :expect   ["datom.query"]}
   {:category "datom"
    :query    "open durable bitemporal write ahead log store"
    :expect   ["datom.wal/" "datom.store/" "ec.data.durable/"]}
   {:category "datom"
    :query    "replicate database changes across distributed mesh peers"
    :expect   ["datom.replica/" "rig.mesh"]}

   ;; ── Logic, Proofs, Verification & Concurrency ────────────────────────────
   {:category "logic"
    :query    "relational logic programming search and constraint solver"
    :expect   ["logic/" "logic.proof"]}
   {:category "logic"
    :query    "spawn monitor and communicate with lightweight concurrent processes"
    :expect   ["ec.system.process/" "ec.system.concurrent"]}
   {:category "logic"
    :query    "reconcile declarative blueprints with a pure step function"
    :expect   ["rig.core/" "rig/"]}
   {:category "logic"
    :query    "deterministic simulation testing with reordered messages"
    :expect   ["rig.sim/" "ec.system.concurrent.simulation/"]}

   ;; ── Browser, Scenario, Dev & Forms ───────────────────────────────────────
   {:category "platform"
    :query    "automate browser page navigation click and record film"
    :expect   ["browser.page/" "browser.film/" "browser/"]}
   {:category "platform"
    :query    "replay multi user scenario history and check ux outcomes"
    :expect   ["scenario/" "scenario.runner/" "scenario.ux/"]}
   {:category "platform"
    :query    "edit and validate structured form inputs"
    :expect   ["ui.patterns.forms/" "ui.patterns.forms.edit/"]}
   {:category "platform"
    :query    "parse edit and migrate enchant source code safely"
    :expect   ["dev.source" "dev.migrate/" "dev.smell/"]}])

(defn hit-matches? [qname expect-prefixes]
  (let [q (str qname)]
    (some (fn [pfx]
            (or (str/starts-with? q pfx)
                (and (str/ends-with? pfx "/")
                     (= q (subs pfx 0 (dec (count pfx)))))))
          expect-prefixes)))

(defn noise-hit? [qname]
  (let [q (str qname)]
    (or (str/starts-with? q "user/")
        (str/includes? q ".internal/"))))

(defn run-ask-query [ec-bin query extra-args]
  (let [args (vec (concat ["ask" "--json" "-k" "8" query] extra-args))
        [out code] (ec.sys/cmd ec-bin args)]
    (if (= 0 code)
      (try
        (json/decode out)
        (catch _ {"ok" false "hits" []}))
      {"ok" false "hits" []})))

(defn eval-case [ec-bin extra-args {:keys [category query expect]}]
  (let [resp  (run-ask-query ec-bin query extra-args)
        hits  (or (get resp "hits") [])
        qnames (mapv #(str (or (get % "qname") (get % "name") "")) hits)
        first-rank (loop [i 0]
                     (cond
                       (>= i (count qnames)) nil
                       (hit-matches? (nth qnames i) expect) (inc i)
                       :else (recur (inc i))))
        hit1  (if (= first-rank 1) 1.0 0.0)
        mrr5  (if (and first-rank (<= first-rank 5)) (/ 1.0 first-rank) 0.0)
        rec8  (if (and first-rank (<= first-rank 8)) 1.0 0.0)
        noise (if (seq qnames)
                (/ (double (count (filter noise-hit? qnames))) (count qnames))
                0.0)]
    {:category   category
     :query      query
     :first-rank first-rank
     :hit1       hit1
     :mrr5       mrr5
     :rec8       rec8
     :noise      noise
     :fns        (or (get resp "fns") 0)
     :model      (or (get resp "model") "unknown")
     :top3       (vec (take 3 qnames))}))

(defn pct [x]
  (/ (double (Math/round (* 1000.0 x))) 10.0))

(defn r3 [x]
  (/ (double (Math/round (* 1000.0 x))) 1000.0))

(defn run-benchmark [ec-bin extra-args label]
  (let [results (mapv #(eval-case ec-bin extra-args %) benchmark-cases)
        n       (double (count results))
        hit1    (/ (reduce + 0.0 (map :hit1 results)) n)
        mrr5    (/ (reduce + 0.0 (map :mrr5 results)) n)
        rec8    (/ (reduce + 0.0 (map :rec8 results)) n)
        noise   (/ (reduce + 0.0 (map :noise results)) n)
        fns     (:fns (first results))
        model   (:model (first results))
        by-cat  (group-by :category results)
        misses  (filter #(nil? (:first-rank %)) results)]
    (println (str "=== Discoverability Eval: " label " ==="))
    (println (str "  Queries: " (count results)
                  " | Indexed fns: " fns
                  " | Model: " model))
    (println (str "  Hit@1:    " (pct hit1) "%"))
    (println (str "  MRR@5:    " (r3 mrr5)))
    (println (str "  Recall@8: " (pct rec8) "%"))
    (println (str "  Noise@8:  " (pct noise) "%"))
    (println "  By category (MRR@5 / Recall@8):")
    (doseq [cat (sort (keys by-cat))]
      (let [rs (get by-cat cat)
            cn (double (count rs))
            cm (/ (reduce + 0.0 (map :mrr5 rs)) cn)
            cr (/ (reduce + 0.0 (map :rec8 rs)) cn)]
        (println (str "    " cat (apply str (repeat (max 1 (- 14 (count cat))) " "))
                      "MRR@5=" (r3 cm)
                      "  Recall@8=" (pct cr) "%"))))
    (when (seq misses)
      (println (str "  Missed queries (" (count misses) "):"))
      (doseq [m misses]
        (println (str "    - [" (:category m) "] \"" (:query m) "\" -> " (:top3 m)))))
    {:hit1 hit1 :mrr5 mrr5 :rec8 rec8 :noise noise :misses (count misses)}))

(defn -main [& args]
  (let [ec-bin (or (ec.sys/env "EC_BIN") "./bin/ec")
        extra  (vec (or args []))]
    (run-benchmark ec-bin extra (if (seq extra) (str/join " " extra) "default (no path args)"))))

(apply -main (or *command-line-args* []))

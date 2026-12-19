(ns ^:native dev.ask.concepts
  "Pure-Enchant natural-language query tokenization, stopword filtering, and
   domain concept expansion for `dev.ask` and `enchant_ask`. Editable live in
   the REPL without recompiling the native kernel."
  (:require [clojure.string :as str]))

(def stopwords
  "English glue words and generic query fillers filtered before ranking."
  #{"a" "an" "the" "to" "of" "in" "on" "at" "by" "for" "with" "from" "and"
    "or" "not" "is" "are" "be" "as" "into" "using" "use" "make" "build"
    "create" "show" "how" "do" "can" "what" "where" "my" "this" "that" "it"
    "new" "all" "one" "some" "any" "user" "code" "fn" "function" "functions"
    "enchant" "program" "things" "way" "really" "cool" "like" "over" "across"})

(def concept-map
  "Domain thesaurus mapping natural-language intent to Enchant package/API terms."
  {;; UI components & overlays
   "popup"         ["dialog" "drawer" "toast" "alert" "components"]
   "modal"         ["dialog" "drawer" "toast" "alert" "components"]
   "confirm"       ["dialog" "drawer" "toast" "alert" "components"]
   "confirmation"  ["dialog" "drawer" "toast" "alert" "components"]
   "dialog"        ["modal" "drawer" "components" "overlay"]
   "notification"  ["toast" "alert" "components"]
   "notifications" ["toast" "alert" "components"]
   "snackbar"      ["toast" "alert" "components"]
   "sidebar"       ["split" "navigation" "drawer" "dock" "layout"]
   "pane"          ["split" "navigation" "drawer" "dock" "layout"]
   "split"         ["split" "navigation" "drawer" "dock" "layout"]
   "menu"          ["navigation" "command" "dock" "context"]
   "palette"       ["navigation" "command" "color" "theme"]
   "tabs"          ["tabs" "components" "navigation"]
   "tab"           ["tabs" "components" "navigation"]
   "table"         ["table" "components" "layout"]
   "grid"          ["table" "components" "layout"]
   "button"        ["controls" "components" "ui"]
   "input"         ["controls" "components" "ui"]
   "checkbox"      ["controls" "components" "ui"]
   "slider"        ["controls" "components" "ui"]
   "form"          ["forms" "edit" "validate" "input" "patterns"]
   "forms"         ["forms" "edit" "validate" "input" "patterns"]
   "layout"        ["layout" "ui" "column" "row" "grid"]
   "column"        ["layout" "ui" "column" "row" "grid"]
   "row"           ["layout" "ui" "column" "row" "grid"]
   "stack"         ["layout" "ui" "column" "row" "grid"]
   "desktop"       ["desktop" "wayland" "webview" "gpu" "split" "run"]
   "window"        ["desktop" "wayland" "webview" "gpu" "split" "run"]

   ;; 2D vector graphics & canvas
   "canvas"        ["picture" "geometry" "scene" "surface" "render"]
   "draw"          ["picture" "geometry" "scene" "surface" "render"]
   "drawing"       ["picture" "geometry" "scene" "surface" "render"]
   "paint"         ["picture" "geometry" "scene" "surface" "render"]
   "rectangle"     ["rect" "picture" "geometry" "quad"]
   "rect"          ["rect" "picture" "geometry" "quad"]
   "square"        ["rect" "picture" "geometry" "quad"]
   "circle"        ["circle" "picture" "geometry"]
   "ellipse"       ["circle" "picture" "geometry"]
   "oval"          ["circle" "picture" "geometry"]
   "vector"        ["geometry" "path" "picture" "polygon" "affine"]
   "shapes"        ["geometry" "path" "picture" "polygon" "affine"]
   "shape"         ["geometry" "path" "picture" "polygon" "affine"]
   "curves"        ["geometry" "path" "picture" "polygon" "affine"]
   "curve"         ["geometry" "path" "picture" "polygon" "affine"]
   "bezier"        ["geometry" "path" "picture" "polygon" "affine"]
   "polygon"       ["geometry" "path" "bounds" "triangulate"]
   "polygons"      ["geometry" "path" "bounds" "triangulate"]
   "chamfered"     ["geometry" "path" "bounds" "triangulate"]
   "triangulate"   ["geometry" "path" "bounds" "triangulate"]
   "affine"        ["geometry" "translate" "rotate" "scale" "multiply"]
   "transform"     ["geometry" "translate" "rotate" "scale" "multiply"]
   "transforms"    ["geometry" "translate" "rotate" "scale" "multiply"]
   "matrix"        ["geometry" "translate" "rotate" "scale" "multiply"]
   "glyph"         ["atlas" "font" "engine" "render"]
   "glyphs"        ["atlas" "font" "engine" "render"]
   "atlas"         ["atlas" "font" "engine" "render"]
   "texture"       ["atlas" "font" "engine" "render"]
   "shelf"         ["atlas" "font" "engine" "render"]
   "bounding"      ["bounds" "union" "geometry"]
   "bbox"          ["bounds" "union" "geometry"]

   ;; 3D, shaders, GPU & visual effects
   "3d"            ["scene" "camera" "hd2d" "gaming" "render" "projection"]
   "diorama"       ["scene" "camera" "hd2d" "gaming" "render" "projection"]
   "hd2d"          ["scene" "camera" "hd2d" "gaming" "render" "projection"]
   "shader"        ["shader" "shaders" "gl" "spirv" "render" "gpu"]
   "shaders"       ["shader" "shaders" "gl" "spirv" "render" "gpu"]
   "glsl"          ["shader" "shaders" "gl" "spirv" "render" "gpu"]
   "wgsl"          ["shader" "shaders" "gl" "spirv" "render" "gpu"]
   "fragment"      ["shader" "shaders" "gl" "spirv" "render" "gpu"]
   "vertex"        ["shader" "shaders" "gl" "spirv" "render" "gpu"]
   "opengl"        ["gl" "gpu" "shader" "spirv" "render"]
   "gles"          ["gl" "gpu" "shader" "spirv" "render"]
   "gles3"         ["gl" "gpu" "shader" "spirv" "render"]
   "webgl"         ["gl" "gpu" "shader" "spirv" "render"]
   "gpu"           ["gl" "gpu" "shader" "spirv" "render"]
   "spirv"         ["shader" "compute" "spirv" "quad"]
   "lighting"      ["shaders" "bloom" "shadow" "render" "gaming"]
   "light"         ["shaders" "bloom" "shadow" "render" "gaming"]
   "lights"        ["shaders" "bloom" "shadow" "render" "gaming"]
   "bloom"         ["shaders" "bloom" "shadow" "render" "gaming"]
   "glow"          ["shaders" "bloom" "shadow" "render" "gaming"]
   "camera"        ["camera" "choreo" "scene" "projection"]
   "viewport"      ["camera" "choreo" "scene" "projection"]

   ;; Styling, glassmorphism, themes & motion
   "glassmorphism" ["material" "frosted" "glass" "blur" "style"]
   "glass"         ["material" "frosted" "glass" "blur" "style"]
   "frosted"       ["material" "frosted" "glass" "blur" "style"]
   "acrylic"       ["material" "frosted" "glass" "blur" "style"]
   "aero"          ["material" "frosted" "glass" "blur" "style"]
   "optical"       ["material" "frosted" "glass" "blur" "style"]
   "blur"          ["material" "frosted" "glass" "blur" "style"]
   "gradient"      ["color" "tone" "theme" "tokens" "style"]
   "color"         ["color" "tone" "theme" "tokens" "style"]
   "colors"        ["color" "tone" "theme" "tokens" "style"]
   "theme"         ["color" "tone" "theme" "tokens" "style"]
   "shadow"        ["shadow" "tokens" "color" "style"]
   "shadows"       ["shadow" "tokens" "color" "style"]
   "elevation"     ["shadow" "tokens" "color" "style"]
   "rounded"       ["rounded" "systems" "tokens" "material" "style"]
   "corners"       ["rounded" "systems" "tokens" "material" "style"]
   "radius"        ["rounded" "systems" "tokens" "material" "style"]
   "border"        ["rounded" "systems" "tokens" "material" "style"]
   "animation"     ["motion" "choreo" "scene" "style"]
   "animate"       ["motion" "choreo" "scene" "style"]
   "spring"        ["motion" "choreo" "scene" "style"]
   "easing"        ["motion" "choreo" "scene" "style"]
   "transition"    ["motion" "choreo" "scene" "style"]
   "motion"        ["motion" "choreo" "scene" "style"]
   "typography"    ["font" "style" "typography"]
   "font"          ["font" "style" "typography"]
   "fonts"         ["font" "style" "typography"]

   ;; LiveView, reactive & web
   "liveview"      ["live" "reactive" "socket" "view" "watch"]
   "live"          ["live" "reactive" "socket" "view" "watch"]
   "websocket"     ["socket" "websocket" "live" "net"]
   "ws"            ["socket" "websocket" "live" "net"]
   "socket"        ["socket" "websocket" "live" "net"]
   "reactive"      ["reactive" "live" "diff" "view" "watch"]
   "diff"          ["reactive" "live" "diff" "view" "watch"]
   "hiccup"        ["view" "compiler" "dom" "reactive" "live"]
   "dom"           ["view" "compiler" "dom" "reactive" "live"]
   "html"          ["view" "compiler" "dom" "reactive" "live"]
   "template"      ["view" "compiler" "dom" "reactive" "live"]
   "dock"          ["dock" "navigation" "patterns"]
   "magnetic"      ["dock" "navigation" "patterns"]
   "watch"         ["live" "watch" "change" "datom"]
   "monotone"      ["live" "watch" "change" "datom"]

   ;; IO, HTTP, JSON, files & crypto
   "fetch"         ["http" "request" "slurp" "io" "net"]
   "http"          ["http" "request" "slurp" "io" "net"]
   "https"         ["http" "request" "slurp" "io" "net"]
   "url"           ["http" "request" "slurp" "io" "net"]
   "request"       ["http" "request" "slurp" "io" "net"]
   "rest"          ["http" "request" "slurp" "io" "net"]
   "json"          ["json" "encode" "decode" "data"]
   "encode"        ["json" "codec" "bytes" "data"]
   "decode"        ["json" "codec" "bytes" "data"]
   "file"          ["files" "slurp" "path" "io" "read" "write"]
   "files"         ["files" "slurp" "path" "io" "read" "write"]
   "disk"          ["files" "slurp" "path" "io" "read" "write"]
   "directory"     ["files" "slurp" "path" "io" "read" "write"]
   "directories"   ["files" "slurp" "path" "io" "read" "write"]
   "sha256"        ["crypto" "digest" "sha256" "bytes" "io"]
   "hash"          ["crypto" "digest" "sha256" "bytes" "io"]
   "digest"        ["crypto" "digest" "sha256" "bytes" "io"]
   "crypto"        ["crypto" "digest" "sha256" "bytes" "io"]
   "cryptographic" ["crypto" "digest" "sha256" "bytes" "io"]
   "random"        ["crypto" "digest" "sha256" "bytes" "io"]

   ;; Datom, logic, rig & platform
   "database"      ["datom" "db" "store" "wal" "durable"]
   "db"            ["datom" "db" "store" "wal" "durable"]
   "store"         ["datom" "db" "store" "wal" "durable"]
   "transaction"   ["tx" "datom" "validate" "transact"]
   "transactions"  ["tx" "datom" "validate" "transact"]
   "tx"            ["tx" "datom" "validate" "transact"]
   "datalog"       ["query" "datom" "plan" "explain"]
   "query"         ["query" "datom" "plan" "explain"]
   "queries"       ["query" "datom" "plan" "explain"]
   "bitemporal"    ["wal" "store" "durable" "time" "datom"]
   "wal"           ["wal" "store" "durable" "time" "datom"]
   "durable"       ["wal" "store" "durable" "time" "datom"]
   "replicate"     ["replica" "mesh" "rig" "datom" "sync"]
   "mesh"          ["replica" "mesh" "rig" "datom" "sync"]
   "relational"    ["logic" "proof" "solver" "verify"]
   "kanren"        ["logic" "proof" "solver" "verify"]
   "solver"        ["logic" "proof" "solver" "verify"]
   "constraint"    ["logic" "proof" "solver" "verify"]
   "proof"         ["logic" "proof" "solver" "verify"]
   "process"       ["process" "concurrent" "actor" "system" "spawn"]
   "processes"     ["process" "concurrent" "actor" "system" "spawn"]
   "actor"         ["process" "concurrent" "actor" "system" "spawn"]
   "concurrent"    ["process" "concurrent" "actor" "system" "spawn"]
   "blueprint"     ["rig" "core" "reconcile" "step"]
   "blueprints"    ["rig" "core" "reconcile" "step"]
   "reconcile"     ["rig" "core" "reconcile" "step"]
   "simulation"    ["sim" "simulation" "replay" "rig"]
   "fuzz"          ["sim" "simulation" "replay" "rig"]
   "browser"       ["browser" "page" "film" "kernel"]
   "automate"      ["browser" "page" "film" "kernel"]
   "scenario"      ["scenario" "runner" "ux" "replay"]
   "replay"        ["scenario" "runner" "ux" "replay"]
   "migrate"       ["migrate" "smell" "source" "edit" "dev"]
   "vc"            ["vc" "repo" "dag" "merge" "polyglot" "proto" "hub"]
   "vcs"           ["vc" "repo" "dag" "merge" "polyglot" "proto" "hub"]
   "evc"           ["vc" "repo" "dag" "merge" "polyglot" "proto" "hub"]
   "git"           ["vc" "bridge" "git" "repo" "proto" "merge"]
   "commit"        ["vc" "repo" "dag" "store" "worktree"]
   "rebase"        ["vc" "repo" "dag" "merge"]
   "merge"         ["vc" "merge" "polyglot" "repo" "logic"]
   "branch"        ["vc" "repo" "dag" "bookmark"]
   "bookmark"      ["vc" "repo" "dag"]
   "evchub"        ["vc" "hub" "proto" "push"]})

(defn tokenize
  "Split a natural-language query into lowercase alphanumeric tokens (>= 2 chars)."
  [query]
  (let [s (str/lower-case (str (or query "")))
        parts (str/split s #"[^a-z0-9]+")]
    (vec (filter #(>= (count %) 2) parts))))

(defn expand-query
  "Return `{:orig [tok...] :weighted [[tok weight]...]}` with stopword removal
   and domain concept-map expansion (0.30x weight for expanded terms)."
  ([query] (expand-query query {}))
  ([query {:keys [concept-weight use-stopwords? use-concepts?]
           :or   {concept-weight 0.30 use-stopwords? true use-concepts? true}}]
   (let [raw  (tokenize query)
         orig (if use-stopwords?
                (let [f (vec (remove stopwords raw))]
                  (if (seq f) f raw))
                raw)
         orig-set (set orig)
         expanded (if use-concepts?
                    (loop [xs orig seen orig-set acc []]
                      (if (empty? xs)
                        acc
                        (let [syns (or (get concept-map (first xs)) [])
                              [seen' acc'] (reduce
                                             (fn [[sn ac] syn]
                                               (if (contains? sn syn)
                                                 [sn ac]
                                                 [(conj sn syn) (conj ac [syn concept-weight])]))
                                             [seen acc]
                                             syns)]
                          (recur (rest xs) seen' acc'))))
                    [])]
     {:orig     orig
      :weighted (into (mapv (fn [t] [t 1.0]) orig) expanded)})))

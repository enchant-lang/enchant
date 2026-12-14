;; Enchant Standard Library — Target-Agnostic Surface IR & Algebraic Paint (`ui.render.engine.surface`).
;;
;; Pure, isomorphic (zero filesystem/server-only dependencies):
;;   1. `parse-look` normalizes concise `:look` vectors/maps into a canonical
;;      Target-Agnostic Surface IR map (shared across HTML/CSS, Typst, TUI, QML).
;;   2. `step-down-surface` enforces nesting-depth awareness (`card -> subtle -> plain`)
;;      to eliminate box-inside-box clutter structurally.
;;   3. `compile-tree` walks a Hiccup tree with memoized IR -> CSS rule caching,
;;      emitting a single deduplicated `<style data-loom-surfaces="true">` block.
;;   4. `paint-vars-css` derives contrast-safe OKLCH CSS custom properties from
;;      a declarative 4-line `:paint` map.
(ns ui.render.engine.surface
  (:require [clojure.string :as str]))

;; ── Target-Agnostic Token Tables ────────────────────────────────────────────

(def spacing-tokens
  {:none    "0"
   :hair    "2px"
   :tight   "6px"
   :related "10px"
   :group   "16px"
   :section "24px"})

(def radius-tokens
  {:none      "0"
   :control   "7px"
   :surface   "10px"
   :editorial "14px"
   :pill      "9999px"
   :round     "50%"})

(def type-tokens
  {:display    {:font "700 26px/1.18 var(--sans, system-ui, sans-serif)" :tracking "-0.03em"}
   :title      {:font "700 18px/1.25 var(--sans, system-ui, sans-serif)" :tracking "-0.02em"}
   :heading    {:font "700 14px/1.3 var(--sans, system-ui, sans-serif)"  :tracking "-0.01em"}
   :body       {:font "400 13.5px/1.5 var(--sans, system-ui, sans-serif)"}
   :small      {:font "500 12px/1.35 var(--sans, system-ui, sans-serif)"}
   :mono       {:font "500 12px/1.35 var(--mono, ui-monospace, monospace)"}
   :mono-label {:font "700 10.5px/1.2 var(--mono, ui-monospace, monospace)" :transform "uppercase" :tracking "0.05em"}})

(def tone-tokens
  {:neutral {:bg "var(--surface-subtle, #f5f0e8)" :fg "var(--ink, #1e1b18)"    :border "var(--line-subtle, #e4dcd0)" :dot "#a8a29e"}
   :accent  {:bg "var(--lm-accent-soft, oklch(0.95 0.03 290))" :fg "var(--lm-accent-ink, oklch(0.35 0.12 290))" :border "var(--lm-accent-line, oklch(0.84 0.06 290))" :dot "var(--lm-accent, oklch(0.54 0.14 290))"}
   :success {:bg "oklch(0.95 0.04 142)" :fg "oklch(0.32 0.11 142)" :border "oklch(0.84 0.07 142)" :dot "oklch(0.62 0.17 142)"}
   :warning {:bg "oklch(0.96 0.06 88)"  :fg "oklch(0.36 0.11 75)"  :border "oklch(0.86 0.09 84)"  :dot "oklch(0.72 0.15 80)"}
   :danger  {:bg "oklch(0.95 0.04 26)"  :fg "oklch(0.38 0.14 26)"  :border "oklch(0.84 0.08 26)"  :dot "oklch(0.58 0.18 26)"}
   :info    {:bg "oklch(0.95 0.03 236)" :fg "oklch(0.34 0.10 236)" :border "oklch(0.84 0.06 236)" :dot "oklch(0.56 0.14 236)"}})

(def preset-flags
  {:row          {:layout :row}
   :stack        {:layout :stack}
   :grid         {:layout :grid}
   :wrap         {:wrap true}
   :align-center {:align :center}
   :align-start  {:align :start}
   :between      {:justify :between}
   :pill         {:radius :pill :pad [:hair :related] :inline true}
   :card         {:surface :card :radius :surface :pad :group :border :subtle}
   :dot          {:radius :round :inline true :dot true}
   :grow         {:grow true}
   :clickable    {:cursor :pointer}})

(def key-valued-props
  #{:layout :gap :pad :surface :tone :border :radius :elev :type :ink
    :cols :size :opacity :y :hover :focus :active :narrow :client :dark :motion :when :max-w})

;; ── 1. Target-Agnostic Surface IR Parser ────────────────────────────────────

(defn parse-look
  "Normalize a `:look` vector or map into a canonical Target-Agnostic Surface IR map."
  [spec]
  (cond
    (nil? spec) {}
    (map? spec) spec
    (vector? spec)
    (loop [i 0 n (count spec) acc {}]
      (if (>= i n)
        acc
        (let [tok (nth spec i)]
          (cond
            (map? tok)
            (recur (inc i) n (merge acc tok))

            (contains? key-valued-props tok)
            (if (< (inc i) n)
              (recur (+ i 2) n (assoc acc tok (nth spec (inc i))))
              (recur (inc i) n acc))

            (contains? preset-flags tok)
            (recur (inc i) n (merge acc (get preset-flags tok)))

            :else
            (recur (inc i) n acc)))))
    :else {}))

(defn step-down-surface
  "Nesting-depth awareness: automatically prevents box-inside-box clutter.
   - depth 0: `:card` stays `:card`
   - depth 1: `:card` steps down to `:subtle`
   - depth >= 2: `:card` / `:raised` / `:subtle` steps down to `:plain`"
  [ir depth]
  (let [surf (:surface ir)]
    (cond
      (and (= surf :card) (= depth 1))
      (assoc ir :surface :subtle :elev 0 :border :subtle :_stepped-down true)

      (and (contains? #{:card :raised :subtle} surf) (>= depth 2))
      (assoc ir :surface :plain :elev 0 :border :none :_stepped-down true)

      :else ir)))

;; ── 2. Memoized HTML/CSS Target Compiler ────────────────────────────────────

(defonce ^:private rule-cache (atom {}))

(defn cache-stats []
  {:cached-rules (count @rule-cache)})

(defn- resolve-space [v]
  (cond
    (keyword? v) (or (get spacing-tokens v) "0")
    (number? v) (str v "px")
    (vector? v) (str/join " " (map resolve-space v))
    (string? v) v
    :else nil))

(defn- ir->decls [ir]
  (let [d (atom [])]
    (case (:layout ir)
      :row   (do (swap! d conj (if (:inline ir) "display:inline-flex" "display:flex"))
                 (swap! d conj "flex-direction:row"))
      :stack (do (swap! d conj (if (:inline ir) "display:inline-flex" "display:flex"))
                 (swap! d conj "flex-direction:column"))
      :grid  (do (swap! d conj "display:grid")
                 (let [c (:cols ir)]
                   (cond
                     (number? c) (swap! d conj (str "grid-template-columns:repeat(" c ",minmax(0,1fr))"))
                     (string? c) (swap! d conj (str "grid-template-columns:" c))
                     :else (swap! d conj "grid-template-columns:repeat(auto-fit,minmax(160px,1fr))"))))
      (when (:inline ir) (swap! d conj "display:inline-flex")))
    (when (:wrap ir) (swap! d conj "flex-wrap:wrap"))
    (case (:align ir)
      :center (swap! d conj "align-items:center")
      :start  (swap! d conj "align-items:flex-start")
      :end    (swap! d conj "align-items:flex-end")
      nil)
    (case (:justify ir)
      :between (swap! d conj "justify-content:space-between")
      :center  (swap! d conj "justify-content:center")
      :end     (swap! d conj "justify-content:flex-end")
      nil)
    (when (:grow ir) (swap! d conj "flex:1 1 auto;min-width:0"))
    (when-let [g (resolve-space (:gap ir))] (swap! d conj (str "gap:" g)))
    (when-let [p (resolve-space (:pad ir))] (swap! d conj (str "padding:" p)))
    (when-let [mw (:max-w ir)] (swap! d conj (str "max-width:" (if (number? mw) (str mw "px") mw))))
    (when-let [sz (:size ir)]
      (let [px (if (number? sz) (str sz "px") (str sz))]
        (swap! d conj (str "width:" px ";height:" px ";flex:none"))))
    (let [tone-m (when-let [t (:tone ir)] (get tone-tokens t))]
      (cond
        (and (:dot ir) tone-m)
        (swap! d conj (str "background:" (:dot tone-m)))

        tone-m
        (do (swap! d conj (str "background:" (:bg tone-m)))
            (swap! d conj (str "color:" (:fg tone-m)))
            (when (not= :none (:border ir))
              (swap! d conj (str "border:1px solid " (:border tone-m)))))

        :else
        (case (:surface ir)
          :card   (do (swap! d conj "background:var(--surface,#fff)")
                      (swap! d conj "box-shadow:var(--lm-card-shadow,0 2px 8px rgba(30,27,24,.04))"))
          :raised (swap! d conj "background:var(--surface,#fff)")
          :subtle (swap! d conj "background:var(--surface-subtle,#f8f5ef)")
          :plain  (swap! d conj "background:transparent;box-shadow:none")
          nil)))
    (when-not (:tone ir)
      (case (:border ir)
        :none    (swap! d conj "border:0")
        :subtle  (swap! d conj "border:1px solid var(--line-subtle,#e6dfd3)")
        :default (swap! d conj "border:1px solid var(--line,#ded5c7)")
        :ink     (swap! d conj "border:1px solid var(--ink,#1e1b18)")
        nil))
    (when-let [r (:radius ir)]
      (swap! d conj (str "border-radius:" (or (get radius-tokens r) (str r)))))
    (when-let [ty (get type-tokens (:type ir))]
      (swap! d conj (str "font:" (:font ty)))
      (when-let [tr (:tracking ty)] (swap! d conj (str "letter-spacing:" tr)))
      (when-let [tf (:transform ty)] (swap! d conj (str "text-transform:" tf))))
    (case (:ink ir)
      :primary (swap! d conj "color:var(--ink,#1e1b18)")
      :muted   (swap! d conj "color:var(--muted,#6e675f)")
      :accent  (swap! d conj "color:var(--lm-accent-ink,oklch(0.35 0.12 290))")
      nil)
    (when-let [op (:opacity ir)] (swap! d conj (str "opacity:" op)))
    (when-let [y (:y ir)] (swap! d conj (str "transform:translateY(" y "px)")))
    (when (= :pointer (:cursor ir))
      (swap! d conj "cursor:pointer;transition:transform 120ms ease,border-color 120ms ease,box-shadow 120ms ease"))
    (when (get-in ir [:motion :enter])
      (swap! d conj "animation:ls-fade-slide 180ms cubic-bezier(.22,1,.36,1) both"))
    (str/join ";" @d)))

(defn stable-class-name [ir]
  (str "ls-" (ec.io.crypto/term-hash (pr-str (dissoc ir :_stepped-down)))))

(defn compile-ir-css [cls ir]
  (let [base-d (ir->decls ir)
        parts (atom [])]
    (when (seq base-d)
      (swap! parts conj (str "." cls "{" base-d "}")))
    (when-let [hov (:hover ir)]
      (let [hd (ir->decls (parse-look hov))]
        (when (seq hd) (swap! parts conj (str "." cls ":hover{" hd "}")))))
    (when-let [foc (:focus ir)]
      (let [fd (ir->decls (parse-look foc))]
        (when (seq fd) (swap! parts conj (str "." cls ":focus-visible{" fd "}")))))
    (when-let [act (:active ir)]
      (let [ad (ir->decls (parse-look act))]
        (when (seq ad) (swap! parts conj (str "." cls ":active{" ad "}")))))
    (when-let [cl (:client ir)]
      (let [cd (ir->decls (parse-look cl))]
        (when (seq cd) (swap! parts conj (str "[data-doc-audience=\"client\"] ." cls "{" cd "}")))))
    (when-let [dk (:dark ir)]
      (let [dd (ir->decls (parse-look dk))]
        (when (seq dd) (swap! parts conj (str "[data-mode=\"dark\"] ." cls "{" dd "}")))))
    (when-let [nr (:narrow ir)]
      (let [nd (ir->decls (parse-look nr))]
        (when (seq nd) (swap! parts conj (str "@media(max-width:680px){." cls "{" nd "}}")))))
    (str/join "\n" @parts)))

(defn- compile-ir-cached [ir]
  (let [k (dissoc ir :_stepped-down)]
    (if-let [hit (get @rule-cache k)]
      hit
      (let [cls (stable-class-name k)
            css (compile-ir-css cls k)
            entry {:cls cls :css css}]
        (when (< (count @rule-cache) 4096)
          (swap! rule-cache assoc k entry))
        entry))))

(defn compile-tree
  "Walk a Hiccup tree, compiling every `:look` attribute into deduplicated scoped
   CSS classes with automatic surface nesting-depth step-down and cross-request
   IR memoization."
  [tree]
  (let [rules (atom {})
        order (atom [])
        stepdowns (atom 0)
        needs-kf? (atom false)]
    (letfn [(walk [node depth]
              (cond
                (vector? node)
                (if (keyword? (first node))
                  (let [tag (first node)
                        has-attrs? (map? (second node))
                        attrs (if has-attrs? (second node) {})
                        children (if has-attrs? (subvec node 2) (subvec node 1))
                        look-spec (:look attrs)]
                    (if (some? look-spec)
                      (let [ir0 (parse-look look-spec)
                            ir (step-down-surface ir0 depth)
                            _ (when (:_stepped-down ir) (swap! stepdowns inc))
                            _ (when (get-in ir [:motion :enter]) (reset! needs-kf? true))
                            {:keys [cls css]} (compile-ir-cached ir)
                            _ (when-not (contains? @rules cls)
                                (swap! rules assoc cls css)
                                (swap! order conj cls))
                            next-depth (if (contains? #{:card :raised :subtle} (:surface ir0))
                                         (inc depth)
                                         depth)
                            prev-cls (:class attrs)
                            merged-cls (if (and (string? prev-cls) (seq prev-cls))
                                         (str prev-cls " " cls)
                                         cls)
                            attrs' (-> attrs (dissoc :look) (assoc :class merged-cls))
                            kids' (mapv #(walk % next-depth) children)]
                        (into [tag attrs'] kids'))
                      (let [kids' (mapv #(walk % depth) children)]
                        (if has-attrs?
                          (into [tag attrs] kids')
                          (into [tag] kids')))))
                  (mapv #(walk % depth) node))

                (seq? node)
                (mapv #(walk % depth) node)

                :else node))]
      (let [rewritten (walk tree 0)
            kf (when @needs-kf?
                 "@keyframes ls-fade-slide{from{opacity:0;transform:translateY(-5px)}to{opacity:1;transform:translateY(0)}}@media(prefers-reduced-motion:reduce){[class*=\"ls-\"]{animation:none!important;transition:none!important}}")
            css (str/join "\n" (cond-> (mapv #(get @rules %) @order)
                                 kf (conj kf)))]
        {:tree rewritten
         :css css
         :stats {:rules (count @order) :stepdowns @stepdowns}}))))

(defn with-surfaces
  "Compile `:look` across `tree` and inject a single deduplicated `<style>` block."
  [tree]
  (let [{:keys [tree css]} (compile-tree tree)]
    (if (seq css)
      [:div {:data-loom-surface-root "true"}
       [:style {:data-loom-surfaces "true"} css]
       tree]
      tree)))

;; ── 3. Algebraic OKLCH `:paint` Derivation ──────────────────────────────────

(def base-paint-presets
  {:machine  {:hue 88  :chroma 0.012 :accent-hue 290 :accent-chroma 0.125 :radius "10px" :shadow "2px 2px 0 var(--ink,#1e1b18)"}
   :atelier  {:hue 75  :chroma 0.015 :accent-hue 28  :accent-chroma 0.130 :radius "12px" :shadow "0 2px 10px rgba(30,27,24,.06)"}
   :registre {:hue 240 :chroma 0.008 :accent-hue 245 :accent-chroma 0.110 :radius "6px"  :shadow "0 1px 4px rgba(15,23,42,.08)"}
   :mono     {:hue 0   :chroma 0.000 :accent-hue 0   :accent-chroma 0.000 :radius "4px"  :shadow "none"}})

(defn resolve-paint
  "Normalize a `:paint` map against `base-paint-presets` into pure numeric tokens."
  [paint-spec]
  (when (map? paint-spec)
    (let [base-k (keyword (name (or (:base paint-spec) :atelier)))
          base (or (get base-paint-presets base-k) (:atelier base-paint-presets))
          ah (or (get-in paint-spec [:accent :hue]) (:accent-hue base))
          ac (or (get-in paint-spec [:accent :chroma]) (:accent-chroma base))
          nh (or (get-in paint-spec [:neutral :hue]) (:hue base))
          nc (or (get-in paint-spec [:neutral :chroma]) (:chroma base))
          rad (case (:radius paint-spec)
                :sharp     "4px"
                :editorial "14px"
                :pill      "18px"
                (:radius base))
          shadow (case (:backbone paint-spec)
                   :hard "2px 2px 0 var(--ink,#1e1b18)"
                   :none "none"
                   :soft "0 2px 10px rgba(30,27,24,.05)"
                   (:shadow base))]
      {:base base-k :accent-hue ah :accent-chroma ac :neutral-hue nh :neutral-chroma nc
       :radius rad :shadow shadow})))

(defn paint-vars-css
  "Derive perceptual OKLCH CSS custom properties from a 4-line `:paint` map."
  [paint-spec & [scope-sel]]
  (when-let [{:keys [accent-hue accent-chroma neutral-hue neutral-chroma radius shadow]}
             (resolve-paint paint-spec)]
    (let [sel (or scope-sel ":root")]
      (str sel "{"
           "--lm-accent:oklch(0.54 " accent-chroma " " accent-hue ");"
           "--lm-accent-soft:oklch(0.95 " (/ (int (+ 0.5 (* accent-chroma 250.0))) 1000.0) " " accent-hue ");"
           "--lm-accent-ink:oklch(0.32 " (/ (int (+ 0.5 (* accent-chroma 920.0))) 1000.0) " " accent-hue ");"
           "--lm-accent-line:oklch(0.84 " (/ (int (+ 0.5 (* accent-chroma 450.0))) 1000.0) " " accent-hue ");"
           "--surface-subtle:oklch(0.97 " neutral-chroma " " neutral-hue ");"
           "--line-subtle:oklch(0.89 " (/ (int (+ 0.5 (* neutral-chroma 1300.0))) 1000.0) " " neutral-hue ");"
           "--lm-radius-surface:" radius ";"
           "--lm-card-shadow:" shadow ";"
           "}"))))

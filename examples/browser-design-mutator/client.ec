(ns examples.browser-design-mutator.client
  (:require [ec.data.history                                :as img]
            [ui.render.web.browser                           :as br]
            [examples.browser-design-mutator.mutator :as m]))

;; ============================================================================
;; Browser Design Mutator — 100% Client-Side Pure-Enchant WASM Application
;;
;; Runs ENTIRELY inside `enchant-browser.wasm` (zero backend, zero WebSocket):
;;   - Persistent bitemporal `ec.data.history` WAL in `localStorage` across reloads
;;   - Rolling 10-Design Deck (`buffer10` default) keeping 10 fresh OKLCH
;;     Loom designs ready at all times & auto-refilling on WebGPU
;;   - Single-pass transducer `ui.design.color/compile-mode` running inside WASM
;;   - Memoized single-pass transducer History filmstrip + `as-of` time-travel
;;   - Persistent OPFS WebGPU model weight cache (zero re-downloads)
;; ============================================================================

(def VIBE-PRESETS
  [["CRT Mainframe"  "Amber phosphor 1983 CRT mainframe with crisp scanlines"]
   ["Swiss Ledger"   "Swiss museum monograph with warm vermilion ink on cream paper"]
   ["Abyssal Sonar"  "Bioluminescent deep-sea sonar studio in abyssal navy and electric cyan"]
   ["Ceramic Pebble" "Soft ceramic pebble studio in warm lavender clay and springy depth"]
   ["Kyoto Matcha"   "Kyoto matcha teahouse menu in oat paper and forest moss ink"]
   ["Obsidian Luxe"  "High-fashion obsidian runway lookbook with vivid magenta flash"]])

(def MODEL-OPTIONS
  [["qwen3-0.6b"   "Qwen3 0.6B (ONNX q4f16 · OPFS)"]
   ["gemma3-270m"  "Gemma 3 270M (ONNX q4 · OPFS)"]
   ["qwen2.5-0.5b" "Qwen2.5 0.5B (ONNX q4f16 · OPFS)"]
   ["qwen3-1.7b"   "Qwen3 1.7B (ONNX q4f16 · OPFS)"]])

(def STORAGE-KEY "enchant-living-loom-static-v1")

(def LAST-CSS-APPLIED (atom ""))
(def TIMELINE-CACHE   (atom {:tx -1 :items []}))

(defn- apply-wasm-style! [css]
  (when (and (string? css)
             (not= css "")
             (not= css @LAST-CSS-APPLIED))
    (try
      (ec.dom/set-style! css)
      (reset! LAST-CSS-APPLIED css)
      (catch _ nil))))

;; ── Pure-Enchant Rolling 10-Design Deck State Machine (Runs in WASM!) ───────

(defn- target-buffer-size [mode-k]
  (cond (= mode-k "buffer10") 10
        (= mode-k "prebake")  1
        :else 0))

(defn- strip-css-for-queue
  "Keep queued deck cards tiny (~800 bytes each) in the `ec.data.history` WAL; the
   compact ~4.4 KB Loom CSS vars are materialized on demand when promoted."
  [compiled]
  (dissoc compiled :css))

(defn- hydrate-active [item]
  (if (and (string? (:css item)) (not= (:css item) ""))
    item
    (m/compile-mutation (or (:recipe item) m/DEFAULT-RECIPE) (:meta item))))

(defn- remove-at [v idx]
  (let [n (count v)]
    (into (subvec v 0 idx)
          (if (< (+ idx 1) n) (subvec v (+ idx 1) n) []))))

(defn- collect-used-vibes [w]
  (let [active-v (get-in w [:design/active :val :meta :vibe])
        q        (vec (or (get-in w [:design/queue :val]) []))
        qv       (into [] (keep (fn [item] (get-in item [:meta :vibe]))) q)]
    (if active-v (conj qv active-v) qv)))

(defn- last-planned-recipe [w]
  (let [q (vec (or (get-in w [:design/queue :val]) []))]
    (if (> (count q) 0)
      (:recipe (nth q (- (count q) 1)))
      (or (get-in w [:design/active :val :recipe]) m/DEFAULT-RECIPE))))

(defn- make-llm-req [w target user-hint]
  (let [meta-st  (or (get-in w [:design/meta :val]) {})
        q        (vec (or (get-in w [:design/queue :val]) []))
        cap      (target-buffer-size (or (:mode meta-st) "buffer10"))
        loads    (or (:loads meta-st) 1)
        seq-id   (+ (or (:req-seq meta-st) 0) 1)
        model-k  (or (:model meta-st) "qwen3-0.6b")
        hint     (ec.str/trim (str (or user-hint "")))
        last-r   (if (= target "prebake")
                   (last-planned-recipe w)
                   (or (get-in w [:design/active :val :recipe]) m/DEFAULT-RECIPE))
        used-vs  (collect-used-vibes w)
        seed     (when (= hint "")
                   (m/pick-diverse-seed last-r (+ seq-id loads (count q)) used-vs))
        vibe     (if (not= hint "") hint (:vibe seed))
        baseline (if seed
                   (m/seed->baseline-recipe seed)
                   (m/infer-hint-baseline hint last-r))
        slot-lbl (when (and (= target "prebake") (> cap 1))
                   (str (+ (count q) 1) "/" cap))
        msgs     (m/build-mutation-messages
                   {:previous-recipe last-r
                    :target-seed     seed
                    :seed-vibe       vibe
                    :user-hint       hint
                    :visit-count     (+ loads seq-id)
                    :single-turn?    (= model-k "gemma3-270m")})]
    {:next-seq seq-id
     :baseline baseline
     :req      {:id        seq-id
                :target    target
                :model     model-k
                :vibe      vibe
                :slotLabel slot-lbl
                :messages  msgs}}))

(defn- maybe-schedule-refill [w meta-st]
  (let [mode-k (or (:mode meta-st) "buffer10")
        cap    (target-buffer-size mode-k)
        q      (vec (or (get-in w [:design/queue :val]) []))]
    (when (< (count q) cap)
      (make-llm-req (assoc-in w [:design/meta :val] meta-st) "prebake" ""))))

(defn- with-refill-datoms [base-datoms meta-st refill]
  (if refill
    (-> base-datoms
        (conj [:add :design/meta     :val (assoc meta-st :req-seq (:next-seq refill))])
        (conj [:add :design/req-base :val (:baseline refill)])
        (conj [:add :design/req      :val (:req refill)]))
    (conj base-datoms [:add :design/req :val nil])))

(defn- parse-int-safe [s fallback]
  (let [p (ec.str/parse-int (str (or s "")))]
    (cond (number? p) (int p)
          (and (some? p) (number? (first p))) (int (first p))
          :else fallback)))

(defn- parse-num-safe [s fallback]
  (let [p (ec.str/parse-float (str (or s "")))]
    (cond (number? p) (double p)
          (and (some? p) (number? (first p))) (double (first p))
          :else fallback)))

(defn- tx-mutate-now [w payload]
  (let [meta-st (or (get-in w [:design/meta :val]) {})
        built   (make-llm-req w "live" payload)]
    [[:add :design/meta     :val (assoc meta-st :req-seq (:next-seq built))]
     [:add :design/req-base :val (:baseline built)]
     [:add :design/req      :val (:req built)]]))

(defn- tx-pop-next [w idx-str]
  (let [q       (vec (or (get-in w [:design/queue :val]) []))
        meta-st (or (get-in w [:design/meta :val]) {})
        raw-i   (parse-int-safe idx-str 0)
        idx     (if (and (>= raw-i 0) (< raw-i (count q))) raw-i 0)]
    (if (empty? q)
      (tx-mutate-now w "")
      (let [picked (hydrate-active (nth q idx))
            rest-q (remove-at q idx)
            w2     (-> w
                       (assoc-in [:design/active :val] picked)
                       (assoc-in [:design/queue  :val] rest-q))
            refill (maybe-schedule-refill w2 meta-st)]
        (with-refill-datoms
          [[:add :design/active :val picked]
           [:add :design/queue  :val rest-q]]
          meta-st refill)))))

(defn- tx-refill-deck [w]
  (let [meta-st (or (get-in w [:design/meta :val]) {})
        refill  (maybe-schedule-refill w meta-st)]
    (if refill
      [[:add :design/meta     :val (assoc meta-st :req-seq (:next-seq refill))]
       [:add :design/req-base :val (:baseline refill)]
       [:add :design/req      :val (:req refill)]]
      [])))

(defn- tx-set-model [w model-val]
  (let [meta-st (or (get-in w [:design/meta :val]) {})]
    [[:add :design/meta :val (assoc meta-st :model (str model-val))]]))

(defn- tx-set-mode [w mode-val]
  (let [meta-st (or (get-in w [:design/meta :val]) {})
        mode-v  (cond (= (str mode-val) "live")    "live"
                      (= (str mode-val) "prebake") "prebake"
                      :else "buffer10")
        cap     (target-buffer-size mode-v)
        q0      (vec (or (get-in w [:design/queue :val]) []))
        q1      (if (> (count q0) cap) (subvec q0 0 cap) q0)
        m1      (assoc meta-st :mode mode-v)
        w1      (-> w (assoc-in [:design/meta :val] m1) (assoc-in [:design/queue :val] q1))
        refill  (maybe-schedule-refill w1 m1)]
    (with-refill-datoms
      [[:add :design/meta  :val m1]
       [:add :design/queue :val q1]]
      m1 refill)))

(defn- tx-reset-design [w]
  (let [meta-st (or (get-in w [:design/meta :val]) {})
        base    (m/compile-mutation m/DEFAULT-RECIPE {:source "baseline" :vibe (:vibe (first m/SEED-VIBES))})
        m1      (assoc meta-st :loads 1)
        w1      (-> w
                    (assoc-in [:design/active :val] base)
                    (assoc-in [:design/queue  :val] [])
                    (assoc-in [:design/meta   :val] m1))
        refill  (maybe-schedule-refill w1 m1)]
    (with-refill-datoms
      [[:add :design/active :val base]
       [:add :design/queue  :val []]
       [:add :design/meta   :val m1]]
      m1 refill)))

(defn- tx-llm-complete [w raw-payload]
  ;; Delimited payload from webgpu_region.js (zero JSON decoding in WASM!):
  ;; target \x1f model \x1f device \x1f durationMs \x1f tokPerSec \x1f vibe \x1f rawText
  (let [parts    (ec.str/split (str (or raw-payload "")) "\u001f")
        target   (or (nth parts 0 nil) "live")
        model-id (or (nth parts 1 nil) "qwen3-0.6b")
        device   (or (nth parts 2 nil) "webgpu")
        dur-ms   (parse-int-safe (nth parts 3 nil) 0)
        tps      (parse-num-safe (nth parts 4 nil) 0.0)
        vibe     (or (nth parts 5 nil) "")
        raw-text (if (> (count parts) 6)
                   (ec.str/join "\u001f" (subvec (vec parts) 6 (count parts)))
                   "")
        meta-st  (or (get-in w [:design/meta :val]) {})
        mode-k   (or (:mode meta-st) "buffer10")
        cap      (target-buffer-size mode-k)
        baseline (or (get-in w [:design/req-base :val])
                     (get-in w [:design/active :val :recipe])
                     m/DEFAULT-RECIPE)
        parsed   (m/parse-llm-recipe raw-text)
        san      (when parsed (m/sanitize-recipe parsed baseline))
        recipe   (cond
                   (and san (>= (:valid-count san) 2)) (:recipe san)
                   (= target "prebake")                baseline
                   :else                               nil)]
    (if (nil? recipe)
      {:status {:ok false :error "Model output could not be parsed into a Loom recipe; click Mutate to retry."}
       :locals {:status-phase "error" :progress-pct nil}}
      (let [compiled (m/compile-mutation
                       recipe
                       {:source target :model model-id :device device
                        :duration-ms dur-ms :tok-per-sec tps :vibe vibe})
            q0       (vec (or (get-in w [:design/queue :val]) []))]
        (if (= target "prebake")
          (let [slim   (strip-css-for-queue compiled)
                q1     (if (< (count q0) cap) (conj q0 slim) q0)
                w1     (assoc-in w [:design/queue :val] q1)
                refill (maybe-schedule-refill w1 meta-st)]
            {:status nil
             :locals {:status-phase (if refill "busy" "ready")
                      :progress-pct nil
                      :status-text  (if refill
                                      (str "Deck " (count q1) "/" cap " ready — minting next on WebGPU…")
                                      (str "Deck " (count q1) "/" cap " ready — instant 0 ms switches & reloads"))}
             :datoms (with-refill-datoms [[:add :design/queue :val q1]] meta-st refill)})
          (let [w1     (assoc-in w [:design/active :val] compiled)
                refill (maybe-schedule-refill w1 meta-st)]
            {:status nil
             :locals {:status-phase (if refill "busy" "ready")
                      :progress-pct nil
                      :status-text  (str "Mutated \"" (:name recipe) "\" (" (:system recipe) " · " (:mode recipe) ")")}
             :datoms (with-refill-datoms [[:add :design/active :val compiled]] meta-st refill)}))))))

(defn on-app-boot
  "Runs once inside WASM on every page load:
   - Restores persisted deck, model, mode, load counter, and bitemporal history
   - Promotes the next ready design from the 10-card deck at 0 ms (if queued)
   - Triggers WebGPU background refill to keep 10 fresh designs ready at all times"
  [st]
  (let [w       (img/current-world (:image st))
        meta-st (or (get-in w [:design/meta :val]) {})
        loads   (+ (or (:loads meta-st) 0) 1)
        mode-k  (or (:mode meta-st) "buffer10")
        q0      (vec (or (get-in w [:design/queue :val]) []))
        popped  (when (> (count q0) 0) (hydrate-active (first q0)))
        q1      (if popped (remove-at q0 0) q0)
        m1      (assoc meta-st :loads loads)
        w1      (if popped
                  (-> w
                      (assoc-in [:design/meta   :val] m1)
                      (assoc-in [:design/queue  :val] q1)
                      (assoc-in [:design/active :val] popped))
                  (-> w
                      (assoc-in [:design/meta  :val] m1)
                      (assoc-in [:design/queue :val] q1)))
        target  (cond
                  (= mode-k "live") "live"
                  (and (nil? popped) (= loads 1)) "live"
                  :else "prebake")
        cap     (target-buffer-size mode-k)
        need?   (or (= target "live") (< (count q1) cap))
        built   (when need? (make-llm-req w1 target ""))
        base-ds (if popped
                  [[:add :design/meta   :val (if built (assoc m1 :req-seq (:next-seq built)) m1)]
                   [:add :design/queue  :val q1]
                   [:add :design/active :val popped]]
                  [[:add :design/meta  :val (if built (assoc m1 :req-seq (:next-seq built)) m1)]
                   [:add :design/queue :val q1]])
        datoms  (if built
                  (-> base-ds
                      (conj [:add :design/req-base :val (:baseline built)])
                      (conj [:add :design/req      :val (:req built)]))
                  (conj base-ds [:add :design/req :val nil]))]
    {:datoms datoms}))

;; ── Memoized Single-Pass Transducer Bitemporal History Extractor ────────────

(defn- tx-entry->timeline-item [entry]
  (let [act-d (some (fn [d]
                      (when (and (vector? d)
                                 (= (first d) :add)
                                 (= (nth d 1) :design/active)
                                 (= (nth d 2) :val))
                        (nth d 3)))
                    (or (:datoms entry) []))]
    (when (map? act-d)
      (let [id (str (or (:id entry) ""))]
        {:tx     (:tx entry)
         :hash   (if (> (count id) 8) (ec.str/subs id 0 8) id)
         :name   (or (get-in act-d [:recipe :name]) "Untitled")
         :system (or (get-in act-d [:recipe :system]) "loom")
         :mode   (or (get-in act-d [:recipe :mode]) "dark")
         :bg     (or (get-in act-d [:tokens :bg]) "#111111")
         :fg     (or (get-in act-d [:tokens :text]) "#ffffff")
         :accent (or (get-in act-d [:tokens :accent]) "#ff5500")
         :border (or (get-in act-d [:tokens :border]) "#444444")}))))

(defn- extract-design-timeline [active tx latest]
  (let [st     (try @br/STATE (catch _ nil))
        tx-log (when (map? st) (or (:tx-log (:image st)) []))
        cur-lt (if (map? st) (img/latest-tx (:image st)) -1)
        cached @TIMELINE-CACHE
        items  (cond
                 (and (>= cur-lt 0) (= (:tx cached) cur-lt))
                 (:items cached)

                 (> (count tx-log) 0)
                 (let [all  (into [] (keep tx-entry->timeline-item) tx-log)
                       n    (count all)
                       trim (if (> n 14) (subvec all (- n 14) n) all)]
                   (reset! TIMELINE-CACHE {:tx cur-lt :items trim})
                   trim)

                 :else [])]
    (if (> (count items) 0)
      items
      [{:tx     (max 1 tx)
        :hash   "static"
        :name   (or (get-in active [:recipe :name]) "Swiss Monograph")
        :system (or (get-in active [:recipe :system]) "ledger")
        :mode   (or (get-in active [:recipe :mode]) "light")
        :bg     (or (get-in active [:tokens :bg]) "#fbf6ee")
        :fg     (or (get-in active [:tokens :text]) "#191610")
        :accent (or (get-in active [:tokens :accent]) "#b70012")
        :border (or (get-in active [:tokens :border]) "#c4beb4")}])))

;; ── Pure-Enchant Hiccup UI (Runs at Build-Time SSR + Live in Browser WASM) ──

(defn- render-swatch [label hex]
  [:div {:class "bdm-swatch"}
   [:span {:class "bdm-chip-color" :style (str "background:" (or hex "#888888"))}]
   [:span (str label " " (or hex ""))]])

(defn- render-unified-deck
  [{:keys [active queue mode-k model-k req tx latest as-of? vibe-val insp? st-phase st-text prog-pct stream-s]}]
  (let [cap      (target-buffer-size mode-k)
        q-vec    (vec (or queue []))
        q-cnt    (count q-vec)
        minting? (and (some? req) (= (:target req) "prebake"))
        timeline (extract-design-timeline active tx latest)
        cur-item (or (reduce (fn [best it] (if (<= (:tx it) tx) it best)) nil timeline)
                     (first timeline))
        cur-hash (or (:hash cur-item) "head")
        cur-dtx  (or (:tx cur-item) tx)]
    [:section {:class (if as-of? "bdm-deck-console is-rewound" "bdm-deck-console")
               :data-part "panel"
               :aria-label "Unified Design Deck and Time Travel"}
     ;; Row 1: Live/Time-Travel Status + Scrubber (No redundant Reload button)
     [:div {:class "bdm-deck-head"}
      [:div {:class "bdm-row"}
       [:span {:data-part "badge" :data-paint (if as-of? "accent-solid" "success-soft")}
        (if as-of? (str "⏪ TIME-TRAVEL · tx " tx " / " latest) (str "● LIVE · tx " latest))]
       [:span {:class "bdm-tt-hash"} (str "sha256:" cur-hash)]
       (when (> cap 0)
         [:span {:data-part "badge" :data-paint (if (>= q-cnt cap) "success-soft" "accent-soft")}
          (str "Deck " q-cnt " / " cap)])
       [:span {:class "bdm-deck-status"}
        [:span {:class "bdm-dot" :data-state st-phase}]
        [:span {:class "bdm-status-text"} st-text]
        (when (and (number? prog-pct) (< prog-pct 100))
          [:div {:class "bdm-prog"}
           [:div {:class "bdm-prog-fill" :style (str "width:" prog-pct "%")}]])]]
      [:div {:class "bdm-deck-nav"}
       [:input {:type "range" :min "1" :max (str (max 1 latest)) :value (str (max 1 tx))
                :aria-label "Scrub bitemporal transaction"
                :data-ev-input "as-of"}]
       (when as-of?
         [:button {:type "button" :data-part "button" :data-paint "accent-soft" :data-ev-click "jump-live"}
          "Live"])]]

     [:p {:class "bdm-deck-explain"}
      "100% static browser app — zero server. A local WebGPU language model mutates this page's design and compiles proved Loom OKLCH stylesheets inside WebAssembly. Click any card in the 10-design deck to switch instantaneously, reload your browser to advance, or click any past transaction in History to time-travel locally."]

     ;; Row 2: Bitemporal History Filmstrip (Past -> Now)
     [:div {:class "bdm-history-row"}
      [:span {:class "bdm-history-label"} "History"]
      [:div {:class "bdm-tt-strip"}
       (mapv (fn [it]
               (let [active-pill? (= (:tx it) cur-dtx)
                     st           (str "--tp-bg:" (:bg it)
                                       ";--tp-fg:" (:fg it)
                                       ";--tp-accent:" (:accent it)
                                       ";--tp-border:" (:border it))]
                 [:button {:key           (str "tt-" (:tx it))
                           :type          "button"
                           :class         (if active-pill? "bdm-tt-pill is-current" "bdm-tt-pill")
                           :style         st
                           :title         (str "Rewind to tx " (:tx it) " · " (:name it) " (" (:system it) " · " (:mode it) ") sha256:" (:hash it))
                           :data-ev-click (str "tx-jump:" (:tx it))}
                  [:span {:class "bdm-tt-dot"}]
                  [:span {:class "bdm-tt-tx"} (str "tx " (:tx it))]
                  [:span (:name it)]]))
             timeline)]]

     ;; Row 3: Rolling 10-Design Deck Grid
     (when (> cap 0)
       [:div {:class "bdm-deck-grid"}
        (mapv (fn [idx]
                (if (< idx q-cnt)
                  (let [item (nth q-vec idx)
                        r    (:recipe item)
                        t    (:tokens item)
                        st   (str "--dc-bg:" (or (:bg t) "#111111")
                                  ";--dc-fg:" (or (:text t) "#ffffff")
                                  ";--dc-accent:" (or (:accent t) "#ff5500")
                                  ";--dc-border:" (or (:border t) "#444444"))]
                    [:button {:key           (str "deck-" idx "-" (or (:name r) idx))
                              :type          "button"
                              :class         (if (= idx 0) "bdm-deck-card is-next" "bdm-deck-card")
                              :style         st
                              :title         (str "Switch to " (:name r) " (" (:system r) " · " (:mode r) " · " (:layout r) ")")
                              :data-ev-click (str "pick-deck:" idx)}
                     [:div {:class "bdm-deck-top"}
                      [:span {:class "bdm-deck-idx"} (if (= idx 0) "NEXT" (str "#" (+ idx 1)))]
                      [:span {:class "bdm-deck-dot"}]]
                     [:div {:class "bdm-deck-name"} (or (:name r) "Untitled")]
                     [:div {:class "bdm-deck-sub"} (str (or (:system r) "loom") " · " (or (:mode r) "dark"))]
                     [:div {:class "bdm-deck-bars"}
                      [:span {:style (str "background:" (or (:surface t) "#222"))}]
                      [:span {:style (str "background:" (or (:accent t) "#f50"))}]
                      [:span {:style (str "background:" (or (:muted t) "#888"))}]]])
                  [:div {:key   (str "slot-" idx)
                         :class (if (and minting? (= idx q-cnt)) "bdm-deck-slot is-minting" "bdm-deck-slot")}
                   [:span {:class "bdm-deck-idx"} (str "#" (+ idx 1))]
                   [:span {:class "bdm-deck-sub"}
                    (if (and minting? (= idx q-cnt)) "minting…" "queued")]]))
              (vec (range cap)))])

     ;; Row 4: Unified Model, Mode, Custom Vibe, Mutate & Inspector Controls
     [:div {:class "bdm-deck-toolbar"}
      [:select {:aria-label "Embedded model" :data-ev-change "set-model"}
       (mapv (fn [pair]
               (let [k (first pair) lbl (second pair)]
                 (if (= k model-k)
                   [:option {:key k :value k :selected "selected"} lbl]
                   [:option {:key k :value k} lbl])))
             MODEL-OPTIONS)]
      [:select {:aria-label "Mutation mode" :data-ev-change "set-mode"}
       (if (= mode-k "buffer10")
         [:option {:value "buffer10" :selected "selected"} "Rolling Deck of 10 (always ready)"]
         [:option {:value "buffer10"} "Rolling Deck of 10 (always ready)"])
       (if (= mode-k "prebake")
         [:option {:value "prebake" :selected "selected"} "Pre-bake next reload (1)"]
         [:option {:value "prebake"} "Pre-bake next reload (1)"])
       (if (= mode-k "live")
         [:option {:value "live" :selected "selected"} "Mutate live on every load"]
         [:option {:value "live"} "Mutate live on every load"])]
      [:input {:type "text"
               :placeholder "Custom vibe (e.g. Tokyo neon, Bauhaus print)…"
               :value vibe-val
               :data-ev-input "set-vibe-draft"
               :data-ev-keydown.enter "mutate-now"}]
      [:button {:type "button" :data-part "button" :data-paint "accent-solid" :data-ev-click "mutate-now"}
       "Mutate"]
      (when (and (> cap 0) (< q-cnt cap) (not minting?))
        [:button {:type "button" :data-part "button" :data-paint "neutral-soft" :data-ev-click "refill-deck"}
         "Refill"])
      [:button {:type "button" :data-part "button" :data-paint "neutral-soft" :data-ev-click "toggle-inspector"}
       (if insp? "Hide Inspector" "Inspector")]]

     ;; Collapsible Inspector Drawer — expands directly inside the Deck
     (when insp?
       [:div {:class "bdm-inspector"}
        [:div {:class "bdm-row" :style "justify-content:space-between;padding-top:10px;border-top:1px solid var(--l-subtle)"}
         [:strong "Loom Inspector · WebGPU Token Stream & 18-Paint WASM Proofs"]
         [:button {:type "button" :data-part "button" :data-paint "neutral-soft" :data-ev-click "reset-design"}
          "Reset & Refill"]]
        [:div {:class "bdm-inspector-grid"}
         [:div
          [:span {:class "bdm-label"} "Live WebGPU Token Stream (Raw Model Output)"]
          [:pre {:class "bdm-code"} stream-s]]
         [:div
          [:span {:class "bdm-label"} "Active Loom Recipe, 18-Paint Proofs & Tokens"]
          [:pre {:class "bdm-code"}
           (ec.data.codec.json/encode {:recipe (:recipe active) :proof (:proof active) :tokens (:tokens active) :meta (:meta active)})]]]])]))

(defn render-mutator-tree [ctx]
  (let [w        (:world ctx)
        active   (or (get-in w [:design/active :val]) {})
        queue    (vec (or (get-in w [:design/queue :val]) []))
        q-cnt    (count queue)
        meta-st  (or (get-in w [:design/meta :val]) {})
        req      (get-in w [:design/req :val])
        rec      (or (:recipe active) {})
        tok      (or (:tokens active) {})
        prf      (or (:proof active) {})
        act-meta (or (:meta active) {})
        locals   (or (:locals ctx) {})
        tx       (or (:tx ctx) 1)
        latest   (max tx (or (:latest-tx ctx) 1))
        as-of?   (and (some? (:as-of ctx)) (< tx latest))
        loads    (or (:loads meta-st) 1)
        model-k  (or (:model meta-st) "qwen3-0.6b")
        mode-k   (or (:mode meta-st) "buffer10")
        cap      (target-buffer-size mode-k)
        insp?    (if (:inspector-open? locals) true false)
        vibe-val (or (:vibe-draft locals) "")
        ctx-err  (when (and (map? (:status ctx)) (= false (:ok (:status ctx))))
                   (:error (:status ctx)))
        minting? (and (some? req) (= (:target req) "prebake"))
        st-phase (cond ctx-err "error"
                       (= (:status-phase locals) "error") "error"
                       (= (:status-phase locals) "busy") "busy"
                       minting? "busy"
                       :else "ready")
        st-text  (cond
                   ctx-err (str ctx-err)
                   (= (:status-phase locals) "error") (or (:status-text locals) "WebGPU engine error")
                   (= (:status-phase locals) "busy") (or (:status-text locals) "Running embedded WebGPU model…")
                   (and (= cap 10) (>= q-cnt 10)) (str "Deck 10/10 ready — instant 0ms switches & reloads (" (or (:system rec) "ledger") " · " (or (:mode rec) "light") ")")
                   (and (> cap 0) (< q-cnt cap)) (str "Deck " q-cnt "/" cap " ready — minting replacement on WebGPU…")
                   :else (str "Active Loom theme: \"" (or (:name rec) "Swiss Monograph") "\" (" (or (:system rec) "ledger") " · " (or (:device act-meta) "wasm") ")"))
        prog-pct (:progress-pct locals)
        stream-s (or (:stream-text locals) "// Waiting for WebGPU token stream…")
        _        (apply-wasm-style! (:css active))]
    [:div {:class        "bdm-shell"
           :data-part    "app"
           :data-mode    (or (:mode rec) "light")
           :data-theme   (or (:system rec) "ledger")
           :data-layout  (or (:layout rec) "split-hero")
           :data-pattern (or (:pattern rec) "grid")}
     [:div {:class "bdm-bg-pattern" :aria-hidden "true"}]
     ;; Thin WebGPU device bridge driven solely by local Enchant datoms
     [:div {:style "display:none"
            :data-live-region (ec.data.codec.json/encode {:kind "webgpu-llm" :id "mutator" :model req})}]
     [:div {:class "bdm-wrap"}
      ;; Masthead
      [:header {:class "bdm-masthead" :data-part "panel"}
       [:div {:class "bdm-row"}
        [:span {:class "bdm-mark" :aria-hidden "true"}]
        [:span {:class "bdm-brand"} "ENCHANT // LIVING LOOM"]
        [:span {:data-part "badge" :data-paint "neutral-soft"} (str "Load #" loads)]
        [:span {:data-part "badge" :data-paint "info-soft"} "Static WASM"]
        (when as-of?
          [:button {:type "button" :data-part "button" :data-paint "accent-solid" :data-ev-click "jump-live"}
           (str "Time-Travel tx " tx " → Live")])]
       [:div {:class "bdm-row"}
        [:span {:class "bdm-meta-strong"} (or (:name rec) "Swiss Monograph")]
        [:span {:class "bdm-meta-dim"} (str (or (:system rec) "ledger") " · " (or (:mode rec) "light") " · " (or (:layout rec) "split-hero"))]
        [:span {:data-part "badge" :data-paint "accent-solid"}
         (str (or (:min-contrast prf) 4.5) ":1 min · 18/18 OKLCH")]]]

      ;; Unified Top Deck Console
      (render-unified-deck
        {:active   active
         :queue    queue
         :mode-k   mode-k
         :model-k  model-k
         :req      req
         :tx       tx
         :latest   latest
         :as-of?   as-of?
         :vibe-val vibe-val
         :insp?    insp?
         :st-phase st-phase
         :st-text  st-text
         :prog-pct prog-pct
         :stream-s stream-s})

      ;; Main Stage
      [:main {:class "bdm-stage"}
       ;; Hero Exhibition Panel (No redundant Reload Page button)
       [:section {:class "bdm-hero" :data-part "panel"}
        [:div
         [:p {:class "bdm-kicker"} (or (:kicker rec) "EDITION 01 // ARCHIVE")]
         [:h1 {:class "bdm-headline"} (or (:headline rec) "Editorial discipline with living ink.")]
         [:p {:class "bdm-subcopy"} (or (:subcopy rec) "")]]
        [:div
         [:div {:class "bdm-actions"}
          (if (> q-cnt 0)
            [:button {:type "button" :data-part "button" :data-paint "accent-solid" :data-ev-click "pop-next"}
             (str (or (:cta-label rec) "Next Design") " →")]
            [:button {:type "button" :data-part "button" :data-paint "accent-solid" :data-ev-click "mutate-now"}
             (or (:cta-label rec) "Mutate Now")])
          [:button {:type "button" :data-part "button" :data-paint "accent-soft" :data-ev-click "mutate-now"}
           "Mutate Fresh"]]
         [:div {:class "bdm-chips"}
          (mapv (fn [pair]
                  [:button {:key (first pair)
                            :type "button"
                            :data-part "button"
                            :data-paint "neutral-plain"
                            :data-ev-click (str "vibe:" (second pair))}
                   (first pair)])
                VIBE-PRESETS)]]]

       ;; Live Loom Specimen Card
       [:aside {:class "bdm-specimen" :data-part "panel"}
        [:div {:class "bdm-card-head"}
         [:span {:class "bdm-num"} (str "SPECIMEN · " (or (:system rec) "ledger"))]
         [:span {:data-part "badge" :data-paint "accent-soft"}
          (str "N " (or (:neutral-hue rec) 82) "° · A " (or (:accent-hue rec) 27) "°")]]
        [:div {:class "bdm-canvas"}
         [:div {:class "bdm-accent-bar"}]
         [:div {:class "bdm-ring"}]
         [:div {:class "bdm-block"}]
         [:div {:class "bdm-aa"} "Aa"]]
        [:div {:class "bdm-swatches"}
         (render-swatch "bg" (:bg tok))
         (render-swatch "surf" (:surface tok))
         (render-swatch "text" (:text tok))
         (render-swatch "muted" (:muted tok))
         (render-swatch "accent" (:accent tok))
         (render-swatch "ink" (:accent-fg tok))]]

       ;; Gallery Card 1: Live Typography Specimen
       [:section {:class "bdm-gallery-card g1" :data-part "card"}
        [:div {:class "bdm-card-head"}
         [:span {:class "bdm-num"} "01 · Type & Cadence"]
         [:span {:class "bdm-meta-dim"} (or (:system rec) "ledger")]]
        [:p {:class "bdm-type-sample-title"} "Form follows perceptual tone."]
        [:p {:class "bdm-type-sample-body"}
         "Every headline, caption, and numeral automatically inherits the active Loom system's type faces, tracking, and rhythm."]
        [:p {:class "bdm-type-sample-data"}
         (str "OKLCH neutral(" (or (:neutral-hue rec) 82) "°, " (or (:neutral-chroma rec) 0.012)
              ") · accent(" (or (:accent-hue rec) 27) "°, " (or (:accent-chroma rec) 0.21) ")")]]

       ;; Gallery Card 2: Live Loom Surface Ladder & Semantic Paints
       [:section {:class "bdm-gallery-card g2" :data-part "card"}
        [:div {:class "bdm-card-head"}
         [:span {:class "bdm-num"} "02 · Surfaces & Tones"]
         [:span {:class "bdm-meta-dim"} (or (:mode rec) "light")]]
        [:div {:class "bdm-ladder"}
         [:div {:class "bdm-ladder-step" :style "background:var(--s-base)"} "base"]
         [:div {:class "bdm-ladder-step" :style "background:var(--s-surface)"} "surf"]
         [:div {:class "bdm-ladder-step" :style "background:var(--s-raised)"} "raise"]
         [:div {:class "bdm-ladder-step" :style "background:var(--s-overlay)"} "over"]]
        [:div {:class "bdm-row"}
         [:span {:data-part "badge" :data-paint "accent-solid"} "Accent"]
         [:span {:data-part "badge" :data-paint "success-soft"} "Verified"]
         [:span {:data-part "badge" :data-paint "info-soft"} "OKLCH"]
         [:span {:data-part "badge" :data-paint "warning-soft"} "Live"]
         [:span {:data-part "badge" :data-paint "danger-soft"} "Alert"]]
        [:div {:class "bdm-meter"}
         [:div {:class "bdm-meter-fill" :style (str "width:" (if (> cap 0) (min 100 (* q-cnt (if (= cap 10) 10 100))) 100) "%")}]]]

       ;; Gallery Card 3: Mathematical Proof & Telemetry
       [:section {:class "bdm-gallery-card g3" :data-part "card"}
        [:div {:class "bdm-card-head"}
         [:span {:class "bdm-num"} "03 · Loom Proof & Engine"]
         [:span {:data-part "badge" :data-paint (if (:all-ok? prf) "success-soft" "warning-soft")}
          (if (:all-ok? prf) "18/18 PASS" "CHECK")]]
        [:div {:class "bdm-stat-grid"}
         [:div {:class "bdm-stat"}
          [:span {:class "bdm-stat-k"} "Text Contrast"]
          [:span {:class "bdm-stat-v"} (str (or (:text-contrast prf) 15.0) ":1")]]
         [:div {:class "bdm-stat"}
          [:span {:class "bdm-stat-k"} "Worst Paint"]
          [:span {:class "bdm-stat-v"} (str (or (:min-contrast prf) 4.5) ":1")]]
         [:div {:class "bdm-stat"}
          [:span {:class "bdm-stat-k"} "Deck Ready"]
          [:span {:class "bdm-stat-v"} (if (> cap 0) (str q-cnt " / " cap) "Live")]]
         [:div {:class "bdm-stat"}
          [:span {:class "bdm-stat-k"} "WebGPU Speed"]
          [:span {:class "bdm-stat-v"}
           (if (and (:tok-per-sec act-meta) (> (:tok-per-sec act-meta) 0))
             (str (:tok-per-sec act-meta) " tok/s")
             "OPFS Ready")]]]]]

      ;; Clear Plain-English Explanation of What This Page Does
      [:section {:class "bdm-about" :data-part "panel" :aria-label "How this page works"}
       [:div {:class "bdm-about-head"}
        [:h2 "What This Page Does"]
        [:span {:class "bdm-meta-dim"} "100% Static Enchant WASM · Single-Pass Loom OKLCH · Local WebGPU + OPFS · Zero Server"]]
       [:div {:class "bdm-about-item"}
        [:h3 "1. Local Browser LLM"]
        [:p "A quantized language model (Qwen3 0.6B by default) runs directly inside your browser tab on WebGPU. Weights download once into Origin Private File System (OPFS) storage and stay cached offline across reloads."]]
       [:div {:class "bdm-about-item"}
        [:h3 "2. Single-Pass Loom in WASM"]
        [:p "Rather than guessing raw CSS, the model proposes a 13-line perceptual recipe. Enchant's Loom OKLCH engine runs right inside WebAssembly to settle all 18 color states in one transducer pass and emit a ~4 KB WCAG-proved variable sheet."]]
       [:div {:class "bdm-about-item"}
        [:h3 "3. Persistent 10-Deck & Time-Travel"]
        [:p "Your active design, 10-design Rolling Deck, settings, and cryptographic bitemporal history persist right in your browser's local image WAL. Reload anytime without losing work, or click History to rewind locally in WASM."]]]]]))

(defn handle-mutator-event [_kind term raw-val st]
  (let [locals (or (:locals st) {})
        w      (img/current-world (:image st))]
    (cond
      (= term "jump-live")
      (do (br/set-as-of! nil) {:locals {:as-of nil}})

      (ec.str/starts-with? term "tx-jump:")
      (let [lt  (img/latest-tx (:image st))
            tgt (parse-int-safe (ec.str/subs term 8 (count term)) lt)]
        (if (>= tgt lt)
          (do (br/set-as-of! nil) {:locals {:as-of nil}})
          (do (br/set-as-of! tgt) {:locals {:as-of tgt}})))

      (= term "toggle-inspector")
      {:locals {:inspector-open? (not (:inspector-open? locals))}}

      (= term "set-vibe-draft")
      {:locals {:vibe-draft (str (or raw-val ""))}}

      (= term "set-model")
      {:datoms (tx-set-model w (str (or raw-val "qwen3-0.6b")))}

      (= term "set-mode")
      {:datoms (tx-set-mode w (str (or raw-val "buffer10")))}

      (= term "mutate-now")
      {:locals {:status-phase "busy" :status-text "Dispatching live WebGPU mutation…"}
       :status nil
       :datoms (tx-mutate-now w (str (or (:vibe-draft locals) "")))}

      (ec.str/starts-with? term "vibe:")
      (let [vibe (ec.str/subs term 5 (count term))]
        {:locals {:vibe-draft vibe :status-phase "busy" :status-text (str "Mutating toward: " vibe "…")}
         :status nil
         :datoms (tx-mutate-now w vibe)})

      (= term "pop-next")
      {:status nil :datoms (tx-pop-next w "0")}

      (ec.str/starts-with? term "pick-deck:")
      {:status nil :datoms (tx-pop-next w (ec.str/subs term 10 (count term)))}

      (= term "refill-deck")
      {:status nil :datoms (tx-refill-deck w)}

      (= term "reset-design")
      {:status nil
       :locals {:as-of nil}
       :datoms (tx-reset-design w)}

      (= term "llm-status")
      {:status nil :locals {:status-phase "busy" :status-text (str raw-val)}}

      (= term "llm-progress")
      (let [parts (ec.str/split (str raw-val) "|")
            label (first parts)
            pct   (when (> (count parts) 1) (parse-int-safe (second parts) nil))]
        {:locals {:status-phase "busy" :status-text label :progress-pct pct}})

      (= term "llm-token")
      {:locals {:status-phase "busy" :stream-text (str raw-val)}}

      (= term "llm-complete")
      (tx-llm-complete w raw-val)

      (= term "llm-error")
      {:locals {:status-phase "error" :progress-pct nil :status-text (str "WebGPU error: " raw-val)}}

      :else {})))

(defn boot-app!
  "Boot the 100% client-side static Living Loom Mutator inside `enchant-browser.wasm`.
   Accepts an optional build-time precompiled `initial` design map for 0 ms startup."
  ([]
   (boot-app! (m/compile-mutation m/DEFAULT-RECIPE {:source "baseline" :vibe (:vibe (first m/SEED-VIBES))})))
  ([initial]
   (br/boot!
     {:mode        :local
      :storage-key STORAGE-KEY
      :seed-datoms [[:add :design/active   :val initial]
                    [:add :design/queue    :val []]
                    [:add :design/meta     :val {:loads 0 :model "qwen3-0.6b" :mode "buffer10" :req-seq 0}]
                    [:add :design/req-base :val m/DEFAULT-RECIPE]
                    [:add :design/req      :val nil]]
      :on-boot     on-app-boot
      :view        render-mutator-tree
      :on-event    handle-mutator-event})))

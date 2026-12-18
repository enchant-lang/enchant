(ns design
  (:require [ui.style.color   :as lc]
            [ui.style.systems :as systems]))

;; ============================================================================
;; Enchant Design — Pure-Enchant Prompt-to-Interface Engine
;;
;; Runs identically on native `ec` (SSR/tests) AND inside `enchant-browser.wasm`:
;;   - Evaluates LLM-generated Enchant UI specs live via `read-string` + `eval`
;;   - Compiles WCAG-proven OKLCH palettes via `ui.style.color/compile-mode`
;;   - Dispatches interactive user events directly into the generated `on-event`
;;   - Provides an instant built-in Enchant synthesizer for zero-setup demos
;; ============================================================================

(def STARTER-PROMPTS
  [["Finance Pulse"
    "Build a personal finance & runway dashboard with budget progress bars, filterable expenses, and a quick-add transaction form"]
   ["Focus Sprint"
    "Build a Pomodoro deep-work timer with adjustable focus block, session counter, and interactive task checklist"]
   ["Launch Kanban"
    "Build a product launch Kanban board with status columns (Todo, In Flight, Shipped), priority badges, and one-click move + new card input"]
   ["Service Radar"
    "Build an API latency & incident radar with service health cards, status filter pills, and incident acknowledgement toggles"]
   ["Beat Matrix"
    "Build a compact 8-step drum & synth pattern matrix with BPM controls, preset grooves, and toggleable step pads"]])

(def SYSTEM-LABELS
  {:loom "Atelier" :ledger "Ledger" :reactor "Reactor" :pebble "Pebble"})

(def SYSTEM-PROMPT
  (str
    "You are Enchant Design, an expert Enchant (Clojure-like Lisp) UI builder.\n"
    "Generate a SINGLE pure-Enchant EDN/code map representing a complete, live interactive interface.\n"
    "Output ONLY the single Enchant map `{...}` (no prose before or after, no markdown fences).\n\n"
    "Required keys in the returned map:\n"
    "  :title      string  (short app name)\n"
    "  :tagline    string  (one-line subtitle)\n"
    "  :system     keyword (:atelier | :ledger | :reactor | :pebble)\n"
    "  :mode       keyword (:dark | :light)\n"
    "  :accent-hue integer (0..360 OKLCH hue for the brand accent)\n"
    "  :state      map     (initial interactive app state — pure Clojure data)\n"
    "  :on-event   (fn [state ev] ...)  ;; ev is [action-kw & args], returns next state map\n"
    "  :view       (fn [state] ...)     ;; returns Hiccup vector [:div ...]\n\n"
    "Rules for :view and :on-event (evaluated directly in enchant-browser.wasm):\n"
    "1. Use ONLY core pure functions: let, if, when, cond, case, fn, map, mapv, filter, filterv,\n"
    "   reduce, assoc, dissoc, update, conj, into, vec, count, get, get-in, first, second, nth,\n"
    "   str, inc, dec, +, -, *, /, min, max, =, not=, <, >, <=, >=, and, or, not, nil?, some?, empty?, range, map-indexed.\n"
    "2. Do NOT use require, def, defn, ns, java/js interop, or host I/O inside the map.\n"
    "3. Interactive events MUST use string event terms starting with \"app:\":\n"
    "   - Buttons: {:on-click \"app:action\"} or {:on-click \"app:action:arg\"}\n"
    "   - Inputs:  {:on-input \"app:set-field\" :value (or (:field state) \"\")}\n"
    "   Enchant Design splits \"app:action:arg\" into [:action \"arg\"] (and appends the typed value on input)\n"
    "   and passes [state ev] to your :on-event function.\n"
    "4. Style with these Enchant Canvas semantic classes (all themed by live OKLCH tokens):\n"
    "   .app-root, .app-head, .app-title, .app-sub, .app-kpis, .app-kpi, .app-kpi-val, .app-kpi-lbl,\n"
    "   .app-grid-2, .app-grid-3, .app-card, .app-card-title, .app-row, .app-between, .app-stack,\n"
    "   .app-btn, .app-btn-solid, .app-btn-soft, .app-btn-danger, .app-pill, .app-pill-active,\n"
    "   .app-badge, .app-badge-ok, .app-badge-warn, .app-badge-err, .app-input, .app-bar, .app-bar-fill,\n"
    "   .app-list-item, .app-muted, .app-mono, .app-pad, .app-pad-on\n"
    "5. Make the UI rich, realistic, immediately interactive, and visibly responsive to clicks and typing."))

;; ── Balanced-form extraction (handles prose & ``` fences cleanly) ───────────

(defn extract-enchant-source
  "Extract the first balanced `{...}` Enchant map expression from model text."
  [text]
  (let [s (str (or text ""))
        n (count s)
        start (loop [i 0]
                (cond (>= i n) nil
                      (= (ec.str/subs s i (+ i 1)) "{") i
                      :else (recur (+ i 1))))]
    (if (nil? start)
      nil
      (loop [j start depth 0 in-str false esc false comment false]
        (if (>= j n)
          nil
          (let [ch (ec.str/subs s j (+ j 1))]
            (cond
              esc      (recur (+ j 1) depth in-str false comment)
              comment  (if (= ch "\n")
                         (recur (+ j 1) depth in-str false false)
                         (recur (+ j 1) depth in-str false true))
              in-str   (cond
                         (= ch "\\") (recur (+ j 1) depth true true false)
                         (= ch "\"") (recur (+ j 1) depth false false false)
                         :else       (recur (+ j 1) depth true false false))
              (= ch "\"") (recur (+ j 1) depth true false false)
              (= ch ";")  (recur (+ j 1) depth in-str false true)
              (or (= ch "{") (= ch "(") (= ch "["))
              (recur (+ j 1) (+ depth 1) in-str false false)
              (or (= ch "}") (= ch ")") (= ch "]"))
              (if (= depth 1)
                (ec.str/subs s start (+ j 1))
                (recur (+ j 1) (- depth 1) in-str false false))
              :else (recur (+ j 1) depth in-str false false))))))))

;; ── Scoped OKLCH CSS compiler for the generated app canvas ──────────────────

(defn- norm-hue [h]
  (let [v (if (number? h) (int h) 24)
        r (rem v 360)]
    (if (< r 0) (+ r 360) r)))

(defn- normalize-system-key [k]
  (case k
    :ledger  :ledger
    :reactor :reactor
    :pebble  :pebble
    :loom))

(defn- system-base [sys-k]
  (case sys-k
    :ledger  systems/ledger
    :reactor systems/reactor
    :pebble  systems/pebble
    systems/loom))

(defn system-label [sys-k]
  (get SYSTEM-LABELS (normalize-system-key sys-k) "Atelier"))

(defn compile-canvas-theme
  "Compile a mathematically WCAG-verified OKLCH palette scoped to
   `.design-canvas` so the generated app's design system lives inside the
   preview stage without overwriting the shell."
  [system-kw mode-kw accent-hue]
  (let [sys-k    (normalize-system-key system-kw)
        mode-k   (if (= mode-kw :light) :light :dark)
        base     (system-base sys-k)
        hue      (norm-hue (or accent-hue 24))
        recipe   (assoc-in base [:tones :accent :hue] hue)
        compiled (lc/compile-mode recipe mode-k)
        vars     (or (:vars compiled) {})
        summary  (or (:summary compiled) {})
        css-blk  (or (:css-block compiled)
                     (apply str (map (fn [[k v]] (str k ":" v ";")) (seq vars))))]
    {:system sys-k
     :label (system-label sys-k)
     :mode mode-k
     :accent-hue hue
     :min-contrast (:min-contrast summary)
     :text-contrast (:text-contrast summary)
     :accent-css (or (get vars "--p-accent-solid-bg") "#d97706")
     :bg-css (or (get vars "--s-base") "#141418")
     :fg-css (or (get vars "--i-text") "#f5f5f7")
     :css (str ".design-canvas{" css-blk "}")}))

;; ── Live Enchant Evaluator (runs natively AND inside enchant-browser.wasm!) ─

(defn compile-ui-source
  "Read, evaluate, and validate a generated Enchant UI module map.
   Optional `theme-override` {:system :mode :accent-hue} overrides the palette
   without mutating the generated source."
  ([raw-source] (compile-ui-source raw-source nil))
  ([raw-source theme-override]
   (let [src (or (extract-enchant-source raw-source)
                 (ec.str/trim (str (or raw-source ""))))]
     (if (= "" src)
       {:error "No Enchant map `{...}` found in source"}
       (try
         (let [form (read-string src)
               val  (eval form)]
           (cond
             (not (map? val))
             {:error "Generated Enchant expression did not evaluate to a map `{...}`"}

             (not (fn? (:view val)))
             {:error "Generated map must provide `:view (fn [state] ...)`"}

             :else
             (let [init-state (if (map? (:state val)) (:state val) {})
                   view-fn    (:view val)
                   on-ev-fn   (if (fn? (:on-event val)) (:on-event val) (fn [s _] s))
                   probe      (view-fn init-state)]
               (if-not (vector? probe)
                 {:error "`:view` must return a Hiccup vector like `[:div ...]`"}
                 (let [sys-k  (or (:system theme-override) (:system val) :atelier)
                       mode-k (or (:mode theme-override) (:mode val) :dark)
                       hue    (or (:accent-hue theme-override) (:accent-hue val) 24)
                       theme  (compile-canvas-theme sys-k mode-k hue)]
                   {:ok {:title      (str (or (:title val) "Untitled Enchant App"))
                         :tagline    (str (or (:tagline val) "Live Enchant interface"))
                         :system     (:system theme)
                         :mode       (:mode theme)
                         :accent-hue (:accent-hue theme)
                         :theme      theme
                         :init-state init-state
                         :view       view-fn
                         :on-event   on-ev-fn
                         :source     src}})))))
         (catch e
           {:error (str "Enchant eval error: " e)}))))))

(defn normalize-hiccup-events
  "Normalize Enchant Hiccup event attributes (`:on-click`, `:on-input`, `:on-change`)
   into the WASM DOM transport attributes (`:data-ev-click`, `:data-ev-input`,
   `:data-ev-change`) so any generated or hand-edited Enchant view works live in
   `enchant-browser.wasm`."
  [node]
  (cond
    (and (vector? node) (> (count node) 0) (keyword? (first node)))
    (let [tag (first node)
          has-attrs? (and (> (count node) 1) (map? (second node)))
          attrs (if has-attrs? (second node) nil)
          kids  (if has-attrs? (subvec node 2) (subvec node 1))
          attrs2 (when attrs
                   (let [a0 (dissoc attrs :on-click :on-input :on-change)
                         a1 (if (:on-click attrs)  (assoc a0 :data-ev-click (:on-click attrs)) a0)
                         a2 (if (:on-input attrs)  (assoc a1 :data-ev-input (:on-input attrs)) a1)
                         a3 (if (:on-change attrs) (assoc a2 :data-ev-change (:on-change attrs)) a2)]
                     a3))
          kids2 (mapv normalize-hiccup-events kids)]
      (if attrs2
        (into [tag attrs2] kids2)
        (into [tag] kids2)))

    (vector? node)
    (mapv normalize-hiccup-events node)

    :else node))

(defn parse-app-event
  "Parse `\"app:action:arg1:arg2\"` (+ input/change value) into `[:action \"arg1\" ...]`."
  ([term raw-val] (parse-app-event "input" term raw-val))
  ([kind term raw-val]
   (let [rest-str (if (ec.str/starts-with? term "app:")
                    (ec.str/subs term 4 (count term))
                    term)
         parts    (vec (ec.str/split rest-str ":"))
         act      (keyword (or (first parts) "noop"))
         args     (if (> (count parts) 1) (subvec parts 1) [])
         base     (into [act] args)]
     (if (and (or (= kind "input") (= kind "change")) (some? raw-val))
       (conj base raw-val)
       base))))

(defn dispatch-app-event
  "Run a compiled app's `:on-event` reducer safely inside WASM."
  ([compiled state term raw-val]
   (dispatch-app-event compiled state "input" term raw-val))
  ([compiled state kind term raw-val]
   (let [ev (parse-app-event kind term raw-val)
         f  (:on-event compiled)]
     (if (fn? f)
       (try
         (let [next-s (f state ev)]
           (if (map? next-s)
             {:ok next-s :event ev}
             {:error "`:on-event` must return a state map" :event ev}))
         (catch e
           {:error (str "Event handler error: " e) :event ev}))
       {:ok state :event ev}))))

;; ── Built-In Instant Enchant UI Templates (Zero-Setup Offline Synthesizer) ──

(def ^:private FINANCE-TEMPLATE
  "{:title \"Finance Pulse\"
 :tagline \"Monthly runway, category budgets & quick expense ledger\"
 :system :ledger
 :mode :light
 :accent-hue 152
 :state {:budget 4200
         :filter :all
         :draft-name \"\"
         :draft-amt \"48\"
         :draft-cat :tools
         :items [{:id 1 :name \"Cloud GPU Cluster\" :cat :infra :amt 640}
                 {:id 2 :name \"Design & Ops Suite\" :cat :tools :amt 185}
                 {:id 3 :name \"Team Offsite Coffee\" :cat :ops :amt 92}
                 {:id 4 :name \"Domain & DNS Renewal\" :cat :infra :amt 110}
                 {:id 5 :name \"Enchant Hardware Kit\" :cat :tools :amt 320}]}
 :on-event
 (fn [s ev]
   (case (first ev)
     :filter (assoc s :filter (keyword (second ev)))
     :draft-name (assoc s :draft-name (or (second ev) \"\"))
     :draft-amt (assoc s :draft-amt (or (second ev) \"\"))
     :draft-cat (assoc s :draft-cat (keyword (or (second ev) \"tools\")))
     :bump (update s :budget + 250)
     :remove (let [rid (second ev)]
               (update s :items (fn [xs] (filterv (fn [x] (not= (str (:id x)) (str rid))) xs))))
     :add (let [nm (or (:draft-name s) \"\")
                raw (or (:draft-amt s) \"0\")
                amt (try (int (read-string raw)) (catch _ 50))
                amt (if (and (number? amt) (> amt 0)) amt 50)]
            (if (= \"\" nm)
              s
              (-> s
                  (update :items conj {:id (+ 1 (count (:items s))) :name nm :cat (:draft-cat s) :amt amt})
                  (assoc :draft-name \"\" :draft-amt \"45\"))))
     s))
 :view
 (fn [s]
   (let [items (:items s)
         spent (reduce (fn [acc x] (+ acc (:amt x))) 0 items)
         budget (:budget s)
         left (max 0 (- budget spent))
         pct (min 100 (int (/ (* spent 100) (max 1 budget))))
         f (:filter s)
         shown (if (= f :all) items (filterv (fn [x] (= (:cat x) f)) items))]
     [:div {:class \"app-root\"}
      [:div {:class \"app-head\"}
       [:div
        [:div {:class \"app-title\"} \"Finance Pulse\"]
        [:div {:class \"app-sub\"} \"Live Enchant budget & runway ledger\"]]
       [:button {:class \"app-btn app-btn-soft\" :on-click \"app:bump\"} \"+$250 Budget\"]]
      [:div {:class \"app-kpis\"}
       [:div {:class \"app-kpi\"} [:div {:class \"app-kpi-lbl\"} \"Monthly Budget\"] [:div {:class \"app-kpi-val\"} (str \"$\" budget)]]
       [:div {:class \"app-kpi\"} [:div {:class \"app-kpi-lbl\"} \"Spent\"] [:div {:class \"app-kpi-val\"} (str \"$\" spent)]]
       [:div {:class \"app-kpi\"} [:div {:class \"app-kpi-lbl\"} \"Remaining\"] [:div {:class \"app-kpi-val\"} (str \"$\" left)]]]
      [:div {:class \"app-card\"}
       [:div {:class \"app-between\"}
        [:span {:class \"app-card-title\"} \"Runway Utilization\"]
        [:span {:class \"app-badge app-badge-ok\"} (str pct \"% used\")]]
       [:div {:class \"app-bar\"} [:div {:class \"app-bar-fill\" :style (str \"width:\" pct \"%\")}]]]
      [:div {:class \"app-card\"}
       [:div {:class \"app-between\"}
        [:span {:class \"app-card-title\"} \"Quick Add Expense\"]
        [:div {:class \"app-row\"}
         (mapv (fn [c]
                 [:button {:key (name c)
                           :class (if (= (:draft-cat s) c) \"app-pill app-pill-active\" \"app-pill\")
                           :on-click (str \"app:draft-cat:\" (name c))}
                  (str \"#\" (name c))])
               [:infra :tools :ops])]]
       [:div {:class \"app-row\"}
        [:input {:class \"app-input\" :aria-label \"Expense description\" :placeholder \"Expense description...\" :value (:draft-name s) :on-input \"app:draft-name\"}]
        [:input {:class \"app-input\" :aria-label \"Expense amount\" :style \"max-width:92px\" :placeholder \"$\" :value (:draft-amt s) :on-input \"app:draft-amt\"}]
        [:button {:class \"app-btn app-btn-solid\" :on-click \"app:add\"} \"Add\"]]]
      [:div {:class \"app-card\"}
       [:div {:class \"app-between\"}
        [:span {:class \"app-card-title\"} (str \"Transactions (\" (count shown) \")\")]
        [:div {:class \"app-row\"}
         (mapv (fn [c]
                 [:button {:key (str \"f-\" (name c))
                           :class (if (= f c) \"app-pill app-pill-active\" \"app-pill\")
                           :on-click (str \"app:filter:\" (name c))}
                  (name c)])
               [:all :infra :tools :ops])]]
       [:div {:class \"app-stack\"}
        (mapv (fn [x]
                [:div {:key (str \"tx-\" (:id x)) :class \"app-list-item\"}
                 [:div
                  [:div {:style \"font-weight:600\"} (:name x)]
                  [:div {:class \"app-muted\"} (name (:cat x))]]
                 [:div {:class \"app-row\"}
                  [:span {:class \"app-mono\"} (str \"$\" (:amt x))]
                  [:button {:class \"app-btn app-btn-soft\" :on-click (str \"app:remove:\" (:id x))} \"×\"]]])
              shown)]]]))}")

(def ^:private POMODORO-TEMPLATE
  "{:title \"Focus Sprint\"
 :tagline \"Deep-work Pomodoro timer with live session ledger\"
 :system :atelier
 :mode :dark
 :accent-hue 28
 :state {:minutes 25
         :running? false
         :completed 3
         :draft \"\"
         :tasks [{:id 1 :text \"Connect Sign in with ChatGPT\" :done? true}
                 {:id 2 :text \"Verify color contrast and readability\" :done? false}
                 {:id 3 :text \"Launch Enchant Design on tailnet\" :done? false}]}
 :on-event
 (fn [s ev]
   (case (first ev)
     :toggle (update s :running? not)
     :inc (update s :minutes (fn [m] (min 90 (+ m 5))))
     :dec (update s :minutes (fn [m] (max 5 (- m 5))))
     :complete (-> s (assoc :running? false) (update :completed inc))
     :draft (assoc s :draft (or (second ev) \"\"))
     :add-task (let [t (or (:draft s) \"\")]
                 (if (= \"\" t)
                   s
                   (-> s
                       (update :tasks conj {:id (+ 1 (count (:tasks s))) :text t :done? false})
                       (assoc :draft \"\"))))
     :flip (let [tid (second ev)]
             (update s :tasks
                     (fn [xs] (mapv (fn [x] (if (= (str (:id x)) (str tid)) (update x :done? not) x)) xs))))
     s))
 :view
 (fn [s]
   (let [done-n (count (filterv :done? (:tasks s)))
         total  (count (:tasks s))]
     [:div {:class \"app-root\"}
      [:div {:class \"app-head\"}
       [:div
        [:div {:class \"app-title\"} \"Focus Sprint\"]
        [:div {:class \"app-sub\"} \"Zero-distraction Pomodoro & task deck\"]]
       [:span {:class (if (:running? s) \"app-badge app-badge-ok\" \"app-badge\")}
        (if (:running? s) \"Session Active\" \"Standby\")]]
      [:div {:class \"app-card\" :style \"text-align:center;padding:24px 18px\"}
       [:div {:class \"app-muted\"} \"FOCUS BLOCK\"]
       [:div {:style \"font-size:52px;font-weight:800;letter-spacing:-0.03em;margin:8px 0\" :class \"app-mono\"}
        (str (:minutes s) \":00\")]
       [:div {:class \"app-row\" :style \"justify-content:center\"}
        [:button {:class \"app-btn app-btn-soft\" :on-click \"app:dec\"} \"-5m\"]
        [:button {:class \"app-btn app-btn-solid\" :on-click \"app:toggle\"}
         (if (:running? s) \"Pause Sprint\" \"Start Sprint\")]
        [:button {:class \"app-btn app-btn-soft\" :on-click \"app:inc\"} \"+5m\"]
        [:button {:class \"app-btn app-btn-soft\" :on-click \"app:complete\"} \"Log Complete\"]]]
      [:div {:class \"app-kpis\"}
       [:div {:class \"app-kpi\"} [:div {:class \"app-kpi-lbl\"} \"Sprints Today\"] [:div {:class \"app-kpi-val\"} (str (:completed s))]]
       [:div {:class \"app-kpi\"} [:div {:class \"app-kpi-lbl\"} \"Focus Minutes\"] [:div {:class \"app-kpi-val\"} (str (* (:completed s) (:minutes s)) \"m\")]]
       [:div {:class \"app-kpi\"} [:div {:class \"app-kpi-lbl\"} \"Tasks Done\"] [:div {:class \"app-kpi-val\"} (str done-n \"/\" total)]]]
      [:div {:class \"app-card\"}
       [:div {:class \"app-card-title\"} \"Sprint Checklist\"]
       [:div {:class \"app-row\"}
        [:input {:class \"app-input\" :placeholder \"Add a focused task...\" :value (:draft s) :on-input \"app:draft\"}]
        [:button {:class \"app-btn app-btn-solid\" :on-click \"app:add-task\"} \"Add\"]]
       [:div {:class \"app-stack\"}
        (mapv (fn [t]
                [:div {:key (str \"t-\" (:id t)) :class \"app-list-item\"}
                 [:span {:style (if (:done? t) \"text-decoration:line-through;opacity:0.55\" \"\")} (:text t)]
                 [:button {:class (if (:done? t) \"app-btn app-btn-soft\" \"app-btn app-btn-solid\")
                           :on-click (str \"app:flip:\" (:id t))}
                  (if (:done? t) \"Done\" \"Check\")]])
              (:tasks s))]]]))}")

(def ^:private KANBAN-TEMPLATE
  "{:title \"Launch Kanban\"
 :tagline \"Three-lane shipping board with one-click promotion\"
 :system :pebble
 :mode :light
 :accent-hue 262
 :state {:draft \"\"
         :prio :high
         :cards [{:id 1 :title \"Sign in with ChatGPT\" :lane :done :prio :high}
                 {:id 2 :title \"Responses streaming\" :lane :done :prio :med}
                 {:id 3 :title \"Browser WASM live eval\" :lane :doing :prio :high}
                 {:id 4 :title \"One-click .ec export\" :lane :todo :prio :low}]}
 :on-event
 (fn [s ev]
   (case (first ev)
     :draft (assoc s :draft (or (second ev) \"\"))
     :prio (assoc s :prio (keyword (or (second ev) \"med\")))
     :add (let [t (or (:draft s) \"\")]
            (if (= \"\" t)
              s
              (-> s
                  (update :cards conj {:id (+ 1 (count (:cards s))) :title t :lane :todo :prio (:prio s)})
                  (assoc :draft \"\"))))
     :advance (let [cid (second ev)
                    nxt {:todo :doing :doing :done :done :todo}]
                (update s :cards
                        (fn [xs] (mapv (fn [c] (if (= (str (:id c)) (str cid)) (assoc c :lane (get nxt (:lane c) :todo)) c)) xs))))
     s))
 :view
 (fn [s]
   (let [by-lane (fn [l] (filterv (fn [c] (= (:lane c) l)) (:cards s)))]
     [:div {:class \"app-root\"}
      [:div {:class \"app-head\"}
       [:div
        [:div {:class \"app-title\"} \"Launch Kanban\"]
        [:div {:class \"app-sub\"} \"Click any card action to advance across lanes\"]]
       [:span {:class \"app-badge app-badge-ok\"} (str (count (by-lane :done)) \"/\" (count (:cards s)) \" shipped\")]]
      [:div {:class \"app-card\"}
       [:div {:class \"app-row\"}
        [:input {:class \"app-input\" :placeholder \"New milestone card...\" :value (:draft s) :on-input \"app:draft\"}]
        [:button {:class (if (= (:prio s) :high) \"app-pill app-pill-active\" \"app-pill\") :on-click \"app:prio:high\"} \"High\"]
        [:button {:class (if (= (:prio s) :med) \"app-pill app-pill-active\" \"app-pill\") :on-click \"app:prio:med\"} \"Med\"]
        [:button {:class \"app-btn app-btn-solid\" :on-click \"app:add\"} \"Create Card\"]]]
      [:div {:class \"app-grid-3\"}
       (mapv (fn [[lane label]]
               (let [cs (by-lane lane)]
                 [:div {:key (name lane) :class \"app-card\"}
                  [:div {:class \"app-between\"}
                   [:span {:class \"app-card-title\"} label]
                   [:span {:class \"app-badge\"} (str (count cs))]]
                  [:div {:class \"app-stack\"}
                   (mapv (fn [c]
                           [:div {:key (str \"c-\" (:id c)) :class \"app-list-item\"}
                            [:div
                             [:div {:style \"font-weight:600;font-size:13px\"} (:title c)]
                             [:span {:class (if (= (:prio c) :high) \"app-badge app-badge-warn\" \"app-badge\")} (name (:prio c))]]
                            [:button {:class \"app-btn app-btn-soft\" :on-click (str \"app:advance:\" (:id c))} \"→\"]])
                         cs)]]))
             [[:todo \"Todo\"] [:doing \"In Flight\"] [:done \"Shipped\"]])]]))}")

(def ^:private RADAR-TEMPLATE
  "{:title \"Service Radar\"
 :tagline \"Live API latency, p99 health & incident response console\"
 :system :reactor
 :mode :dark
 :accent-hue 196
 :state {:filter :all
         :services [{:id \"auth\" :name \"auth.openai.com\" :p99 42 :status :ok :ack? false}
                    {:id \"resp\" :name \"api.openai.com/v1/responses\" :p99 184 :status :ok :ack? false}
                    {:id \"vault\" :name \"credential.store (AES-GCM)\" :p99 3 :status :ok :ack? false}
                    {:id \"edge\" :name \"eu-west-relay\" :p99 612 :status :warn :ack? false}]}
 :on-event
 (fn [s ev]
   (case (first ev)
     :filter (assoc s :filter (keyword (second ev)))
     :ack (let [sid (second ev)]
            (update s :services
                    (fn [xs] (mapv (fn [x] (if (= (:id x) sid) (update x :ack? not) x)) xs))))
     :spike (update s :services
                    (fn [xs] (mapv (fn [x] (if (= (:id x) \"edge\") (assoc x :p99 (if (> (:p99 x) 500) 94 740) :status (if (> (:p99 x) 500) :ok :warn)) x)) xs)))
     s))
 :view
 (fn [s]
   (let [svcs (:services s)
         f (:filter s)
         shown (if (= f :all) svcs (filterv (fn [x] (= (:status x) f)) svcs))
         warns (count (filterv (fn [x] (= (:status x) :warn)) svcs))]
     [:div {:class \"app-root\"}
      [:div {:class \"app-head\"}
       [:div
        [:div {:class \"app-title\"} \"Service Radar\"]
        [:div {:class \"app-sub\"} \"Real-time gateway & OAuth endpoint telemetry\"]]
       [:button {:class \"app-btn app-btn-soft\" :on-click \"app:spike\"} \"Toggle Load Spike\"]]
      [:div {:class \"app-kpis\"}
       [:div {:class \"app-kpi\"} [:div {:class \"app-kpi-lbl\"} \"Monitored\"] [:div {:class \"app-kpi-val\"} (str (count svcs))]]
       [:div {:class \"app-kpi\"} [:div {:class \"app-kpi-lbl\"} \"Degraded\"] [:div {:class \"app-kpi-val\"} (str warns)]]
       [:div {:class \"app-kpi\"} [:div {:class \"app-kpi-lbl\"} \"SLO\"] [:div {:class \"app-kpi-val\"} (if (= warns 0) \"99.99%\" \"99.41%\")]]]
      [:div {:class \"app-row\"}
       (mapv (fn [k]
               [:button {:key (name k)
                         :class (if (= f k) \"app-pill app-pill-active\" \"app-pill\")
                         :on-click (str \"app:filter:\" (name k))}
                (name k)])
             [:all :ok :warn])]
      [:div {:class \"app-grid-2\"}
       (mapv (fn [x]
               [:div {:key (:id x) :class \"app-card\"}
                [:div {:class \"app-between\"}
                 [:span {:class \"app-card-title app-mono\"} (:name x)]
                 [:span {:class (if (= (:status x) :ok) \"app-badge app-badge-ok\" \"app-badge app-badge-warn\")}
                  (if (= (:status x) :ok) \"HEALTHY\" \"ELEVATED\")]]
                [:div {:class \"app-between\"}
                 [:span {:class \"app-mono\" :style \"font-size:22px;font-weight:700\"} (str (:p99 x) \" ms\")]
                 [:button {:class (if (:ack? x) \"app-btn app-btn-soft\" \"app-btn app-btn-solid\")
                           :on-click (str \"app:ack:\" (:id x))}
                  (if (:ack? x) \"Acknowledged\" \"Ack\")]]])
             shown)]]))}")

(def ^:private BEAT-TEMPLATE
  "{:title \"Beat Matrix\"
 :tagline \"8-step polyrhythmic pattern matrix in pure Enchant\"
 :system :reactor
 :mode :dark
 :accent-hue 322
 :state {:bpm 118
         :preset \"House\"
         :tracks [{:name \"KICK\"  :steps [true false false false true false false false]}
                  {:name \"SNARE\" :steps [false false true false false false true false]}
                  {:name \"HIHAT\" :steps [true true true true true true true true]}
                  {:name \"BASS\"  :steps [true false false true false true false false]}]}
 :on-event
 (fn [s ev]
   (case (first ev)
     :bpm-up (update s :bpm (fn [b] (min 180 (+ b 4))))
     :bpm-dn (update s :bpm (fn [b] (max 70 (- b 4))))
     :clear (update s :tracks (fn [ts] (mapv (fn [t] (assoc t :steps [false false false false false false false false])) ts)))
     :groove (assoc s :preset \"Breakbeat\"
                    :tracks [{:name \"KICK\"  :steps [true false false true false false true false]}
                             {:name \"SNARE\" :steps [false false true false false true false false]}
                             {:name \"HIHAT\" :steps [true false true true true false true true]}
                             {:name \"BASS\"  :steps [true false true false false true false true]}])
     :pad (let [ti (int (read-string (second ev)))
                si (int (read-string (nth ev 2)))]
            (update-in s [:tracks ti :steps si] not))
     s))
 :view
 (fn [s]
   (let [active (reduce (fn [n t] (+ n (count (filterv true? (:steps t))))) 0 (:tracks s))]
     [:div {:class \"app-root\"}
      [:div {:class \"app-head\"}
       [:div
        [:div {:class \"app-title\"} \"Beat Matrix\"]
        [:div {:class \"app-sub\"} (str \"Preset: \" (:preset s) \" · \" active \" active steps\")]]
       [:div {:class \"app-row\"}
        [:button {:class \"app-btn app-btn-soft\" :on-click \"app:bpm-dn\"} \"-\"]
        [:span {:class \"app-badge app-mono\"} (str (:bpm s) \" BPM\")]
        [:button {:class \"app-btn app-btn-soft\" :on-click \"app:bpm-up\"} \"+\"]
        [:button {:class \"app-btn app-btn-solid\" :on-click \"app:groove\"} \"Breakbeat\"]
        [:button {:class \"app-btn app-btn-soft\" :on-click \"app:clear\"} \"Clear\"]]]
      [:div {:class \"app-card\"}
       [:div {:class \"app-stack\"}
        (vec
          (map-indexed
            (fn [ti tr]
              [:div {:key (:name tr) :class \"app-row\" :style \"flex-wrap:nowrap\"}
               [:span {:class \"app-mono\" :style \"width:58px;font-weight:700;font-size:11px\"} (:name tr)]
               [:div {:style \"display:grid;grid-template-columns:repeat(8,minmax(0,1fr));gap:6px;flex:1\"}
                (vec
                  (map-indexed
                    (fn [si on?]
                      [:button {:key (str ti \"-\" si)
                                :class (if on? \"app-pad app-pad-on\" \"app-pad\")
                                :on-click (str \"app:pad:\" ti \":\" si)}
                       (str (+ si 1))])
                    (:steps tr)))]])
            (:tracks s)))]]]))}")

(defn- escape-ec-str [s]
  (let [s1 (ec.str/replace (str (or s "")) "\\" "\\\\")]
    (ec.str/replace s1 "\"" "\\\"")))

(defn- custom-prompt-template [prompt]
  (let [clean (ec.str/trim (str (or prompt "Interactive Enchant Interface")))
        title (if (> (count clean) 34) (str (ec.str/subs clean 0 34) "…") clean)
        esc-t (escape-ec-str title)
        esc-p (escape-ec-str clean)]
    (str
      "{:title \"" esc-t "\"\n"
      " :tagline \"Built live in Enchant Design\"\n"
      " :system :atelier\n"
      " :mode :dark\n"
      " :accent-hue 214\n"
      " :state {:tab :overview :score 78 :draft \"\" :entries [\"Initial prototype wired from prompt\" \"WCAG AA OKLCH tokens verified\" \"Live state reducer active in WASM\"]}\n"
      " :on-event\n"
      " (fn [s ev]\n"
      "   (case (first ev)\n"
      "     :tab (assoc s :tab (keyword (second ev)))\n"
      "     :boost (update s :score (fn [n] (min 100 (+ n 6))))\n"
      "     :draft (assoc s :draft (or (second ev) \"\"))\n"
      "     :add (let [v (or (:draft s) \"\")]\n"
      "            (if (= \"\" v) s (-> s (update :entries conj v) (assoc :draft \"\"))))\n"
      "     s))\n"
      " :view\n"
      " (fn [s]\n"
      "   [:div {:class \"app-root\"}\n"
      "    [:div {:class \"app-head\"}\n"
      "     [:div\n"
      "      [:div {:class \"app-title\"} \"" esc-t "\"]\n"
      "      [:div {:class \"app-sub\"} \"" esc-p "\"]]\n"
      "     [:button {:class \"app-btn app-btn-solid\" :on-click \"app:boost\"} \"Boost +6%\"]]\n"
      "    [:div {:class \"app-row\"}\n"
      "     [:button {:class (if (= (:tab s) :overview) \"app-pill app-pill-active\" \"app-pill\") :on-click \"app:tab:overview\"} \"Overview\"]\n"
      "     [:button {:class (if (= (:tab s) :activity) \"app-pill app-pill-active\" \"app-pill\") :on-click \"app:tab:activity\"} \"Activity\"]]\n"
      "    [:div {:class \"app-card\"}\n"
      "     [:div {:class \"app-between\"}\n"
      "      [:span {:class \"app-card-title\"} \"Readiness\"]\n"
      "      [:span {:class \"app-badge app-badge-ok\"} (str (:score s) \"%\")]]\n"
      "     [:div {:class \"app-bar\"} [:div {:class \"app-bar-fill\" :style (str \"width:\" (:score s) \"%\")}]]]\n"
      "    [:div {:class \"app-card\"}\n"
      "     [:div {:class \"app-card-title\"} \"Live Entries\"]\n"
      "     [:div {:class \"app-row\"}\n"
      "      [:input {:class \"app-input\" :placeholder \"Add item to live state...\" :value (:draft s) :on-input \"app:draft\"}]\n"
      "      [:button {:class \"app-btn app-btn-solid\" :on-click \"app:add\"} \"Add\"]]\n"
      "     [:div {:class \"app-stack\"}\n"
      "      (vec (map-indexed (fn [i item] [:div {:key (str \"e-\" i) :class \"app-list-item\"} [:span item] [:span {:class \"app-badge\"} (str \"#\" (+ i 1))]]) (:entries s)))]]])}")))

(defn synthesize-for-prompt
  "Built-in zero-credential Enchant UI synthesizer for instant offline demos."
  [prompt]
  (let [low (lower-case (str (or prompt "")))]
    (cond
      (or (ec.str/contains? low "finance") (ec.str/contains? low "budget") (ec.str/contains? low "expense") (ec.str/contains? low "money"))
      FINANCE-TEMPLATE

      (or (ec.str/contains? low "pomodoro") (ec.str/contains? low "focus") (ec.str/contains? low "timer") (ec.str/contains? low "habit"))
      POMODORO-TEMPLATE

      (or (ec.str/contains? low "kanban") (ec.str/contains? low "board") (ec.str/contains? low "sprint") (ec.str/contains? low "launch") (ec.str/contains? low "task"))
      KANBAN-TEMPLATE

      (or (ec.str/contains? low "latency") (ec.str/contains? low "radar") (ec.str/contains? low "monitor") (ec.str/contains? low "incident") (ec.str/contains? low "api"))
      RADAR-TEMPLATE

      (or (ec.str/contains? low "beat") (ec.str/contains? low "drum") (ec.str/contains? low "synth") (ec.str/contains? low "music") (ec.str/contains? low "sequencer") (ec.str/contains? low "matrix"))
      BEAT-TEMPLATE

      :else
      (custom-prompt-template prompt))))

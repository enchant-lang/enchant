(ns design.verify
  "Deep `scenario` namespace integration for Enchant Design.

   Runs identically on native `ec` AND inside `enchant-browser.wasm`:
   - `design-app-world` adapts any compiled Enchant UI module into a first-class
     `scenario` World (`scenario/run-world`, `scenario/bisect`, `scenario/stays`).
   - `auto-scenario` discovers live `:on-click` / `:on-input` controls from the
     compiled view and synthesizes a decidable verification scenario.
   - `recorded->scenario` turns live recorded user interactions on the canvas
     into runnable `scenario` specs + editable Enchant source.
   - `render-certificate` delegates directly to `scenario.certificate/render`."
  (:require [scenario]
            [scenario.certificate]
            [design]))

(def ^:private s-does      scenario/does)
(def ^:private s-sees      scenario/sees)
(def ^:private s-witness   scenario/witness)
(def ^:private s-stays     scenario/stays)
(def ^:private s-scenario  scenario/scenario)
(def ^:private s-run-world scenario/run-world)
(def ^:private s-bisect    scenario/bisect)
(def ^:private s-refuted   scenario/refuted)
(def ^:private cert-render scenario.certificate/render)

;; ── First-Class Scenario World for Compiled Enchant Design Apps ─────────────

(defn design-app-world
  "Create a pure `scenario` World over a compiled Enchant Design app.

   Action terms:
     [:click \"app:add\"]
     [:input \"app:draft\" \"Ship it\"]
     [:change \"app:filter\" \"infra\"]
     [:ev :bump]
     [:add]

   Basis at every step is `{:state app-state :hiccup view-tree :event ev}`."
  [compiled]
  {:kind :model
   :open (fn [_scen]
           (let [s0 (:init-state compiled)
                 h0 (try ((:view compiled) s0) (catch _ [:div "init-error"]))]
             (atom {:state s0 :hiccup h0 :event :init})))
   :step! (fn [st-atom ev]
            (if (= :beat (first ev))
              :ok
              (let [term (nth ev 2)
                    cur  (:state @st-atom)
                    res  (cond
                           (and (vector? term) (= :click (first term)))
                           (design/dispatch-app-event compiled cur "click" (second term) nil)

                           (and (vector? term) (= :input (first term)))
                           (design/dispatch-app-event compiled cur "input" (second term)
                                                      (if (> (count term) 2) (nth term 2) ""))

                           (and (vector? term) (= :change (first term)))
                           (design/dispatch-app-event compiled cur "change" (second term)
                                                      (if (> (count term) 2) (nth term 2) ""))

                           (and (vector? term) (= :ev (first term)))
                           (let [e (vec (rest term))]
                             (try {:ok ((:on-event compiled) cur e) :event e}
                                  (catch ex {:error (str ex) :event e})))

                           (vector? term)
                           (try {:ok ((:on-event compiled) cur term) :event term}
                                (catch ex {:error (str ex) :event term}))

                           :else
                           {:error (str "Unsupported scenario term: " (pr-str term))})]
                (if (:error res)
                  {:ok false :refused (:error res)}
                  (let [nxt (:ok res)]
                    (if-not (map? nxt)
                      {:ok false :refused ":on-event did not return a map"}
                      (try
                        (let [tree ((:view compiled) nxt)]
                          (if (vector? tree)
                            (do (reset! st-atom {:state nxt :hiccup tree :event (:event res)})
                                :ok)
                            {:ok false :refused ":view did not return a Hiccup vector"}))
                        (catch ex
                          {:ok false :refused (str "View render error: " ex)}))))))))
   :claim!   (fn [st-atom _actor claim ctx] (boolean (claim @st-atom ctx)))
   :observe  (fn [st-atom _actor lens] (lens @st-atom))
   :liveness (fn [_] nil)
   :basis    (fn [st-atom] @st-atom)
   :close!   (fn [st-atom] @st-atom)
   :views-fn (fn [basis _actor] {:state (:state basis) :event (:event basis)})})

;; ── Affordance Discovery & Auto-Synthesized Verification Scenarios ──────────

(defn- node-label [attrs kids]
  (let [txt (ec.str/trim (apply str (keep (fn [k] (when (or (string? k) (number? k)) (str k))) kids)))]
    (cond
      (not= "" txt) txt
      (string? (:placeholder attrs)) (:placeholder attrs)
      :else nil)))

(defn discover-affordances
  "Walk the compiled app's initial Hiccup tree and extract unique interactive
   `app:*` controls in render order."
  [compiled]
  (let [tree (try (design/normalize-hiccup-events ((:view compiled) (:init-state compiled)))
                  (catch _ nil))
        seen (atom #{})
        out  (atom [])]
    (letfn [(walk [node]
              (cond
                (and (vector? node) (> (count node) 0) (keyword? (first node)))
                (let [has-attrs? (and (> (count node) 1) (map? (second node)))
                      attrs (if has-attrs? (second node) {})
                      kids  (if has-attrs? (subvec node 2) (subvec node 1))
                      lbl   (node-label attrs kids)
                      add!  (fn [kind term]
                              (when (and (string? term)
                                         (ec.str/starts-with? term "app:")
                                         (not (contains? @seen [kind term])))
                                (swap! seen conj [kind term])
                                (swap! out conj {:kind kind :term term :label (or lbl term)})))]
                  (add! "input"  (:data-ev-input attrs))
                  (add! "change" (:data-ev-change attrs))
                  (add! "click"  (:data-ev-click attrs))
                  (doseq [k kids] (walk k)))

                (vector? node)
                (doseq [k node] (walk k))

                :else nil))]
      (when tree (walk tree))
      @out)))

(defn auto-scenario
  "Synthesize a decidable `scenario/scenario` from the compiled app's live controls."
  [compiled]
  (let [title (or (:title compiled) "Enchant App")
        ctrls (discover-affordances compiled)
        inputs (vec (take 2 (filter (fn [c] (= (:kind c) "input")) ctrls)))
        clicks (vec (take 4 (filter (fn [c] (= (:kind c) "click")) ctrls)))
        picked (into inputs clicks)
        act-steps (mapv (fn [c]
                          (if (= (:kind c) "input")
                            (s-does :user [:input (:term c)
                                           (if (ec.str/contains? (lower-case (:term c)) "amt")
                                             "75"
                                             "Enchant Check")])
                            (s-does :user [:click (:term c)])))
                        picked)
        steps (into [(s-witness :user (fn [b] (:state b)) :initial-state)
                     (s-sees :user
                             (fn [b _] (and (map? (:state b)) (vector? (:hiccup b))))
                             "Starting screen loads cleanly")]
                    (into act-steps
                          (if (> (count picked) 0)
                            [(s-sees :user
                                     (fn [b _] (and (map? (:state b)) (vector? (:hiccup b))))
                                     (str "All " (count picked) " controls work without errors"))
                             (s-sees :user
                                     (fn [b ctx] (not= (:state b) (get-in ctx [:witnesses :initial-state])))
                                     "Clicking controls visibly updates the app")]
                            [])))
        stretches [(s-stays :user (fn [b] (vector? (:hiccup b)))
                            "Screen stays valid through the final step")]]
    (s-scenario (str title " — Auto Verification")
      {:user {:role :designer}}
      steps
      stretches)))

;; ── Recorded User Journey -> Scenario Value & Editable Enchant Code ─────────

(defn recorded->scenario
  "Build a `scenario/scenario` from recorded canvas interactions and optional
   user text assertions (`[{:text \"GPU Box\" :msg \"...\"}]`)."
  ([title recorded-steps] (recorded->scenario title recorded-steps []))
  ([title recorded-steps text-asserts]
   (let [act-steps
         (mapv (fn [r]
                 (let [k (:kind r)
                       t (:term r)
                       v (:val r)]
                   (cond
                     (= k "input")  (s-does :user [:input t (or v "")])
                     (= k "change") (s-does :user [:change t (or v "")])
                     :else          (s-does :user [:click t]))))
               (or recorded-steps []))
         claim-steps
         (mapv (fn [a]
                 (let [needle (str (or (:text a) ""))
                       msg    (or (:msg a) (str "View renders \"" needle "\""))]
                   (s-sees :user
                           (fn [b _] (ec.str/contains? (pr-str (:hiccup b)) needle))
                           msg)))
               (or text-asserts []))
         base-steps (into [(s-witness :user (fn [b] (:state b)) :before)]
                          act-steps)
         all-steps (into base-steps
                         (into [(s-sees :user
                                        (fn [b _] (and (map? (:state b)) (vector? (:hiccup b))))
                                        "Recorded journey produces valid state & Hiccup")]
                               claim-steps))]
     (s-scenario (str (or title "App") " — Recorded Journey")
       {:user {:role :designer}}
       all-steps
       [(s-stays :user (fn [b] (vector? (:hiccup b)))
                 "Recorded journey keeps valid Hiccup invariant")]))))

(defn scenario->code
  "Render recorded canvas steps + assertions as clean Enchant `scenario` code."
  [title recorded-steps text-asserts]
  (let [step-lines
        (mapv (fn [r]
                (cond
                  (= (:kind r) "input")
                  (str "   (s/does :user [:input " (pr-str (:term r)) " " (pr-str (or (:val r) "")) "])")
                  (= (:kind r) "change")
                  (str "   (s/does :user [:change " (pr-str (:term r)) " " (pr-str (or (:val r) "")) "])")
                  :else
                  (str "   (s/does :user [:click " (pr-str (:term r)) "])")))
              (or recorded-steps []))
        assert-lines
        (mapv (fn [a]
                (let [needle (str (or (:text a) ""))]
                  (str "   (s/sees :user (fn [b _] (ec.str/contains? (pr-str (:hiccup b)) "
                       (pr-str needle) ")) " (pr-str (str "View shows " needle)) ")")))
              (or text-asserts []))]
    (str "(s/scenario " (pr-str (str (or title "App") " — Journey")) "\n"
         "  {:user {:role :designer}}\n"
         "  [(s/witness :user (fn [b] (:state b)) :before)\n"
         (if (empty? step-lines) "" (str (ec.str/join "\n" step-lines) "\n"))
         "   (s/sees :user (fn [b _] (and (map? (:state b)) (vector? (:hiccup b)))) \"Valid Hiccup\")"
         (if (empty? assert-lines) "" (str "\n" (ec.str/join "\n" assert-lines)))
         "]\n"
         "  [(s/stays :user (fn [b] (vector? (:hiccup b))) \"View stays valid\")])")))

;; ── Execution, Step Bisect, Certificate & Self-Repair ───────────────────────

(defn- step-label [entry]
  (let [ev (:action entry)
        tag (first ev)]
    (cond
      (= tag :act)     (let [term (get ev 2)]
                         (if (vector? term)
                           (str (name (first term)) " " (second term)
                                (if (> (count term) 2) (str " = " (pr-str (nth term 2))) ""))
                           (pr-str term)))
      (= tag :expect)  (str "sees: " (or (:because entry) "claim"))
      (= tag :witness) (str "witness " (pr-str (get ev 3)))
      (= tag :beat)    (str "beat " (second ev) "ms")
      :else            (name tag))))

(defn run-verification
  "Execute a `scenario` against `compiled` via `scenario/run-world` and return
   a rich UI + agent verification report."
  ([compiled] (run-verification compiled (auto-scenario compiled)))
  ([compiled scen]
   (let [world  (design-app-world compiled)
         result (s-run-world scen world)
         trace  (vec (or (:trace result) []))
         verds  (vec (or (:verdicts result) []))
         strs   (vec (or (:stretches result) []))
         proven (count (filter (fn [v] (= :proven (:verdict v))) verds))
         refd   (count (filter (fn [v] (= :refuted (:verdict v))) verds))
         str-bad (count (filter (fn [x] (= :refuted (:verdict x))) strs))
         ok?    (and (:ok result) (= refd 0) (= str-bad 0))
         verdict (cond
                   (not ok?) :refuted
                   (> proven 0) :proven
                   :else :unknown)
         steps  (mapv (fn [entry]
                        {:i (:step entry)
                         :kind (first (:action entry))
                         :label (step-label entry)
                         :verdict (if (or (= (:verdict entry) :n/a) (nil? (:verdict entry)))
                                    :witnessed
                                    (:verdict entry))
                         :outcome (:outcome entry)})
                      trace)]
     {:ok ok?
      :name (:name result)
      :verdict verdict
      :proven-count proven
      :refuted-count (+ refd str-bad)
      :step-count (count trace)
      :steps steps
      :claims verds
      :stretches strs
      :result result})))

(defn frame-at
  "Time-travel to exact 1-based `step-n` via `scenario/bisect` so the preview
   canvas becomes a live NLE Program Monitor."
  [verification step-n]
  (when-let [res (:result verification)]
    (let [n (max 1 (min (count (:bases res)) (int step-n)))
          b (s-bisect res n)
          basis (:basis b)]
      {:step n
       :total (count (:bases res))
       :entry (:entry b)
       :state (:state basis)
       :hiccup (:hiccup basis)
       :event (:event basis)
       :views (:views b)})))

(defn render-certificate
  "Generate a deterministic, zero-JS self-contained HTML proof certificate via
   `scenario.certificate/render`."
  [verification]
  (when-let [res (:result verification)]
    (cert-render res)))

(defn refutation-repair-prompt
  "Build a surgical self-repair prompt from the first refuted claim and its
   falsifying `scenario/bisect` witness basis."
  [compiled verification]
  (let [res (:result verification)
        bad (first (s-refuted res))
        step (or (:step bad) 1)
        bis  (when res (s-bisect res step))
        w-st (get-in bis [:basis :state])]
    (str "SELF-REPAIR FROM REFUTED SCENARIO CLAIM:\n"
         "- Scenario: " (:name verification) "\n"
         "- Refuted claim at step " step ": " (or (:msg bad) "Interaction or invariant failed") "\n"
         "- Falsifying app state at step " step ": " (pr-str w-st) "\n\n"
         "Fix the `:on-event` / `:view` / `:state` in this Enchant app so every interactive "
         "control works cleanly and the refuted claim passes. Return ONLY the complete fixed Enchant map `{...}`.\n\n"
         "Current Enchant app source:\n" (:source compiled))))

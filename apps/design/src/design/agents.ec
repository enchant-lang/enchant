(ns ^:native design.agents
  "Supervised parallel agent orchestrator & harness integration for Enchant Design.

   Built natively on Enchant's concurrent & harness primitives:
   - `ec.system.concurrent.actor` (`start-supervisor` + `start-server` M:N fiber coordinator)
   - `ec.system.concurrent.choreography` (`project-all` deadlock-free multi-agent protocol)
   - `ec.system.process` (`spawn`, `send`, `receive`, `alive?`) for true parallel LLM turns
   - `gen.chatgpt` (streaming `/v1/responses` via `:on-delta`)
   - `gen.harness` (`append-org!` literate `.ec.org` session transcripts)
   - `design.scenario` (automatic `scenario/run-world` verification on every agent output)"
  (:require [clojure.string                    :as str]
            [ec.system.concurrent.actor        :as actor]
            [ec.system.concurrent.choreography :as chor]
            [gen.chatgpt                       :as chatgpt]
            [gen.harness                       :as harness]
            [design                            :as engine]
            [design.ledger                     :as ledger]
            [design.sourcemap                  :as sm]
            [design.ux                         :as ux]
            [scenario]
            [scenario.certificate]
            [design.verify                     :as ds]))

(def ^:private HARNESS-DIR ".local/harness")

;; ── Deadlock-Free Multi-Agent Choreography (EPP) ────────────────────────────

(def SWARM-ROLES [:orchestrator :designer-a :designer-b :designer-c :verifier])

(def SWARM-PROTOCOL
  [{:op :comm :from :orchestrator :to :designer-a :tag :brief}
   {:op :comm :from :orchestrator :to :designer-b :tag :brief}
   {:op :comm :from :orchestrator :to :designer-c :tag :brief}
   {:op :comm :from :designer-a   :to :verifier   :tag :candidate}
   {:op :comm :from :designer-b   :to :verifier   :tag :candidate}
   {:op :comm :from :designer-c   :to :verifier   :tag :candidate}
   {:op :select :decider :verifier :ok-tag :proven :deny-tag :refuted
    :ok   [{:op :comm :from :verifier :to :orchestrator :tag :verified-candidates}]
    :deny [{:op :comm :from :verifier :to :designer-a   :tag :refutation-witness}]}])

(def PROJECTED-CHOREOGRAPHY
  (chor/project-all SWARM-PROTOCOL SWARM-ROLES))

;; ── Supervised Coordinator Actor (160-byte Stackless M:N Fiber) ─────────────

(def ^:private RUN-SEQ (ec.system/ephemeral-atom 0))

(defn- next-run-id [prefix]
  (str prefix "-" (swap! RUN-SEQ (fn [n] (inc (or n 0))))))

(defn- now-ms []
  (ec.core.time/monotonic :millisecond))

(defn- safe-append-harness! [doc-path heading body]
  (try
    (ec.io.files/mkdir-p HARNESS-DIR)
    (gen.harness/append-org! doc-path heading body)
    (catch _ nil)))

(defn- public-run-view [run]
  {:id (:id run)
   :swarm_id (:swarm-id run)
   :role (:role run)
   :title (:title run)
   :status (name (or (:status run) :idle))
   :model (:model run)
   :base_rev (:base-rev run)
   :prompt (:prompt run)
   :target_path (get-in run [:target :path])
   :target_line (get-in run [:target :line])
   :target_tag (get-in run [:target :tag])
   :partial (let [p (str (or (:partial run) ""))]
              (if (> (count p) 260) (subs p (- (count p) 260)) p))
   :source (:source run)
   :compiled_title (:compiled-title run)
   :system (when (:system run) (name (:system run)))
   :mode (when (:mode-kw run) (name (:mode-kw run)))
   :accent_hue (:accent-hue run)
   :verdict (when (:verdict run) (name (:verdict run)))
   :proven (or (:proven run) 0)
   :refuted (or (:refuted run) 0)
   :steps (or (:steps run) 0)
   :ux_score (:ux-score run)
   :ux_grade (:ux-grade run)
   :steers (vec (or (:steers run) []))
   :turn (or (:turn run) 1)
   :harness_doc (:harness-doc run)
   :merged (boolean (:merged? run))
   :error (:error run)
   :elapsed_ms (if (:finished-ms run)
                 (- (:finished-ms run) (or (:started-ms run) (:finished-ms run)))
                 (- (now-ms) (or (:started-ms run) (now-ms))))})

(defn start-coordinator!
  "Start the supervised Enchant Design parallel agent coordinator."
  []
  (let [sup (actor/start-supervisor
              [{:id :design-swarm
                :start
                (fn []
                  (actor/start-server
                    {:runs {}
                     :order []
                     :events []
                     :swarms 0}
                    {:call
                     (fn [req st]
                       (let [[op & args] req]
                         (case op
                           :list
                           (let [ordered (vec (keep (fn [id]
                                                      (when-let [r (get-in st [:runs id])]
                                                        (public-run-view r)))
                                                    (:order st)))
                                 active (count (filter (fn [r]
                                                         (or (= (:status r) "starting")
                                                             (= (:status r) "running")
                                                             (= (:status r) "verifying")))
                                                       ordered))]
                             [{:runs ordered
                               :active active
                               :total (count ordered)
                               :swarms (:swarms st)
                               :choreography {:roles (mapv name SWARM-ROLES)
                                              :steps (count SWARM-PROTOCOL)
                                              :projections (into {} (map (fn [[k v]] [(name k) (count v)])
                                                                         PROJECTED-CHOREOGRAPHY))}
                               :recent_events (vec (take-last 16 (:events st)))}
                              st])

                           :get
                           (let [[id] args]
                             [(when-let [r (get-in st [:runs id])] (public-run-view r)) st])

                           :get-raw
                           (let [[id] args]
                             [(get-in st [:runs id]) st])

                           :register
                           (let [[id meta] args
                                 prev-order (vec (remove (fn [x] (= x id)) (:order st)))
                                 order2 (vec (take 24 (cons id prev-order)))
                                 keep-set (set order2)
                                 runs2 (reduce (fn [acc k]
                                                 (if (contains? keep-set k)
                                                   (assoc acc k (get (:runs st) k))
                                                   acc))
                                               {id meta}
                                               (keys (:runs st)))
                                 ev {:ts (now-ms) :op "spawn" :run_id id :role (:role meta)}]
                             [:ok (-> st
                                      (assoc :runs runs2 :order order2)
                                      (update :events (fn [es] (vec (take-last 80 (conj es ev))))))])

                           :bump-swarm
                           [:ok (update st :swarms inc)]

                           :attach-pid
                           (let [[id pid] args]
                             [:ok (assoc-in st [:runs id :pid] pid)])

                           :record-steer
                           (let [[id note] args
                                 r (get-in st [:runs id])]
                             (if (nil? r)
                               [:not-found st]
                               (let [pid (:pid r)
                                     alive? (and pid (try (ec.system.process/alive? pid) (catch _ false)))]
                                 (when alive?
                                   (ec.system.process/send pid [:steer note]))
                                 [{:ok true :live? alive? :run r}
                                  (-> st
                                      (update-in [:runs id :steers] (fnil conj []) note)
                                      (update :events (fn [es]
                                                        (vec (take-last 80 (conj es {:ts (now-ms) :op "steer" :run_id id :note note}))))))])))

                           :cancel
                           (let [[id] args
                                 r (get-in st [:runs id])]
                             (if (nil? r)
                               [:not-found st]
                               (do
                                 (when-let [pid (:pid r)]
                                   (try (ec.system.process/send pid :cancel) (catch _ nil)))
                                 [:cancelled
                                  (-> st
                                      (assoc-in [:runs id :status] :cancelled)
                                      (assoc-in [:runs id :finished-ms] (now-ms))
                                      (update :events (fn [es]
                                                        (vec (take-last 80 (conj es {:ts (now-ms) :op "cancel" :run_id id}))))))])))

                           :mark-merged
                           (let [[id current-rev] args
                                 r (get-in st [:runs id])]
                             (cond
                               (nil? r) [{:error "Agent run not found"} st]
                               (not= :done (:status r)) [{:error "Agent has not finished yet"} st]
                               (nil? (:source r)) [{:error "Agent produced no compilable Enchant source"} st]
                               :else
                               (let [stale? (and (some? current-rev) (some? (:base-rev r))
                                                 (not= (str current-rev) (str (:base-rev r))))]
                                 [{:ok true
                                   :stale stale?
                                   :base_rev (:base-rev r)
                                   :source (:source r)
                                   :title (:compiled-title r)
                                   :role (:role r)
                                   :verdict (when (:verdict r) (name (:verdict r)))}
                                  (-> st
                                      (assoc-in [:runs id :merged?] true)
                                      (update :events (fn [es]
                                                        (vec (take-last 80 (conj es {:ts (now-ms) :op "merge" :run_id id}))))))])))

                           :clear
                           [:ok (assoc st :runs {} :order [] :events [])]

                           [:unknown st])))

                     :cast
                     (fn [[op id payload] st]
                       (if-not (get-in st [:runs id])
                         st
                         (case op
                           :phase
                           (-> st
                               (assoc-in [:runs id :status] payload)
                               (update :events (fn [es]
                                                 (vec (take-last 80 (conj es {:ts (now-ms) :op (name payload) :run_id id}))))))

                           :delta
                           (update-in st [:runs id :partial] (fn [s] (str (or s "") payload)))

                           :done
                           (let [r0 (get-in st [:runs id])]
                             (if (= :cancelled (:status r0))
                               st
                               (-> st
                                   (assoc-in [:runs id]
                                             (merge r0 payload {:status :done :finished-ms (now-ms) :error nil}))
                                   (update :events (fn [es]
                                                     (vec (take-last 80 (conj es {:ts (now-ms) :op "done" :run_id id
                                                                                  :verdict (when (:verdict payload) (name (:verdict payload)))}))))))))

                           :failed
                           (-> st
                               (assoc-in [:runs id :status] :failed)
                               (assoc-in [:runs id :error] (str payload))
                               (assoc-in [:runs id :finished-ms] (now-ms))
                               (update :events (fn [es]
                                                 (vec (take-last 80 (conj es {:ts (now-ms) :op "failed" :run_id id}))))))

                           st)))}))}]
              5)]
    {:supervisor sup
     :coord (actor/supervisor-child sup :design-swarm)
     :ledger (ledger/open-ledger!)}))

(defn ledger-conn [swarm] (:ledger swarm))

(defn ledger-summary [swarm]
  (when-let [conn (:ledger swarm)]
    (ledger/inspect-ledger conn)))

(defn list-runs [swarm]
  (actor/call (:coord swarm) [:list] 3000))

(defn get-run [swarm id]
  (actor/call (:coord swarm) [:get id] 3000))

(defn cancel-run! [swarm id]
  (actor/call (:coord swarm) [:cancel id] 3000))

(defn merge-run! [swarm id current-rev]
  (let [res (actor/call (:coord swarm) [:mark-merged id current-rev] 3000)]
    (when (and (:ok res) (:ledger swarm))
      (try
        (ledger/promote-run! (:ledger swarm) id (inc (or current-rev 1)))
        (catch _ nil)))
    res))

(defn clear-runs! [swarm]
  (actor/call (:coord swarm) [:clear] 3000))

;; ── Offline Variant Transformer (So Parallel Swarm Works Even Without Auth) ─

(defn- synthesize-variant-source [prompt base-code {:keys [system mode-kw accent-hue role title-suffix]}]
  (let [raw (if (and (string? base-code) (not (clojure.string/blank? base-code))
                     (or (= role "Element Polish") (= role "Element Bold")
                         (= role "Interaction Engineer") (= role "Scenario QA")))
              base-code
              (design/synthesize-for-prompt prompt))
        s1 (if system
             (clojure.string/replace raw #":system\s+:[a-zA-Z0-9_-]+" (str ":system :" (name system)))
             raw)
        s2 (if mode-kw
             (clojure.string/replace s1 #":mode\s+:(?:dark|light)" (str ":mode :" (name mode-kw)))
             s1)
        s3 (if accent-hue
             (clojure.string/replace s2 #":accent-hue\s+\d+" (str ":accent-hue " accent-hue))
             s2)
        s4 (if (and title-suffix (clojure.string/includes? s3 ":title \""))
             (clojure.string/replace-first s3 #":title \"([^\"]+)\"" (str ":title \"$1 · " title-suffix "\""))
             s3)]
    s4))

;; ── Parallel Worker Execution (Real OS Thread via `ec.system.process/spawn`) ─

(defn- verify-and-finish! [coord ledger-db id doc-path raw-text role prompt base-rev]
  (ec.system.concurrent.actor/cast coord [:phase id :verifying])
  (try
    (let [comp-r (design/compile-ui-source raw-text nil)]
      (if (:error comp-r)
        (do
          (safe-append-harness! doc-path (str "error · " role) (:error comp-r))
          (ec.system.concurrent.actor/cast coord [:failed id (:error comp-r)]))
        (let [comp (:ok comp-r)
              ver  (design.verify/run-verification comp)
              v-kw (:verdict ver)
              pux  (try (ux/evaluate-page-ux comp) (catch _ {:overall 0 :grade "F"}))]
          (safe-append-harness!
            doc-path
            (str "candidate · " role " · " (name v-kw))
            (str "Title: " (:title comp) "\n"
                 "Scenario verdict: " (name v-kw)
                 " (" (:proven-count ver) " proven, " (:refuted-count ver) " refuted, " (:step-count ver) " steps)\n"
                 "Page UX: " (:overall pux) "/100 (" (:grade pux) ")\n\n"
                 "#+begin_src enchant\n" (:source comp) "\n#+end_src"))
          (when ledger-db
            (try
              (ledger/record-run! ledger-db {:id id :role role :prompt prompt :verdict v-kw
                                             :ux-score (:overall pux) :source (:source comp)
                                             :base-rev base-rev})
              (catch _ nil)))
          (ec.system.concurrent.actor/cast coord [:done id {:source (:source comp)
                                       :compiled-title (:title comp)
                                       :system (:system comp)
                                       :mode-kw (:mode comp)
                                       :accent-hue (:accent-hue comp)
                                       :verdict v-kw
                                       :ux-score (:overall pux)
                                       :ux-grade (:grade pux)
                                       :proven (:proven-count ver)
                                       :refuted (:refuted-count ver)
                                       :steps (:step-count ver)}]))))
    (catch e
      (safe-append-harness! doc-path (str "exception · " role) (str e))
      (ec.system.concurrent.actor/cast coord [:failed id (str e)]))))

(defn- check-mailbox []
  (receive
    :cancel       [:cancel]
    [:steer note] [:steer note]
    (after 0      [:go])))

(defn- launch-worker! [swarm handle spec]
  (let [coord (:coord swarm)
        ledger-db (:ledger swarm)
        id (:id spec)
        doc-path (str HARNESS-DIR "/design-" id ".ec.org")
        reg-meta (assoc spec :harness-doc doc-path :status :starting :started-ms (now-ms) :steers (vec (or (:steers spec) [])) :turn (or (:turn spec) 1))
        _ (actor/call coord [:register id reg-meta] 3000)
        pid (ec.system.process/spawn
              (fn []
                (try
                  (ec.system.concurrent.actor/cast coord [:phase id :running])
                  (safe-append-harness!
                    doc-path
                    (str "turn " (:turn reg-meta) " · " (:role spec))
                    (str "Model: " (or (:model spec) "offline") "\n"
                         "Base rev: " (or (:base-rev spec) "0") "\n\n"
                         (:prompt spec)))
                  (let [[ctrl arg] (check-mailbox)]
                    (if (= ctrl :cancel)
                      (ec.system.concurrent.actor/cast coord [:phase id :cancelled])
                      (let [effective-prompt (if (= ctrl :steer)
                                               (str (:prompt spec) "\n\nLIVE STEER DIRECTION:\n" arg)
                                               (:prompt spec))]
                        (if handle
                          ;; Live ChatGPT Responses API call running concurrently in this worker thread
                          (let [prov (gen.chatgpt/from-connection
                                       handle
                                       {:model (or (:model spec) gen.chatgpt/DEFAULT-MODEL)
                                        :on-delta (fn [chunk]
                                                    (ec.system.concurrent.actor/cast coord [:delta id chunk]))})
                                reply (gen.chatgpt/chat prov [{:role "system" :content (:instructions spec)}
                                                              {:role "user"   :content effective-prompt}])]
                            (let [[post-ctrl post-arg] (check-mailbox)]
                              (cond
                                (= post-ctrl :cancel)
                                (ec.system.concurrent.actor/cast coord [:phase id :cancelled])

                                (:ok reply)
                                (if (= post-ctrl :steer)
                                  ;; Honor mid-flight steer with an immediate refinement turn
                                  (let [reply2 (gen.chatgpt/chat prov
                                                 [{:role "system" :content (:instructions spec)}
                                                  {:role "user"   :content effective-prompt}
                                                  {:role "assistant" :content (:ok reply)}
                                                  {:role "user"   :content (str "Apply this steering adjustment and return ONLY the updated Enchant map `{...}`:\n" post-arg)}])]
                                    (if (:ok reply2)
                                      (verify-and-finish! coord ledger-db id doc-path (:ok reply2) (:role spec) (:prompt spec) (:base-rev spec))
                                      (ec.system.concurrent.actor/cast coord [:failed id (pr-str (:error reply2))])))
                                  (verify-and-finish! coord ledger-db id doc-path (:ok reply) (:role spec) (:prompt spec) (:base-rev spec)))

                                :else
                                (do
                                  (safe-append-harness! doc-path (str "api-error · " (:role spec)) (pr-str (:error reply)))
                                  (ec.system.concurrent.actor/cast coord [:failed id (pr-str (:error reply))])))))
                          ;; Offline Enchant parallel synthesizer (staggered slightly so parallel progress is visible)
                          (do
                            (ec.system.process/sleep (or (:offline-delay-ms spec) 180))
                            (let [[post-ctrl _] (check-mailbox)]
                              (if (= post-ctrl :cancel)
                                (ec.system.concurrent.actor/cast coord [:phase id :cancelled])
                                (let [src (synthesize-variant-source effective-prompt (:current-code spec) spec)]
                                  (ec.system.concurrent.actor/cast coord [:delta id (subs src 0 (min 180 (count src)))])
                                  (verify-and-finish! coord ledger-db id doc-path src (:role spec) (:prompt spec) (:base-rev spec))))))))))
                  (catch e
                    (ec.system.concurrent.actor/cast coord [:failed id (str "Worker error: " e)])))))]
    (actor/call coord [:attach-pid id pid] 3000)
    (get-run swarm id)))

;; ── Public Swarm Spawners & Live Steering ───────────────────────────────────

(defn- build-swarm-specs [preset prompt current-code model base-rev target]
  (let [swarm-id (next-run-id "swarm")
        base-instr engine/SYSTEM-PROMPT
        cur-ctx (if (and (string? current-code) (not (str/blank? current-code)))
                  (str "\n\nCurrent Enchant app (iterate on or reimagine it):\n" current-code)
                  "")]
    (case preset
      "squad"
      [{:id (next-run-id "designer") :swarm-id swarm-id :role "Visual Designer" :title "Visual Hierarchy"
        :model model :base-rev base-rev :current-code current-code :target target
        :system :atelier :mode-kw :dark :accent-hue 32 :title-suffix "Atelier" :offline-delay-ms 160
        :instructions base-instr
        :prompt (str "ROLE: Visual Designer (Choreography :designer-a).\nFocus on crisp visual hierarchy, spacing, typography, and Atelier dark polish.\n\nUser brief:\n" prompt cur-ctx)}
       {:id (next-run-id "ux") :swarm-id swarm-id :role "Interaction Engineer" :title "Rich Interactions"
        :model model :base-rev base-rev :current-code current-code :target target
        :system :ledger :mode-kw :light :accent-hue 158 :title-suffix "Interactive" :offline-delay-ms 280
        :instructions base-instr
        :prompt (str "ROLE: Interaction Engineer (Choreography :designer-b).\nFocus on richer interactive controls, filtering, inline creation/editing, and clean state transitions.\n\nUser brief:\n" prompt cur-ctx)}
       {:id (next-run-id "qa") :swarm-id swarm-id :role "Scenario QA" :title "Verified & Resilient"
        :model model :base-rev base-rev :current-code current-code :target target
        :system :reactor :mode-kw :dark :accent-hue 210 :title-suffix "Verified" :offline-delay-ms 390
        :instructions base-instr
        :prompt (str "ROLE: Scenario QA Engineer (Choreography :designer-c).\nBuild a rock-solid, edge-case-safe Enchant interface where every button & input produces a clear visible state transition and zero empty-state crashes.\n\nUser brief:\n" prompt cur-ctx)}]

      "element"
      (let [sel-prompt (if target
                         (sm/build-scoped-prompt (or current-code "") target prompt)
                         (str prompt cur-ctx))]
        [{:id (next-run-id "el-polish") :swarm-id swarm-id :role "Element Polish" :title "Surgical Polish"
          :model model :base-rev base-rev :current-code current-code :target target
          :system :atelier :mode-kw :dark :accent-hue 42 :title-suffix "Polished" :offline-delay-ms 170
          :instructions base-instr
          :prompt (str "SIDE SESSION A (Minimal Surgical Polish):\n" sel-prompt)}
         {:id (next-run-id "el-bold") :swarm-id swarm-id :role "Element Bold" :title "Bold Rework"
          :model model :base-rev base-rev :current-code current-code :target target
          :system :pebble :mode-kw :dark :accent-hue 285 :title-suffix "Bold" :offline-delay-ms 290
          :instructions base-instr
          :prompt (str "SIDE SESSION B (Expressive Reimagining of the Selected Element):\n" sel-prompt)}])

      ;; Default: "variants" — 3 parallel visual explorations
      [{:id (next-run-id "var-atelier") :swarm-id swarm-id :role "Atelier Variant" :title "Atelier · Warm Dark"
        :model model :base-rev base-rev :current-code current-code :target target
        :system :atelier :mode-kw :dark :accent-hue 28 :title-suffix "Atelier" :offline-delay-ms 160
        :instructions base-instr
        :prompt (str "VARIANT 1 of 3 — Atelier Warm Dark (:system :atelier, :mode :dark, :accent-hue 28).\nBuild a calm, editorial, craft-focused interpretation.\n\nUser brief:\n" prompt cur-ctx)}
       {:id (next-run-id "var-ledger") :swarm-id swarm-id :role "Ledger Variant" :title "Ledger · Crisp Light"
        :model model :base-rev base-rev :current-code current-code :target target
        :system :ledger :mode-kw :light :accent-hue 152 :title-suffix "Ledger" :offline-delay-ms 270
        :instructions base-instr
        :prompt (str "VARIANT 2 of 3 — Ledger Crisp Light (:system :ledger, :mode :light, :accent-hue 152).\nBuild a high-clarity analytical, structured dashboard interpretation.\n\nUser brief:\n" prompt cur-ctx)}
       {:id (next-run-id "var-reactor") :swarm-id swarm-id :role "Reactor Variant" :title "Reactor · Vivid Signal"
        :model model :base-rev base-rev :current-code current-code :target target
        :system :reactor :mode-kw :dark :accent-hue 215 :title-suffix "Reactor" :offline-delay-ms 380
        :instructions base-instr
        :prompt (str "VARIANT 3 of 3 — Reactor High-Contrast (:system :reactor, :mode :dark, :accent-hue 215).\nBuild an energetic telemetry / command-deck interpretation.\n\nUser brief:\n" prompt cur-ctx)}])))

(defn spawn-swarm!
  "Spawn a parallel agent swarm (`variants`, `squad`, or `element`) concurrently."
  [swarm handle {:keys [preset prompt current-code model base-rev target]}]
  (actor/call (:coord swarm) [:bump-swarm] 2000)
  (let [specs (build-swarm-specs (or preset "variants")
                                 (or prompt "Build an interactive dashboard")
                                 current-code
                                 (or model chatgpt/DEFAULT-MODEL)
                                 (or base-rev 1)
                                 target)
        launched (mapv (fn [sp] (launch-worker! swarm handle sp)) specs)]
    {:ok true
     :preset (or preset "variants")
     :runs launched}))

(defn steer-run!
  "Steer an in-flight agent directly via its Erlang-style mailbox, OR if it has
   already completed, launch a follow-up refinement turn on the same side session."
  [swarm handle id note]
  (let [res (actor/call (:coord swarm) [:record-steer id note] 3000)]
    (cond
      (= res :not-found) {:error "Agent run not found"}
      (:live? res) {:ok true :mode "live-mailbox" :run (get-run swarm id)}
      :else
      (let [prev (:run res)
            next-spec {:id id
                       :swarm-id (:swarm-id prev)
                       :role (:role prev)
                       :title (:title prev)
                       :model (:model prev)
                       :base-rev (:base-rev prev)
                       :current-code (or (:source prev) (:current-code prev))
                       :target (:target prev)
                       :system (:system prev)
                       :mode-kw (:mode-kw prev)
                       :accent-hue (:accent-hue prev)
                       :instructions engine/SYSTEM-PROMPT
                       :steers (conj (vec (or (:steers prev) [])) note)
                       :turn (+ 1 (or (:turn prev) 1))
                       :offline-delay-ms 180
                       :prompt (str "FOLLOW-UP STEER ON SIDE SESSION `" id "` (" (:role prev) "):\n"
                                    "Direction: " note "\n\n"
                                    "Update this existing Enchant app to satisfy the steering direction. "
                                    "Return ONLY the complete updated Enchant map `{...}`.\n\n"
                                    (or (:source prev) (:current-code prev)))}]
        {:ok true :mode "continuation-turn" :run (launch-worker! swarm handle next-spec)}))))

;; ui.internal.split.authority — the one place a split app's shared state changes.
;;
;; A split app (`ui.split/defapp`) is ordinary functions and one declaration.
;; Its seats (ui.internal.split.seat: a browser tab, a terminal, a desktop window)
;; PROPOSE; this authority DECIDES. It names no app function: every
;; app-specific decision is a role in the app value, reached through the gates
;; below.
;;
;; ONE PROPOSAL AT A TIME, IN ORDER. A proposal is
;;
;;   {:request n :revision r :digest d :nonce s :actor a :op o :args x}
;;
;; and passes these gates, in this order, or is refused at the first that says
;; no (`why` shows the walk):
;;
;;   :digest     the proposal was built from this app's contract
;;   :signed-in  an app with a roster requires a person
;;   :declared   the op is a declared intent
;;   :args       the arguments satisfy the intent's wire type
;;   :revision   the proposal was made against the current revision
;;   :check      the shared :check agrees, again, on the authoritative board
;;   :allow      this person may
;;   :guard      the server-only :guard agrees
;;   :apply      :apply answers a state that still projects onto the snapshot
;;
;; Only then does the revision advance. A refusal is a value, never a raise,
;; so no proposal can stop the authority.
;;
;; DURABLE BEFORE ACKNOWLEDGED. With a log (`:commit!`), every commit is handed
;; to it BEFORE the result or the snapshot goes out. A log that raises stops
;; the authority: nothing is acknowledged that is not on disk.
;;
;; AT MOST ONCE. A committed nonce is remembered (the last `nonce-memory`): the
;; same proposal again is answered `:ok` with `:duplicate true` and commits
;; nothing.
;;
;; HISTORY (an app with `:server {:history n}`). Every commit pushes the state
;; before it onto PAST and clears FUTURE; the built-in intents `:undo` and
;; `:redo` move one state between them, shared by everyone and recorded like
;; any other commit. The board of each recent revision is kept for "view as
;; of" (`:peek`), and every commit yields an ENTRY (revision, person, op, one
;; line) kept in RECENT.
;;
;; The decisions (`initial`, `propose`, `why`) are pure, so a test, a REPL or
;; `ui.split/play` runs them without a process. `start` wraps them in one.
(ns ui.internal.split.authority
  (:require [ui.internal.split.protocol :as wire]))

(def nonce-memory 256)
(def recent-size 30)

(def gates
  "The gates a proposal passes, in order, with what each one asks."
  [[:digest    "the proposal was built from this app's contract"]
   [:signed-in "an app with a roster requires a signed-in person"]
   [:declared  "the op is a declared intent"]
   [:args      "the arguments satisfy the intent's wire type"]
   [:revision  "the proposal was made against the current revision"]
   [:check     "the shared :check finds no problem on the authoritative board"]
   [:allow     "this person may do it"]
   [:guard     "the server-only :guard finds no problem"]
   [:apply     ":apply answers a state that projects onto the snapshot type"]])

(def reasons
  "What each built-in refusal means, in words. An app's own reasons (what its
   :check, :allow and :guard answer) are its own to word."
  {:client-outdated        "this page is older than the app; reload it"
   :not-signed-in          "sign in first"
   :unknown-intent         "the app declares no such intent"
   :malformed-args         "the arguments do not have the declared shape"
   :malformed-proposal     "the proposal is not a proposal"
   :stale-revision         "something changed first; try again"
   :handler-broke-contract "the app's :apply answered a state its own snapshot type refuses"
   :nothing-to-undo        "there is nothing to undo"
   :nothing-to-redo        "there is nothing to redo"
   :too-many-pending       "too many changes are waiting"
   :viewing-history        "you are looking at the past; return to now first"
   :authority-unavailable  "the app is not answering"})

;; ── the app's roles, reached through the app value ───────────────────────────

(defn role [a op k] (get-in a [:intents op k]))

(defn check
  "The shared :check of intent `op`: nil, or the reason it would be refused.
   An intent that declares none has no problem."
  [a op board args]
  (when-let [f (role a op :check)] (f board args)))

(defn- guard [a op state args]
  (when-let [f (role a op :guard)] (f state args)))

(defn- allow [a op who board args]
  (when-let [f (role a op :allow)] (f who board args)))

(defn- says [a op board args]
  (when-let [f (role a op :says)] (f board args)))

(defn apply-intent [a op state args who]
  (when-let [f (role a op :apply)]
    (if (= 3 (role a op :apply-arity)) (f state args who) (f state args))))

(defn roster [a] (when-let [f (get-in a [:server :people])] (f)))

(defn history-size [a] (or (get-in a [:server :history]) 0))

(defn- undo-allow [a who board]
  (when-let [f (get-in a [:server :undo-allow])] (f who board)))

;; ── people ───────────────────────────────────────────────────────────────────

(defn- public-person [p] {:id (:id p) :name (:name p) :role (:role p)})

(defn person
  "The roster entry for `id`, projected to its public fields, or nil."
  [a id]
  (when-let [p (some (fn [p] (when (= id (:id p)) p)) (or (roster a) []))]
    (public-person p)))

(defn public-people [a] (mapv public-person (or (roster a) [])))

;; ── one decision ─────────────────────────────────────────────────────────────

(defn- cap [xs n] (if (< n (count xs)) (vec (rest xs)) xs))

(defn- drop-last-one [xs] (vec (take (dec (count xs)) xs)))

(defn history-summary
  "What undo and redo would do next, for the view: the entries on top."
  [h]
  {:undo (when (seq (:past h)) (:entry (last (:past h))))
   :redo (when (seq (:future h)) (:entry (last (:future h))))})

(defn- no [reason] {:reason reason})

(defn- history-walk
  "The gates of the built-in :undo and :redo."
  [a op revision proposal who h board]
  (let [stack (if (= op :undo) (:past h) (:future h))
        verb (if (= op :undo) "undid " "redid ")]
    [[:revision (fn [] (when (not (= revision (:revision proposal))) (no :stale-revision)))]
     [:declared (fn [] (when (empty? stack) (no (if (= op :undo) :nothing-to-undo :nothing-to-redo))))]
     [:allow (fn [] (when-let [r (undo-allow a who board)] (no r)))]
     [:apply (fn [] {:commit (:state (last stack)) :says (str verb (:says (:entry (last stack))))})]]))

(defn- intent-walk
  "The gates of a declared intent."
  [a state revision proposal who board]
  (let [contract (:contract a)
        op (:op proposal)
        args (:args proposal)]
    [[:declared (fn [] (when (nil? (wire/intent contract op)) (no :unknown-intent)))]
     [:args (fn [] (when-let [p (wire/explain-args contract op args)]
                     {:reason :malformed-args :detail (wire/problem-text p)}))]
     [:revision (fn [] (when (not (= revision (:revision proposal))) (no :stale-revision)))]
     [:check (fn [] (when-let [r (check a op board args)] (no r)))]
     [:allow (fn [] (when-let [r (allow a op who board args)] (no r)))]
     [:guard (fn [] (when-let [r (guard a op state args)] (no r)))]
     [:apply (fn []
               (let [next (apply-intent a op state args who)
                     problem (if (map? next)
                               (wire/explain-board contract (wire/board contract next))
                               {:path [] :problem :not-a-record :got next})]
                 (if (some? problem)
                   {:reason :handler-broke-contract :detail (wire/problem-text problem)}
                   {:commit next :says (or (says a op board args) (name op))})))]]))

(defn- walk
  "Every gate proposal `proposal` meets, in order, as `[gate thunk]`. A thunk
   answers nil (pass), `{:reason r :detail d?}` (refused) or, for the last
   gate, `{:commit state :says line}`."
  [a state revision proposal who h]
  (let [board (wire/board (:contract a) state)
        op (:op proposal)]
    (into [[:digest (fn [] (when (not (= (:digest a) (:digest proposal))) (no :client-outdated)))]
           [:signed-in (fn [] (when (and (some? (roster a)) (nil? who)) (no :not-signed-in)))]]
          (if (and (< 0 (history-size a)) (contains? #{:undo :redo} op))
            (history-walk a op revision proposal who h board)
            (intent-walk a state revision proposal who board)))))

(defn- run-walk
  "Walk the gates until one refuses or the last one commits. Answers
   `{:steps [{:gate g :passed bool …}] :outcome {…}}`."
  [gates]
  (loop [gs (seq gates) steps []]
    (let [[gate thunk] (first gs)
          r (thunk)]
      (cond
        (contains? r :commit) {:steps (conj steps {:gate gate :passed true}) :outcome r}
        (some? r) {:steps (conj steps (merge {:gate gate :passed false} r)) :outcome r}
        :else (recur (next gs) (conj steps {:gate gate :passed true}))))))

(defn decide
  "The whole decision for one proposal: `[:commit state entry-line]` or
   `[:refuse reason detail]`. `h` is the history record (past/future)."
  [a state revision proposal who h]
  (let [r (:outcome (run-walk (walk a state revision proposal who h)))]
    (if (contains? r :commit)
      [:commit (:commit r) (:says r)]
      [:refuse (:reason r) (:detail r)])))

(defn- next-history
  "The history after committing `op` from `state` (the state before)."
  [a h op state entry]
  (let [size (history-size a)]
    (cond
      (= op :undo) {:past (drop-last-one (:past h))
                    :future (cap (conj (:future h) {:state state :entry (:entry (last (:past h)))}) size)}
      (= op :redo) {:past (cap (conj (:past h) {:state state :entry (:entry (last (:future h)))}) size)
                    :future (drop-last-one (:future h))}
      :else {:past (cap (conj (:past h) {:state state :entry entry}) size) :future []})))

(defn proposal-problem
  "Why `p` is not a proposal at all, or nil: the first missing or misshapen
   field. The transport and a REPL both ask this before the gates."
  [p]
  (cond
    (not (map? p)) "a proposal is a map"
    (not (int? (:request p))) ":request must be an integer"
    (not (int? (:revision p))) ":revision must be an integer (the revision the proposal was made against)"
    (not (string? (:digest p))) ":digest must be the app's digest (a string)"
    (not (and (string? (:nonce p)) (<= 1 (count (:nonce p)) 64))) ":nonce must be a string of 1..64 characters"
    (not (or (nil? (:actor p)) (and (string? (:actor p)) (<= (count (:actor p)) 32)))) ":actor must be nil or a person's id"
    (not (or (nil? (:tab p)) (and (string? (:tab p)) (<= (count (:tab p)) 32)))) ":tab must be nil or a short string"
    (not (keyword? (:op p))) ":op must be a keyword"
    (not (map? (:args p))) ":args must be a map"
    :else nil))

(defn- peek-board [boards k]
  (some (fn [e] (when (= k (first e)) (nth e 1))) boards))

;; ── the world: everything the authority holds ────────────────────────────────

(defn initial
  "The authority's first world, or a raise when the app's :init does not
   satisfy its own snapshot type (an app that could never publish)."
  [a]
  (when (seq (:unfinished a))
    (throw (ex-info (str "ui.split: " (:name a) " cannot start: "
                         (pr-str (mapv :path (:unfinished a))) " not declared yet")
                    {:app (:name a) :unfinished (:unfinished a)})))
  (let [state ((get-in a [:server :init]))
        board (wire/board (:contract a) state)
        problem (wire/explain-board (:contract a) board)]
    (when (some? problem)
      (throw (ex-info (str "ui.split: " (:name a) " :server :init does not satisfy the snapshot type — "
                           (wire/problem-text problem))
                      {:app (:name a) :problem problem})))
    {:state state :revision 0 :seen [] :h {:past [] :future []} :recent [] :boards [[0 board]]
     :subs #{}}))

(defn current
  "What a newcomer needs: the board now, who may take part, what happened."
  [a w]
  {:revision (:revision w) :board (wire/board (:contract a) (:state w))
   :people (when (some? (roster a)) (public-people a))
   :recent (:recent w) :history (history-summary (:h w))})

(defn- refused [req reason detail revision board]
  (cond-> {:request req :ok false :reason reason :revision revision :board board}
    (some? detail) (assoc :detail detail)))

(defn propose
  "Decide one proposal in world `w`. Answers `[w' result snapshot-or-nil
   commit-or-nil]`. Pure: the loop does the effects, in the durable order."
  [a w proposal]
  (let [contract (:contract a)
        board-now (fn [] (wire/board contract (:state w)))
        shape (proposal-problem proposal)]
    (if (some? shape)
      [w (refused -1 :malformed-proposal shape (:revision w) (board-now)) nil nil]
      (let [req (:request proposal)
            who (person a (:actor proposal))]
        (if (some (fn [n] (= n (:nonce proposal))) (:seen w))
          [w {:request req :ok true :duplicate true :revision (:revision w) :board (board-now)
              :recent (:recent w) :history (history-summary (:h w))} nil nil]
          (let [verdict (decide a (:state w) (:revision w) proposal who (:h w))]
            (if (= :refuse (first verdict))
              [w (refused req (nth verdict 1) (nth verdict 2) (:revision w) (board-now)) nil nil]
              (let [next (nth verdict 1)
                    rev (inc (:revision w))
                    keep (history-size a)
                    board (wire/board contract next)
                    entry {:revision rev :actor (:actor proposal) :name (if (nil? who) "" (:name who))
                           :op (:op proposal) :says (nth verdict 2)}
                    h2 (if (< 0 keep) (next-history a (:h w) (:op proposal) (:state w) entry) (:h w))
                    recent2 (cap (conj (:recent w) entry) recent-size)
                    summary (history-summary h2)]
                [(assoc w :state next :revision rev :h h2 :recent recent2
                          :seen (cap (conj (:seen w) (:nonce proposal)) nonce-memory)
                          :boards (if (< 0 keep) (cap (conj (:boards w) [rev board]) (inc keep)) (:boards w)))
                 {:request req :ok true :revision rev :board board :recent recent2 :history summary}
                 ;; `:tab` is transport metadata (which seat proposed): echoed
                 ;; for a timeline, never read by any decision
                 {:revision rev :board board :op (:op proposal) :request req :recent recent2 :history summary
                  :tab (:tab proposal)}
                 {:entry entry :nonce (:nonce proposal) :args (:args proposal) :actor (:actor proposal)}]))))))))

(defn why
  "The walk of one proposal through the gates of world `w`, without changing
   anything: which gates it passed, and where and why it stopped.

     {:ok false :reason :stale-revision
      :steps [{:gate :digest :passed true} … {:gate :revision :passed false :reason :stale-revision}]}

   A proposal that is not one at all answers `:malformed-proposal` with the
   reason in `:detail`; a nonce already committed answers `:duplicate true`."
  [a w proposal]
  (let [shape (proposal-problem proposal)]
    (cond
      (some? shape) {:ok false :reason :malformed-proposal :detail shape :steps []}
      (some (fn [n] (= n (:nonce proposal))) (:seen w)) {:ok true :duplicate true :steps []}
      :else
      (let [r (run-walk (walk a (:state w) (:revision w) proposal (person a (:actor proposal)) (:h w)))
            out (:outcome r)]
        (if (contains? out :commit)
          {:ok true :says (:says out) :steps (:steps r)}
          (cond-> {:ok false :reason (:reason out) :steps (:steps r)}
            (some? (:detail out)) (assoc :detail (:detail out))))))))

;; ── the process ──────────────────────────────────────────────────────────────
;;
;; WHAT IT ANSWERS (each answer `[tag ref v]` to the caller of `call`):
;;   [:intent from proposal]           → :split/result result
;;   [:login from {:user id}]          → :split/login person|nil
;;   [:people from {:users [id …]}]    → :split/people [person …]   (presence)
;;   [:peek from {:revision k}]        → :split/peek {:revision k :board b|nil}
;;   [:why from proposal]              → :split/why (see `why`)
;;   [:current from]                   → :split/current (see `current`)
;;   [:stop from]                      → :split/stopped revision
;; and it pushes `[:split/snapshot v]` to every subscriber after each commit:
;;   [:subscribe pid] / [:unsubscribe pid]   (a subscriber that dies is dropped)

(defn- reply
  "Answer a question. `from` is the reply address `call` sent: `[pid ref]`.
   The answer carries `ref`, so a caller that timed out and asked again can
   never take an old answer for a new question."
  [from tag v]
  (ec.system.process/send (first from) [tag (second from) v]))

(defn- serve-loop [a opts w]
  (receive
    [:intent from proposal]
      (let [[w2 result snapshot commit] (propose a w proposal)]
        (if (some? commit)
          (do
            ;; durable before acknowledged: a log that raises stops the authority
            (when-let [f (:commit! opts)] (f commit))
            (reply from :split/result result)
            (doseq [s (:subs w2)] (ec.system.process/send s [:split/snapshot snapshot]))
            (serve-loop a opts w2))
          (do
            (reply from :split/result result)
            (serve-loop a opts w2))))
    [:login from q]
      (do (reply from :split/login (person a (:user q)))
          (serve-loop a opts w))
    [:people from q]
      (do (reply from :split/people (filterv some? (mapv (fn [id] (person a id)) (or (:users q) []))))
          (serve-loop a opts w))
    [:peek from q]
      (do (reply from :split/peek {:revision (:revision q) :board (peek-board (:boards w) (:revision q))})
          (serve-loop a opts w))
    [:why from proposal]
      (do (reply from :split/why (why a w proposal))
          (serve-loop a opts w))
    [:current from]
      (do (reply from :split/current (current a w))
          (serve-loop a opts w))
    [:subscribe pid]
      (do (ec.system.process/watch :process pid)
          (serve-loop a opts (update w :subs conj pid)))
    [:unsubscribe pid]
      (serve-loop a opts (update w :subs disj pid))
    [:DOWN _ _ pid _]
      (serve-loop a opts (update w :subs disj pid))
    [:stop from]
      (reply from :split/stopped (:revision w))))

(defn replay
  "World `w` after deciding `proposals` again, silently (the durable log at
   boot). A line the authority refuses stops the start: no history is served
   that the rules cannot explain."
  [a w proposals]
  (reduce (fn [w p]
            (let [[w2 result _ commit] (propose a w p)]
              (if (and (some? commit) (not (:duplicate result)))
                w2
                (throw (ex-info (str "ui.split: " (:name a) " log revision " (:revision p)
                                     " does not replay: " (pr-str (or (:reason result) :duplicate)))
                                {:app (:name a) :revision (:revision p) :reason (:reason result)})))))
          w proposals))

(defn start
  "Start the authority for app value `a` and answer its pid. `opts`:
   `:commit!` (fn [commit], called before a commit is acknowledged; raise to
   refuse) and `:replay` (proposals to decide first; see `replay`)."
  ([a] (start a {}))
  ([a opts]
   (let [w (replay a (initial a) (or (:replay opts) []))]
     (spawn (fn [] (serve-loop a opts w))))))

(defn call
  "Ask the authority `pid` one question and wait for its answer. `msg` is
   `[kind & args]` without the reply address; `call` adds a fresh one as the
   second element and accepts only the answer tagged `tag` carrying that ref.
   Answers `:timeout` after `ms`, `:down` when the authority is gone."
  [pid msg tag ms]
  (let [ref (ec.system.process/watch :process pid)]
    (ec.system.process/send pid (vec (concat [(first msg) [(ec.system.process/self) ref]] (rest msg))))
    (receive
      [t r v] :when (and (= t tag) (= r ref)) (do (ec.system.process/unwatch ref (list :flush)) v)
      [:DOWN r _ _ _] :when (= r ref) :down
      (after ms (do (ec.system.process/unwatch ref (list :flush)) :timeout)))))

(def timeout-ms 4000)

(defn ask
  "The common questions, by name: `(ask pid :current)`, `(ask pid :intent
   proposal)`, `(ask pid :peek {:revision 3})`, `(ask pid :why proposal)`,
   `(ask pid :login {:user id})`, `(ask pid :people {:users […]})`,
   `(ask pid :stop)`. Answers the value, `:timeout` or `:down`."
  ([pid kind] (ask pid kind nil))
  ([pid kind arg]
   (let [tag (case kind
               :intent :split/result :login :split/login :people :split/people
               :peek :split/peek :why :split/why :current :split/current :stop :split/stopped)]
     (call pid (if (contains? #{:current :stop} kind) [kind] [kind arg]) tag timeout-ms))))

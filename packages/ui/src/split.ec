;; ui.split — one declaration, one authority, any number of seats.
;;
;; A split app is an ordinary namespace of pure functions and one declaration:
;;
;;   (ns groceries (:require [ui] [ui.split :as split]))
;;
;;   (defn tick-problem [board args] …)   ; ordinary functions
;;   (defn tick [state args] …)
;;   (defn screen [board local sync] (ui/column …))
;;
;;   (ui/defapp groceries
;;     {:wire    {:item   [:record {:id [:int 1 9999] :name [:text 1 32] :got :bool}]
;;                :basket [:record {:items [:list 40 :item]}]}
;;      :server  {:init initial-list :snapshot :basket}
;;      :client  {:view screen}
;;      :intents {:tick {:params {:id [:int 1 9999] :got :bool}
;;                       :check tick-problem :apply tick :predict :apply}}})
;;
;;   (split/run! groceries {:target :web})
;;
;; WHAT THE DECLARATION SAYS
;;
;;   :wire     the shapes that may cross between the halves (ui.internal.split.protocol)
;;   :server   what only the authority holds
;;               :init        (fn []) the first state
;;               :snapshot    the wire type the state is projected onto: the BOARD
;;               :people      (fn []) a roster [{:id :name :role}], to require sign-in
;;               :history     n, to keep n undo steps, an activity feed and "as of"
;;               :undo-allow  (fn [who board]) nil, or why this person may not undo
;;               :private     [f …] functions that must never be shipped to a seat
;;   :client   what each seat holds
;;               :init  (fn []) the seat's own state (a draft, a filter); default {}
;;               :view  (fn [board local sync]) the screen, as a `ui` tree
;;               :on    (fn [local event]) → {:local l' :intent [op args]?}; optional:
;;                      a control may say `:on-click [:intent :tick {:id 1 :got true}]`
;;   :intents  everything that may change the shared state, by name
;;               :params   {key wire-type}: the arguments
;;               :apply    (fn [state args]) or (fn [state args who]) → the next state
;;               :check    (fn [board args]) nil, or why not. Runs in BOTH halves
;;               :predict  (fn [board args]) → the board the seat expects, shown at
;;                         once; `:apply` when the prediction is :apply itself
;;               :agrees?  (fn [predicted confirmed]) when a prediction cannot know
;;                         a value the authority chooses (a new id)
;;               :allow    (fn [who board args]) nil, or why this person may not
;;               :guard    (fn [state args]) nil, or why not: authority only, may
;;                         read what the board does not show
;;               :says     (fn [board args]) one line for the activity feed
;;
;; FINDING YOUR WAY (all usable at a REPL, none needs a running app)
;;
;;   (split/apps)                 every app declared in this process
;;   (split/describe app)         the declaration as a table of data
;;   (split/show app)             the same, printed
;;   (split/doctor app)           what is wrong or missing, with hints
;;   (split/play app [[op args] …])        decide a script of intents, purely
;;   (split/why app op args)      which gate an intent stops at, and why
;;   (split/seat app)             a seat with its own in-process authority
;;   (split/trace seat)           what happened to this seat's intents
;;
;; RUNNING ONE
;;
;;   (split/run! app opts)        on a desktop, a terminal or the web (`ui/run!`);
;;                                on the web every tab is its own seat
;;   (split/start! app opts)      the authority alone, with a durable log
;;   (split/serve apps opts)      the JSON + event-stream face, for other clients
(ns ui.split
  "Split-authority desktop/web application host with resizable panes, sidebars, and live multi-seat sync."
  (:require [ui.internal.split.protocol :as wire]
            [ui.internal.split.authority :as authority]
            [ui.internal.split.seat :as seat]))

;; ── canonical JSON: the digest's bytes ───────────────────────────────────────

(defn- hex2 [b]
  (let [digits "0123456789abcdef"]
    (str (ec.str/subs digits (quot b 16) (inc (quot b 16)))
         (ec.str/subs digits (rem b 16) (inc (rem b 16))))))

(defn- json-str
  "One JSON string literal: `\"`, `\\`, \\n, \\r, \\t, other controls as
   \\u00XX, everything else verbatim."
  [s]
  (str "\""
       (apply str
              (map (fn [c]
                     (cond
                       (= c 34) "\\\""
                       (= c 92) "\\\\"
                       (= c 10) "\\n"
                       (= c 13) "\\r"
                       (= c 9) "\\t"
                       (< c 32) (str "\\u00" (hex2 c))
                       :else (ec.data.bytes/from-iolist (list c))))
                   (ec.data.bytes/to-list s)))
       "\""))

(defn- key-name [k] (if (keyword? k) (name k) (str k)))

(defn cjson
  "Canonical JSON: object keys sorted, keywords as their bare names, no
   whitespace. The contract digest is the SHA-256 of exactly these bytes."
  [v]
  (cond
    (nil? v) "null"
    (= v true) "true"
    (= v false) "false"
    (int? v) (str v)
    (string? v) (json-str v)
    (keyword? v) (json-str (name v))
    (symbol? v) (json-str (str v))
    (map? v) (str "{" (apply str (interpose "," (map (fn [k] (str (json-str (key-name k)) ":" (cjson (get v k))))
                                                     (sort-by key-name (keys v))))) "}")
    (or (vector? v) (seq? v) (set? v) (list? v)) (str "[" (apply str (interpose "," (map cjson (vec v)))) "]")
    :else (throw (ex-info "ui.split: cjson: not contract data" {:value v}))))

(defn contract
  "The contract of declaration `decl` (the QUOTED data) for app `app-name`:
   the part both halves must agree on, as data."
  [app-name decl]
  (let [history? (some? (get-in decl [:server :history]))
        intents (get decl :intents)]
    {:schema 1 :app app-name :wire (get decl :wire) :snapshot (get-in decl [:server :snapshot])
     :people (some? (get-in decl [:server :people]))
     :history history?
     :intents (reduce (fn [m op] (assoc m op {:params (get-in intents [op :params])}))
                      (if history? {:undo {:params {}} :redo {:params {}}} {})
                      (keys intents))}))

(defn digest
  "The contract's name: SHA-256 of its canonical JSON, in hex. Two halves
   built from different declarations carry different digests and refuse each
   other (`:client-outdated`)."
  [c]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (cjson c))))

;; ── the doctor: what is wrong with a declaration, in words ───────────────────

(def ^:private top-keys #{:wire :server :client :intents})
(def ^:private server-keys #{:init :snapshot :people :history :undo-allow :private})
(def ^:private client-keys #{:init :view :on})
(def ^:private intent-keys #{:params :apply :check :predict :agrees? :allow :guard :says})

(defn- distance
  "Edit distance between two short names."
  [a b]
  (let [a (vec (ec.str/codepoints a)) b (vec (ec.str/codepoints b))]
    (last
      (reduce (fn [row [i ca]]
                (reduce (fn [acc [j cb]]
                          (conj acc (min (inc (nth row (inc j)))
                                         (inc (last acc))
                                         (+ (nth row j) (if (= ca cb) 0 1)))))
                        [(inc i)]
                        (map-indexed vector b)))
              (vec (range (inc (count b))))
              (map-indexed vector a)))))

(defn- nearest
  "The known key closest to `k`, when close enough to be a slip."
  [known k]
  (let [scored (sort-by first (map (fn [x] [(distance (name x) (key-name k)) x]) known))
        best (first scored)]
    (when (and (some? best) (<= (first best) 2)) (second best))))

(defn- problem [path what hint]
  (cond-> {:level :error :path path :problem what} (some? hint) (assoc :hint hint)))

(defn- advice [path what hint]
  (assoc (problem path what hint) :level :advice))

(defn- unfinished [path what hint]
  (assoc (problem path what hint) :level :unfinished))

(defn- unknown-keys [path m known]
  (keep (fn [k]
          (when (not (contains? known k))
            (problem (conj path k) "is not a key the declaration reads"
                     (if-let [n (nearest known k)]
                       (str "did you mean " n "?")
                       (str "known keys: " (pr-str (vec (sort known))))))))
        (if (map? m) (keys m) [])))

(defn- type-problems
  "What is wrong with wire type declaration `t` at `path`."
  [types path t depth]
  (cond
    (< 8 depth) []
    (contains? #{:bool :exact} t) []
    (keyword? t)
    (if (contains? types t)
      []
      [(problem path (str "names the wire type " t ", which :wire does not declare")
                (if-let [n (nearest (keys types) t)]
                  (str "did you mean " n "?")
                  (str "declared: " (pr-str (vec (sort (keys types)))) ", built in: :bool :exact")))])
    (not (vector? t)) [(problem path (str (pr-str t) " is not a wire type") "a type is :bool, :exact, a declared name or one of [:text min max] [:int min max] [:one-of …] [:list max T] [:record {…}]")]
    :else
    (let [k (first t) n (count t)]
      (cond
        (contains? #{:text :int} k)
        (if (and (= 3 n) (int? (nth t 1)) (int? (nth t 2)) (<= (nth t 1) (nth t 2)))
          []
          [(problem path (str (pr-str t) " is not a bounded " (name k)) (str "write " (get wire/tags k) " with min <= max"))])
        (= k :one-of)
        (if (and (< 1 n) (every? keyword? (rest t)))
          []
          [(problem path (str (pr-str t) " lists no keywords") (str "write " (get wire/tags k)))])
        (= k :list)
        (if (and (= 3 n) (int? (nth t 1)) (<= 0 (nth t 1)))
          (type-problems types (conj path 2) (nth t 2) (inc depth))
          [(problem path (str (pr-str t) " is not a bounded list") (str "write " (get wire/tags k)))])
        (= k :record)
        (if (and (= 2 n) (map? (nth t 1)) (every? keyword? (keys (nth t 1))))
          (mapcat (fn [f] (type-problems types (conj path f) (get (nth t 1) f) (inc depth))) (keys (nth t 1)))
          [(problem path (str (pr-str t) " is not a record") (str "write " (get wire/tags k) " with keyword keys"))])
        :else
        [(problem path (str k " is not a wire tag")
                  (if-let [near (nearest (keys wire/tags) k)]
                    (str "did you mean " near "?")
                    (str "tags: " (pr-str (vec (sort (keys wire/tags)))))))]))))

(defn- role-problems
  "A role that must be a function and is not."
  [path fns k required?]
  (let [f (get fns k)]
    (cond
      (and (nil? f) required?) [(problem (conj path k) "is missing" nil)]
      (and (some? f) (not (fn? f))) [(problem (conj path k) (str "must be a function, got " (pr-str f)) nil)]
      :else [])))

(defn- intent-problems [decl fns types arities op]
  (let [path [:intents op]
        d (get-in decl path)
        f (get-in fns path)
        history? (some? (get-in decl [:server :history]))]
    (if (not (map? d))
      [(problem path "must be a map of roles" "at least {:params {…} :apply f}")]
      (concat
        (unknown-keys path d intent-keys)
        (when (and history? (contains? #{:undo :redo} op))
          [(problem path "is built in when the app keeps :history" "name the intent something else")])
        (cond
          (not (contains? d :params)) [(problem (conj path :params) "is missing" "write :params {} for an intent with no arguments")]
          (not (and (map? (:params d)) (every? keyword? (keys (:params d)))))
          [(problem (conj path :params) "must be a map of keyword → wire type" nil)]
          :else (mapcat (fn [k] (type-problems types (conj path :params k) (get (:params d) k) 0)) (keys (:params d))))
        (role-problems path f :apply true)
        (mapcat (fn [k] (role-problems path f k false)) [:check :agrees? :allow :guard :says])
        (cond
          (= :apply (:predict d))
          (when (= 3 (get arities op 2))
            [(problem (conj path :predict) ":predict :apply needs an :apply of two arguments" "a prediction is (fn [board args]); it cannot know the person")])
          :else (role-problems path f :predict false))))))

(defn- structure-problems
  "Everything wrong with a declaration that can be seen without running it.
   A part that is not written yet is `:level :unfinished`: the app can be
   declared and inspected, and cannot be started."
  [decl fns arities]
  (if (not (map? decl))
    [(problem [] "a declaration is a map" "{:wire {…} :server {…} :client {…} :intents {…}}")]
    (let [types (if (map? (:wire decl)) (:wire decl) {})
          snapshot (get-in decl [:server :snapshot])]
      (vec
        (concat
          (unknown-keys [] decl top-keys)
          (cond
            (not (contains? decl :wire)) [(unfinished [:wire] "is missing" "the named wire types, at least the board's")]
            (not (map? (:wire decl))) [(problem [:wire] "must be a map of name → wire type" nil)]
            :else (mapcat (fn [k] (type-problems types [:wire k] (get types k) 0)) (keys types)))
          (if (not (map? (:server decl)))
            [(unfinished [:server] "is missing" "{:init f :snapshot :type}")]
            (concat
              (unknown-keys [:server] (:server decl) server-keys)
              (if (nil? (:init (:server fns)))
                [(unfinished [:server :init] "is missing" "(fn []) answering the first state")]
                (role-problems [:server] (:server fns) :init true))
              (role-problems [:server] (:server fns) :people false)
              (role-problems [:server] (:server fns) :undo-allow false)
              (cond
                (nil? snapshot) [(unfinished [:server :snapshot] "is missing" "the wire type the state is projected onto")]
                :else
                (let [ps (type-problems types [:server :snapshot] snapshot 0)
                      t (wire/spec-type types snapshot)]
                  (if (and (empty? ps) (not (and (vector? t) (= :record (first t)))))
                    [(problem [:server :snapshot] "must be a record type" "the board is a map: declare it [:record {…}]")]
                    ps)))
              (let [h (get-in decl [:server :history])]
                (when (and (some? h) (not (and (int? h) (< 0 h))))
                  [(problem [:server :history] "must be a positive number of undo steps" nil)]))))
          (when (contains? decl :client)
            (if (not (map? (:client decl)))
              [(problem [:client] "must be a map" "{:view f}")]
              (concat
                (unknown-keys [:client] (:client decl) client-keys)
                (mapcat (fn [k] (role-problems [:client] (:client fns) k false)) [:init :view :on]))))
          (cond
            (not (map? (:intents decl))) [(problem [:intents] "is missing" "a map of intent name → roles")]
            (empty? (:intents decl)) [(problem [:intents] "declares no intent" "nothing could ever change the board")]
            :else (mapcat (fn [op] (intent-problems decl fns types arities op)) (keys (:intents decl)))))))))

(defn problem-line [p]
  (str "  " (if (empty? (:path p)) "the declaration" (pr-str (:path p))) " " (:problem p)
       (when (some? (:hint p)) (str " — " (:hint p)))))

;; ── the app value ────────────────────────────────────────────────────────────

(defonce ^:private registry (atom {}))

(defn apply-arity
  "2, or 3 when a function with these argument lists receives the person."
  [arglists]
  (if (some #(= 3 (count %)) arglists) 3 2))

(defn- resolve-intent
  "An intent's roles as functions, with `:predict :apply` resolved and the
   arity of :apply recorded (3 to receive the person)."
  [decl-roles roles arity]
  (cond-> (assoc roles :apply-arity arity)
    (= :apply (:predict decl-roles)) (assoc :predict (:apply roles))))

(defn app
  "The app value: the declaration as data, its contract and digest, and the
   roles resolved to functions (`fns` is `decl` evaluated). `apply-arities`
   maps each intent to its :apply's arity (2, or 3 to receive the person).
   Raises, naming every problem, when the declaration is wrong. A declaration
   that is only unfinished (no :server yet) is accepted: see `doctor`."
  ([app-name decl fns] (app app-name decl fns {}))
  ([app-name decl fns apply-arities]
   (let [found (structure-problems decl fns apply-arities)
         problems (filterv #(= :error (:level %)) found)]
     (when (seq problems)
       (throw (ex-info (str "ui.split: " app-name " cannot be declared:\n"
                            (apply str (interpose "\n" (map problem-line problems))))
                       {:app app-name :problems problems})))
     (let [c (contract app-name decl)]
       {:name app-name :decl decl :contract c :digest (digest c)
        :unfinished (filterv #(= :unfinished (:level %)) found)
        :server (get fns :server) :client (get fns :client)
        :intents (reduce (fn [m op] (assoc m op (resolve-intent (get-in decl [:intents op]) (get-in fns [:intents op])
                                                               (get apply-arities op 2))))
                         {} (keys (get fns :intents)))}))))

(defn register!
  "Remember app value `a` under its name (see `apps`) and answer it."
  [a]
  (swap! registry assoc (:name a) a)
  a)

(defmacro defapp
  "Declare a split app: `(defapp name {:wire … :server … :client … :intents
   …})` defines `name` as the app value. The head of this namespace says what
   each part means; `(ui.split/show name)` prints what was understood. Run it
   with `(ui.split/run! name)`. `ui/defapp` is this macro."
  [app-name decl]
  (let [arities (reduce (fn [m [op intent]]
                          (let [f (:apply intent)]
                            (assoc m op
                              (cond
                                (symbol? f) `(ui.split/apply-arity (:arglists (meta (var ~f))))
                                (and (seq? f) (vector? (second f))) (apply-arity [(second f)])
                                :else 2))))
                        {} (if (map? decl) (:intents decl) {}))]
    `(def ~app-name (ui.split/register! (ui.split/app ~(str app-name) '~decl ~decl ~arities)))))

(defn apps
  "Every split app declared in this process, by name."
  []
  @registry)

;; ── reading an app ───────────────────────────────────────────────────────────

(defn describe
  "The app as a table of data: its board, its intents with their parameters
   and which roles each declares, and what it keeps."
  [a]
  (let [decl (:decl a)]
    {:name (:name a)
     :digest (:digest a)
     :board (get-in decl [:server :snapshot])
     :wire (:wire decl)
     :people? (some? (get-in decl [:server :people]))
     :history (authority/history-size a)
     :view? (some? (get-in a [:client :view]))
     :intents (mapv (fn [op]
                      (let [d (get-in decl [:intents op])]
                        {:op op
                         :params (or (:params d) {})
                         :roles (vec (sort (remove #{:params} (keys d))))
                         :predicts? (contains? d :predict)}))
                    (sort (keys (:intents decl))))}))

(defn show
  "Print what `describe` answers, for a person."
  [a]
  (let [d (describe a)]
    (println (str (:name d) "  " (ec.str/subs (:digest d) 0 12) "…"))
    (println (str "  board    " (pr-str (:board d)) " = " (pr-str (get (:wire d) (:board d) (:board d)))))
    (println (str "  keeps    " (if (:people? d) "a roster (sign-in required)" "no roster")
                  ", " (if (< 0 (:history d)) (str (:history d) " undo steps") "no history")))
    (println "  intents")
    (doseq [i (:intents d)]
      (println (str "    " (:op i) " " (pr-str (:params i))
                    "   " (apply str (interpose " " (map name (:roles i))))
                    (when (not (:predicts? i)) "   (no prediction: shown when confirmed)"))))
    nil))

(defn doctor
  "What is wrong or worth knowing about app `a`, as `{:level :path :problem
   :hint}` maps; empty when all is well. `:level :error` will not work;
   `:level :unfinished` is not written yet, so the app cannot start;
   `:level :advice` works and could be better. Beyond what `defapp` already
   refuses, it runs the app's :init and checks the board it gives, and names
   intents that will feel slow (no :predict) or refuse nothing early (no
   :check)."
  [a]
  (let [init (if (seq (:unfinished a))
               (:unfinished a)
               (try (authority/initial a) nil
                    (catch e [(problem [:server :init] (str "does not give a board: " (ex-message e)) nil)])))
        decl (:decl a)]
    (vec
      (concat
        init
        (when (nil? (get-in a [:client :view]))
          [(advice [:client :view] "is missing" "the app decides but has no screen; `run!` needs (fn [board local sync])")])
        (mapcat (fn [op]
                  (let [d (get-in decl [:intents op])]
                    (concat
                      (when (not (contains? d :predict))
                        [(advice [:intents op :predict] "is not declared"
                                  "the change shows only once the authority confirms; add :predict (or :predict :apply)")])
                      (when (not (contains? d :check))
                        [(advice [:intents op :check] "is not declared"
                                  "nothing is refused before :apply; add (fn [board args]) answering nil or a reason")]))))
                (sort (keys (:intents decl))))))))

;; ── deciding without a process ───────────────────────────────────────────────

(defn proposal
  "A proposal for intent `op` against world `w`, as a seat would send it.
   `opts`: `:as` (a person's id), `:nonce`, `:revision` (to propose against an
   older revision on purpose)."
  ([a w op args] (proposal a w op args {}))
  ([a w op args opts]
   (let [n (inc (:revision w))]
     {:request n :revision (get opts :revision (:revision w)) :digest (:digest a)
      :nonce (get opts :nonce (str "play:" n ":" (count (:seen w))))
      :actor (:as opts) :op op :args (or args {})})))

(defn play
  "Decide a script of intents, purely, from the app's first world (or
   `:world`). Each step is `[op args]` or `[op args {:as person-id}]`.

     (play groceries [[:tick {:id 1 :got true}] [:tick {:id 1 :got true}]])
     ⇒ {:revision 1 :board {…}
        :steps [{:op :tick :ok true :revision 1 :says \"tick\"}
                {:op :tick :ok false :reason :already-so}]}

   `:world` in the answer continues the play: `(play a more {:world w})`."
  ([a steps] (play a steps {}))
  ([a steps opts]
   (let [r (reduce (fn [acc step]
                     (let [w (:world acc)
                           op (first step)
                           p (proposal a w op (nth step 1 nil) (or (nth step 2 nil) {}))
                           [w2 result _ commit] (authority/propose a w p)]
                       {:world w2
                        :steps (conj (:steps acc)
                                     (cond-> {:op op :ok (:ok result)}
                                       (:ok result) (assoc :revision (:revision result) :says (:says (:entry commit)))
                                       (not (:ok result)) (assoc :reason (:reason result))
                                       (some? (:detail result)) (assoc :detail (:detail result))))}))
                   {:world (or (:world opts) (authority/initial a)) :steps []}
                   steps)
         w (:world r)]
     {:revision (:revision w) :board (wire/board (:contract a) (:state w)) :steps (:steps r) :world w})))

(defn why
  "Which gate intent `op` stops at, and why, without changing anything:

     (why groceries :tick {:id 99 :got true})
     ⇒ {:ok false :reason :no-such-item
        :steps [{:gate :digest :passed true} … {:gate :check :passed false :reason :no-such-item}]}

   `opts`: `:world` (default: the app's first world; `(:world (play …))` to
   ask about a later one), `:as`, `:revision`."
  ([a op args] (why a op args {}))
  ([a op args opts]
   (let [w (or (:world opts) (authority/initial a))]
     (authority/why a w (proposal a w op args opts)))))

(defn reason-text
  "What a refusal means, in words: the app's own wording (`texts`, a map of
   reason → text), then the built-in reasons, then the reason's name."
  ([reason] (reason-text reason {}))
  ([reason texts]
   (or (get texts reason)
       (get authority/reasons reason)
       (cond (keyword? reason) (ec.str/replace (name reason) "-" " ")
             (nil? reason) ""
             :else (str reason)))))

;; ── a running app: the authority, its log, and who is listening ──────────────

(defn start!
  "Start app `a`'s authority and answer the HOST: `{:app :authority :latest
   :seats …}`. `opts`: `:data` (a directory: an app that keeps :history
   records every commit in <data>/<name>.fjall and decides them again at the
   next start), `:name` (the log's name; default the app's).

   Seats join a host with `seat!`; `stop!` ends it."
  ([a] (start! a {}))
  ([a opts]
   (let [stem (or (:name opts) (:name a))
         log (when (and (some? (:data opts)) (< 0 (authority/history-size a)))
               (require 'ui.internal.split.persistence)
               ((ec.ns/fetch "ui.internal.split.persistence" "open") (str (:data opts) "/" stem ".fjall") stem))
         replay (if (nil? log) [] ((ec.ns/fetch "ui.internal.split.persistence" "proposals") log (:digest a)))
         auth (authority/start a {:replay replay
                                  :commit! (when (some? log)
                                             (let [append! (ec.ns/fetch "ui.internal.split.persistence" "append!")]
                                               (fn [commit] (append! log commit))))})
         latest (atom (authority/ask auth :current))
         seats (atom {})
         ;; one listener for the whole host: it keeps `latest` and tells every
         ;; seat, so a seat never misses a commit made from another one
         bridge (spawn (fn []
                         (loop []
                           (receive
                             [:split/snapshot v]
                             (do (reset! latest (select-keys v [:revision :board :recent :history :op]))
                                 (doseq [[_ notify] @seats] (try (notify v) (catch _ nil)))
                                 (recur))
                             [:split/stop] :stopped))))]
     (ec.system.process/send auth [:subscribe bridge])
     {:app a :authority auth :latest latest :seats seats :bridge bridge :log log :replayed (count replay)})))

(defn stop!
  "Stop a host started with `start!`."
  [host]
  (ec.system.process/send (:bridge host) [:split/stop])
  (let [r (authority/ask (:authority host) :stop)]
    (when (some? (:log host)) ((ec.ns/fetch "ui.internal.split.persistence" "close") (:log host)))
    r))

(defn- tab-id []
  (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6)))

(defn- drive
  "Step seat `s` with `input`, carrying out every proposal against the
   host's authority until none is left."
  [host me s input]
  (let [a (:app host)]
    (loop [[s fx] (seat/step a s input)]
      (if-let [p (first (seat/proposals fx))]
        (let [r (authority/ask (:authority host) :intent
                               (assoc p :actor (:id me) :tab (:tab (:sync s))))]
          (recur (seat/step a s (if (map? r) [:result r] [:unreachable (:request p)]))))
        s))))

(defn- caught-up
  "Seat `s` holding the host's latest confirmed board."
  [host s]
  (first (seat/step (:app host) s [:snapshot @(:latest host)])))

(defn seat!
  "A seat at `host`, as a `ui` application: `{:state-atom :view :on-event
   :tab}`. Hand it to `ui/run!` (`run!` does), or drive it yourself:

     (def s (seat! host {:as \"ada\"}))
     ((:on-event s) @(:state-atom s) [:intent :tick {:id 1 :got true}])

   `opts`: `:as` (a person's id, for an app with a roster), `:tab`."
  ([host] (seat! host {}))
  ([host opts]
   (let [a (:app host)
         tab (or (:tab opts) (tab-id))
         me (when (some? (:as opts)) (authority/person a (:as opts)))
         hello (assoc (authority/ask (:authority host) :current)
                      :digest (:digest a) :tab tab :me me)
         state (atom (seat/open a hello))
         on-event (fn [s ev]
                    (let [s (if (= :down (:link (:sync s))) (drive host me s [:online]) s)]
                      (caught-up host (drive host me (caught-up host s) [:event ev]))))]
     (swap! (:seats host) assoc tab (fn [_] (swap! state (fn [s] (caught-up host s)))))
     {:tab tab :me me :state-atom state
      :title (:name a)
      :view (fn [s] (seat/view a s))
      :on-event on-event
      :leave! (fn [] (swap! (:seats host) dissoc tab) :left)})))

(defn seat
  "A seat with its own in-process authority, for a REPL or a test: no
   server, no surface. Answers `{:host :seat}`; `act!` plays events on it.

     (def s (split/seat groceries))
     (split/act! s [:intent :tick {:id 1 :got true}])
     (split/board s)   (split/trace s)"
  ([a] (seat a {}))
  ([a opts]
   (let [host (start! a opts)]
     {:host host :seat (seat! host opts)})))

(defn act!
  "Play UI events on a seat from `seat` (or `seat!`), as its surface would.
   Answers the seat's state after the last one."
  [s & events]
  (let [st (or (:seat s) s)]
    (doseq [ev events]
      (reset! (:state-atom st) ((:on-event st) @(:state-atom st) ev)))
    @(:state-atom st)))

(defn- seat-state [s]
  (cond
    (contains? s :sync) s
    (contains? s :seat) @(:state-atom (:seat s))
    (contains? s :state-atom) @(:state-atom s)
    :else s))

(defn board
  "The board a seat shows now (predictions included)."
  [s]
  (let [st (seat-state s)
        a (:app (or (:host s) {}))]
    (if (some? a) (seat/shown a st) (:board st))))

(defn trace
  "What happened to a seat's intents, oldest first: each step it took
   (`:proposed`, `:confirmed`, `:rebased`, `:server-refused`, `:diverged` …)."
  [s]
  (:trace (seat-state s)))

(defn note-text
  "The seat's last note as a sentence, or nil: what to tell the person. `texts`
   words the app's own refusal reasons, and `:adjusted` what to say when the
   authority kept something other than the prediction."
  ([sync] (note-text sync {}))
  ([sync texts]
   (when-let [n (:note sync)]
     (case (:where n)
       :adjusted (or (get texts :adjusted) "The app decided that differently than shown; this is what it kept.")
       :link "Offline: your changes are kept and will be sent when you are back."
       :client (str "Not done: " (reason-text (:reason n) texts) ".")
       :server (str "Refused: " (reason-text (:reason n) texts) ".")
       nil))))

(defn sync-text
  "The state of the conversation with the authority, as a short label: what a
   status line says."
  [sync]
  (let [n (count (:pending sync))]
    (cond
      (some? (:asof sync)) (str "Viewing revision " (:asof sync))
      (and (= :down (:link sync)) (< 0 n)) (str "Offline · " n " change" (if (= 1 n) "" "s") " waiting")
      (= :down (:link sync)) "Offline · changes will wait"
      (< 0 n) (str "Saving " n "…")
      :else "All changes saved")))

(defn pending?
  "Is something about `args-key` = `value` still unconfirmed? For marking a
   row \"saving\": `(pending? sync :id (:id item))`."
  [sync args-key value]
  (some? (some (fn [p] (when (= value (get (:args p) args-key)) p)) (:pending sync))))

;; ── on a surface ─────────────────────────────────────────────────────────────

(defn run!
  "Run app `a` on a surface, with its own authority.

     (run! groceries)                                 ; the terminal
     (run! groceries {:target :web :port 4040})       ; every tab its own seat
     (run! groceries {:target :gui :as \"ada\"})

   `opts`: everything `ui/run!` takes (`:target :targets :theme :repl-port
   :port :host :non-blocking`), plus `:as` (who is seated, for an app with a
   roster), `:data` (see `start!`) and `:host` … a host already started with
   `start!`, as `:split/host`, to seat a second surface at the same app."
  ([a] (run! a {}))
  ([a opts]
   (when (nil? (get-in a [:client :view]))
     (throw (ex-info (str "ui.split: " (:name a) " declares no :client :view; there is nothing to show") {:app (:name a)})))
   (require 'ui.render.portable)
   (let [host (or (:split/host opts) (start! a opts))
         spec (fn [] (dissoc (seat! host opts) :leave! :me :tab))
         ;; on the web a page may send only what its seat's view offers:
         ;; no code evaluation, and each tab is its own seat
         run-opts (merge {:web-clicks :offered :web-inputs true}
                         (assoc (dissoc opts :split/host :as :data :name) :new-view spec))]
     ((ec.ns/fetch "ui.render.portable" "run!") (spec) run-opts))))

(defn serve
  "Serve `apps` (one app, or a vector of them or of `[stem app]`) as JSON and
   an event stream, for clients that are not `ui` surfaces: a script, a test,
   a page with its own compiled half. `opts`: `:port` (0 picks a free one),
   `:host`, `:hosts`, `:data`, `:statics`, `:index`. Answers `{:port :url
   :mounts :server}`; the routes and guarantees are at the head of
   ui.internal.split.web."
  ([apps] (serve apps {}))
  ([apps opts]
   (require 'ui.internal.split.web)
   ((ec.ns/fetch "ui.internal.split.web" "serve") apps opts)))

(defn stop-serving
  "Stop what `serve` started: the server, each authority and each log."
  [served]
  ((ec.ns/fetch "ui.internal.split.web" "stop") served))

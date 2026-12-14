; datom/query/domain.bl — one declaration of what the data means, what may write it,
; and how it lives. The schema, the intents and every screen are read from it.
;
; ── Why ───────────────────────────────────────────────────────────────
;
; A datom schema says what a value IS (a string, a long, one or many). It
; does not say what it MEANS: that this string names the task, that this one
; refers to a person, that a priority lies between 0 and 100, that a task
; ends when it is done. Nor does it say what may change a value. Those facts
; decide every screen, so until now each screen restated them by hand, and the
; intents that write the values parsed and clamped by hand as well.
;
; A domain holds them once:
;
;   (defdomain work
;     {:entities
;      {:task {:id       {:type :string :key true}
;              :title    {:type :string :means :name :length [1 120]}
;              :owner    {:ref :person :means :person}
;              :priority {:type :long :means :measure :range [0 100]}
;              :done     {:type :boolean :means :state :lifecycle :progress}}}
;      :lifecycles {:progress {:states [:open :done] :terminal [:done]
;                              :moves {:finish [:open :done] :reopen [:done :open]}}}
;      :intents {:prioritise {:params {:id :task/id :value :task/priority}
;                             :writes [:task/priority]}
;                :finish     {:params {:id :task/id} :moves [:progress :finish]}}})
;
; and from that value:
;
;   (schema work)       the attribute maps datom/connect takes
;   (performers work)   live.app's :intents, each checked against the
;                       attributes it names before it writes, none hand-written
;   (entities work db :task)  every task as a map
;   ui.internal.projection          every screen
;
; A parameter names an ATTRIBUTE (:value :task/priority), not a repeated
; type, so a control's range, the server's check and the stored value can
; never disagree.
;
; ── Kinds of intent ──────────────────────────────────────────────────
;
;   :writes [attr]       set an attribute of one entity to a given value
;   :adjusts [attr]      change a number by a bounded step (:by [:int -1 1])
;   :moves [lc move]     take a lifecycle from one state to the next
;   :creates entity      add one, from the parameters, the rest defaulted
;
; An intent may also give :apply (fn [conn params who] → tx | {:refused why})
; to do more than these four; its parameters are still checked first.
;
; ── Keys an attribute may carry ──────────────────────────────────────
;
;   :type :key :ref :means :label :doc :order :default (a value, or :now)
;   :range [lo hi]  :length [lo hi]  :choices [v | [v label] …]
;   :lifecycle name           the attribute is that lifecycle's state
;   :means :tags              a set of words (stored many-valued); a :writes
;                             intent on it takes the whole new set, as a
;                             vector or "a,b", or only what changed: "+a,-b"
;                             adds a and takes b out, so two people changing
;                             one set at once both land. Each word is checked
;                             against its :choices or :length; the difference
;                             is written
;   :while [state …]          a deadline that only holds in those states
;
;; ── In the store ────────────────────────────────────────────────────
;
; A reference is a datom ref; intents and screens name its target by key.
; (install! dom conn) writes the domain into the store beside the schema:
; each attribute's meaning on the attribute's own entity, the lifecycles and
; the intents as entities of their own. (read-domain db) rebuilds the domain
; from those datoms alone, so meaning survives a reopen and a query can ask
; "every attribute that means a person". Functions an intent carries (:apply,
; :also) are code, not data, and are not stored.
;
; Every intent's transaction is annotated with :tx/intent and :tx/by, so an
; entity's history says what changed, when, by which intent and for whom;
; and the last change a person made can be undone.

(ns datom.query.domain
  (:require [datom]))

;; ── reading a declaration ───────────────────────────────────────────

(def meanings
  "What an attribute can mean. Small on purpose: each one has an answer in
   every job ui.internal.projection knows."
  [:key :name :person :ref :measure :quantity :amount :choice :state :moment :deadline :prose :tags :text])

(def store-types
  {:string :db.type/string :long :db.type/long :boolean :db.type/boolean
   :keyword :db.type/keyword :instant :db.type/instant :ref :db.type/ref})

(defn- humanise [k]
  (let [s (String/replace (name k) "-" " ")]
    (if (= "" s) s (str (String/upcase (subs s 0 1)) (subs s 1 (count s))))))

(defn- choice-pairs
  "[:a :b] or [[:a \"A\"] …] → [[:a \"A\"] …]."
  [cs]
  (into [] (map (fn [c] (if (vector? c) c [c (humanise c)])) cs)))

(defn- guess-meaning
  "The meaning an attribute has when it does not say."
  [a]
  (cond (get a :key) :key
        (some? (get a :ref)) :ref
        (some? (get a :lifecycle)) :state
        (some? (get a :choices)) :choice
        (some? (get a :range)) :measure
        (= :instant (get a :type)) :moment
        :else :text))

(defn- normalise-attr [ent k a order]
  (let [a (if (some? (get a :ref)) (assoc a :type :ref) a)
        a (if (some? (get a :choices)) (assoc a :choices (choice-pairs (get a :choices)) :type (get a :type :keyword)) a)]
    (merge a {:ident (keyword (name ent) (name k))
              :entity ent
              :field k
              :order order
              :means (get a :means (guess-meaning a))
              :label (get a :label (humanise k))})))

(defn- normalise-entity [ent attrs]
  (let [ks (keys attrs)
        ;; declaration order is the order of the map as written; a map
        ;; literal of more than eight keys loses it, so :order may be given
        ordered (sort-by (fn [k] (get (get attrs k) :order 0)) ks)]
    (into [] (map-indexed (fn [i k] (normalise-attr ent k (get attrs k) i)) ordered))))

(defn- fail! [what data] (throw (ex-info (str "defdomain: " what) data)))

(defn domain
  "Check a declaration and return the domain value every reader uses.
   Refuses, with the reason, a reference to an entity that does not exist,
   a lifecycle attribute with no lifecycle, an intent parameter that names
   no attribute, or a move that is not declared."
  [nm decl]
  (let [ents (get decl :entities {})
        entity-order (get decl :order (sort (keys ents)))
        by-entity (reduce (fn [m e] (assoc m e (normalise-entity e (get ents e)))) {} entity-order)
        all (apply concat (map (fn [e] (get by-entity e)) entity-order))
        attrs (reduce (fn [m a] (assoc m (:ident a) a)) {} all)
        lcs (get decl :lifecycles {})
        intents (get decl :intents {})]
    (doseq [a all]
      (when (and (some? (:ref a)) (not (contains? ents (:ref a))))
        (fail! (str (:ident a) " refers to " (:ref a) ", which is not an entity") {:attr (:ident a)}))
      (when (and (some? (:lifecycle a)) (not (contains? lcs (:lifecycle a))))
        (fail! (str (:ident a) " follows lifecycle " (:lifecycle a) ", which is not declared") {:attr (:ident a)})))
    (doseq [e entity-order]
      (when (not (some :key (get by-entity e)))
        (fail! (str e " has no key attribute") {:entity e})))
    (doseq [op (keys intents)]
      (let [it (get intents op)]
        (doseq [p (keys (get it :params {}))]
          (let [t (get (get it :params) p)]
            (when (and (keyword? t) (not (contains? attrs t)))
              (fail! (str op " parameter " p " names " t ", which is not an attribute") {:intent op}))))
        (when (some? (get it :moves))
          (let [lc (nth (get it :moves) 0) mv (nth (get it :moves) 1)]
            (when (nil? (get (get (get lcs lc) :moves {}) mv))
              (fail! (str op " moves " lc " by " mv ", which is not a declared move") {:intent op}))))))
    {:name nm
     :entities entity-order
     :by-entity by-entity
     :attrs attrs
     :lifecycles lcs
     :intents intents
     :labels (get decl :labels {})
     :source (get decl :entities {})}))

(defmacro defdomain
  "Declare a domain: `(defdomain name {:entities … :lifecycles … :intents …})`."
  [nm decl]
  `(def ~nm (domain ~(keyword (name nm)) ~decl)))

(defn merge-domains
  "Several domains as one, for one store: entities, lifecycles and intents
   together. Refuses two intents with one name."
  [nm & ds]
  (let [ops (mapcat (fn [d] (keys (:intents d))) ds)]
    (when (not (= (count ops) (count (distinct ops))))
      (fail! "two domains declare the same intent" {:intents ops}))
    {:name nm
     :entities (into [] (distinct (mapcat :entities ds)))
     :by-entity (apply merge (map :by-entity ds))
     :attrs (apply merge (map :attrs ds))
     :lifecycles (apply merge (map :lifecycles ds))
     :intents (apply merge (map :intents ds))
     :labels (apply merge (map :labels ds))
     :source (apply merge (map :source ds))}))

;; ── from split's wire types ─────────────────────────────────────────

(defn from-wire
  "An attribute from a split wire type, so a domain can be declared with the
   types an app already states: [:int lo hi] → a long in a range, [:text lo
   hi] → a string of that length, [:one-of …] → choices, :bool → a boolean."
  [t]
  (cond (= t :bool) {:type :boolean}
        (and (vector? t) (= :int (first t))) {:type :long :range [(nth t 1) (nth t 2)]}
        (and (vector? t) (= :text (first t))) {:type :string :length [(nth t 1) (nth t 2)]}
        (and (vector? t) (= :one-of (first t))) {:type :keyword :choices (into [] (rest t))}
        :else (fail! (str "no attribute for wire type " (pr-str t)) {:type t})))

;; ── questions a reader asks ─────────────────────────────────────────

(defn attr [dom ident] (get (:attrs dom) ident))
(defn attrs [dom ent] (get (:by-entity dom) ent []))
(defn key-attr [dom ent] (first (filter :key (attrs dom ent))))
(defn name-attr [dom ent] (first (filter (fn [a] (= :name (:means a))) (attrs dom ent))))
(defn state-attr [dom ent] (first (filter (fn [a] (some? (:lifecycle a))) (attrs dom ent))))

(defn label
  "What an entity is called, one and many: {:one \"Task\" :many \"Tasks\"}."
  [dom ent]
  (get (:labels dom) ent {:one (humanise ent) :many (str (humanise ent) "s")}))

(defn lifecycle [dom a] (get (:lifecycles dom) (:lifecycle a)))

(defn state-of
  "The lifecycle state a stored value stands for. A yes-or-no attribute
   stands for the first state when false and the second when true."
  [dom a v]
  (let [lc (lifecycle dom a)]
    (if (= :boolean (:type a))
      (if (= true v) (nth (:states lc) 1) (nth (:states lc) 0))
      v)))

(defn value-of-state [dom a s]
  (let [lc (lifecycle dom a)]
    (if (= :boolean (:type a)) (= s (nth (:states lc) 1)) s)))

(defn terminal? [dom a s] (contains? (set (:terminal (lifecycle dom a) [])) s))

(defn moves-from
  "The moves a lifecycle allows from state `s`, as [op move from to], in the
   order the intents declare them. The first is the primary next move."
  [dom a s]
  (let [lc-name (:lifecycle a) lc (lifecycle dom a)]
    (into []
      (filter some?
        (map (fn [op]
               (let [it (get (:intents dom) op) mv (get it :moves)]
                 (when (and (some? mv) (= lc-name (nth mv 0)))
                   (let [ft (get (:moves lc) (nth mv 1))]
                     (when (= s (nth ft 0)) [op (nth mv 1) (nth ft 0) (nth ft 1)])))))
             (sort-by (fn [op] (get (get (:intents dom) op) :rank 0)) (keys (:intents dom))))))))

(defn writer
  "How an attribute may be changed, or nil if nothing may change it:
   {:op :how (:writes :adjusts :moves) :param :intent}."
  [dom ident]
  (let [a (attr dom ident)]
    (first
      (filter some?
        (map (fn [op]
               (let [it (get (:intents dom) op)]
                 (cond
                   (contains? (set (get it :writes [])) ident) {:op op :how :writes :intent it}
                   (contains? (set (get it :adjusts [])) ident) {:op op :how :adjusts :intent it}
                   (and (some? (get it :moves)) (= (:lifecycle a) (nth (get it :moves) 0))) {:op op :how :moves :intent it}
                   :else nil)))
             (sort (keys (:intents dom))))))))

(defn creator [dom ent]
  (first (filter (fn [op] (= ent (get (get (:intents dom) op) :creates))) (sort (keys (:intents dom))))))

;; ── the store ───────────────────────────────────────────────────────

(def meta-schema
  "The attributes a domain is written into the store with."
  [{:db/ident :attr/means :db/valueType :db.type/keyword}
   {:db/ident :attr/entity :db/valueType :db.type/keyword}
   {:db/ident :attr/ref :db/valueType :db.type/keyword}
   {:db/ident :attr/declared :db/valueType :db.type/term :db/doc "the attribute as declared, functions removed"}
   {:db/ident :lifecycle/name :db/valueType :db.type/keyword :db/unique :db.unique/identity}
   {:db/ident :lifecycle/spec :db/valueType :db.type/term}
   {:db/ident :intent/op :db/valueType :db.type/keyword :db/unique :db.unique/identity}
   {:db/ident :intent/spec :db/valueType :db.type/term}
   {:db/ident :domain/entity :db/valueType :db.type/keyword :db/unique :db.unique/identity}
   {:db/ident :domain/order :db/valueType :db.type/long}
   {:db/ident :domain/label :db/valueType :db.type/term}
   {:db/ident :tx/intent :db/valueType :db.type/keyword :db/doc "the intent that made this transaction"}
   {:db/ident :tx/by :db/valueType :db.type/string :db/doc "on whose behalf"}
   {:db/ident :tx/says :db/valueType :db.type/string :db/doc "what the change was, in words"}
   {:db/ident :tx/undoes :db/valueType :db.type/long :db/doc "the transaction this one took back"}
   {:db/ident :seen/id :db/valueType :db.type/string :db/unique :db.unique/identity
    :db/doc "one reader's mark on one thing (who|ent/key), or on everything (who|*)"}
   {:db/ident :seen/t :db/valueType :db.type/long :db/doc "the last change the reader has seen there"}
   {:db/ident :seen/until :db/valueType :db.type/long :db/doc "put off until this instant (ms); 0 when not"}])

(defn schema
  "The attribute maps datom/connect takes: the domain's, then the ones it is
   stored with."
  [dom]
  (into []
    (concat
      (map (fn [a]
             (merge {:db/ident (:ident a)
                     :db/valueType (get store-types (:type a) :db.type/string)}
                    (if (:key a) {:db/unique :db.unique/identity} {})
                    (if (= :tags (:means a)) {:db/cardinality :db.cardinality/many} {})
                    (if (some? (:doc a)) {:db/doc (:doc a)} {})))
           (vals (:attrs dom)))
      meta-schema)))

(defn- storable
  "A declaration as data: functions are code, and are left out."
  [m]
  (into {} (filter (fn [kv] (not (fn? (nth kv 1)))) (seq m))))

(defn- ident-eid [db ident]
  (first (first (datom/q [:find '?e :in '$ '?i :where ['?e :db/ident '?i]] db ident))))

(defn install!
  "Write the domain into the store beside its schema. Returns conn."
  [dom conn]
  (let [db (datom/db conn)]
    (datom/transact! conn
      (into []
        (concat
          (map (fn [a] (merge {:db/id (ident-eid db (:ident a)) :attr/means (:means a) :attr/entity (:entity a)
                               :attr/declared (storable (get (get (:source dom) (:entity a)) (:field a)))}
                              (if (some? (:ref a)) {:attr/ref (:ref a)} {})))
               (vals (:attrs dom)))
          (map-indexed (fn [i lc] {:db/id (- -1 i) :lifecycle/name lc :lifecycle/spec (get (:lifecycles dom) lc)})
                       (keys (:lifecycles dom)))
          (map-indexed (fn [i op] {:db/id (- -1000 i) :intent/op op :intent/spec (storable (get (:intents dom) op))})
                       (keys (:intents dom)))
          (map-indexed (fn [i e] {:db/id (- -2000 i) :domain/entity e :domain/order i :domain/label (label dom e)})
                       (:entities dom)))))
    conn))

(defn connect!
  "A store for the domain: its schema, and the domain written into it."
  [dom]
  (install! dom (datom/connect (schema dom))))

(defn read-domain
  "The domain, rebuilt from the store alone."
  [db nm]
  (let [ents (map first (sort-by (fn [r] (nth r 1))
                                 (datom/q '[:find ?e ?o :where [?d :domain/entity ?e] [?d :domain/order ?o]] db)))
        decls (datom/q '[:find ?i ?ent ?decl :where [?a :attr/entity ?ent] [?a :db/ident ?i] [?a :attr/declared ?decl]] db)]
    (domain nm {:order ents
                :entities (reduce (fn [m r] (assoc-in m [(nth r 1) (keyword (name (nth r 0)))] (nth r 2))) {} decls)
                :lifecycles (into {} (map (fn [r] [(nth r 0) (nth r 1)])
                                          (datom/q '[:find ?n ?s :where [?l :lifecycle/name ?n] [?l :lifecycle/spec ?s]] db)))
                :intents (into {} (map (fn [r] [(nth r 0) (nth r 1)])
                                       (datom/q '[:find ?o ?s :where [?i :intent/op ?o] [?i :intent/spec ?s]] db)))
                :labels (into {} (map (fn [r] [(nth r 0) (nth r 1)])
                                      (datom/q '[:find ?e ?l :where [?d :domain/entity ?e] [?d :domain/label ?l]] db)))})))

(defn meaning-of
  "Every attribute the store says means `m`, as idents."
  [db m]
  (into [] (sort (map first (datom/q '[:find ?i :in $ ?m :where [?a :attr/means ?m] [?a :db/ident ?i]] db m)))))

(defn eid
  "The entity id of `ent` whose key is `k`, or nil."
  [dom db ent k]
  (let [ka (:ident (key-attr dom ent))]
    (first (first (datom/q [:find '?e :in '$ '?k :where ['?e ka '?k]] db k)))))

(defn- pattern [dom ent]
  (into [] (map (fn [a] (if (some? (:ref a)) {(:ident a) [(:ident (key-attr dom (:ref a)))]} (:ident a)))
                (attrs dom ent))))

(defn- flat
  "A pulled entity with each reference given as its target's key."
  [dom ent m]
  (reduce (fn [m a]
            (let [v (get m (:ident a))]
              (if (and (some? (:ref a)) (map? v))
                (assoc m (:ident a) (get v (:ident (key-attr dom (:ref a)))))
                m)))
          m (attrs dom ent)))

(defn entities
  "Every `ent` as a map of its attributes, references as their targets' keys."
  [dom db ent]
  (let [ka (:ident (key-attr dom ent))
        es (map first (datom/q [:find '?e :where ['?e ka '_]] db))]
    (sort-by (fn [m] (get m ka)) (map (fn [e] (flat dom ent (datom/pull db (pattern dom ent) e))) es))))

(defn entity [dom db ent k]
  (let [e (eid dom db ent k)]
    (if (nil? e) nil (flat dom ent (datom/pull db (pattern dom ent) e)))))

(defn- ref-eid
  "A value as the store keeps it: a reference's key becomes its target's id."
  [dom db a v]
  (if (and (some? (:ref a)) (some? v) (not (int? v))) (eid dom db (:ref a) v) v))

(defn- targets-first
  "The domain's entities, each after every entity it refers to."
  [dom]
  (let [deps (fn [ent] (set (filter (fn [t] (not (= t ent))) (filter some? (map :ref (attrs dom ent))))))]
    (loop [left (:entities dom) done []]
      (if (empty? left) done
        (let [ready (filter (fn [e] (every? (fn [t] (some (fn [x] (= x t)) done)) (deps e))) left)
              ;; a cycle of references cannot be ordered; take the rest as declared
              ready (if (empty? ready) left ready)]
          (recur (filter (fn [e] (not (some (fn [x] (= x e)) ready))) left) (into done ready)))))))

(defn seed!
  "Transact entity maps written with keys for references, each entity after
   the ones it refers to, so every reference finds its target."
  [dom conn maps]
  (doseq [ent (targets-first dom)]
    (let [mine (filter (fn [m] (some (fn [k] (= (name ent) (namespace k))) (keys m))) maps)]
      (when (seq mine)
        (let [db (datom/db conn)]
          (datom/transact! conn
            (into [] (map-indexed (fn [i m]
                                    (reduce (fn [acc k] (assoc acc k (ref-eid dom db (attr dom k) (get m k))))
                                            {:db/id (- -1 i)} (filter (fn [k] (not (= :db/id k))) (keys m))))
                                  mine)))))))
  conn)

(defn- day-words
  "A time as a day and an hour, in UTC: 28 Nov 2026, 18:02 UTC."
  [ms]
  (let [z (+ (quot ms 86400000) 719468)
        era (quot (if (>= z 0) z (- z 146096)) 146097)
        doe (- z (* era 146097))
        yoe (quot (+ (- doe (quot doe 1460)) (quot doe 36524) (- 0 (quot doe 146096))) 365)
        doy (- doe (+ (* 365 yoe) (quot yoe 4) (- 0 (quot yoe 100))))
        mp (quot (+ (* 5 doy) 2) 153)
        d (+ (- doy (quot (+ (* 153 mp) 2) 5)) 1)
        m (if (< mp 10) (+ mp 3) (- mp 9))
        y (+ yoe (* era 400) (if (<= m 2) 1 0))
        mins (quot (mod ms 86400000) 60000)
        two (fn [n] (if (< n 10) (str "0" n) (str n)))]
    (str d " " (nth ["Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec"] (- m 1)) " " y
         ", " (two (quot mins 60)) ":" (two (mod mins 60)) " UTC")))

(defn tag-set
  "A many-valued attribute's value, as pull answers it or as given, as a set."
  [v]
  (cond (nil? v) #{}
        (set? v) v
        (or (vector? v) (seq? v) (list? v)) (set v)
        :else #{v}))

(defn- named-by-key
  "The name of whatever entity of the domain carries key `k`, or nil."
  [dom db k]
  (first (filter some?
           (map (fn [ent]
                  (let [ka (key-attr dom ent) na (name-attr dom ent)]
                    (if (or (nil? ka) (nil? na)) nil
                      (let [e (first (first (datom/q [:find '?e :where ['?e (:ident ka) k]] db)))]
                        (if (nil? e) nil (str (get (datom/pull db [(:ident na)] e) (:ident na))))))))
                (keys (:by-entity dom))))))

(def ^:private ref-mark (Regex/compile! "[@#^]\\[([^\\]\\[]+)\\]"))

(defn- shown-prose
  "Prose as a person reads it in one line: each reference (ui.patterns.forms.edit's
   @[key]) by the name of what it points at, and no longer than a line."
  [dom db v]
  (let [pieces (Regex/split ref-mark (str v))
        found (Regex/scan ref-mark (str v))
        s (apply str (map-indexed (fn [i p] (str p (if (< i (count found))
                                                    (let [k (nth (nth found i) 1)] (or (named-by-key dom db k) k))
                                                    "")))
                                  pieces))]
    (if (> (count s) 80) (str (String/trim (subs s 0 78)) "…") s)))

(defn- shown-value
  "A stored value as a person reads it: a choice's label, a reference's name."
  [dom db a v]
  (cond (nil? v) nil
        (= :prose (:means a)) (str "“" (shown-prose dom db v) "”")
        (= :tags (:means a))
        (let [ws (map (fn [x] (shown-value dom db (dissoc a :means) x)) (sort-by str (tag-set v)))]
          (if (empty? ws) "none" (join ", " ws)))
        (some? (:choices a)) (or (some (fn [c] (if (= (nth c 0) v) (nth c 1) nil)) (:choices a)) (str v))
        (some? (:ref a))
        (let [na (name-attr dom (:ref a))
              m (if (int? v) (datom/pull db [(:ident (or na (key-attr dom (:ref a))))] v) nil)]
          (if (some? m) (str (get m (:ident (or na (key-attr dom (:ref a)))))) (str v)))
        (some? (:lifecycle a)) (humanise (state-of dom a v))
        ;; a time stays a number: how to say it is the screen's business
        (= :instant (:type a)) v
        :else (str v)))

(defn history
  "What happened to one entity, newest first, a row per transaction:
   [{:t :at :intent :by :changes [{:attr :value :was} …]}]. Values are as a
   person reads them."
  [dom db ent k]
  (let [e (eid dom db ent k)]
    (if (nil? e) []
      (let [rows (mapcat (fn [a]
                           (let [chs (datom/changes db e (:ident a))]
                             (filter some?
                               (map (fn [ch]
                                      (when (:added ch)
                                        (let [was (first (filter (fn [x] (and (= (:t x) (:t ch)) (not (:added x)))) chs))]
                                          {:attr a :t (:t ch)
                                           :value (shown-value dom db a (:value ch))
                                           :was (if (some? was) (shown-value dom db a (:value was)) nil)})))
                                    chs))))
                         (filter (fn [a] (not (:key a))) (attrs dom ent)))
            ts (reverse (sort (distinct (map :t rows))))]
        (into []
          (map (fn [t]
                 (let [tx (datom/pull db [:db/txInstant :tx/intent :tx/by] t)]
                   {:t t :at (:db/txInstant tx) :intent (:tx/intent tx) :by (:tx/by tx)
                    :changes (into [] (filter (fn [r] (= t (:t r))) rows))}))
               ts))))))

;; ── checking what an intent was given ───────────────────────────────

(defn- number-of [v]
  (cond (int? v) v
        (and (string? v) (not (nil? (Regex/run (Regex/compile! "^-?[0-9]+$") v)))) (ec.data.codec/parse-integer v)
        :else nil))

(defn- type-of-param [dom t]
  (if (keyword? t) (attr dom t) (from-wire t)))

(defn coerce
  "A parameter's value as its attribute stores it, or {:refused why}."
  [dom a raw]
  (let [lbl (:label a)]
    (cond
      (nil? raw) {:refused (str lbl " is missing.")}

      (some? (:ref a))
      (let [k (str raw)]
        (if (= "" k) {:refused (str lbl " is missing.")} {:ok k :ref (:ref a)}))

      (= :long (:type a))
      (let [n (number-of raw) r (:range a)]
        (cond (nil? n) {:refused (str lbl " must be a whole number.")}
              (and (some? r) (or (< n (nth r 0)) (> n (nth r 1))))
              {:refused (str lbl " must be between " (nth r 0) " and " (nth r 1) ".")}
              :else {:ok n}))

      (= :instant (:type a))
      (let [n (number-of raw)] (if (nil? n) {:refused (str lbl " must be a time.")} {:ok n}))

      (and (some? (:lifecycle a)) (some? (:states a)))
      (let [k (if (keyword? raw) raw (keyword (str raw)))]
        (if (contains? (set (:states a)) k) {:ok k}
            {:refused (str lbl " must be one of " (join ", " (map humanise (:states a))) ".")}))

      (= :boolean (:type a)) {:ok (or (= true raw) (= "true" raw))}

      (= :tags (:means a))
      (let [items (cond (string? raw) (String/split raw ",")
                        (or (vector? raw) (seq? raw) (list? raw) (set? raw)) (vec raw)
                        :else [raw])
            words (distinct (filter (fn [x] (not (= "" x)))
                                    (map (fn [x] (String/trim (if (keyword? x) (name x) (str x)))) items)))
            sign (fn [w] (cond (String/starts_with? w "+") :add (String/starts_with? w "-") :remove :else nil))
            signed (and (seq words) (every? some? (map sign words)))
            bare (fn [w] (if (some? (sign w)) (String/trim (subs w 1)) w))
            ;; each word is one value of the attribute, checked as such
            rs (map (fn [w] (assoc (coerce dom (dissoc a :means) (bare w)) :sign (sign w))) words)
            bad (first (filter (fn [r] (contains? r :refused)) rs))]
        (cond (some? bad) (dissoc bad :sign)
              signed {:ok {:add (into #{} (map :ok (filter (fn [r] (= :add (:sign r))) rs)))
                           :remove (into #{} (map :ok (filter (fn [r] (= :remove (:sign r))) rs)))}}
              :else {:ok (into #{} (map :ok rs))}))

      (some? (:choices a))
      (let [k (if (keyword? raw) raw (keyword (str raw)))]
        (if (some (fn [c] (= k (nth c 0))) (:choices a)) {:ok k}
            {:refused (str lbl " must be one of " (join ", " (map (fn [c] (nth c 1)) (:choices a))) ".")}))

      :else
      (let [s (String/trim (str raw)) n (count s) l (:length a)]
        (cond (and (some? l) (< n (nth l 0)))
              {:refused (if (= 1 (nth l 0)) (str lbl " is missing.") (str lbl " needs at least " (nth l 0) " characters."))}
              (and (some? l) (> n (nth l 1))) {:refused (str lbl " is longer than " (nth l 1) " characters.")}
              :else {:ok s})))))

(defn check
  "The parameters of intent `op`, each coerced to what its attribute stores,
   or {:refused why} naming the first that is not. A reference must name an
   entity that exists."
  [dom db op payload]
  (let [it (get (:intents dom) op)]
    (reduce (fn [acc p]
              (cond
                (contains? acc :refused) acc
                ;; an optional parameter left out keeps the attribute's default
                (and (some (fn [x] (= x p)) (get it :optional []))
                     (let [v (get payload p)] (or (nil? v) (= "" v))))
                acc
                :else
                (let [t (get (:params it) p)
                      a (type-of-param dom t)
                      ;; a lifecycle's state is checked against its states
                      a (if (and (some? a) (some? (:lifecycle a))) (assoc a :states (:states (lifecycle dom a))) a)
                      ;; a key names an entity, so it is checked like a reference to it
                      a (if (and (keyword? t) (:key a)) (assoc a :ref (:entity a) :label (:one (label dom (:entity a)))) a)
                      r (coerce dom (assoc a :label (get a :label (humanise p))) (get payload p))]
                  (cond (contains? r :refused) r
                        (and (some? (:ref r)) (nil? (eid dom db (:ref r) (:ok r))))
                        {:refused (str "No " (:one (label dom (:ref r))) " called " (:ok r) ".")}
                        :else (assoc-in acc [:ok p] (:ok r))))))
            {:ok {}}
            (sort (keys (get it :params {}))))))

;; ── performers: live.app's intents, derived ─────────────────────────

(defn target-entity
  "The entity an intent acts on: the one it creates, or whose attribute it
   writes, adjusts or moves."
  [dom op]
  (let [it (get (:intents dom) op)]
    (cond (some? (get it :creates)) (get it :creates)
          (seq (get it :writes [])) (:entity (attr dom (first (get it :writes))))
          (seq (get it :adjusts [])) (:entity (attr dom (first (get it :adjusts))))
          (seq (get it :transfers [])) (:entity (attr dom (first (get it :transfers))))
          (some? (get it :moves))
          (:entity (first (filter (fn [a] (= (nth (get it :moves) 0) (:lifecycle a))) (vals (:attrs dom)))))
          (some? (get it :moves-to))
          (:entity (first (filter (fn [a] (= (get it :moves-to) (:lifecycle a))) (vals (:attrs dom)))))
          :else nil)))

(defn key-param
  "The parameter of `op` that names the entity it acts on."
  [dom op]
  (let [it (get (:intents dom) op)
        ka (:ident (key-attr dom (target-entity dom op)))]
    (first (filter (fn [p] (= ka (get (:params it) p))) (sort (keys (get it :params {})))))))

(defn- target
  "The entity an intent acts on, as [entity key]."
  [dom it params op]
  [(target-entity dom op) (get params (key-param dom op))])

(defn- value-param
  "The parameter that carries the new value of `ident`: the one naming that
   attribute, or naming the key of the entity it refers to. With no ident,
   the one parameter that is not a key."
  [dom it ident]
  (if (nil? ident)
    (first (filter (fn [p] (let [a (attr dom (get (:params it) p))] (not (and (some? a) (:key a)))))
                   (sort (keys (:params it)))))
  (let [a (attr dom ident)]
    (first (filter (fn [p] (let [t (get (:params it) p)]
                             (or (= t ident)
                                 (and (some? (:ref a)) (= t (:ident (key-attr dom (:ref a))))))))
                   (sort (keys (:params it))))))))

(defn- next-key [dom db ent]
  (let [ka (key-attr dom ent)
        n (count (datom/q [:find '?e :where ['?e (:ident ka) '_]] db))
        prefix (get ka :prefix (subs (name ent) 0 1))]
    (str prefix (inc n))))

(defn- name-of [dom db ent e]
  (let [na (name-attr dom ent)]
    (if (nil? na) "" (str (get (datom/pull db [(:ident na)] e) (:ident na))))))

(defn- kind-of-eid
  "Which of the domain's entities `e` is, by the key it carries in `db`."
  [dom db e]
  (first (filter (fn [ent] (let [k (:ident (key-attr dom ent))]
                             (and (some? k) (some? (get (datom/pull db [k] e) k)))))
                 (sort (keys (:by-entity dom))))))

(defn moments
  "Every change made through an intent, oldest first, for going back in time:
   [{:t :at :intent :by :what}]. :what names the things the change touched,
   as they were called just after it. `(datom/as-of db t)` is the store as it
   stood once that change was made."
  [dom db]
  (let [rows (datom/q '[:find ?t ?i ?by ?at :where [?t :tx/intent ?i] [?t :tx/by ?by] [?t :db/txInstant ?at]] db)
        hdb (datom/history db)]
    (into []
      (map (fn [r]
             (let [t (nth r 0)
                   then (datom/as-of db t)
                   es (distinct (map first (datom/q '[:find ?e :in $ ?tx :where [?e ?a ?v ?tx]] hdb t)))
                   what (filter (fn [x] (not (= "" x)))
                                (map (fn [e] (let [ent (if (= e t) nil (kind-of-eid dom then e))]
                                               (if (nil? ent) "" (name-of dom then ent e))))
                                     es))]
               {:t t :intent (nth r 1) :by (nth r 2) :at (nth r 3) :what (into [] (distinct what))}))
           (sort-by first rows)))))

(defn- tx-for
  "{:tx … :says \"…\"} for a checked intent, or {:refused why}. Taking it back
   is read from the log (see `inverse`).
   An intent may declare `:when (fn [db params who] true | {:refused why})` for
   multi-entity relational preconditions, and `:transfers [attr from-param to-param]`
   for guarded atomic custody transfers."
  [dom conn op it params who]
  (let [db (datom/db conn)
        guard-res (when-let [g (get it :when)] (g db params who))]
    (if (or (= false guard-res) (and (map? guard-res) (contains? guard-res :refused)))
      (if (map? guard-res) guard-res {:refused (str (humanise op) " precondition was not met.")})
    (cond
      (some? (get it :apply))
      (let [r ((get it :apply) conn params who)]
        (if (map? r) r {:tx r :says (humanise op)}))

      (some? (get it :creates))
      (let [ent (get it :creates)
            ka (key-attr dom ent)
            k (next-key dom db ent)
            base (reduce (fn [m a]
                           (cond (:key a) (assoc m (:ident a) k)
                                 (some? (:lifecycle a)) (assoc m (:ident a) (value-of-state dom a (first (:states (lifecycle dom a)))))
                                 (= :now (:default a)) (assoc m (:ident a) (ec.core.time/system-time :millisecond))
                                 (contains? a :default) (assoc m (:ident a) (:default a))
                                 :else m))
                         {:db/id -1} (attrs dom ent))
            ;; a parameter naming another entity's key fills the attribute
            ;; that refers to that entity
            into-attr (fn [t]
                        (let [a (attr dom t)]
                          (cond (nil? a) nil
                                (= ent (:entity a)) t
                                (:key a) (:ident (first (filter (fn [x] (= (:entity a) (:ref x))) (attrs dom ent))))
                                :else nil)))
            given (reduce (fn [m p] (let [t (get (:params it) p)
                                          dest (if (keyword? t) (into-attr t) nil)]
                                      (if (some? dest) (assoc m dest (get params p)) m)))
                          {} (keys params))
            whole (merge base given)
            also (if (some? (get it :also)) ((get it :also) whole) {})
            whole (merge whole also)
            stored (reduce (fn [m kv] (assoc m (nth kv 0) (if (= :db/id (nth kv 0)) (nth kv 1) (ref-eid dom db (attr dom (nth kv 0)) (nth kv 1)))))
                           {} (seq whole))
            na (name-attr dom ent)]
        {:tx [stored]
         :says (str (if (some? na) (str "“" (get whole (:ident na)) "”") (:one (label dom ent))) " added")})

      :else
      (let [tg (target dom it params op)
            ent (nth tg 0)
            e (eid dom db ent (nth tg 1))
            title (if (nil? e) "" (name-of dom db ent e))]
        (cond
          (nil? e) {:refused (str "No " (:one (label dom ent)) " called " (nth tg 1) ".")}

          (or (some? (get it :moves)) (some? (get it :moves-to)))
          (let [a (state-attr dom ent)
                cur (state-of dom a (get (datom/pull db [(:ident a)] e) (:ident a)))
                lc (lifecycle dom a)
                to (if (some? (get it :moves))
                     (let [ft (get (:moves lc) (nth (get it :moves) 1))] (if (= cur (nth ft 0)) (nth ft 1) nil))
                     ;; to a named state: only by a move the lifecycle declares
                     (let [want (get params (value-param dom it nil))]
                       (if (some (fn [ft] (and (= cur (nth ft 0)) (= want (nth ft 1)))) (vals (:moves lc))) want nil)))]
            (if (nil? to)
              {:refused (if (some? (get it :moves))
                          (str "It is " (humanise cur) ", not " (humanise (nth (get (:moves lc) (nth (get it :moves) 1)) 0)) ".")
                          (str (humanise cur) " cannot become " (humanise (get params (value-param dom it nil))) "."))}
              (let [w [[:db/add e (:ident a) (value-of-state dom a to)]]]
                {:tx w :says (str "“" title "” moved to " (humanise to))})))

          (some? (get it :adjusts))
          (let [ident (first (get it :adjusts)) a (attr dom ident)
                cur (get (datom/pull db [ident] e) ident 0)
                by (get params (first (filter (fn [p] (not (keyword? (get (:params it) p)))) (keys (:params it)))) 0)
                n (+ cur by) r (:range a)]
            (if (and (some? r) (or (< n (nth r 0)) (> n (nth r 1))))
              {:refused (str (:label a) " stays between " (nth r 0) " and " (nth r 1) ".")}
              (let [w [[:db/add e ident n]]]
                {:tx w :says (str (:label a) " of “" title "” is now " n)})))

          (= :tags (:means (attr dom (first (get it :writes [])))))
          (let [ident (first (get it :writes [])) a (attr dom ident)
                cur (tag-set (get (datom/pull db [ident] e) ident))
                given (get params (value-param dom it ident))
                ;; only what changed ({:add :remove}), or the whole new set
                want (if (and (map? given) (or (contains? given :add) (contains? given :remove)))
                       (into #{} (filter (fn [v] (not (contains? (:remove given) v))) (into cur (:add given))))
                       (tag-set given))
                gone (filter (fn [v] (not (contains? want v))) (sort-by str cur))
                added (filter (fn [v] (not (contains? cur v))) (sort-by str want))
                w (into [] (concat (map (fn [v] [:db/retract e ident v]) gone)
                                   (map (fn [v] [:db/add e ident v]) added)))]
            {:tx w
             :says (str "“" title "”: " (:label a) " " (if (empty? want) "cleared" (str "are now " (shown-value dom db a want))))})

          (some? (get it :transfers))
          (let [[ident from-p to-p] (get it :transfers)
                a (attr dom ident)
                cur (get (datom/pull db [ident] e) ident)
                cur-eid (if (map? cur) (:db/id cur) cur)
                want-from (when (some? from-p) (ref-eid dom db a (get params from-p)))
                dest-v (ref-eid dom db a (get params to-p))]
            (cond
              (and (some? want-from) (not= cur-eid want-from))
              {:refused (str "“" title "” is no longer held by " (get params from-p) ".")}
              (nil? dest-v)
              {:refused (str "Unknown transfer target: " (get params to-p) ".")}
              :else
              {:tx [[:db/add e ident dest-v]]
               :says (str "“" title "” transferred to " (shown-value dom db a dest-v))}))

          :else
          (let [w (into [] (map (fn [ident] [:db/add e ident (ref-eid dom db (attr dom ident) (get params (value-param dom it ident)))])
                                (get it :writes [])))
                a (attr dom (first (get it :writes [])))]
            {:tx w
             :says (let [v (shown-value dom db a (nth (first w) 3))]
                     (str "“" title "”: " (:label a) " is now " (if (int? v) (day-words v) v)))})))))))

;; ── what each person did, read from the log ─────────────────────────
;;
;; Every change is annotated with its intent, for whom, and what it said
;; (:tx/intent :tx/by :tx/says). So the trail of what someone did is a query,
;; and taking a change back is the exact inverse of that transaction's
;; datoms, read from history: it survives a restart, every viewer sees the
;; same trail, and nothing is kept beside the store.

(defn- annotate [tx op who says]
  (conj (into [] tx) (merge {:db/id :db/current-tx :tx/intent op :tx/by (str who)}
                            (if (some? says) {:tx/says says} {}))))

(defn- touched
  "The [e a] pairs transaction `t` changed, its own annotations aside."
  [db t]
  (distinct (map (fn [r] [(nth r 0) (nth r 1)])
                 (filter (fn [r] (not (= (nth r 0) t)))
                         (datom/q '[:find ?e ?a ?v :in $ ?tx :where [?e ?a ?v ?tx]] (datom/history db) t)))))

(defn inverse
  "The transaction that takes back what transaction `t` did: what it added is
   retracted, what it retracted is added again."
  [db t]
  (let [ops (mapcat (fn [ea]
                      (map (fn [ch] [(if (:added ch) :db/retract :db/add) (nth ea 0) (nth ea 1) (:value ch)])
                           (filter (fn [ch] (= t (:t ch))) (datom/changes db (nth ea 0) (nth ea 1)))))
                    (touched db t))]
    (into [] (concat (filter (fn [o] (= :db/retract (nth o 0))) ops)
                     (filter (fn [o] (= :db/add (nth o 0))) ops)))))

(defn trail
  "What `who` did through this domain's intents, newest first, at most `n`:
   [{:t :says :at :intent :undone}]. An undo is not itself in the trail; the
   change it took back is, marked :undone."
  ([dom db who] (trail dom db who 20))
  ([dom db who n]
   (let [rows (datom/q '[:find ?t ?i ?at :in $ ?by :where [?t :tx/by ?by] [?t :tx/intent ?i] [?t :db/txInstant ?at]] db (str who))
         undone (set (map first (datom/q '[:find ?u :where [_ :tx/undoes ?u]] db)))]
     (into []
       (take n (map (fn [r]
                      (let [t (nth r 0)]
                        {:t t :intent (nth r 1) :at (nth r 2) :undone (contains? undone t)
                         :says (or (:tx/says (datom/pull db [:tx/says] t)) (humanise (nth r 1)))}))
                    (filter (fn [r] (not (= :undo (nth r 1)))) (reverse (sort-by first rows)))))))))

(defn last-change
  "The last change `who` made in this store through this domain that is not
   undone, or nil: {:id :says :at}. Its :id is its transaction."
  [dom conn who]
  (let [x (first (filter (fn [e] (not (:undone e))) (trail dom (datom/db conn) who)))]
    (if (nil? x) nil {:id (:t x) :says (:says x) :at (:at x)})))

(defn- changed-since?
  "Whether a transaction after `t` changed something `t` changed."
  [db t]
  (some (fn [ea] (some (fn [ch] (> (:t ch) t)) (datom/changes db (nth ea 0) (nth ea 1)))) (touched db t)))

(defn- undo-tx
  "Take back `who`'s change `t` (their last one not undone, when nil)."
  [dom conn who t]
  (let [db (datom/db conn)
        mine (trail dom db who 200)
        x (if (nil? t) (first (filter (fn [e] (not (:undone e))) mine))
              (first (filter (fn [e] (= t (:t e))) mine)))]
    (cond (nil? x) {:refused (if (nil? t) "Nothing to undo." "That is not a change of yours.")}
          (:undone x) {:refused "That change is already undone."}
          (changed-since? db (:t x)) {:refused (str (:says x) " — changed again since; undo the later change first.")}
          :else (conj (annotate (inverse db (:t x)) :undo who (str "Undid: " (:says x)))
                      {:db/id :db/current-tx :tx/undoes (:t x)}))))

;; ── what you missed ─────────────────────────────────────────────────
;
; What others changed since you last looked is the log read from where your
; mark stands: every change made through an intent, by someone else, after
; the change you last saw, grouped by the thing it touched. A mark is a
; datom in the same store (:seen/id who|thing), so having read something is
; known on every device, and putting a thing off is a mark with an :until.
; Marks carry no :tx/intent, so they are never news, nor in a trail.

(defn- thing-id [ent k] (str (name ent) "/" k))

(defn about
  "What a change says, said where the thing is already named: \"“Fix it”:
   Owner is now Ada\" under “Fix it” reads \"Owner is now Ada\"."
  [says nm]
  (let [s (str says) q (str "“" nm "”")]
    (cond (String/starts_with? s (str q ": ")) (subs s (+ 2 (count q)))
          (String/starts_with? s (str q " "))
          (let [r (subs s (inc (count q)))] (str (String/upcase (subs r 0 1)) (subs r 1)))
          :else s)))

(defn- marks
  "`who`'s marks: {thing-id {:t :until}}, with \"*\" for everything."
  [db who]
  (let [pre (str who "|")]
    (into {}
      (map (fn [r]
             [(subs (nth r 0) (count pre)) {:t (nth r 1) :until (nth r 2)}])
           (filter (fn [r] (String/starts_with? (nth r 0) pre))
                   (datom/q '[:find ?id ?t ?u :where [?m :seen/id ?id] [?m :seen/t ?t] [?m :seen/until ?u]] db))))))

(defn- mentions-who?
  "Whether change `t` wrote prose that points at `who` (ui.patterns.forms.edit's @[who])."
  [dom db t who]
  (let [needle (str "@[" who "]")]
    (some (fn [ea]
            (let [a (attr dom (nth ea 1))]
              (and (some? a) (= :prose (:means a))
                   (some (fn [ch] (and (= t (:t ch)) (:added ch) (string? (:value ch))
                                       (String/contains? (:value ch) needle)))
                         (datom/changes db (nth ea 0) (nth ea 1))))))
          (touched db t))))

(defn news
  "What others changed since `who` last looked, the thing changed last
   first: [{:id :ent :key :name :changes [{:t :at :by :says :intent} …]
   :mentions-you :last}]. A thing put off (until a later instant than `now`)
   waits; its newer changes bring it back once that time has passed."
  ([dom db who] (news dom db who (ec.core.time/system-time :millisecond)))
  ([dom db who now]
   (let [ms (marks db who)
         all-t (get (get ms "*" {}) :t 0)
         rows (datom/q '[:find ?t ?i ?by ?at :where [?t :tx/intent ?i] [?t :tx/by ?by] [?t :db/txInstant ?at]] db)
         rows (filter (fn [r] (and (not (= (str who) (nth r 2))) (not (= :undo (nth r 1))) (> (nth r 0) all-t))) rows)
         hits (mapcat (fn [r]
                        (let [t (nth r 0)
                              es (distinct (map first (touched db t)))
                              says (or (:tx/says (datom/pull db [:tx/says] t)) (humanise (nth r 1)))
                              ch {:t t :intent (nth r 1) :by (nth r 2) :at (nth r 3) :says says
                                  :mention (mentions-who? dom db t who)}]
                          (filter some?
                            (map (fn [e]
                                   (let [ent (kind-of-eid dom db e)
                                         ka (if (nil? ent) nil (key-attr dom ent))
                                         k (if (nil? ka) nil (get (datom/pull db [(:ident ka)] e) (:ident ka)))]
                                     (if (nil? k) nil
                                       {:id (thing-id ent k) :ent ent :key k :e e :change ch})))
                                 es))))
                      rows)
         groups (group-by :id hits)
         items (filter some?
                 (map (fn [kv]
                        (let [id (first kv) hs (second kv)
                              m (get ms id {})
                              seen-t (max all-t (get m :t 0))
                              chs (reverse (sort-by :t (filter (fn [c] (> (:t c) seen-t)) (distinct (map :change hs)))))
                              h (first hs)]
                          (cond (empty? chs) nil
                                (and (> (get m :until 0) now) (<= (:t (first chs)) (get m :t 0))) nil
                                (> (get m :until 0) now) nil
                                :else (let [nm (name-of dom db (:ent h) (:e h))]
                                {:id id :ent (:ent h) :key (:key h) :name nm
                                       :changes (into [] (map (fn [c] (assoc c :about (about (:says c) nm))) chs))
                                       :mentions-you (some :mention chs)
                                       :last (:t (first chs))}))))
                      groups))]
     (into [] (reverse (sort-by :last items))))))

(defn- seen-tx
  "The mark that says `who` has seen `thing` (an id from `news`, or \"*\")
   up to transaction `t`, put off until `until` (ms) when given."
  [db who thing t until]
  (let [t (if (string? t) (ec.data.codec/parse-integer t) t)
        t (if (nil? t) (datom/basis-t db) t)
        until (cond (nil? until) 0 (string? until) (ec.data.codec/parse-integer until) :else until)]
    [{:db/id -1 :seen/id (str who "|" thing) :seen/t t :seen/until until}]))

(defn perform
  "Run intent `op` with `payload`: check, then the derived (or given) write,
   annotated with the intent, whom it was for and what it said. :undo takes
   back the last change (or {:t t}, that one) from the log; :seen marks what
   `who` has read ({:thing id-or-* :t :until})."
  [dom conn op payload who]
  (if (= op :seen)
    (seen-tx (datom/db conn) who (get payload :thing "*") (get payload :t) (get payload :until))
  (if (= op :undo)
    (let [t (get payload :t)
          t (if (string? t) (ec.data.codec/parse-integer t) t)]
      (undo-tx dom conn who t))
    (let [r (check dom (datom/db conn) op payload)]
      (if (contains? r :refused) r
        (let [x (tx-for dom conn op (get (:intents dom) op) (:ok r) who)]
          (if (contains? x :refused) x
            (annotate (:tx x) op who (:says x)))))))))

;; ── before and after ────────────────────────────────────────────────

(defn compare-dbs
  "What changed between two values of the store, thing by thing:
   [{:ent :k :title :changes [{:label :before :after}]}], values as a person
   reads them. Things that came or went say so (:before or :after nil)."
  [dom before after]
  (into []
    (mapcat (fn [ent]
              (let [ka (key-attr dom ent)
                    shown (fn [db e a] (shown-value dom db a (get e (:ident a))))
                    old (into {} (map (fn [e] [(get e (:ident ka)) e]) (entities dom before ent)))
                    new (into {} (map (fn [e] [(get e (:ident ka)) e]) (entities dom after ent)))
                    ks (sort (distinct (concat (keys old) (keys new))))]
                (filter some?
                  (map (fn [k]
                         (let [o (get old k) n (get new k)
                               chs (into [] (filter some?
                                              (map (fn [a]
                                                     (let [b (if (nil? o) nil (shown before o a))
                                                           f (if (nil? n) nil (shown after n a))]
                                                       (if (= b f) nil {:label (:label a) :before b :after f})))
                                                   (filter (fn [a] (not (:key a))) (attrs dom ent)))))
                               na (name-attr dom ent)
                               title (str (get (or n o) (:ident (or na ka))))]
                           (if (empty? chs) nil {:ent ent :k k :title title :came (nil? o) :went (nil? n) :changes chs})))
                       ks))))
            (keys (:by-entity dom)))))

(defn performers
  "live.app's :intents for every intent of the domain, :undo and :seen."
  [dom]
  (reduce (fn [m op] (assoc m op (fn [conn payload who] (perform dom conn op payload who))))
          {} (conj (into [] (keys (:intents dom))) :undo :seen)))

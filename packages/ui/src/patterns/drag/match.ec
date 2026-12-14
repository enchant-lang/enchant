; ui/patterns/drag/match.bl — pure typed Carrier × Receptor algebra.
;
; Host-neutral: nothing here touches a DOM, a look registry, a process or a
; clock, so the exact same resolver runs on BEAM (SSR, server checks, tests,
; agents) and compiled to JavaScript via bl.js (0ms hover affordance lighting,
; live verb badges, keyboard teleporter filtering).
;
; ── The algebra ────────────────────────────────────────────────────────
;
;   A CARRIER is any draggable thing:
;     {:kind :task :id "t1" :label "Ship carry" :traits #{:schedulable :placeable}
;      :meta {:place "hq" :stage "TODO" :due "" :writable true}}
;
;   A RECEPTOR is any surface that makes sense to drop onto:
;     {:id "cal-2026-12-05" :effect :schedule :accepts #{:task :capture-proposal}
;      :label "Dec 5" :verb "Schedule · Dec 5" :tone :accent
;      :target {:due "2026-12-05" :count 2} :spring "/tasks?view=calendar"}
;
;   A RULE is a declarative entry in a domain rule table:
;     {:from   #{:task}          ; carrier kind(s), keyword, set, or :*
;      :to     #{:schedule}      ; receptor effect(s), keyword, set, or :*
;      :guard  (fn [c r mods] ...)  ; optional -> {:ok? bool :noop? bool :reason str}
;      :verb   (fn [c r mods] ...)  ; string or fn -> micro-verb shown on hover
;      :tone   :accent              ; keyword or (fn [c r mods] ...)
;      :action (fn [c r mods] ...)} ; pure command descriptor {:op ... :payload ...}
;
; Adding a new carrier, receptor, or cross-entity drop pair requires only a
; single declarative rule map — no custom drag-and-drop listeners.

(ns ui.patterns.drag.match)

(defn kw
  "Normalize a string or keyword to a keyword, or nil when blank."
  [x]
  (cond (keyword? x) x
        (and (string? x) (not (= "" x))) (keyword x)
        :else nil))

(defn kw-name
  "Normalize a keyword or string to its name string."
  [x]
  (cond (keyword? x) (name x)
        (nil? x) ""
        :else (str x)))

(defn normalize-tokens
  "Turn a space-separated string, vector, or set of keywords/strings into a set of keywords."
  [xs]
  (cond
    (nil? xs) #{}
    (set? xs) (into #{} (keep kw xs))
    (keyword? xs) #{xs}
    (string? xs)
    (into #{} (keep kw (filter (fn [s] (not (= "" s))) (String/split xs " "))))
    :else (into #{} (keep kw xs))))

(defn normalize-carrier
  "Normalize a carrier map from either BEAM or JS attribute data."
  [c]
  (if (nil? c) nil
    {:kind   (kw (get c :kind))
     :id     (str (or (get c :id) ""))
     :label  (str (or (get c :label) (get c :id) "Item"))
     :traits (normalize-tokens (get c :traits))
     :meta   (or (get c :meta) {})}))

(defn normalize-receptor
  "Normalize a receptor map from either BEAM or JS attribute data."
  [r]
  (if (nil? r) nil
    {:id      (str (or (get r :id) ""))
     :effect  (kw (get r :effect))
     :accepts (normalize-tokens (get r :accepts))
     :label   (str (or (get r :label) (get r :id) ""))
     :verb    (get r :verb)
     :tone    (or (kw (get r :tone)) :accent)
     :target  (or (get r :target) {})
     :spring  (get r :spring)
     :guard   (get r :guard)}))

(defn matches-spec?
  "Whether `val` (a keyword) matches `spec` (:* , keyword, set, or vector)."
  [spec val]
  (cond
    (= spec :*) true
    (nil? val) false
    (keyword? spec) (= spec val)
    (set? spec) (or (contains? spec :*) (contains? spec val))
    (vector? spec) (boolean (some (fn [x] (or (= x :*) (= (kw x) val))) spec))
    :else false))

(defn accepts?
  "Whether `receptor` structurally accepts `carrier` by kind, trait (`:trait/<t>`),
   or wildcard (`:*`). Also guards against dropping an item onto itself."
  [carrier receptor]
  (let [c (normalize-carrier carrier)
        r (normalize-receptor receptor)]
    (if (or (nil? c) (nil? r))
      false
      (let [acc (:accepts r)
            ck (:kind c)
            self-id (get (:target r) :id)
            same-self? (and (some? self-id)
                            (= (str self-id) (:id c))
                            (= (kw (get (:target r) :kind ck)) ck))]
        (if same-self?
          false
          (or (contains? acc :*)
              (and (some? ck) (contains? acc ck))
              (boolean (some (fn [t]
                               (or (contains? acc t)
                                   (contains? acc (keyword (str "trait/" (kw-name t))))))
                             (:traits c)))))))))

(defn- eval-field [f-or-v c r mods fallback]
  (cond
    (fn? f-or-v) (f-or-v c r mods)
    (some? f-or-v) f-or-v
    :else fallback))

(defn find-rule
  "Find the first rule in `rules` whose `:from` matches `carrier` and `:to` matches `receptor`."
  [rules carrier receptor]
  (let [ck (:kind carrier)
        re (:effect receptor)]
    (first
      (filter (fn [rule]
                (and (or (matches-spec? (:from rule) ck)
                         (boolean (some (fn [t] (matches-spec? (:from rule) t)) (:traits carrier))))
                     (matches-spec? (:to rule) re)))
              rules))))

(defn resolve-drop
  "Purely resolve dropping `carrier` onto `receptor` under `rules` and `modifiers`
   (e.g. {:alt true :shift false}).

   Returns:
     {:ok?    boolean     ; true when drop is allowed and meaningful
      :noop?  boolean     ; true when carrier is already in that exact target state
      :reason string/nil  ; human explanation when refused or noop
      :verb   string      ; quiet live affordance label shown on hover
      :tone   keyword     ; UI semantic tone (:accent :success :warning :danger :info)
      :effect keyword     ; receptor effect
      :action map/nil}    ; pure command/intent descriptor"
  ([rules carrier receptor] (resolve-drop rules carrier receptor {}))
  ([rules carrier receptor modifiers]
   (let [c (normalize-carrier carrier)
         r (normalize-receptor receptor)
         mods (or modifiers {})]
     (cond
       (or (nil? c) (nil? r))
       {:ok? false :noop? false :reason "Missing carrier or receptor" :verb "" :tone :neutral :effect nil :action nil}

       (not (accepts? c r))
       {:ok? false :noop? false :reason "Incompatible target" :verb "" :tone :neutral :effect (:effect r) :action nil}

       :else
       (let [rule (find-rule rules c r)]
         (if (nil? rule)
           ;; Structural match without a custom domain rule still works for generic UI receptors
           (let [default-verb (or (:verb r) (str "Drop on " (:label r)))]
             {:ok? true :noop? false :reason nil
              :verb default-verb
              :tone (or (:tone r) :accent)
              :effect (:effect r)
              :action {:op (str "carry/" (kw-name (:effect r)))
                       :carrier c :target (:target r) :modifiers mods}})
           (let [guard-res (when (fn? (:guard rule)) ((:guard rule) c r mods))
                 g-ok? (cond (nil? guard-res) true
                             (boolean? guard-res) guard-res
                             (map? guard-res) (not= false (:ok? guard-res))
                             :else true)
                 g-noop? (and (map? guard-res) (true? (:noop? guard-res)))
                 g-reason (if (map? guard-res) (:reason guard-res) (when (not g-ok?) "Unavailable"))
                 verb (str (eval-field (:verb rule) c r mods (or (:verb r) (:label r) "Drop")))
                 tone (or (kw (eval-field (:tone rule) c r mods (:tone r))) :accent)
                 action (when (and g-ok? (not g-noop?))
                          (eval-field (:action rule) c r mods nil))]
             {:ok? (and g-ok? (not g-noop?))
              :noop? g-noop?
              :reason g-reason
              :verb (if (and (not g-ok?) (some? g-reason) (not (= "" g-reason))) g-reason verb)
              :tone (if (not g-ok?) :neutral tone)
              :effect (:effect r)
              :action action})))))))

(defn resolve-batch
  "Resolve dropping a handful (`carriers`, 1..N) onto `receptor`.
   Succeeds when at least one carrier resolves `:ok? true`."
  ([rules carriers receptor] (resolve-batch rules carriers receptor {}))
  ([rules carriers receptor modifiers]
   (let [cs (into [] (keep normalize-carrier carriers))
         r (normalize-receptor receptor)]
     (if (empty? cs)
       {:ok? false :count 0 :accepted [] :skipped [] :verb "" :tone :neutral :effect (:effect r) :actions []}
       (if (= 1 (count cs))
         (let [one (resolve-drop rules (first cs) r modifiers)]
           {:ok? (:ok? one)
            :noop? (:noop? one)
            :reason (:reason one)
            :count (if (:ok? one) 1 0)
            :accepted (if (:ok? one) [(first cs)] [])
            :skipped (if (:ok? one) [] [(first cs)])
            :verb (:verb one)
            :tone (:tone one)
            :effect (:effect one)
            :actions (if (some? (:action one)) [(:action one)] [])})
         (let [results (mapv (fn [c] {:carrier c :res (resolve-drop rules c r modifiers)}) cs)
               ok-items (filterv (fn [x] (:ok? (:res x))) results)
               bad-items (filterv (fn [x] (not (:ok? (:res x)))) results)
               n-ok (count ok-items)
               first-ok (:res (first ok-items))
               first-bad (:res (first bad-items))]
           (if (pos? n-ok)
             {:ok? true
              :noop? false
              :reason nil
              :count n-ok
              :accepted (mapv :carrier ok-items)
              :skipped (mapv :carrier bad-items)
              :verb (str (:verb first-ok) " (" n-ok ")")
              :tone (:tone first-ok)
              :effect (:effect first-ok)
              :actions (into [] (keep (fn [x] (:action (:res x))) ok-items))}
             {:ok? false
              :noop? (boolean (every? (fn [x] (:noop? (:res x))) results))
              :reason (or (:reason first-bad) "Incompatible targets")
              :count 0
              :accepted []
              :skipped (mapv :carrier bad-items)
              :verb (or (:verb first-bad) "")
              :tone :neutral
              :effect (:effect r)
              :actions []})))))))

(defn valid-receptors
  "Return every receptor from `receptors` that accepts `carrier` (or batch),
   annotated with its resolved `{:receptor :resolution}`. Powers both live
   page-wide affordance lighting and the keyboard `m` Teleporter palette."
  ([rules carrier-or-batch receptors] (valid-receptors rules carrier-or-batch receptors {}))
  ([rules carrier-or-batch receptors modifiers]
   (let [batch (if (vector? carrier-or-batch) carrier-or-batch [carrier-or-batch])]
     (into []
           (keep (fn [r]
                   (let [res (resolve-batch rules batch r modifiers)]
                     (when (:ok? res)
                       {:receptor (normalize-receptor r) :resolution res})))
                 receptors)))))

(defn json-escape
  "Minimal JSON string escaper, identical on BEAM and BLJS."
  [s]
  (let [s (str s)]
    (loop [i 0 out "\""]
      (if (>= i (count s))
        (str out "\"")
        (let [ch (subs s i (inc i))]
          (recur (inc i)
                 (str out
                      (cond (= ch "\\") "\\\\"
                            (= ch "\"") "\\\""
                            (= ch "\n") "\\n"
                            (= ch "\r") "\\r"
                            (= ch "\t") "\\t"
                            :else ch))))))))

(defn to-json
  "Host-neutral JSON encoder for carrier/receptor data attributes."
  [v]
  (cond
    (nil? v) "null"
    (= v true) "true"
    (= v false) "false"
    (number? v) (str v)
    (keyword? v) (json-escape (name v))
    (string? v) (json-escape v)
    (map? v)
    (str "{"
         (join "," (map (fn [k]
                          (str (json-escape (kw-name k)) ":" (to-json (get v k))))
                        (sort-by kw-name (keys v))))
         "}")
    (or (vector? v) (set? v) (seq? v))
    (str "[" (join "," (map to-json v)) "]")
    :else (json-escape (str v))))

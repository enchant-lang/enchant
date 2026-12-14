(ns ^:native ec.dev.check.verify.evidence
  "Incremental obligations for a trusted workspace. Certificates apply to
   the stated mathematical guard. Code generation remains outside scope."
  (:require [ec.dev.check.verify.workspace :as w]
            [ec.dev.check.verify.admission :as admission]))

(def required [:schema :plan :policy :target :assumptions :verifier])

(def profile {:target "integer-model" :assumptions "n >= 0" :verifier "guard.v1"})

(defn- require! [ok]
  (when-not ok (throw (ex-info "Incomplete verification input" {}))))

(defn- declarations [ws]
  (assoc ws :multiplicity (frequencies (map :qname (mapcat :defs (vals (:files ws)))))))

(defn- dependencies [ws root]
  (let [node (get (:graph ws) root)]
    (conj (set (:reaches node)) root)))

(defn- basis [ws root]
  (into {} (map (fn [qn]
                  (let [n (get (:graph ws) qn)]
                    [qn [(:hash n) (:calls n) (:unknown-calls n) (:file n)
                         (get-in ws [:files (:file n) :hash])]]))
                (dependencies ws root))))

(defn- exact? [node term]
  ;; Admit only this single-arity, unguarded source form.
  ;; Sequence equality alone also accepts literal vectors in place of calls.
  (let [form (get-in node [:defn :form]) body (get-in node [:defn :body])]
    (and (list? form) (vector? (nth form 2 nil)) (list? body)
         (list? (second body)) (list? (nth body 2 nil))
         (:transitive-closed? node) (empty? (:transitive-effects node))
         (= form
            (list 'defn (get-in node [:defn :sym]) '[n]
                  (list 'if (list '>= 'n (:guard term)) (list '+ 'n (:delta term)) 'n))))))

(defn- check [ws spec]
  (let [root (:root spec) term (:term spec) node (get (:graph ws) root)
        eligible (and node (= 1 (get-in ws [:multiplicity root]))
                      (= profile (select-keys spec (keys profile)))
                      (= (into #{:root :term} required) (set (keys spec)))
                      (map? term)
                      (every? #(let [v (get spec %)] (and (string? v) (seq v))) required)
                      (= #{:guard :delta :bindings} (set (keys term))) (exact? node term))
        result (if eligible (admission/check-counter term) {:modality :unknown :reason :binding})]
    {:spec spec :basis (basis ws root) :result result}))

(defn- edges [index id receipt add?]
  (reduce (fn [m k]
            (let [old (get m k #{}) xs (if add? (conj old id) (disj old id))]
              (if (empty? xs) (dissoc m k) (assoc m k xs)))) index (keys (:basis receipt))))

(defn- update-one [l id]
  (let [old (get-in l [:checks id]) spec (get-in l [:specs id])
        new (check (:workspace l) spec)
        outstanding (if (= :proven (get-in new [:result :modality]))
                      (disj (:outstanding l) id) (conj (:outstanding l) id))]
    (-> l (assoc-in [:checks id] new)
        (update :index edges id old false)
        (update :index edges id new true)
        (assoc :outstanding outstanding)
        (update :delta into (if old [[-1 id old] [1 id new]] [[1 id new]])))))

(defn start [files specs]
  (require! (and (map? specs) (seq specs) (every? #(string? (:root %)) (vals specs))))
  (reduce update-one {:workspace (declarations (w/new-workspace files)) :specs specs :checks {}
                      :index {} :outstanding #{} :delta [] :rechecked (set (keys specs))}
          (keys specs)))

(defn- signature [ws qn]
  (let [node (get-in ws [:graph qn])]
    [(get-in ws [:multiplicity qn]) (:hash node) (:file node) (get-in ws [:files (:file node) :hash])
     (:calls node) (:unknown-calls node)]))

(defn advance
  "Replace entire named specs. A missing binding blocks the obligation.
   Removing a mandatory obligation requires a newly reviewed manifest."
  [l files specs]
  (require! (and (map? specs) (every? #(contains? (:specs l) %) (keys specs))
                 (every? #(string? (:root %)) (vals specs))))
  (let [old (:workspace l) parsed (w/apply-delta old files)
        ws (if (zero? (:reindexed parsed)) parsed (declarations parsed))
        changed (if (zero? (:reindexed ws)) []
                  (filter #(not= (signature old %) (signature ws %)) (keys (:index l))))
        touched (set (concat (mapcat #(get-in l [:index %]) changed)
                             (filter #(not= (get specs %) (get-in l [:specs %])) (keys specs))))]
    (reduce update-one (assoc l :workspace ws :specs (merge (:specs l) specs)
                              :delta [] :rechecked touched) touched)))

(defn audit
  "Rebuild from the external manifest at promotion. No self-attested hits."
  [l files specs]
  (let [expected (start files specs)]
    (and (empty? (:outstanding expected))
         (= (select-keys l [:specs :checks :index :outstanding])
            (select-keys expected [:specs :checks :index :outstanding])))))

(defn trace
  "Compare emitted transition triples with a separate reference step.
   Return the first mismatch and any required labels never observed."
  [initial step mandatory observations]
  (loop [state initial remaining observations missing (set mandatory) i 0]
    (if (seq remaining)
      (let [[from event to] (first remaining)
            next (step state event)]
        (if (and (= state from) (some? next) (= next to))
          (recur to (rest remaining) (disj missing (first event)) (inc i))
          {:status :refuted :at i :missing missing}))
      {:status (if (and (pos? i) (empty? missing)) :observed :incomplete)
       :checked i :missing missing})))

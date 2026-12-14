;; Evidence for successful emitted code, never synthetic source compilation.
(ns system.publication
 (:require [system.incr :as incr] [data.bounded-cache :as cache]))

(defn- snapshot-once
 "Read actual published clauses and dispatch, bound to the interned value,
  shim bytes, environment generation and immutable body-module identities.
  Captured/unpublished/rebound functions and in-flight publishers decline."
 [ns name]
  (let [before (BeamLisp.Env/namespace_generations (list ns))
        raw (BeamLisp.Env/lookup (tuple :emitted_publication ns))
        publication (when (and (tuple? raw) (= :ok (elem raw 0))) (elem raw 1))
        definition-row (BeamLisp.Env/lookup (tuple :emitted_definition ns name))
        stored-definition (when (and (tuple? definition-row) (= :ok (elem definition-row 0)))
                            (elem definition-row 1))
        entries (BeamLisp.Env/ns_definition ns name)
        ;; Mutable Env rows are not executable authority. Validate their raw
        ;; data before a collection/identity helper can dispatch on a forged
        ;; struct or force a caller-supplied sequence. Empty witnesses admit
        ;; no callable, resource or deferred constructor. Validate separately:
        ;; the definition row already contains a copy of these entries.
        inert {:callables {} :recipes {} :recipe-frame nil}
        _ (do (BeamLisp.CompilerData/constructor_data_cost! publication inert)
              (BeamLisp.CompilerData/constructor_data_cost! stored-definition inert)
              (BeamLisp.CompilerData/constructor_data_cost! entries inert))
        definition (BeamLisp.Env/emitted_definition_data stored-definition)
        _ (BeamLisp.CompilerData/constructor_data_cost! definition inert)
        publication (when publication (assoc publication :bodies (:bodies definition)))
        mod (:module publication)
        defs (when (and (seq entries)
                       (every? (fn [e] (and (tuple? e) (= 5 (ec.core.collections.tuple/size e))
                                            (map? (elem e 3)) (= :defn-clause (:op (elem e 3))))) entries))
               (mapv (fn [e] (elem e 3)) entries))
        actual (BeamLisp.Env/peek_binding_initialized ns name true)
        identity (when defs
                   (cache/key-data
                     {:dispatch (mapv (fn [e] [(elem e 0) (elem e 1) (elem e 2)]) entries)
                      :bodies (mapv (fn [e] (elem e 4)) entries)
                      :clauses (incr/fn-identity
                                 {:clauses (mapv (fn [d] {:params (mapv :name (:params d))
                                          :body (dissoc d :fname)}) defs)})} 0))
        valid (and before (= 4 (:version publication))
              (contains? #{1 2} (:version definition)) identity
              (= entries (:entries definition))
              (tuple? actual) (= :ok (elem actual 0))
              (BeamLisp.AOT/published_callable_matches? (elem actual 1) entries mod)
              (= (:md5 publication) (ec.core.functions/apply mod :module_info (list :md5)))
              (every? (fn [entry]
                        (let [body (elem entry 4) expected (get (:bodies publication) body)]
                         (and expected (= expected (ec.core.functions/apply body :module_info (list :md5)))))) entries))
        execution (when (and valid (= 2 (:version definition)))
                  ;; Env rows are mutable. Rebind descriptors to loaded artifact
                  ;; attributes instead of trusting a caller-replaced receipt.
                  (let [receipt (BeamLisp.Emit/execution_entries ns name entries (:bodies definition))]
                   (when (= receipt (:execution definition)) receipt)))
        after (BeamLisp.Env/namespace_generations (list ns))]
   (if (and before after (not= before after)) :retry
    (when (and valid after (= before after))
     {:version 1 :namespace ns :name name :generation before
      :shim publication :identity identity :entries entries :execution execution :receipt stored-definition}))))

(defn snapshot-result
 "Explicit read result over actual published code. Missing/captured/rebound or
  unstable bindings are unknown; reader/identity failures are error. Retrying
  one publication race repeats every fence. No exception object or execution
  authority is returned. snapshot retains the legacy nil-on-decline interface."
 [ns name]
 (try
  (when-not (and (ec.core.types/binary? ns) (ec.core.types/binary? name)
                 (<= (ec.str/byte-size ns) 4096) (<= (ec.str/byte-size name) 4096))
   (throw (ex-info "Invalid publication reference" {:kind :invalid-publication-reference})))
  (let [first (snapshot-once ns name)
        saved (if (= :retry first) (snapshot-once ns name) first)
        common {:version 1 :scope :published-definition-identity :namespace ns :name name :native-admission false}]
   (cond
    (= :retry saved) (assoc common :status :unknown :reason :unstable-publication)
    (some? saved) (assoc common :status :proved :snapshot saved)
    :else (assoc common :status :unknown :reason :unpublished-or-unbound-definition)))
  (catch error
   {:version 1 :scope :published-definition-identity :status :error :native-admission false
    :kind :publication-analysis-error :cause (:kind (ex-data error))})))

(defn snapshot
 "Compatibility snapshot or nil. Qualification consumers use snapshot-result
  to distinguish unavailable evidence from identity/reader failures."
 [ns name] (:snapshot (snapshot-result ns name)))

(defn valid?
 "Compare complete identities, not hash hints. A fresh snapshot performs all
  publication/binding checks again. No solver or recompile runs here."
 [saved]
 (and (some? saved) (= saved (snapshot (:namespace saved) (:name saved)))))

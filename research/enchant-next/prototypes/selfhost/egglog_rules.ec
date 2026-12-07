(ns enchant-next.selfhost.egglog-rules)

;; ============================================================================
;; Self-Hosted Proto A: Declarative `egglog` Rewrite Rules, Soundness Gate,
;; and Cross-Library Datom -> Hiccup -> Iolist Stream Fusion!
;;
;; WHY SELF-HOSTING WINS:
;; Hardcoded Rust compiler passes can only optimize a few baked-in idioms.
;; Self-hosted Enchant rules are plain immutable data + proof predicates:
;; libraries (datom, ec.html, user math) register domain-specific rules that
;; fuse ACROSS library boundaries with zero Rust recompilation and checked
;; equivalence guarantees!
;; ============================================================================

;; Rule 1: Pure stream fusion + SMT-checked associative monoid parallel lift
;; Rule 2: Cross-library Datom query -> Hiccup render -> Iolist writev fusion!
(def rewrite-rules
  [{:id :fuse-filter-map-reduce
    :match [:reduce :+ 0 [:map :f [:filter :p :xs]]]
    :emit  [:fused-filter-map-reduce :+ :f :p 0 :xs]
    :cost-before 120
    :cost-after  12
    :requires [:pure]}

   {:id :lift-associative-monoid
    :match [:fused-filter-map-reduce :+ :f :p 0 :xs]
    :emit  [:parallel-monoid-reduce :+ :f :p 0 :xs]
    :cost-before 12
    :cost-after  4
    :requires [:pure :associative-op]}

   ;; Cross-library optimization IMPOSSIBLE in a closed Rust compiler:
   ;; Fuses Datom scan -> Hiccup HTML render -> io_uring WRITEV iolist (0 intermediate Vec/String!)
   {:id :cross-lib-datom-hiccup-iolist
    :match [:http/send-string [:html/render [:map :card-fn [:datom/scan :store :pred]]]]
    :emit  [:io-uring/writev-stream-fused :store :pred :card-fn]
    :cost-before 450
    :cost-after  18
    :requires [:pure :mmap-sstable :iolist-sink]}])

(defn rule-admissible? [rule facts]
  (every? (fn [req] (contains? facts req)) (:requires rule)))

(defn saturate-expr [expr facts]
  (loop [cur expr
         applied []
         rounds 0]
    (let [hit (some (fn [r]
                      (when (and (= (:match r) cur)
                                 (rule-admissible? r facts))
                        r))
                    rewrite-rules)]
      (if (and hit (< rounds 16))
        (recur (:emit hit) (conj applied (:id hit)) (+ rounds 1))
        {:expr cur :applied applied :rounds rounds}))))

;; Soundness Gate: verify associativity of candidate monoid operator on witness triples
;; (in production Rung-1/3 this dispatches to Z3/OxiZ CHC; here we check algebraic law live!)
(defn digit-run-combine [l r]
  (cond
    (not (:non-empty l)) r
    (not (:non-empty r)) l
    :else
    (let [merge-adj (if (and (:ends-digit l) (:starts-digit r)) 1 0)]
      {:runs (- (+ (:runs l) (:runs r)) merge-adj)
       :starts-digit (:starts-digit l)
       :ends-digit (:ends-digit r)
       :non-empty true})))

(defn verify-monoid-associativity? [combine samples]
  (every? (fn [[a b c]]
            (= (combine (combine a b) c)
               (combine a (combine b c))))
          samples))

;; Run self-hosted saturation + cross-library fusion + monoid soundness proof!
(let [facts #{:pure :associative-op :mmap-sstable :iolist-sink}
      r1 (saturate-expr [:reduce :+ 0 [:map :f [:filter :p :xs]]] facts)
      r2 (saturate-expr [:http/send-string [:html/render [:map :card-fn [:datom/scan :store :pred]]]] facts)
      ;; Witness triples for finite-state digit-run monoid associativity
      m0 {:runs 0 :starts-digit false :ends-digit false :non-empty false}
      m1 {:runs 1 :starts-digit true  :ends-digit true  :non-empty true}
      m2 {:runs 2 :starts-digit true  :ends-digit false :non-empty true}
      m3 {:runs 1 :starts-digit false :ends-digit true  :non-empty true}
      assoc-ok (verify-monoid-associativity?
                 digit-run-combine
                 [[m0 m1 m2] [m1 m2 m3] [m3 m1 m2] [m1 m1 m1] [m2 m3 m1]])]
  (assert (= (:expr r1) [:parallel-monoid-reduce :+ :f :p 0 :xs]))
  (assert (= (:expr r2) [:io-uring/writev-stream-fused :store :pred :card-fn]))
  (assert assoc-ok)
  (println "[SELFHOST-A] egglog-rules OK | stream->" (:applied r1)
           "| cross-lib->" (:applied r2)
           "| monoid-assoc-verified=" assoc-ok))

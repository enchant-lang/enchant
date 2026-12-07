(ns enchant-next.selfhost.frontier7-living-image-time-travel)

;; ============================================================================
;; Frontier VII Prototype: Bitemporal Living Image (Zero Image Rot!),
;; Time-Travel `as-of`, What-If World Branching & Moldable Inspector Views
;;
;; Classic Smalltalk/Lisp images drifted into irreproducible mutable RAM dumps.
;; Here the ENTIRE living image is an immutable bitemporal Datom event log:
;;   - Instant resumption + time-travel (`as-of tx`)
;;   - Cheap speculative branching (`branch-from tx`) for safe experimentation
;;   - Moldable inspector rendering specialized views by object kind!
;; ============================================================================

(defn new-living-image []
  {:tx-log [] :next-tx 1})

(defn image-transact [img datoms]
  (let [tx-id (:next-tx img)
        entry {:tx tx-id :datoms datoms}]
    {:tx-id tx-id
     :img (assoc img
                 :tx-log (conj (:tx-log img) entry)
                 :next-tx (+ tx-id 1))}))

;; Materialize the exact world state at ANY historical transaction `as-of-tx`!
(defn image-as-of [img as-of-tx]
  (reduce (fn [world entry]
            (if (<= (:tx entry) as-of-tx)
              (reduce (fn [w [op e a v]]
                        (if (= op :add)
                          (assoc-in w [e a] v)
                          (update w e (fn [m] (dissoc (or m {}) a)))))
                      world
                      (:datoms entry))
              world))
          {}
          (:tx-log img)))

;; Speculative World Branching: fork a zero-copy "what-if" sandbox from any past tx!
(defn image-branch-from [img base-tx]
  (let [prefix (vec (filter (fn [e] (<= (:tx e) base-tx)) (:tx-log img)))]
    {:tx-log prefix :next-tx (+ base-tx 1)}))

;; Moldable Inspector (Glamorous Toolkit style): every object kind renders its
;; own custom domain view instead of a generic raw map dump!
(defn mold-inspect [obj]
  (let [k (:kind obj)]
    (cond
      (= k :actor)
      [:inspector/actor {:pid (:pid obj) :state (:state obj)}
       [:bar {:label "Arena" :used (:arena-b obj) :cap (:cap-b obj)}]
       [:badge (str "mailbox=" (:qlen obj))]]

      (= k :egraph)
      [:inspector/egraph {:rounds (:rounds obj)}
       [:metric (str "cost " (:before obj) " -> " (:after obj))]
       [:code (:extracted obj)]]

      (= k :proof)
      [:inspector/proof {:verified (:verified obj)}
       [:formula (:invariant obj)]
       [:badge (str "kernel-loc=" (:kernel-loc obj))]]

      :else
      [:inspector/raw obj])))

;; Run bitemporal living image + time-travel + speculative fork + moldable views!
(let [img0 (new-living-image)
      t1 (image-transact img0 [[:add :realm/web :code/rev 1]
                               [:add :realm/web :heap/cap 8192]
                               [:add :actor/1 :kind :actor]
                               [:add :actor/1 :pid 101]
                               [:add :actor/1 :arena-b 1024]
                               [:add :actor/1 :cap-b 8192]
                               [:add :actor/1 :qlen 0]
                               [:add :actor/1 :state :waiting]])
      t2 (image-transact (:img t1) [[:add :realm/web :code/rev 2]
                                    [:add :actor/1 :qlen 3]])
      t3 (image-transact (:img t2) [[:add :realm/web :code/rev 3]
                                    [:add :actor/1 :arena-b 4096]])
      img3 (:img t3)
      ;; Time-travel query: inspect exact world at tx 1 vs tx 3!
      w-tx1 (image-as-of img3 1)
      w-tx3 (image-as-of img3 3)
      ;; Fork a speculative "what-if" branch from tx 2 without touching main image!
      branch (image-branch-from img3 2)
      tb (image-transact branch [[:add :realm/web :code/rev 99]])
      w-branch (image-as-of (:img tb) 99)
      ;; Moldable views over live actor, e-graph, and PDR proof certificate
      v-actor (mold-inspect (get w-tx3 :actor/1))
      v-eg (mold-inspect {:kind :egraph :rounds 3 :before 120 :after 4 :extracted "ParallelMonoidReduce"})
      v-proof (mold-inspect {:kind :proof :verified true :invariant "(and (>= y 0) (>= x 0))" :kernel-loc 25})]
  (assert (= (get-in w-tx1 [:realm/web :code/rev]) 1))
  (assert (= (get-in w-tx3 [:realm/web :code/rev]) 3))
  (assert (= (get-in w-branch [:realm/web :code/rev]) 99))
  ;; Main image untouched by speculative branch!
  (assert (= (get-in (image-as-of img3 99) [:realm/web :code/rev]) 3))
  (assert (= (first v-actor) :inspector/actor))
  (assert (= (first v-eg) :inspector/egraph))
  (assert (= (first v-proof) :inspector/proof))
  (println "[FRONTIER-VII] Living Bitemporal Image OK | tx1-rev=" (get-in w-tx1 [:realm/web :code/rev])
           "| tx3-rev=" (get-in w-tx3 [:realm/web :code/rev])
           "| fork-rev=" (get-in w-branch [:realm/web :code/rev])
           "| MoldableViews=3/3"))

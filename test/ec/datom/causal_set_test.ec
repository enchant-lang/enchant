(ns datom.causal-set-test
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit]
            [ec.dev.check.verify.model :as model]))

(def p (a/causal-plan "desk" {:team :set}))
(def old (a/plan "desk" (:policies p)))
(def root (store/fresh-path ".causal-set"))
(defn open [suffix]
  (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) a/schema))
(defn clear! [suffix]
  (doseq [ext ["" ".blobs"]] (ec.io.fs/rm-rf (str root suffix ext))))
(defn edit [db nonce verb] (a/prepare db p nonce [["job" :team verb "Ada"]]))
(defn parents [e] (last (first (:ops e))))
(defn members [db] (:value (a/inspect db p "job" :team)))

;; Three siblings all observed the initial add, never one another.
;; A remove on one branch cannot withdraw either sibling add.
(defn history [events order]
  (let [name (apply str order) c (open name)]
    (try
      (a/accept! c p (first events))
      (loop [remaining order children #{}]
        (if (seq remaining)
          (let [i (first remaining)
                expected (if (= 3 i) children (conj children (:id (nth events i))))
                e (nth events i)]
            (a/accept! c p e)
            (and (:duplicate (a/accept! c p e))
                 (= expected (set (parents (edit (d/db c) "check" :remove))))
                 (= (if (seq expected) ["Ada"] []) (members (d/db c)))
                 (recur (rest remaining) expected)))
          (let [withdraw (edit (d/db c) "all" :remove)]
            (a/accept! c p withdraw)
            (and (= [] (members (d/db c)))
                 (empty? (:live (audit/compare-cut (d/db c) p)))))))
      (finally (d/close! c) (clear! name)))))

(let [src (open "src")]
  (try
    (let [base (edit (d/db src) "init" :insert)
          _ (a/accept! src p base)
          db (d/db src)
          x (edit db "x" :insert) y (edit db "y" :insert) z (edit db "z" :remove)
          orders [[1 2 3] [1 3 2] [2 1 3] [2 3 1] [3 1 2] [3 2 1]]
          proof (model/forall (model/gen-elements orders) #(history [base x y z] %) {})]
      (assert (= [(:id base)] (parents x) (parents y) (parents z)))
      (assert (= :proven-bounded (:modality proof)))
      (assert (= 6 (:tried proof)))
      (assert (try (a/envelope old "x" (:ops x) nil) false
                   (catch e (= :invalid-op (:kind (ex-data e))))))
      (assert (try (a/accept! src p (a/envelope p "wrong" [["job" :team :insert "Bo" [(:id base)]]] nil))
                   false (catch e (= :missing-parent (:kind (ex-data e))))))
      (doseq [i (range 20)]
        (let [e (edit (d/db src) (str "repeat" i) :insert)]
          (assert (= 1 (count (parents e))))
          (assert (empty? (:delta (a/accept! src p e))))))
      (assert (= 1 (count (:live (audit/compare-cut (d/db src) p)))))
      (let [removal (edit (d/db src) "end" :remove)]
        (assert (= 1 (count (parents removal))))
        (a/accept! src p removal)
        (assert (= [] (members (d/db src))))))
    (finally (d/close! src) (clear! "src"))))

;; Model the live tags of one unusually wide concurrent member without
;; persisting thousands of edits. A partial removal must never leak out.
(let [tags (set (mapv #(a/digest ["insert" %]) (range 2048)))]
  (with-redefs [a/head (fn [_ _] {}) a/row (fn [_ _ _ _] {:sync/state {"Ada" tags}})]
    (assert (try (edit nil "drop" :remove) false (catch e (= :oversize-edit (:kind (ex-data e))))))
    (assert (try (a/envelope p "large" [["job" :team :insert "Ada" (vec (take 17 (sort tags)))]] nil)
                 false (catch e (= :invalid-op (:kind (ex-data e))))))
    (let [seen (parents (edit nil "bounded" :insert))]
      (assert (= 16 (count seen)))
      (assert (every? #(contains? tags %) seen)))))

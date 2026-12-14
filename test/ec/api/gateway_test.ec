(ns api.gateway-test
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.ballot :as b]
            [ec.io.api.gateway :as gate] [ec.dev.check.verify.model :as model]))

(def p (a/causal-plan "office" {:owner :register}))
(def names ["A" "B" "C"])
(def group (b/group "host" names))
(def root (store/fresh-path ".gateway"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn edit! [c nonce job]
  (let [e (a/prepare (d/db c) p nonce [[job :owner :put "Ada"]])]
    (a/accept! c p e)
    e))

(let [voters (mapv #(open % b/schema) names)
      peers (mapv b/local voters names)
      dir (fn [is] (b/directory group (mapv #(nth peers %) is)))
      left (dir [0 1]) right (dir [1 2]) last-pair (dir [0 2])
      x (open "x" a/schema) y (open "y" a/schema)
      read-at (fn [route owner c] (gate/resolver route "feed" p "review" owner c))]
  (try
    (doseq [n (range 3)] (b/enroll! (nth voters n) group (nth names n)))
    (let [e (edit! x "x" "one") f (edit! y "y" "two")
          first-state (gate/assign! left "feed" p "review" nil "east" x [(:id e)])
          east (read-at left "east" x) west (read-at right "west" y)
          initial (east)
          change #(gate/assign! right "feed" p "review" first-state "west" y [(:id f)])]
      (assert (string? initial))
      (assert (nil? (west)))
      (assert (= :no-quorum (refused (read-at (dir [0]) "east" x))))
      (assert (= :wrong-gateway (refused #(gate/current! left "feed" p "other"))))
      ;; Matching heights cannot replace the missing assignment.
      (assert (= :behind (refused change)))
      (assert (= initial (east)))
      (a/accept! y p e)
      (let [second-state (change)]
        (assert (= 2 (count (:floor second-state))))
        (assert (nil? (east)))
        (assert (string? (west)))
        (assert (= :behind (refused (read-at right "west" x))))
        (assert (= :route-changed (refused change)))
        (a/accept! x p f)
        (let [back (gate/assign! last-pair "feed" p "review" second-state "east" x [])
              returned (east)]
          (assert (and (string? returned) (not= initial returned)))
          (assert (nil? (west)))
          (let [closed (gate/withdraw! right "feed" p "review" back)]
            (assert (= :withdrawn (refused #(gate/assign! left "feed" p "review" closed "east" x []))))
            (assert (= :route-changed (refused #(gate/assign! left "feed" p "review" nil "east" x []))))
            (doseq [route [left right last-pair]]
              (assert (= closed (gate/current! route "feed" p "review")))
              (assert (nil? ((read-at route "east" x)))))))))
    (finally
      (doseq [c (into voters [x y])] (d/close! c))
      (doseq [n (into names ["x" "y"]) ext ["" ".blobs"]]
        (ec.io.fs/rm-rf (str root n ext))))))

;; Model the gate separately from the provider's decision. A local allow
;; cannot compensate for a missing vote, a different owner or a stale copy.
(defn gate-law [[owner quorum covered scope]]
  (let [dir {:ballot/group (:id group)}
        id (a/digest ["required"])
        state {:kind :gateway.v1 :owner owner :revision 3 :stream "feed" :scope scope
               :group (:id group) :policy (:version p) :floor [id]}
        allowed (and quorum covered (= "review" scope) (= "east" owner))]
    (with-redefs [b/latest! (fn [& _] (a/check quorum :no-quorum) state)
                  a/snapshot! (fn [_ _ ids] (a/check (and covered (= [id] ids)) :behind) {})]
      (let [resolve (gate/resolver dir "feed" p "review" "east" {})]
        (= allowed (string? (try (resolve) (catch e nil))))))))

(let [cases (vec (for [owner ["east" "west" nil] quorum [true false]
                       covered [true false] scope ["review" "other"]]
                   [owner quorum covered scope]))
      proof (model/forall (model/gen-elements cases) gate-law {})]
  (assert (= :proven-bounded (:modality proof)))
  (assert (= 24 (:tried proof))))

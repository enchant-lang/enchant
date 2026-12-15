(ns datom.generation-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.generation :as route] [dev.verify.model :as model]))

(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))
(defn attempt [f] (try (f) (catch e (:kind (ex-data e)))))
(defn open [path schema]
  (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(defn clear! [path]
  (doseq [ext ["" ".blobs"]] (ec.io.files/rm-rf (str path ext))))
(defn with-stores! [path f]
  (let [directory (open (str path "routes") route/schema)
        old (open (str path "a") sub/schema) fresh (open (str path "b") sub/schema)]
    (try (f directory {"a" old "b" fresh} old fresh)
         (finally (doseq [c [directory old fresh]] (d/close! c))))))

(defn interrupt! [phase wanted]
  (when (= phase wanted) (throw (ex-info "Lost reply" {:kind :lost}))))

;; A crash after any durable step. Race a late append on the old store
;; or an extra import on the candidate. Unreachable cuts are excluded.
(def cases [[:none :intent] [:none :reserve] [:none :retire] [:none :decision]
            [:writer :reserve] [:writer :decision] [:import :decision]])

(defn check! [source view reference [race phase]]
  (let [path (store/fresh-path ".rotate")]
    (try
      (let [[first-route writer importer]
            (with-stores! path
              (fn [directory stores old fresh]
                (let [writer (log/handoff! old "counts" 0 nil "old")
                      importer (log/handoff! fresh "counts" 0 nil "import")
                      start (route/start! directory feed "a" old writer)
                      propose! (fn [] (route/prepare! directory feed start stores "b"
                                        importer source view [] nil))
                      commit log/apply! handoff log/handoff!]
                  (sub/accept-page! old writer feed (sub/page! reference feed 0 1))
                  (assert (= :diverged (attempt propose!)))
                  (sub/accept-page! fresh importer feed (sub/page! reference feed 0 1))
                  (assert (= :wrong-store (attempt #(route/recover! directory feed {"a" fresh}))))
                  (assert (= :duplicate-store
                             (attempt #(route/prepare! directory feed start stores "a"
                                         writer source view [] nil))))
                  (assert (= start (route/status! directory feed)))
                  (let [drive!
                        (fn []
                          (propose!)
                          (assert (= :route-changed (attempt propose!)))
                          (assert (= :wrong-store (attempt #(route/recover! directory feed {"a" old}))))
                          (case race
                            :writer (sub/advance! old writer feed source view [] nil)
                            :import (sub/accept-page! fresh importer feed (sub/page! reference feed 1 1))
                            :none nil)
                          (route/recover! directory feed stores))]
                    (with-redefs
                      [log/apply! (fn [out entry plan & args]
                                    (let [result (apply commit out entry plan args)]
                                      (when (= "generation.v1" (:command entry))
                                        (interrupt! phase (if (= 2 (:position entry)) :intent :decision)))
                                      result))
                       log/handoff! (fn [out stream n previous owner]
                                      (let [result (handoff out stream n previous owner)]
                                        (interrupt! phase (if (= previous writer) :retire :reserve))
                                        result))]
                      (assert (= :lost (attempt drive!)))))
                  [start writer importer])))]
        (with-stores! path
          (fn [directory stores old fresh]
            (let [before (route/status! directory feed)
                  _ (assert (= (if (= phase :decision) 3 2) (:revision before)))
                  _ (assert (= :directory-regressed
                               (attempt #(route/recover! directory feed stores (assoc first-route :revision 4)))))
                  _ (assert (= :directory-regressed
                               (attempt #(route/status! directory feed (assoc-in first-route [:active :name] "x")))))
                  ;; Interleave recovery immediately before the private
                  ;; result would return to the caller.
                  _ (when (= :retire phase)
                      (let [project (fn [out] (sub/next-change! out feed nil))]
                        (assert (= (project old) (route/read! directory feed stores before project)))
                        (assert (= :route-changed
                                   (attempt #(route/read! directory feed stores before
                                               (fn [out]
                                                 (let [row (project out)]
                                                   (route/recover! directory feed stores)
                                                   row))))))))
                  after (route/recover! directory feed stores first-route)
                  active (:active after)
                  current (get stores (:name active))
                  publish! (fn [c t] (sub/advance! c t feed source view [] nil))]
              (assert (= (if (= race :none) "b" "a") (:name active)))
              (assert (= 3 (:revision after)))
              (assert (nil? (:pending after)))
              (assert (= :route-changed
                         (attempt #(route/prepare! directory feed first-route stores "b"
                                     importer source view [] nil))))
              (when (= race :none)
                (assert (= :writer-fenced (attempt #(publish! old writer))))
                (assert (= :writer-fenced (attempt #(publish! fresh importer)))))
              (assert (= 2 (publish! current (:token active)) (publish! current (:token active))))
              (assert (= (sub/page! reference feed 0 2) (sub/page! current feed 0 2)))
              (assert (= (sub/next-change! reference feed nil)
                         (route/read! directory feed stores after #(sub/next-change! % feed nil))))
              (assert (= after (route/recover! directory feed stores)))
              true))))
      (finally (doseq [suffix ["routes" "a" "b"]] (clear! (str path suffix)))))))

(let [path (store/fresh-path ".origin")
      src (open (str path "src") a/schema) view (open (str path "view") g/schema)
      out (open (str path "out") sub/schema) token (log/handoff! out "counts" 0 nil "writer")]
  (try
    (doseq [[id ops] [["first" [["visit" :owner :put "Ada"] ["Ada" :status :put "free"]]]
                      ["second" [["Ada" :status :put "busy"]]]]]
      (a/accept! src policy (a/prepare (d/db src) policy id ops))
      (g/advance! src view query 8 16384 nil)
      (sub/advance! out token feed src view [] nil))
    (let [proof (model/forall (model/gen-elements cases) #(check! src view out %) {})]
      (assert (= :proven-bounded (:modality proof)))
      (assert (= 7 (:tried proof))))
    (finally
      (doseq [c [src view out]] (d/close! c))
      (doseq [name ["src" "view" "out"]] (clear! (str path name))))))

;; Simulated committed input. No agreement protocol or remote effect.
(ns research.connected-datom-consistency.assignment
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.replica.apply :as r]
            [datom.store-durable :as disk]))

(def schema
  [{:db/ident :deal/id :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :deal/rep :db/valueType :db.type/string}])

(defn entry [i id who]
  {:stream "team" :position i :id id :command "assign" :input {:rep who}})

(defn decide [db command input]
  (when-not (= "assign" command) (throw (ex-info "Unexpected command" {})))
  (if-let [rep (:deal/rep (d/entity db [:deal/id "deal"]))]
    {:tx [] :result {:rejected rep}}
    {:tx [{:db/id -1 :deal/id "deal" :deal/rep (:rep input)}]
     :result {:assigned (:rep input)}}))

(defn open-team [path]
  (let [c (d/connect-with (disk/open path) schema)]
    (r/install! c)
    c))

(defn with-team [path f]
  (let [c (open-team path)]
    (try (f c) (finally (d/close! c)))))

(defn verify! [label ok]
  (when-not ok (throw (ex-info "Assignment invariant failed" {:check label}))))

(defn refused [f]
  ;; The native CLI wraps the exception data inside a message at this boundary.
  ;; Only use this fallback in the probe, never for a business decision.
  (try (f) nil
    (catch error
      (or (:kind (ex-data error))
          (some (fn [k]
                  (when (str/includes? (str error)
                          (str "Replica command refused, :data {:kind " k "}")) k))
                [:out-of-order :replica-behind :operation-conflict])))))

(defn exercise [path first-op next-op]
  (let [winner (get-in first-op [:input :rep])
        receipt (with-team path
          (fn [c]
            (verify! :gap (= :out-of-order (refused #(r/apply! c next-op decide))))
            (r/apply! c first-op decide)))]
    (verify! :win (= {:assigned winner} (:result receipt)))
    (with-team path
      (fn [c]
        (verify! :lag (= :replica-behind (refused #(r/db-at-least c "team" 2))))
        (let [other (r/apply! c next-op decide)
              retry (r/apply! c first-op (fn [_ _ _] (throw (ex-info "Replay ran twice" {}))))
              db (r/db-at-least c "team" 2)]
          (verify! :replay (= receipt retry))
          (verify! :rejected (= {:rejected winner} (:result other)))
          (verify! :conflict (= :operation-conflict
                      (refused #(r/apply! c (assoc first-op :input (:input next-op)) decide))))
          (verify! :position (= 2 (r/position db "team")))
          (verify! :assignee (= winner (:deal/rep (d/entity db [:deal/id "deal"]))))
          [retry other])))))

(defn trial []
  (let [prefix (str "/tmp/ec-assignment-" (ec.sys/pid) "-" (ec.sys/unique-id))
        paths (mapv #(str prefix %) ["-a" "-b" "-reverse"])]
    (try
      (let [x (entry 1 "x" "Sam") y (entry 2 "y" "Ali")
            a (exercise (first paths) x y)
            b (exercise (second paths) x y)
            reverse-order (exercise (last paths) (assoc y :position 1) (assoc x :position 2))]
        (verify! :same (= a b))
        (verify! :reverse (not= a reverse-order))
        (println {:same-order a :reverse-order reverse-order}))
      (finally
        (doseq [path paths]
          (ec.io.fs/rm-rf path)
          (ec.io.fs/rm-rf (str path ".blobs")))))))
(trial)

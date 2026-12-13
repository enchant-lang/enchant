(ns datom.dbsp.replica
  "Durable private projections for bounded dependent reads. The authenticated
   publisher owns the stream, its epoch and its ordered positions. A receipt
   is never authority to release a row."
  (:require [datom :as d] [datom.replica.apply :as log] [datom.dbsp.join :as join]))

(def ^:private interval 16)
(def ^:private command "joined-projection-v1")

(defn- ensure! [ok]
  (when-not ok (throw (ex-info "Invalid projection stream" {:kind :invalid-projection}))))

(defn- receipt [db stream n]
  (let [r (d/entity db [:replica/operation (str stream "/" n)])
        entry (:replica/entry r)]
    (ensure! (and (= command (:command entry)) (= stream (:stream entry)) (= n (:position entry))))
    r))

(defn- restore [db stream n]
  (let [base (- n (mod n interval))
        start (if (zero? base) (join/replica stream 0 :target {} {})
                (let [snap (get-in (receipt db stream base) [:replica/result :result :snapshot])]
                  (ensure! (and (= stream (:lineage snap)) (= base (:position snap))))
                  snap))]
    (loop [v start i (inc base)]
      (if (> i n) (assoc v :delta [] :visited 0)
        (let [next (join/advance v (get-in (receipt db stream i) [:replica/entry :input]))]
          (ensure! (= i (:position next)))
          (recur next (inc i)))))))

(defn recover
  "Return a replacement view from one immutable basis. Reject lagging stores.
   Restore at most 15 patches after the most recent snapshot."
  [conn stream floor]
  (let [db (log/db-at-least conn stream floor)]
    (restore db stream (log/position db stream))))

(defn- valid-side? [m field]
  (and (map? m) (<= (count m) 128)
       (every? (fn [[id row]]
                 (and (string? id) (seq id)
                      (or (nil? row)
                          (and (map? row) (= #{:id field} (set (keys row)))
                               (= id (:id row)) (some? (get row field))
                               (if (= field :target) (string? (:target row))
                                 (or (keyword? (:value row)) (string? (:value row)))))))) m)))

(defn commit!
  "Consume a trusted ordered patch on a dedicated stream. Install
   datom.replica.apply/schema first. Exact duplicates return their original
   position. Pass the current handoff token on an enrolled source.
   Never apply a receipt to a device as a new delta."
  ([conn stream batch] (commit! conn stream batch nil))
  ([conn stream batch token]
   (let [n (:position batch)]
     (ensure! (and (= stream (:lineage batch))
                   (= #{:position :lineage :left :right} (set (keys batch)))
                   (valid-side? (:left batch) :target) (valid-side? (:right batch) :value)))
     (:position
       (log/apply! conn {:stream stream :id (str n) :position n :command command :input batch}
         (fn [db _ patch]
           (let [next (join/advance (restore db stream (dec n)) patch)
                 state (:state next)]
             (ensure! (and (= n (:position next)) (<= (count (:l-map state)) 64)
                           (<= (count (:r-by-k state)) 64)))
             {:tx [] :result (if (zero? (mod n interval))
                               {:snapshot (dissoc next :delta :visited)} {})}))
         token)))))

(defn committed-page!
  "Read up to 64 private patches after a follower position. The high-water
   mark and every patch come from one synced source basis. Use one dedicated
   stream per authority partition and deliver over authenticated transport."
  [source stream after limit]
  (ensure! (and (ec.lang.types/integer? limit) (<= 1 limit 64)))
  (let [db (log/committed-db! source stream after)
        high (log/position db stream)
        size (min limit (- high after))]
    {:stream stream :after after :through (+ after size) :high high
     :patches (mapv (fn [i]
                      (get-in (receipt db stream (+ after (inc i))) [:replica/entry :input]))
                    (range size))}))

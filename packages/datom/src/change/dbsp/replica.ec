(ns datom.change.dbsp.replica
  "Durable private projections for bounded dependent reads. The authenticated
   publisher owns the stream, its epoch and its ordered positions. A receipt
   is never authority to release a row."
  (:require [datom :as d] [datom.replica.apply :as log] [datom.change.dbsp.join :as join]))

(def ^:private interval 16)
(def ^:private command "joined-projection-v1")
(def ^:private published "joined-source-v1")

(defn- ensure! [ok]
  (when-not ok (throw (ex-info "Invalid projection stream" {:kind :invalid-projection}))))

(defn- receipt [db stream n]
  (let [r (d/entity db [:replica/operation (str stream "/" n)])
        entry (:replica/entry r)]
    (ensure! (and (= stream (:stream entry)) (= n (:position entry))
                  (= (if (get-in entry [:input :source]) published command) (:command entry))))
    r))

(defn- patch-at [db stream n]
  ;; Authority metadata belongs only to the source log.
  (select-keys (get-in (receipt db stream n) [:replica/entry :input])
               [:lineage :position :left :right]))

(defn- restore [db stream n]
  (let [base (- n (mod n interval))
        start (if (zero? base) (join/replica stream 0 :target {} {})
                (let [snap (get-in (receipt db stream base) [:replica/result :result :snapshot])]
                  (ensure! (and (= stream (:lineage snap)) (= base (:position snap))))
                  snap))]
    (loop [v start i (inc base)]
      (if (> i n) (assoc v :delta [] :visited 0)
        (let [next (join/advance v (patch-at db stream i))]
          (ensure! (= i (:position next)))
          (recur next (inc i)))))))

(defn recover
  "Return a replacement view from one synced immutable basis. Reject lagging stores.
   Restore at most 15 patches after the most recent snapshot."
  [conn stream floor]
  (let [db (log/committed-db! conn stream floor)]
    (restore db stream (log/position db stream))))

(defn- projected-value? [v]
  ;; ETF reserves these atoms for nil and booleans in nested terms.
  (or (string? v) (and (keyword? v) (not (contains? #{:nil :true :false} v)))))

(defn- valid-side? [m field]
  (and (map? m) (<= (count m) 128)
       (every? (fn [[id row]]
                 (and (string? id) (seq id)
                      (or (nil? row)
                          (and (map? row) (= #{:id field} (set (keys row)))
                               (= id (:id row)) (some? (get row field))
                               (if (= field :target) (string? (:target row))
                                 (projected-value? (:value row))))))) m)))

(defn- digest [v]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (ec.data.bytes/term-encode v)) :lower))

(defn- prefix [db stream n]
  (if (zero? n) (digest ["datom.join.prefix.v1" stream])
    (get-in (receipt db stream n) [:replica/result :result :prefix])))

(defn- ordered-side [side field]
  ;; Bind deletes separately from updates. The row id equals the map key.
  (mapv (fn [[id row]] (if row [id (get row field)] [id])) (sort-by first side)))

(defn- extend-prefix [prior batch]
  (digest [prior (:position batch) (ordered-side (:left batch) :target)
           (ordered-side (:right batch) :value)]))

(defn- validate-patch! [stream batch]
  (let [n (:position batch)]
    (ensure! (and (map? batch) (ec.core.types/integer? n) (<= 1 n 9223372036854775807)
                  (= stream (:lineage batch))
                  (= #{:position :lineage :left :right} (set (keys batch)))
                  (valid-side? (:left batch) :target) (valid-side? (:right batch) :value)))))

(defn- append! [conn stream batch token source]
  (validate-patch! stream batch)
  (let [n (:position batch)]
    (:position
      (log/apply! conn {:stream stream :id (str n) :position n :command (if source published command)
                        :input (if source (assoc batch :source source) batch)}
        (fn [db _ input]
          (let [prev (when (> n 1) (receipt db stream (dec n)))
                prior (get-in prev [:replica/entry :input :source])
                _ (when prev
                    (ensure! (and (= (:partition prior) (:partition source))
                                  (or (nil? source) (<= (:basis prior) (:basis source))))))
                chain (if prev (get-in prev [:replica/result :result :prefix]) (prefix db stream 0))
                next (join/advance (restore db stream (dec n)) (dissoc input :source))
                state (:state next)]
            (ensure! (and (= n (:position next)) (<= (count (:l-map state)) 64)
                          (<= (count (:r-by-k state)) 64)))
            ;; Legacy receipts have no chain. Never invent a verified prefix
            ;; for a stream whose earlier history was not covered.
            {:tx [] :result (cond-> {}
                              chain (assoc :prefix (extend-prefix chain batch))
                              (zero? (mod n interval)) (assoc :snapshot (dissoc next :delta :visited)))}))
        token))))

(defn commit!
  "Consume a trusted ordered patch on a dedicated stream. Install
   datom.replica.apply/schema first. Exact duplicates return their original
   position. Pass the current handoff token on an enrolled stream.
   Never apply a receipt to a device as a new delta."
  ([conn stream batch] (commit! conn stream batch nil))
  ([conn stream batch token] (append! conn stream batch token nil)))

(defn publish!
  "Append a private host projection at an explicit position. Compute changes
   against the actual stored predecessor, including on retry after restart.
   The caller supplies a reviewed tick from a single authority partition."
  [conn stream n token tick]
  (let [{:keys [state partition basis]} tick]
    (ensure! (and (map? token) (ec.core.types/integer? n) (<= 1 n 9223372036854775807)
                  (vector? partition) (seq partition)
                  (= partition (ec.data.bytes/term-decode (ec.data.bytes/term-encode partition)))
                  (ec.core.types/integer? basis) (<= 0 basis 9223372036854775807)
                  (valid-side? (:l-map state) :target) (valid-side? (:r-by-k state) :value)
                  (<= (count (:l-map state)) 64) (<= (count (:r-by-k state)) 64)
                  (every? some? (vals (:l-map state))) (every? some? (vals (:r-by-k state)))))
    (let [db (log/db-at-least conn stream (dec n))
          before (:state (restore db stream (dec n)))
          batch {:lineage stream :position n
                 :left (join/changes (:l-map before) (:l-map state))
                 :right (join/changes (:r-by-k before) (:r-by-k state))}]
      (append! conn stream batch token {:partition partition :basis basis}))))

(defn committed-page!
  "Read up to 64 private patches after a follower position. The high-water
   mark and every patch come from one synced source basis. An optional byte
   budget bounds the sum of encoded patches before transport framing.
   Deliver only to an authenticated receiver for this stream."
  ([source stream after limit] (committed-page! source stream after limit nil))
  ([source stream after limit byte-budget]
   (ensure! (and (ec.core.types/integer? limit) (<= 1 limit 64)
                 (or (nil? byte-budget)
                     (and (ec.core.types/integer? byte-budget) (pos? byte-budget)))))
   (let [db (log/committed-db! source stream after)
         high (log/position db stream)
         size (min limit (- high after))
         patches (loop [out [] remaining byte-budget]
                   (if (= size (count out)) out
                     (let [batch (patch-at db stream (+ after (inc (count out))))
                           left (when remaining
                                  (- remaining (ec.data.bytes/size (ec.data.bytes/term-encode batch))))]
                       (if (and left (neg? left))
                         (if (seq out) out
                           (throw (ex-info "Patch exceeds transfer budget" {:kind :oversize-patch})))
                         (recur (conj out batch) left)))))
         through (+ after (count patches))]
     {:stream stream :after after :through through :high high
      :from-prefix (prefix db stream after) :through-prefix (prefix db stream through)
      :patches patches})))

(defn accept-page!
  "Apply a page from an authenticated source to a dedicated follower.
   Validate lineage, ordered contents and the local predecessor before
   writing. Each position is a separate synced transaction. Retry the
   same page after interruption. Returns the actual durable position."
  [conn stream page]
  (let [{:keys [after through high patches from-prefix through-prefix]} page]
    (ensure! (and (map? page) (= stream (:stream page))
                  (every? ec.core.types/integer? [after through high])
                  (<= 0 after through high 9223372036854775807)
                  (vector? patches) (= (- through after) (count patches))
                  (<= (count patches) 64) (or (= high through) (seq patches))
                  (string? from-prefix) (string? through-prefix)))
    (let [db (log/committed-db! conn stream after)]
      (when-not (= from-prefix (prefix db stream after))
        (throw (ex-info "Follower prefix disagrees with source" {:kind :prefix-conflict})))
      (let [end (reduce (fn [[pos chain] batch]
                          (validate-patch! stream batch)
                          (ensure! (= (inc pos) (:position batch)))
                          [(:position batch) (extend-prefix chain batch)])
                        [after from-prefix] patches)]
        (ensure! (= [through through-prefix] end))))
    (doseq [batch patches] (commit! conn stream batch))
    (log/position (log/committed-db! conn stream through) stream)))

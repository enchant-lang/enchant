(ns ui.edit.internal.blocks
  "Range operations shared by both document schemas. Each reducer supplies
   its own index lookup, point mapping, block validation and result builder."
  (:require [ui.edit.internal.registry :as r]
            [ui.edit.internal.mapping :as mapping]))

(defn bounds! [length b from to]
  (when-not (and (int? from) (int? to) (<= 0 from to (length (:text b)))) (r/fail "invalid-range")))

(defn mapped-marks [map-point marks mapping]
  (filterv (fn [m] (< (:from m) (:to m)))
    (mapv (fn [m]
            (let [base {:block (:block (first mapping))}
                  start (map-point (assoc base :offset (:from m) :affinity "left") mapping)
                  end (map-point (assoc base :offset (:to m) :affinity "right") mapping)]
              (assoc m :from (:offset start) :to (:offset end)))) marks)))

(defn calls [b] (into (:wraps b) (mapv :call (:marks b))))

(defn call-ids [doc] (set (mapcat (fn [b] (map :id (calls b))) (:blocks doc))))

(defn new-call! [doc id]
  (when-not (and (mapping/identifier? id) (not (contains? (call-ids doc) id))) (r/fail "duplicate-application")))

(defn restore-blocks [block-index length result doc op]
  (let [ids (:ids op) i (block-index doc (first ids)) n (count ids)]
    (when-not (and (vector? ids) (pos? n) (int? i) (<= (+ i n) (count (:blocks doc)))
                   (= ids (mapv :id (subvec (:blocks doc) i (+ i n))))
                   (= (:expected op) (subvec (:blocks doc) i (+ i n)))
                   (vector? (:blocks op)) (seq (:blocks op))) (r/fail "undo-conflict"))
    (let [before (:expected op) after (:blocks op)
          mapping (cond
                    (and (= 1 n) (= 2 (count after)))
                    [{:kind "split" :block (:id (first before)) :new (:id (second after)) :at (length (:text (first after)))}]
                    (and (= 2 n) (= 1 (count after)))
                    [{:kind "join" :left (:id (first before)) :right (:id (second before)) :at (length (:text (first before)))}]
                    (not= (mapv :id before) (mapv :id after))
                    [{:kind "range" :blocks (mapv :id before) :first (:id (first before)) :last (:id (last before))
                      :from 0 :to (length (:text (last before)))
                      :end {:block (:id (last after)) :offset (length (:text (last after)))}}]
                    :else (vec (keep (fn [old]
                                      (when-let [next (first (filter #(= (:id old) (:id %)) after))]
                                        (when (not= (:text old) (:text next))
                                          {:kind "replace" :block (:id old) :from 0 :to (length (:text old))
                                           :inserted (length (:text next))}))) before)))]
      (result doc i (+ i n) after mapping))))

(defn ordered-range [block-index doc anchor head]
  (let [a (block-index doc (:block anchor)) b (block-index doc (:block head))]
    (when-not (and (int? a) (int? b)) (r/fail "missing-block"))
    (if (or (< a b) (and (= a b) (<= (:offset anchor) (:offset head)))) [anchor head] [head anchor])))

(defn clipped [length slice block from to]
  (bounds! length block from to)
  (assoc block :text (slice (:text block) from to)
               :marks (filterv #(< (:from %) (:to %))
                        (mapv #(assoc % :from (max 0 (- (:from %) from))
                                       :to (- (min to (:to %)) from)) (:marks block)))))

(defn fragment [block-index length slice doc anchor head]
  (let [[a b] (ordered-range block-index doc anchor head) ai (block-index doc (:block a)) bi (block-index doc (:block b))]
    (mapv (fn [i] (let [block (nth (:blocks doc) i)]
                    (clipped length slice block (if (= ai i) (:offset a) 0)
                                   (if (= bi i) (:offset b) (length (:text block)))))) (range ai (inc bi)))))

(defn shifted [marks by]
  (mapv #(assoc % :from (+ by (:from %)) :to (+ by (:to %))) marks))

(defn replacement-fragment [block block? doc op]
  (let [seed (:seed op)]
    (when-not (mapping/identifier? seed) (r/fail "invalid-paste-id"))
    (let [fragments (if (contains? op :fragment) (:fragment op)
                      (mapv #(block "fragment" %) (split (replace-str (replace-str (:text op) "\r\n" "\n") "\r" "\n") "\n")))]
      (when-not (and (vector? fragments) (<= 1 (count fragments) 128) (every? block? fragments)) (r/fail "invalid-fragment"))
      (let [ids (vec (distinct (mapcat (fn [b] (map :id (calls b))) fragments)))
            rename (into {} (map-indexed (fn [i id] [id (str seed "/a/" i)]) ids))
            rename-call (fn [c] (assoc c :id (get rename (:id c))))]
        (when (some (call-ids doc) (vals rename)) (r/fail "duplicate-application"))
        (mapv (fn [b] (assoc b :wraps (mapv rename-call (:wraps b))
                               :marks (mapv #(assoc % :call (rename-call (:call %))) (:marks b)))) fragments)))))

(defn attempt [apply-op registry doc op]
  (try (assoc (apply-op registry doc op) :ok true)
       (catch error {:ok false :reason (get (ex-data error) :edit/error "edit-failed")})))

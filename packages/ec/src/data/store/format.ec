(ns ec.data.store.format
  "Binary WAL framing shared by the eager and indexed snapshot readers.")

(def ^:private WAL-MAGIC "ECWL")
(def ^:private OP-PUT 1)
(def ^:private OP-DEL 2)
(defn- pack [spec] (ec.data.bytes/pack spec))
(defn- cat-bytes [xs] (ec.data.bytes/concat xs))
(defn- size [b] (ec.data.bytes/size b))
(defn- path [dir file] (str dir "/" file))

(defn frame
  "One WAL record: magic, op, payload length, payload, CRC-32 of the rest."
  [op payload]
  (let [head (pack [:bytes WAL-MAGIC :u8 op :u32 (size payload)])
        crc (ec.data.bytes/crc32 payload (ec.data.bytes/crc32 head 0))]
    (cat-bytes [head payload (pack [:u32 crc])])))

(defn put-payload [k v]
  (cat-bytes [(pack [:u32 (size k)]) k v]))

(defn batch-payload [ops]
  (cat-bytes
    (into [(pack [:u32 (count ops)])]
          (mapcat (fn [op]
                    (let [put? (= :put (nth op 0)) k (nth op 1) v (nth op 2)]
                      [(pack [:u8 (if put? OP-PUT OP-DEL) :u32 (size k) :u32 (if put? (size v) 0)])
                       k
                       (if put? v "")])))
          ops)))

(defn legacy-fjall? [dir]
  (and (ec.io.files/dir? dir)
       (or (ec.io.files/file? (path dir "version")) (ec.io.files/dir? (path dir "partitions")))
       (not (ec.io.files/exists? (path dir "ec.wal")))
       (not (ec.io.files/exists? (path dir "ec.snap")))))

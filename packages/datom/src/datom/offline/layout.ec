;; Explicit persisted-format readers. No Conn, initialization, application
;; callback or current-runtime format admission is involved in offline reads.
(ns datom.offline.layout
 (:require [datom.codec :as codec] [datom.value-codec :as slot]))

(def FIRST-TX 1000000)
(def ENTITY-KEY (ec.data.bytes/from-iolist (list 0 101)))
(def TX-KEY (ec.data.bytes/from-iolist (list 0 116)))
(def FORMAT-KEY (ec.data.bytes/from-iolist (list 0 107)))
(def DERIVED-PREFIX (ec.data.bytes/from-iolist (list 0 100)))
(def INDEXES {1 :eavt 2 :aevt 3 :avet 4 :vaet})
(def TAGS {:eavt 1 :aevt 2 :avet 3 :vaet 4})

(defn refuse! [kind]
 (throw (ex-info "Offline Datom preparation refused; retain the captured generation"
           {:kind kind})))

(defn refuse-with!
 "Refuse with bounded, non-payload diagnostics (schema names, reasons)."
 [kind data]
 (throw (ex-info "Offline Datom preparation refused; retain the captured generation"
           (assoc data :kind kind))))

(defn bytes [values] (ec.data.bytes/from-iolist (to-list values)))
(defn starts? [value prefix]
 (and (ec.core.types/binary? value) (<= (ec.str/byte-size prefix) (ec.str/byte-size value))
      (= (ec.data.bytes/to-list prefix)
         (ec.data.bytes/to-list (ec.str/binary-part value 0 (ec.str/byte-size prefix))))))
;; Native storage can return a byte slice for a key built from UTF-8 text.
(defn- same-key? [key expected]
 (and (= (ec.str/byte-size key) (ec.str/byte-size expected)) (starts? key expected)))
(defn byte-at [value at] (slot/byte-at value at))

(defn prefix [version index components]
 (when-not (get TAGS index) (refuse! :offline-unknown-index))
 (codec/concat-bins
  (into [(bytes [(get TAGS index)])]
        (mapv #(codec/encode-for-format version %) components))))
(defn prefix-end [value] (codec/concat-bins [value (bytes [255])]))
(defn derived-key [ident] (codec/concat-bins [DERIVED-PREFIX (ec.data.bytes/term-encode ident)]))
(defn key-for [version index d]
 (let [[e a v tx op] d]
  (prefix version index
   (case index :eavt [e a v tx op] :aevt [a e v tx op]
               :avet [a v e tx op] :vaet [v a e tx op]
               (refuse! :offline-unknown-index)))))

(declare checked-slot-in)
(defn- checked-etf [raw]
 (ec.data.bytes/decode-persisted raw slot/PAYLOAD-RECORDS))

(defn- checked-slot-in [raw depth]
 ;; Lanes come from the shared payload table (value-codec LANES), the same
 ;; declaration the writer encodes against. An undeclared lane refuses.
 (when-not (and (ec.core.types/binary? raw) (< 0 (ec.str/byte-size raw) 16777217) (< depth 64))
  (refuse! :offline-invalid-slot))
 (let [n (ec.str/byte-size raw) lane (byte-at raw 0) spec (get slot/LANES lane)]
  (case (:shape spec)
   :etf (checked-etf (if (zero? (:offset spec)) raw (ec.str/binary-part raw (:offset spec) (- n (:offset spec)))))
   :datom (do
            (when (or (< n 19) (> (byte-at raw 17) 1)
                      (>= (+ 19 (byte-at raw 18)) n))
             (refuse! :offline-invalid-slot))
            (let [offset (+ 19 (byte-at raw 18))]
             (checked-slot-in (ec.str/binary-part raw offset (- n offset)) (inc depth)))
            (slot/decode-slot raw))
   :fixed (do (when-not (= n (:size spec)) (refuse! :offline-invalid-slot)) (slot/decode-slot raw))
   :bool (do (when (or (not= n 2) (> (byte-at raw 1) 1)) (refuse! :offline-invalid-slot))
             (slot/decode-slot raw))
   :text (slot/decode-slot raw)
   (refuse! :offline-invalid-slot))))

(defn checked-slot
 "Strict supported slot reader. In particular non-0/1 operation bytes cannot
  quietly become retractions. Error data never includes customer payloads."
 [raw]
 (try (checked-slot-in raw 0)
  (catch error
   (if (= :offline-unsupported-payload-encoding (:kind (ex-data error)))
    (refuse! :offline-unsupported-payload-encoding)
    (refuse! :offline-invalid-slot)))))

(defn checked-datom [raw basis]
 (let [d (checked-slot raw)]
  (when-not (and (vector? d) (= 5 (count d))
                (ec.core.types/integer? (get d 0)) (keyword? (get d 1))
                (ec.core.types/integer? (get d 3)) (<= FIRST-TX (get d 3) basis)
                (or (ec.core.compare/= true (get d 4)) (ec.core.compare/= false (get d 4))))
   (refuse! :offline-invalid-datom))
  d))

(def CACHE-IDENTS
 {:datom.attr-basis/build 1
  :datom.current/attribute 2 :datom.current/pair 3 :datom.current/reverse 2
  :datom.index-coverage/avet 2
  :datom.text/indexed 2 :datom.text/ready 2 :datom.text/frequency 3
  :datom.corpus 3
  :datom.query.rank/registry 1 :datom.query.rank/retired 1
  :datom.query.rank/header 2 :datom.query.rank/node 4 :datom.query.rank/member 4})

(defn- derived-class [key]
 (when (> (ec.str/byte-size key) 65536) (refuse! :offline-unknown-metadata))
 (let [ident (try (checked-etf (ec.str/binary-part key 2 (- (ec.str/byte-size key) 2)))
                 (catch _ (refuse! :offline-unknown-metadata)))]
  (when-not (vector? ident) (refuse! :offline-unknown-metadata))
  (cond (= [:datom.attr-basis] ident) :authoritative
        (= (get CACHE-IDENTS (get ident 0)) (count ident)) :cache
        :else (refuse! :offline-unknown-metadata))))

(defn classify
 "Every persisted namespace has a handler or refuses. Recognized disposable
  artifacts are invalidated; their original bytes remain in the sealed backup."
 [key]
 (when-not (and (ec.core.types/binary? key) (pos? (ec.str/byte-size key)))
  (refuse! :offline-unknown-namespace))
 (cond (get INDEXES (byte-at key 0)) {:kind :index :index (get INDEXES (byte-at key 0))}
       (or (same-key? key ENTITY-KEY) (same-key? key TX-KEY)) {:kind :counter}
       (same-key? key FORMAT-KEY) {:kind :format}
       (starts? key DERIVED-PREFIX) {:kind (derived-class key)}
       (or (starts? key (bytes [0 99 1])) (starts? key (bytes [0 99 2]))
           (starts? key (bytes [0 120]))) {:kind :cache}
       :else (refuse! :offline-unknown-namespace)))

(defn- digest-value [value]
 ;; Equal persistent vectors can have different internal trie/tail layouts
 ;; (literal, conj, slice, JSON decoding). Deterministic ETF orders maps, but
 ;; does not erase those implementation details. Rebuild logical vector
 ;; contents, including nested keys/values, before hashing. Ordinary lists
 ;; remain lists; this does not conflate a vector with a protocol list.
 (cond
  (vector? value) (BeamLisp.Vector/new (Enum/map (to-list value) digest-value))
  (ec.core.types/map? value)
   (maps/from_list (Enum/map (maps/to_list value)
                    (fn [pair] (tuple (digest-value (elem pair 0))
                                      (digest-value (elem pair 1))))))
  (ec.core.types/tuple? value)
   (ec.core.collections.tuple/from-list (Enum/map (ec.core.collections.tuple/to-list value) digest-value))
  (ec.core.types/list? value) (Enum/map value digest-value)
  :else value))

(defn digest [value]
 ;; Offline protocol identities must survive a fresh VM and JSON inventory
 ;; transport. This is separate from frozen application identity-v1. Jobs
 ;; remain bound to their exact tool/runtime; do not reinterpret old receipts
 ;; with another runtime or accept alternate hashes after an integrity error.
 (String/downcase (binary/encode_hex
  (crypto/hash :sha256 (ec.data.bytes/term-encode (digest-value value) (list :deterministic))))))

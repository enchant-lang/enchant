;; Pure-Enchant `clojure.core.reducers` implementation.
;; Composes zero-allocation reducible transforms via Enchant's native `eduction`
;; reduce protocol, preserving `reduced` short-circuiting and lazy sources.

(ns ^:native clojure.core.reducers
  (:refer-clojure :exclude [reduce map mapcat filter remove take take-while drop flatten cat]))

(defn monoid
  "Builds a combining fn out of the supplied operator and identity constructor.
   op must be associative and ctor called with no args must return an identity value for it."
  [op ctor]
  (fn m
    ([] (ctor))
    ([a b] (op a b))))

(defn reducer
  "Given a reducible collection, and a transformation function xf,
   returns a reducible collection where any supplied reducing fn will be
   transformed by xf."
  [coll xf]
  (eduction xf coll))

(defn folder
  "Given a foldable collection, and a transformation function xf,
   returns a foldable collection where any supplied reducing fn will be
   transformed by xf."
  [coll xf]
  (eduction xf coll))

(defn reduce
  "Like clojure.core/reduce except when init is not provided, (f) is used
   and maps are reduced with 3-arg (f acc k v) when supported."
  ([f coll] (reduce f (f) coll))
  ([f init coll]
   (if (nil? coll)
     init
     (ec.core/reduce f init coll))))

(defn fold
  "Reduces a collection using a (potentially parallel) reduce-combine strategy.
   The collection is partitioned into groups of approximately n (default 512),
   each of which is reduced with reducef (with a seed value obtained by calling
   (combinef) with no arguments). The results of these reductions are then
   reduced with combinef (default reducef)."
  ([reducef coll] (fold reducef reducef coll))
  ([combinef reducef coll] (fold 512 combinef reducef coll))
  ([_n combinef reducef coll]
   (cond
     (nil? coll)
     (combinef)

     (and (map? coll) (not= :eduction (:__type coll)))
     (reduce-kv reducef (combinef) coll)

     :else
     (ec.core/reduce reducef (combinef) coll))))

(defn map
  "Applies f to every value in the reduction of coll. Foldable."
  ([f] (ec.core/map f))
  ([f coll] (eduction (ec.core/map f) coll)))

(defn mapcat
  "Applies f to every value in the reduction of coll, concatenating the result colls
   of (f val). Foldable."
  ([f] (ec.core/mapcat f))
  ([f coll] (eduction (ec.core/mapcat f) coll)))

(defn filter
  "Retains values in the reduction of coll for which (pred val) returns logical true. Foldable."
  ([pred] (ec.core/filter pred))
  ([pred coll] (eduction (ec.core/filter pred) coll)))

(defn remove
  "Removes values in the reduction of coll for which (pred val) returns logical true. Foldable."
  ([pred] (ec.core/remove pred))
  ([pred coll] (eduction (ec.core/remove pred) coll)))

(defn flatten
  "Takes any nested combination of sequential things and returns their contents as
   a single, flat foldable collection."
  ([]
   (fn [f1]
     (fn flat
       ([] (f1))
       ([acc] (f1 acc))
       ([acc x]
        (if (sequential? x)
          (ec.core/reduce flat acc x)
          (f1 acc x))))))
  ([coll]
   (eduction (flatten) coll)))

(defn take-while
  "Ends the reduction of coll when (pred val) returns logical false."
  ([pred] (ec.core/take-while pred))
  ([pred coll] (eduction (ec.core/take-while pred) coll)))

(defn take
  "Ends the reduction of coll after consuming n values."
  ([n] (ec.core/take n))
  ([n coll] (eduction (ec.core/take n) coll)))

(defn drop
  "Elides the first n values from the reduction of coll."
  ([n] (ec.core/drop n))
  ([n coll] (eduction (ec.core/drop n) coll)))

(defn append!
  "Appends x to mutable/persistent collection acc (returns updated vector)."
  ([] [])
  ([acc x] (conj acc x)))

(defn cat
  "A high-performance combining fn that yields the catenation of the reduced values."
  ([] [])
  ([left right] (into (vec left) right)))

(defn foldcat
  "Equivalent to (fold cat append! coll)."
  [coll]
  (fold cat append! coll))


(defn fold-avx2
  "Execute a fused affine/clamp pipeline (symbolic AST or stage vector) over a native
   f32 TypedBuf handle via Enchant's 8-core L1-tiled AVX2 auto-dispatcher (`ec.compute.simd`)."
  [buf-id pipeline]
  (require '[ec.compute.simd :as _ec_simd])
  (_ec_simd/auto-dispatch-sum buf-id pipeline))

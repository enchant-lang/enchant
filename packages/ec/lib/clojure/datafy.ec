;; Pure-Enchant `clojure.datafy` implementation (Clojure 1.10+ conformant).
;;
;; Implements `datafy` and `nav` over `clojure.core.protocols/Datafiable` and
;; `clojure.core.protocols/Navigable` (both `:extend-via-metadata true`), plus
;; standard Clojure datafication for atoms (`IDeref` -> `[deref-val]`) and
;; `ex-info` exceptions (`Throwable->map` shape), attaching `::obj` and
;; `::class` metadata to transformed IObj results.

(ns clojure.datafy
  (:require [clojure.core.protocols :as p]))

(defn- iobj? [v]
  (or (map? v) (vector? v) (set? v) (list? v) (seq? v) (symbol? v) (fn? v)))

(defn- ex-info-map? [x]
  (and (map? x) (true? (:__ec_ex_info x))))

(defn- ex-info->map [e]
  (let [chain (loop [cur e acc []]
                (if (ex-info-map? cur)
                  (let [entry (cond-> {:type (or (:__ec_ex_type cur) 'clojure.lang.ExceptionInfo)
                                       :message (:message cur)}
                                (some? (:data cur)) (assoc :data (:data cur)))]
                    (recur (:cause cur) (conj acc entry)))
                  (if (some? cur)
                    (conj acc {:type (ec.env/type-tag cur) :message (str cur)})
                    acc)))
        root (last chain)]
    (cond-> {:via chain
             :trace []
             :cause (or (:message root) (:message e))}
      (some? (:data e)) (assoc :data (:data e)))))

(defn- default-datafy [x]
  (let [m (try (meta x) (catch _ nil))
        meta-fn (when (map? m)
                  (or (get m 'clojure.core.protocols/datafy)
                      (get m :clojure.core.protocols/datafy)))]
    (cond
      (fn? meta-fn) (meta-fn x)
      (nil? x) nil
      (atom? x) [@x]
      (ex-info-map? x) (ex-info->map x)
      :else (p/datafy x))))

(defn datafy
  "Attempts to return `x` as data.
   `datafy` will return the value of `clojure.core.protocols/datafy` (honoring
   `:extend-via-metadata` `'clojure.core.protocols/datafy` first, plus built-in
   `IDeref`/atom and `ex-info` conversions). If the value has been transformed
   and supports metadata, it will have `:clojure.datafy/obj` and
   `:clojure.datafy/class` attached in its metadata."
  [x]
  (let [v (default-datafy x)]
    (if (identical? v x)
      v
      (if (iobj? v)
        (vary-meta v assoc
                   :clojure.datafy/obj x
                   :clojure.datafy/class (ec.env/type-tag x))
        v))))

(defn nav
  "Returns (possibly transformed) `v` in the context of `coll` and `k`
   (a key/index or nil). Honors `'clojure.core.protocols/nav` metadata on
   `coll` first, then `clojure.core.protocols/Navigable`. Defaults to `v`."
  [coll k v]
  (let [m (try (meta coll) (catch _ nil))
        meta-fn (when (map? m)
                  (or (get m 'clojure.core.protocols/nav)
                      (get m :clojure.core.protocols/nav)))]
    (if (fn? meta-fn)
      (meta-fn coll k v)
      (p/nav coll k v))))

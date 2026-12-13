;; Index encoding admission. Value-slot encoding and app dataVersion are separate.
(ns datom.key-format (:require [datom.store :as store] [datom.codec :as codec]))

(def KEY (ec.data.bytes/from-iolist (list 0 107)))
(def CURRENT {:version (codec/supported-format-version! codec/INDEX-VERSION)})

(defn- refuse! [found reason]
 (let [version (when (ec.core.types/map? found) (maps/get :version found nil))]
  ;; Unknown metadata may contain unrelated data. Report only a bounded version,
  ;; never the descriptor's contents or a guessed downgrade/relabel operation.
  (throw (ex-info "Datom index format is not supported by this runtime"
           {:kind :incompatible-index-key-format :reason reason
            :expected-version (:version CURRENT)
            :found-version (when (and (ec.core.types/integer? version) (<= 0 version 65535)) version)
            :action :compatible-runtime-or-offline-inventory-required}))))

(defn check!
 "Read-only admission before schema/counter mutation or Db construction.
  A current descriptor is one point read. Missing/nil uses one exact-key probe
  and a bounded emptiness check; nonempty unversioned stores require conversion.
  Stored nil is corruption. The retained format1 encoder preserves legacy reads."
 [st]
 (let [found (store/-get st KEY)]
  (cond
   (ec.core.compare/= found CURRENT) :current
   (some? found) (refuse! found :unsupported-descriptor)
   :else
    (do
     (when (store/entry-present? st KEY) (refuse! nil :malformed-descriptor))
     (if (= 1 codec/INDEX-VERSION)
      :legacy
      (let [counted (store/count-range st nil nil 1)]
       (when (nil? counted) (refuse! nil :bounded-empty-check-required))
       (when (pos? (:count counted)) (refuse! nil :unversioned-nonempty-store))
       :empty))))))

(defn open!
 "Publish the current descriptor for a writable empty store before schema or
  counter mutation. Read-only empty stores defer initialization until admission.
  Existing nonempty unversioned stores require conversion."
 [st]
 (when (and (= :empty (check! st)) (store/write-admitted? st))
  (store/require-write-admission! st)
  (store/-update st KEY
   (fn [found]
    (when (and (some? found) (not (ec.core.compare/= found CURRENT)))
     (refuse! found :unsupported-descriptor))
    CURRENT))) st)

(defn checked-extra-ops
 "Materialize once. Transaction side operations cannot publish, erase or
  relabel index format, including through host list/tuple operation forms."
 [ops]
 (mapv (fn [operation]
         (let [op (store/checked-op operation)]
          (when (ec.core.compare/= KEY (get op 1))
            (throw (ex-info "Index format metadata is reserved for the storage upgrade protocol"
                     {:kind :reserved-index-format-key})))
          op)) ops))

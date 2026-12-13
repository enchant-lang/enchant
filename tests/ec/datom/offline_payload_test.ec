(ns ec.datom.offline-payload-test
  (:require [datom.value-codec :as slot] [datom.offline.layout :as layout]))

(doseq [value [true false 123 "sample" :demo {:n 1}]]
  (assert (= value (layout/checked-slot (slot/encode value)))))
(defn refused? [bytes]
  (try (layout/checked-slot bytes) false (catch _ true)))
(doseq [bad [[2 3] [1 0] [131 97 1 0] [131 108 255 255 255 255] [131 80 0 0 0 1]]]
  (assert (refused? (ec.data.bytes/from-iolist (to-list bad)))))
(let [record {:__struct__ :Elixir.BeamLisp.Record.Datom.Vector.DVec :dim 1 :body "abcd"}]
  (assert (= record (layout/checked-slot (ec.data.bytes/term-encode record))))
  (assert (refused? (ec.data.bytes/term-encode (assoc record :extra 0))))
  (assert (refused? (ec.data.bytes/term-encode (assoc record :__struct__ :unknown)))))

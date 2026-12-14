(ns example.repair-budget
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]))

;; A disconnected peer needs nine short notes followed by seven large ones.
;; Charge the actual transmitted bytes, including base64 padding and newline.
(def path (store/fresh-path ".frames"))
(def p (a/plan "desk" {:note :register}))
(defn open [name] (d/connect-with (disk/open (str path name) {:layout :paged-ranges}) r/schema))
(def small (apply str (repeat 100 "w")))
(def big (apply str (repeat 32768 "x")))
(defn us [] (ec.core.time/monotonic-time :microsecond))

(let [src (open "src") dst (open "dst")
      serve (r/serve src p "peer" 1) key (r/endpoint p "peer" 1)
      pull (fn [budget] (r/round! dst p (fn [_ _] serve) "peer" 1 16 budget))]
  (try
    (doseq [i (range 1 17)]
      (a/accept! src p (a/prepare (d/db src) p (str i)
                         [["job" :note :put (str i (if (<= i 9) small big))]])))
    ;; Use a row cap to learn the exact cost. Repeat with a byte cap only.
    (doseq [n [1 9 16]]
      (let [frame (serve [key 0 (:version p) n 1048576])
            bytes (ec.data.bytes/size frame)]
        (println "Edits" n "bytes" bytes "five page times (us)"
                 (mapv (fn [_]
                         (let [s (us) result (serve [key 0 (:version p) 16 bytes]) t (us)]
                           (assert (= result frame))
                           (- t s))) (range 5)))))
    (let [budget (ec.data.bytes/size (serve [key 0 (:version p) 9 1048576]))
          first-page (pull budget)
          before (d/basis-t (d/db dst))]
      (assert (= [9 7] [(:through first-page) (:pending first-page)]))
      (assert (= :budget-too-small (try (pull budget) (catch e (:kind (ex-data e))))))
      (assert (= before (d/basis-t (d/db dst))))
      (println "The next note cannot fit. Destination stays at edit 9.")
      (assert (zero? (:pending (pull 1048576))))
      (assert (= (a/head (d/db src) p) (a/head (d/db dst) p)))
      (assert (= (str 16 big) (:value (a/inspect (d/db dst) p "job" :note))))
      (println "Larger budget resumed with edit 10. Both replicas agree at 16."))
    (finally
      (d/close! src)
      (d/close! dst)
      (doseq [s ["src" "dst"] ext ["" ".blobs"]] (ec.io.files/rm-rf (str path s ext))))))

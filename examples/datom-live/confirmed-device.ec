(ns example.confirmed-device
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.totals :as totals]))

;; The private host verifies a complete batch before dispatch. Only
;; dense group slots and signed amounts are sent to a trusted device.
;; Synthetic, small integer changes fit the Vulkan i32 kernel.
(def root (store/fresh-path ".device"))
(defn open [suffix schema]
  (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) schema))
(def p (a/causal-plan "schedule" {:owner :register :status :register}))
(def q (g/plan p "by-status" :owner :status))
(def feed (sub/plan q "dashboard" ["free" "busy"]))

(defn replay! [rows target]
  (let [advance (fn [state row]
                  (let [changes (:changes row) at (get-in row [:cursor :position])]
                    (assert (= at (inc (or (:basis state) 0))))
                    (totals/execute
                      (totals/split state
                        {:query (:id feed) :view ["example" (:stream feed)]
                         :previous (:basis state) :basis at
                         :added (mapv (fn [i label] [i label (get changes label)])
                                      (range (count changes)) (keys changes))
                         :removed []} 1)
                      (if (= at 1) :cpu target))))]
    (let [result (reduce advance (totals/start (:groups feed)) rows)]
      (assert (= target (:target result)))
      (totals/values result))))

(let [source (open "events" a/schema) view (open "view" g/schema)
      out (open "publisher" sub/schema) mirror (open "mirror" sub/schema)
      writer (log/handoff! out "dashboard" 0 nil "publisher")
      token (log/handoff! mirror "dashboard" 0 nil "mirror")
      target (if (= "1" (ec.sys/env "DATOM_GROUPED_GPU")) :gpu :cpu)]
  (try
    (doseq [[id ops] [["morning" [["visit" :owner :put "Ada"] ["Ada" :status :put "free"]]]
                      ["call" [["call" :owner :put "Ada"]]]
                      ["meeting" [["Ada" :status :put "busy"]]]]]
      (a/accept! source p (a/prepare (d/db source) p id ops))
      (g/advance! source view q 8 16384 nil)
      (sub/advance! out writer feed source view [] nil))
    (let [ack (sub/accept-page! mirror token feed (sub/page! out feed 0 8))
          rows (sub/confirmed-changes! out feed nil ack 8)
          result (replay! rows target)]
      (assert (= 3 (count rows)))
      (assert (= {"free" 0 "busy" 2} result (:counts (g/read! view q (:groups feed) 3))))
      (println "First output on CPU, remaining two on" target "verified against the live query" result))
    (finally
      (doseq [c [source view out mirror]] (d/close! c))
      (doseq [suffix ["events" "view" "publisher" "mirror"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root suffix ext))))))

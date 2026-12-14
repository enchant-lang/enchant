(ns datom.count-rotation-test
  (:require [datom :as d] [datom.store.durable :as disk] [datom.replica.apply :as log]
            [datom.change.dbsp.counts :as c] [datom.change.dbsp.movable :as m]
            [datom.change.dbsp.generation :as route]))

(def plan (c/plan "shift" [1]))
(defn try! [f] (try (f) (catch e (:kind (ex-data e)))))
(defn add! [live]
  ((:commit! live) (m/batch (:join ((:view live))) [[1 2 1]] [[1 3 1]]) :cpu))

(defn with-copies! [root work]
  (let [open (fn [name schema] (d/connect-with (disk/open (str root "/" name) {:layout :paged-ranges}) schema))
        dir (open "directory" route/schema)
        a (open "a" c/schema) b (open "b" c/schema)]
    (try (work dir {"a" a "b" b} a b)
      (finally (d/close! a) (d/close! b) (d/close! dir)))))

(doseq [mode [:writer :lost :remote :full]]
  (let [root (str (ec.sys/tmp-dir) "/rotate-test-" (ec.sys/pid) "-" (ec.sys/unique-id))]
    (try
      (with-copies! root
        (fn [dir stores a b]
          (let [writer (log/handoff! a "shift" 0 nil "writer")
                importer (log/handoff! b "shift" 0 nil "copy")
                source (c/resume! a writer [1] 1 nil)
                start (route/start! dir plan "a" a writer)
                cut (add! source)
                image (c/checkpoint! a [1] cut)
                _ (c/seed! b importer [1] (:expected image) (:payload image) (if (= mode :full) 1 4))
                copy (c/resume! b importer [1] 2 cut)
                prepare #(route/prepare! dir plan start stores "b" importer)]
            (case mode
              :full (do (add! source) (add! copy)
                        (assert (= :window-full (try! prepare)))
                        (assert (= start (route/status! dir plan))))
              :writer (do (prepare) (add! source))
              :remote (let [offer (route/offer! dir plan start a "b")
                            read! #(route/reserved-counts! dir plan %1 %2)
                            _ (assert (= :unconfirmed (try! #(read! offer b))))
                            reservation (route/reserve! dir plan offer "b" b importer)
                            confirmed c/confirmed-totals!]
                        (assert (= :writer-fenced (try! #(add! copy))))
                        (assert (= :wrong-store (try! #(read! reservation a))))
                        (assert (= :writer-fenced (try! #(confirmed b importer plan cut))))
                        (assert (= :diverged (try! #(confirmed b (get-in reservation [:pending :reserved :token])
                                                              plan (assoc cut :position 0)))))
                        (assert (= {:pin cut :groups [1] :totals [1]} (read! reservation b)))
                        ;; If retirement races the read, the old decision may not escape.
                        (with-redefs [c/confirmed-totals!
                                      (fn [out token spec pin]
                                        (let [reply (confirmed out token spec pin)]
                                          (route/retire! dir plan reservation a)
                                          reply))]
                          (assert (= :route-changed (try! #(read! reservation b)))))
                        (assert (= :route-changed (try! #(read! reservation b)))))
              :lost (let [intent (prepare) handoff log/handoff!]
                      (with-redefs [log/handoff!
                                    (fn [out stream n previous name]
                                      (let [reply (handoff out stream n previous name)]
                                        (when (= previous writer) (throw (ex-info "lost" {:kind :lost})))
                                        reply))]
                        (assert (= :lost (try! #(route/recover! dir plan stores intent)))))
                      (assert (= :writer-fenced (try! #(add! source)))))))))
      (with-copies! root
        (fn [dir stores a b]
          (let [state (route/recover! dir plan stores)
                {:keys [name token]} (:active state)
                live (c/resume! (get stores name) token [1] 3 (:floor state))
                retained? (contains? #{:writer :full} mode)]
            (assert (= (if retained? "a" "b") name))
            (assert (= state (route/recover! dir plan stores)))
            (assert (= (if retained? 3 2) (:position (add! live))))
            (assert (= (if retained? [9] [4]) (get-in ((:view live)) [:totals :totals]))))))
      (finally (ec.io.files/rm-rf root)))))

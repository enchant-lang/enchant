(ns datom.subscription-mirror-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.transfer :as transfer] [ec.system.cluster :as wire]))

(def root (store/fresh-path ".mirror"))
(defn open [name schema] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def p (a/causal-plan "team" {:owner :register :status :register :hours :counter}))
(def q (g/plan p "counts" :owner :status))
(def feed (sub/plan q "inbox" ["busy" "free"]))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn pages [c]
  (loop [cursor nil rows []]
    (if-let [row (sub/next-change! c feed cursor)]
      (recur (:cursor row) (conj rows row)) rows)))

(defn poll [out after serve owner epoch]
  (let [socket (str root ".return") [status listener] (ec.io.net/listen-unix socket :line)]
    (assert (= :ok status))
    (try
      (let [job (Task/async (fn [] (serve listener)))
            result (try (transfer/confirmed-change! out feed after owner epoch socket)
                        (catch e (:kind (ex-data e))))]
        [result (Task/await job 15000)])
      (finally (ec.io.net/close listener) (ec.io.files/rm-rf socket)))))

(defn substitute [reply]
  (fn [listener]
    (let [[status socket] (ec.io.net/accept listener)]
      (try
        (assert (= status :ok))
        (ec.io.net/recv socket 0 15000)
        (ec.io.net/send socket (wire/encode-wire reply))
        :sent
        (finally (ec.io.net/close socket))))))

(let [src (open "src" a/schema) view (open "view" g/schema)
      out (open "out" sub/schema) mirror (open "backup" sub/schema)
      owner (log/handoff! out "inbox" 0 nil "old")
      token (log/handoff! mirror "inbox" 0 nil "copy")
      observe (fn [id edits]
                (a/accept! src p (a/prepare (d/db src) p id edits))
                (g/advance! src view q 8 16384 nil))
      write (fn [id edits] (observe id edits) (sub/advance! out owner feed src view [] nil))
      accept (fn [page] (sub/accept-page! mirror token feed page))]
  (try
    (let [[expected page]
          (try
            (write "one" [["task" :owner :put "Ada"] ["Ada" :status :put "free"]])
            (write "two" [["task" :hours :add 1]])
            (write "three" [["Ada" :status :put "busy"]])
            (let [page (sub/page! out feed 0 3)
                  original (pages out)
                  high (fn [] (log/position (d/db mirror) "inbox"))]
              (assert (= [{"free" 1} {} {"busy" 1 "free" -1}] (mapv :changes original)))
              (assert (= page (wire/decode-wire (wire/encode-wire page))))
              (assert (= :replica-behind (refused #(accept (sub/page! out feed 1 2)))))
              (assert (= :diverged (refused #(accept (assoc page :parent "old")))))
              (assert (= :invalid-page (refused #(accept (assoc page :token owner)))))
              (assert (= :invalid-page (refused #(accept (assoc page :subscription "wrong")))))
              (assert (= :invalid-page (refused #(accept (assoc page :rows (vec (repeat 65 nil)))))))
              (doseq [bad [(assoc-in page [:rows 2 2 0] 7) (assoc-in page [:rows 1 1] "bad")
                           (assoc-in page [:rows 1 2] [1]) (assoc-in page [:rows 1 2] [-1 0])
                           (assoc-in page [:rows 0 2] [1.5 1])]]
                (assert (= :invalid-row (refused #(accept bad)))))
              (assert (zero? (high)))
              ;; Lose the reply after the first synced commit.
              (let [commit log/apply!]
                (with-redefs [log/apply! (fn [conn entry plan fence]
                                           (commit conn entry plan fence)
                                           (throw (ex-info "Lost reply" {:kind :interrupted})))]
                  (assert (= :interrupted (refused #(accept page))))))
              (assert (= 1 (high)))
              (assert (= [(first original)] (pages mirror)))
              (let [serve #(transfer/serve-ack! mirror token feed %)
                    first-ack (:cursor (first original))
                    ack-stream (transfer/ack-stream feed "copy" 1)
                    fake (fn [stream cursor]
                           (poll out nil (substitute {:stream stream :cursor cursor}) "copy" 1))]
                (assert (= [(first original) :sent] (poll out nil serve "copy" 1)))
                (assert (= [nil :sent] (poll out first-ack serve "copy" 1)))
                (doseq [[peer epoch] [["copy" 2] ["other" 1]]]
                  (let [[denial response] (poll out nil serve peer epoch)]
                    (assert (= :invalid-request (:error response)))
                    (assert (= :relay-unavailable denial))))
                (assert (= [:invalid-frame :sent] (fake (:id feed) first-ack)))
                (assert (= [:invalid-frame :sent]
                           (fake (transfer/ack-stream (sub/plan q "inbox" ["busy"]) "copy" 1) first-ack)))
                (assert (= [:diverged :sent] (fake ack-stream (assoc first-ack :prefix "other")))))
              (let [socket (str root ".sock") [status listener] (ec.io.net/listen-unix socket :line)]
                (assert (= :ok status))
                (try
                  (let [job (Task/async (fn [] (transfer/serve-subscription! out feed listener)))]
                    (assert (= (:cursor (last original))
                               (transfer/pull-subscription! mirror token feed socket 8)))
                    (assert (= :sent (Task/await job 15000))))
                  (finally (ec.io.net/close listener) (ec.io.files/rm-rf socket))))
              (assert (= original (pages mirror)))
              (let [first-ack (:cursor (first original)) tip (accept page)
                    read! (fn [cursor ack] (sub/confirmed-change! out feed cursor ack))]
                (assert (= (first original) (read! nil first-ack)))
                (doseq [limit [0 65 1.5]]
                  (assert (= :invalid-request (refused #(sub/confirmed-changes! out feed nil tip limit))))
                  (assert (= :invalid-request
                             (refused #(transfer/confirmed-changes! out feed nil "copy" 1 "unused" limit)))))
                (assert (= original (sub/confirmed-changes! out feed nil tip 64)))
                (assert (= (vec (take 2 original)) (sub/confirmed-changes! out feed nil tip 2)))
                (assert (= [(first original)] (sub/confirmed-changes! out feed nil first-ack 3)))
                (assert (= [] (sub/confirmed-changes! out feed first-ack first-ack 3)))
                (assert (= (vec (rest original)) (sub/confirmed-changes! out feed first-ack tip 8)))
                (assert (nil? (read! first-ack first-ack)))
                (assert (= (second original) (read! first-ack tip)))
                (assert (nil? (read! tip tip)))
                (assert (= :mirror-behind (refused #(read! tip first-ack))))
                (assert (= :unconfirmed (refused #(read! nil nil))))
                (assert (= :diverged (refused #(read! nil (assoc tip :prefix (:prefix first-ack)))))))
              (let [basis (d/basis-t (d/db mirror))]
                (assert (= (:cursor (last original)) (accept page)))
                (assert (= :source-regressed (refused #(accept (sub/page! out feed 0 1)))))
                (assert (= basis (d/basis-t (d/db mirror)))))
              (disk/checkpoint! (:store mirror))
              [original page])
            (finally (d/close! out) (d/close! mirror)))
          backup (open "backup" sub/schema)]
      (try
        (assert (= expected (pages backup)))
        (assert (= (:cursor (last expected)) (sub/mirror-cursor! backup token feed)))
        ;; Old publisher is closed. Fence the importer before taking over.
        (let [promoted (log/handoff! backup "inbox" 3 token "new")]
          (assert (= :writer-fenced (refused #(sub/mirror-cursor! backup token feed))))
          (assert (= :writer-fenced (refused #(sub/accept-page! backup token feed page))))
          (assert (= :writer-fenced (refused #(sub/accept-page! backup token feed (sub/page! backup feed 3 1)))))
          (observe "four" [["next" :owner :put "Ada"]])
          (assert (= 4 (sub/advance! backup promoted feed src view [] nil)))
          (let [next (sub/next-change! backup feed (:cursor (last expected)))]
            (assert (= {"busy" 1} (:changes next)))
            (assert (nil? (sub/next-change! backup feed (:cursor next))))))
        (finally (d/close! backup))))
    (finally
      (d/close! src) (d/close! view)
      (doseq [name ["src" "view" "out" "backup"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))

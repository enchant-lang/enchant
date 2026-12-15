(ns datom.count-window-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.apply :as log] [datom.change.dbsp.movable :as m]
            [datom.change.dbsp.counts :as c] [datom.change.dbsp.transfer :as x]))

(def root (str (ec.sys/tmp-dir) "/count-window-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [slot] (d/connect-with (disk/open (str root "/" slot) {:layout :paged-ranges}) c/schema))
(defn enroll [db owner] (log/handoff! db "desk" 0 nil owner))
(defn attempt [f] (try (f) (catch e (:kind (ex-data e)))))
(defn append [v i]
  ((:commit! v) (m/batch (:join ((:view v))) [[1 i 1]] [[1 1 1]]) :cpu))

(let [a (open "a") b (open "b") lag (open "lag")
      writer (enroll a "source") importer (enroll b "copy")
      origin (c/seed! a writer [1] nil nil 16)
      source (c/resume! a writer [1] 1 origin)
      follower (c/resume! lag (enroll lag "late") [1] 1 nil)
      socket (str root "/live.sock") [status listener] (ec.io.net/listen-unix socket :line)]
  (try
    (assert (= :ok status))
    (let [pins (mapv #(append source %) (range 16))
          head (nth pins 8) end (last pins)
          {:keys [expected payload] :as image} (c/checkpoint! a [1] head)
          seed #(c/seed! b importer [1] expected payload 7)]
      (assert (= :window-full (attempt #(append source 16))))
      (assert (= :bad-checkpoint (attempt #(c/seed! b importer [1] expected (str payload "x") 7))))
      (assert (= :wrong-history (attempt #(c/seed! b importer [2] expected payload 7))))
      (assert (= :wrong-history (attempt #(c/seed! b importer [1] (assoc expected :head end) payload 7))))
      (assert (zero? (log/position (d/db b) "desk")))
      ;; A durable seed survives a lost reply without creating a second base.
      (let [sync store/sync!]
        (with-redefs [store/sync! (fn [s] (sync s) (throw (ex-info "lost" {:kind :lost})))]
          (assert (= :lost (attempt seed)))))
      (assert (= head (seed)))
      (assert (= :not-empty (attempt #(c/seed! b importer [1] expected payload 8))))
      (assert (= :resnapshot-required (attempt #(c/resume! b importer [1] 1 origin))))
      (let [copy (c/resume! b importer [1] 3 head)
            page (c/export-page! a [1] end 9 8)
            final (first (c/page! a "desk" [1] (nth pins 7) 1))]
        (assert (= [81] (get-in ((:view copy)) [:totals :totals])))
        (assert (= head ((:commit! copy) final :cpu)))
        (assert (= end ((:commit-page! copy) page :auto)))
        (assert (= :window-full (attempt #(append copy 16))))
        (assert (= head (seed)))
        (assert (= 16 (log/position (d/db b) "desk")))
        (assert (= :resnapshot-required (attempt #(c/page! b "desk" [1] origin 1))))
        (assert (= :resnapshot-required (attempt #(c/checkpoint! b [1] (nth pins 7)))))
        (let [job (Task/async #(x/serve-count-page! b [1] end listener))]
          (assert (= :resnapshot-required (attempt #(x/pull-count-page! follower end socket 8 :cpu))))
          (assert (= :sent (Task/await job 15000)))
          (assert (= origin ((:pin follower)))))
        ;; The replacement metadata arrives independently of its bytes.
        ;; Force small pieces to exercise offsets across many exchanges.
        (with-redefs [x/chunk-size 256]
          (let [chunks (quot (+ 255 (:bytes expected)) 256)
                job (Task/async (fn [] (dotimes [_ chunks]
                                          (assert (= :sent (x/serve-count-checkpoint! image listener))))
                                  :done))
                token (enroll lag "late")]
            (assert (> chunks 1))
            (assert (= head (x/pull-count-checkpoint! lag token [1] expected socket 6)))
            (assert (= :done (Task/await job 15000)))
            (let [v (c/resume! lag token [1] 2 head)]
              (assert (= :window-full (attempt #((:commit-page! v) page :cpu))))
              (assert (= head ((:pin v))))
              (assert (= 9 (log/position (d/db lag) "desk"))))))
        (let [new-token (log/handoff! b "desk" 16 importer "active")]
          (assert (= :writer-fenced (attempt seed)))
          (assert (= :writer-fenced (attempt #(append copy 16))))
          (assert (= :window-full
                     (attempt #(append (c/resume! b new-token [1] 1 end) 16)))))))
    (finally (ec.io.net/close listener) (d/close! a) (d/close! b) (d/close! lag)))
  (let [db (open "b")]
    (try
      (let [token (:replica/fence (d/entity (d/db db) [:replica/stream "desk"]))
            v (c/resume! db token [1] 2 nil)]
        (assert (= [256] (get-in ((:view v)) [:totals :totals])))
        (assert (= :window-full (attempt #(append v 16))))
        (assert (= :resnapshot-required (attempt #(c/page! db "desk" [1] origin 1)))))
      (finally (d/close! db) (ec.io.files/rm-rf root)))))

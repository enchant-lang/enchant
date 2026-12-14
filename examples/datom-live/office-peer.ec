(ns example.office-peer
  "One side of the two-office VM rehearsal. Only the data socket faces the relay."
  (:require [clojure.string :as str] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.exchange :as exchange]
            [datom.replica.repair :as r] [examples.datom-live.office :as office]))

(def dir (ec.sys/env "RELAY_DIR"))
(def node (ec.sys/env "DATOM_OFFICE_NODE"))
(assert (and (seq dir) (contains? #{"east" "west"} node)))
(def root (str dir "/office-"))
(def remote (if (= node "east") "west" "east"))
(def peer {:name remote :fetch (exchange/page-client (str root "pull") 3000)})
(def n 5)

(defn command! [site request]
  (case request
    "endpoint" (r/endpoint office/policy node 1)
    "seed" (:prefix (office/prepare-backlog! site n (if (= node "east") office/tasks office/calendars)))
    "partial" (let [row (office/repair-page! site peer)]
                (assert (and (= 3 (:through row)) (pos? (:pending row))))
                (:high (office/head site)))
    "offline" (let [before (office/head site)]
                (assert (try (office/repair-page! site peer) false
                             (catch e (= :exchange-failed (:kind (ex-data e))))))
                (assert (= before (office/head site)))
                "offline")
    "settle" (let [row (office/repair-page! site peer)]
               (assert (and (= (* 2 n) (:through row)) (zero? (:pending row))
                            (every? empty? (:changes row))))
               "caught-up")
    ;; The requester retained the original prefix outside both workers.
    (do
      (assert (re-matches #"[a-f0-9]{64}" request))
      (let [cut {:high n :prefix request}
            copy (Task/async #(disk/compact-ranges! (:store (:facts site))))]
        (office/resume! site peer n cut)
        (Task/await copy 30000)
        (:high (office/head site))))))

(defn listen [path]
  (let [[status sock] (ec.io.net/listen-unix path :line)]
    (assert (= :ok status))
    sock))

(defn run! [site]
  (let [data (listen (str root "out"))
        control (listen (str dir "/" node ".control"))
        serve (r/serve (:facts site) office/policy node 1)]
    (Task/async (fn [] (loop [] (exchange/serve-page! serve data) (recur))))
    (loop []
      (let [[accepted sock] (ec.io.net/accept control)]
        (assert (= :ok accepted))
        (try
          (let [[received raw] (ec.io.net/recv sock 0 10000)]
            (assert (= :ok received))
            (let [request (str/trim (if (string? raw) raw (ec.str/from-unicode raw)))]
              (assert (= :ok (ec.io.net/send sock (str (command! site request) "\n"))))))
          (finally (ec.io.net/close sock))))
      (recur))))

(case (ec.sys/env "PHASE")
  "office-live" (let [site (office/open-site root node)]
                  (try (run! site) (finally (office/close! site))))
  "office-check" (let [ids (office/recovered-ids root node (office/counts n n) (* 2 n))]
                   (println (a/digest (vec (sort ids))))))

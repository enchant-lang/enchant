;; ecvm-fleet.ec — the "Fork the machine" showcase server.
;;
;;   PORT=8099 ECVM_TEMPLATE=/path/to/snapshot enchant-native run ecvm-fleet.ec
;;
;; GET  /            the page
;; GET  /api/fleet   live fleet view (JSON)
;; POST /api/run     {"cmd": "...", "n": 16}   run in n fresh VMs
;; POST /api/exec    {"id": "vm-007", "cmd": "..."}
;; POST /api/fork    {"id": "vm-007", "n": 32}
;; POST /api/keep    {"id": "vm-007"}           make it the template
;; POST /api/kill    {"id": "vm-007"}
;; POST /api/clear
(ns ecvm-fleet
  (:require [clojure.string :as str]
            [ecvm.fleet :as fleet]
            [ecvm.cpio :as cpio]))

(defn env [k default] (or (ec.sys/env k) default))

(def here (str (ec.sys/cwd)))
(def page (ec.fs/read (str here "/ecvm/fleet.html")))

(defn json [x] {:status 200 :headers {"content-type" "application/json" "cache-control" "no-store"}
                :resp-body (ec.json/encode x)})

(defn body-of [conn]
  (try (ec.json/decode (or (:body conn) "{}")) (catch e {})))

(defn enqueue! [cmd] (swap! fleet/inbox conj cmd) (json {:ok true}))

(defn handler [conn]
  (let [m (:method conn) p (:path conn)]
    (cond
      (and (= m "GET") (= p "/")) {:status 200 :headers {"content-type" "text/html; charset=utf-8"} :resp-body page}
      (and (= m "GET") (= p "/api/fleet")) (json @fleet/view)
      ;; The rendered showcase film, when one exists.
      (and (= m "GET") (= p "/film.mp4"))
      (let [f (str here "/ecvm/film/demos/fork-the-machine/film/demo.mp4")]
        (if (ec.fs/exists? f)
          {:status 200 :headers {"content-type" "video/mp4" "cache-control" "max-age=3600"} :resp-body (cpio/file-bytes f)}
          {:status 404 :resp-body "no film rendered yet"}))
      (and (= m "POST") (str/starts-with? p "/api/"))
      (let [op (subs p 5)
            b (body-of conn)
            c {:op op :id (get b "id") :cmd (get b "cmd") :n (or (get b "n") 1)}]
        (if (= op "run")
          (do (dotimes [_ (min 64 (max 1 (:n c)))] (swap! fleet/inbox conj c))
              (json {:ok true :queued (:n c)}))
          (enqueue! (if (= op "fork")
                      (assoc c :cmds (mapv (fn [k] (str "echo child " k " of " (:id c) ": $(cat /tmp/state 2>/dev/null)"))
                                           (range (:n c))))
                      c))))
      :else {:status 404 :resp-body "not found"})))

(let [port (read-string (env "PORT" "8099"))
      host (env "HOST" "127.0.0.1")
      srv (ec.http/serve! host port handler)]
  (println (str "ecvm fleet on http://" host ":" port))
  (fleet/start! {:ec (env "ECVM_ENCHANT" (str here "/../target/release/enchant-native"))
                 :ecvm (str here "/ecvm.ec")
                 :template (env "ECVM_TEMPLATE" "")
                 :state-dir (env "ECVM_STATE" (str (env "HOME" "/tmp") "/.cache/ecvm/fleet"))
                 :pool-size (read-string (env "ECVM_POOL" "24"))
                 :jail (not= "false" (env "ECVM_JAIL" "true"))
                 :report (= "true" (env "ECVM_REPORT" "false"))}))

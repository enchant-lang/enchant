;; ecvmd.ec — the ecvm control plane's HTTP API and the showcase page.
;;
;;   PORT=8790 ECVM_STATE=~/.local/share/ecvm enchant-native run ecvmd.ec
;;
;; POST /api/lease   Build SDK open, exec, status, renew, close
;; GET  /api/journal?since=TX        facts {:tx :ts :e :a :v} after TX
;; POST /api/jobs   {"cmd", "tree", "template"?, "allow"?} -> {"id"}
;; GET  /api/jobs/ID                 {"state", "exit", "output", "ms"}
;; POST /api/template-build {"name", "paths": [...], "warm"?, "mem"?}
;; POST /api/template-use   {"name"}
;;
;; GET  /            the page
;; GET  /api/fleet   live fleet view (JSON)
;; POST /api/run     {"cmd": "...", "n": 16}   run in n fresh VMs
;; POST /api/exec    {"id": "vm-007", "cmd": "..."}
;; POST /api/fork    {"id": "vm-007", "n": 32}
;; POST /api/keep    {"id": "vm-007"}           make it the template
;; POST /api/kill    {"id": "vm-007"}
;; POST /api/clear
(ns ecvmd
  (:require [clojure.string :as str]
            [ecvm.control.fleet :as fleet]
            [ecvm.guest.cpio :as cpio]))

(defn env [k default] (or (ec.sys/env k) default))

(def here (str (ec.sys/cwd)))
(def page (ec.io.files/read (str here "/ecvm/control/fleet.html")))

(defn json [x] {:status 200 :headers {"content-type" "application/json" "cache-control" "no-store"}
                :resp-body (ec.data.json/encode x)})

(defn body-of [conn]
  (try (ec.data.json/decode (or (:body conn) "{}")) (catch e {})))

(defn enqueue! [cmd] (swap! fleet/inbox conj cmd) (json {:ok true}))

(def required-key
  (when-let [f (ec.sys/env "ECVM_KEY_FILE")]
    (when (ec.io.files/exists? f) (str/trim (ec.io.files/read f)))))

;; Build-local SDK endpoint. The showcase gate never forwards this header.
;; Paths and commands must each fit one field of the standby wire protocol.
(defn lease-api [conn]
  (let [b (body-of conn)
        token (get b "token")
        action (get b "action")
        cmd (get b "cmd")
        snap (get b "snap")
        work (get b "work")
        profile (get b "profile")
        path? (fn [p] (and (string? p) (re-matches #"/[a-zA-Z0-9_./+-]+" p)
                           (ec.io.files/exists? p)))]
    (cond
      (or (not required-key) (not= required-key (get-in conn [:headers "x-ecvm-local"])))
      {:status 403 :resp-body "local client only"}
      (not (and (string? token) (re-matches #"[0-9a-f]{64}" token)))
      {:status 400 :resp-body "invalid lease"}
      (= action "status") (json (fleet/lease-view token (get b "seq")))
      (not (contains? #{"open" "exec" "renew" "close"} action))
      {:status 400 :resp-body "invalid action"}
      (and (#{"open" "exec"} action)
           (not (and (string? cmd) (< (count cmd) 3800)
                     (not (re-find #"[\x00-\x1f]" cmd)))))
      {:status 400 :resp-body "invalid console command"}
      (and (= action "open")
           (not (and (path? snap) (ec.io.files/exists? (str snap "/state.edn"))
                     (or (nil? work) (path? work)) (or (nil? profile) (path? profile)))))
      {:status 400 :resp-body "invalid snapshot or disk"}
      :else (enqueue! {:op :lease :token token :action action :cmd cmd
                       :snap snap :work work :profile profile :seqno (get b "seq")}))))

(defn handler [conn]
  (let [m (:method conn) p (:path conn)]
    (cond
      ;; Bound to a tailnet address: every caller must present the key.
      (and required-key (not= required-key (get-in conn [:headers "x-ecvm-key"])))
      {:status 401 :resp-body "ecvmd: missing or wrong key"}
      (and (= m "POST") (= p "/api/lease")) (lease-api conn)
      (and (= m "GET") (= p "/")) {:status 200 :headers {"content-type" "text/html; charset=utf-8"} :resp-body page}
      (and (= m "GET") (= p "/api/fleet")) (json @fleet/view)
      (and (= m "GET") (str/starts-with? p "/api/jobs/"))
      (let [j (get-in @fleet/fleet [:jobs (subs p 10)])]
        (if j (json (select-keys j [:id :state :exit :output :ms :image-ms :vm :error])) {:status 404 :resp-body "no such job"}))
      (and (= m "GET") (= p "/api/journal"))
      (let [q (:query conn)
            since (or (when (map? q) (some-> (or (get q "since") (get q :since)) str read-string)) 0)]
        (json (vec (filter (fn [f] (> (:tx f) since)) (:facts @fleet/journal)))))
      (and (= m "POST") (= p "/api/jobs"))
      (let [b (body-of conn)
            jid (str "job-" (ec.kvm/now-ns))]
        ;; visible at once, so a client polling right after this POST finds it
        (swap! fleet/fleet assoc-in [:jobs jid] {:id jid :state :queued :t0 (fleet/now-us)})
        (swap! fleet/inbox conj {:op "job" :jid jid :cmd (get b "cmd") :tree (get b "tree")
                                 :template (get b "template") :allow (get b "allow")})
        (json {:id jid}))
      ;; The rendered showcase film, when one exists.
      (and (= m "GET") (= p "/film.mp4"))
      (let [f (env "ECVM_FILM" (str here "/ecvm/film/demos/fork-the-machine/film/demo.mp4"))]
        (if (ec.io.files/exists? f)
          {:status 200 :headers {"content-type" "video/mp4" "cache-control" "max-age=3600"} :resp-body (cpio/file-bytes f)}
          {:status 404 :resp-body "no film rendered yet"}))
      (and (= m "POST") (str/starts-with? p "/api/"))
      (let [op (subs p 5)
            b (body-of conn)
            c {:op op :id (get b "id") :cmd (get b "cmd") :n (or (get b "n") 1)
               :template (get b "template") :allow (get b "allow")
               :name (get b "name") :paths (get b "paths") :warm (get b "warm") :mem (get b "mem")}]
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
                 :template-name (ec.sys/env "ECVM_TEMPLATE_NAME")
                 :image (let [i (ec.sys/env "ECVM_IMAGE")] (when (and i (ec.io.files/exists? i)) i))
                 :state-dir (env "ECVM_STATE" (str (env "HOME" "/tmp") "/.cache/ecvm/fleet"))
                 :kernel (ec.sys/env "ECVM_KERNEL")
                 :busybox (ec.sys/env "ECVM_BUSYBOX")
                 :ec-deps (remove str/blank? (str/split (env "ECVM_EC_DEPS" "") #" "))
                 :default-allow (remove str/blank? (str/split (env "ECVM_ALLOW" "") #" "))
                 :pool-size (read-string (env "ECVM_POOL" "24"))
                 :jail (not= "false" (env "ECVM_JAIL" "true"))
                 :report (= "true" (env "ECVM_REPORT" "false"))}))

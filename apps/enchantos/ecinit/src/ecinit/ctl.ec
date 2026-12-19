;; ecinit/ecctl.ec — Enchant PID 1 control CLI over /run/ecinit/ctl.sock.
;;
;;   ecctl status
;;   ecctl start|stop|restart <name>
;;   ecctl limit <name> [--mem 64M] [--pids 16] [--cpu "50000 100000"]
;;   ecctl run [--name foo] [--mem 64M] [--pids 16] -- <cmd...>
;;   ecctl facts [limit]
;;   ecctl logs <name>
;;   ecctl nix <file> [get k1.k2 | emit]
;;   ecctl reload | switch <toplevel> | poweroff | reboot
;;   ecctl vm <ls|run|fork|kill|keep|templates|build-template|journal>   (ecvm control plane)
(ns ecinit.ctl
  (:require [ecinit.metrics :as metrics]
            [ecinit.client :as client] [ecinit.protocol :as protocol]
            [clojure.string :as str]
            [ui.render.engine.surface.targets :as tui]
            [ecinit.nix :as nix]
            [ecinit.compile :as comp]
            [ecinit.vm :as vm]))


(def to-int metrics/to-int)

(def run-dir protocol/run-dir)
(def ctl-sock protocol/socket)
(defn notify-sock [] (str (or (ec.sys/env "NOTIFY_SOCKET") (str (run-dir) "/notify.sock"))))
(defn log-dir []
  (if @protocol/user-mode?
    (str (run-dir) "/logs")
    (or (ec.sys/env "ECINIT_LOG_DIR") "/var/log/ecinit")))

(defn- render [tree]
  (tui/render-tui tree {:palette :workstation}))

(defn- println-loom [tree]
  (println (render tree)))

(defn rpc! [req]
  (let [r (client/request! req 2500)]
    (if-let [err (:error r)]
      (do (println-loom [:div {:look {:tone :danger}} (str "ecctl: " (ctl-sock) " " err)])
          (ec.sys/exit 1))
      (:ok r))))

(defn pad [s n]
  (let [s (str s)]
    (if (< (count s) n) (str s (apply str (repeat (- n (count s)) " "))) s)))

(def fmt-bytes metrics/fmt-bytes)

(defn status-tone [st]
  (case st
    :running :success
    :in-vm :accent
    :done :info
    :backoff :warning
    :starting :warning
    :danger))

(defn cmd-status [args]
  (let [json? (some #{"--json"} args)
        resp (rpc! {:op :status})]
    (when-not (:ok resp)
      (if json?
        (println (ec.data.json/encode {"ok" false "error" (:error resp)}))
        (println-loom [:div {:look {:tone :danger}} (str "error: " (:error resp))]))
      (ec.sys/exit 1))
    (let [d (:data resp)]
      (if json?
        (println (ec.data.json/encode
                   {"ok" true
                    "hostname" (:hostname d)
                    "phase" (name (:phase d))
                    "pid1" (boolean (:pid1 d))
                    "uptime_ms" (:uptime-ms d)
                    "tx" (:tx d)
                    "boot_blessed" (boolean (:boot-blessed d))
                    "pending_switch" (when-let [ps (:pending-switch d)]
                                       {"next" (:next ps) "prev" (:prev ps) "remaining_ms" (:remaining-ms ps)})
                    "psi" {"mem" (get-in d [:psi :mem]) "cpu" (get-in d [:psi :cpu])}
                    "timers" (into {} (map (fn [[k v]] [(str k) {"service" (:service v) "every_ms" (:every-ms v) "last_fired" (:last-fired v)}]) (:timers d {})))
                    "services" (into {} (map (fn [[n s]]
                                               [(str n) {"status" (name (:status s))
                                                         "pid" (:pid s)
                                                         "restarts" (:restarts s)
                                                         "frozen" (boolean (:frozen s))
                                                         "up_ms" (:up-ms s)
                                                         "note" (:note s)}])
                                             (:services d)))}))
        (println-loom
          [:div {:look [:stack]}
           [:row {:look [:row :gap :related]}
            [:span {:look {:type :title :tone :accent}} "✦ ecinit"]
            [:span {:look {:type :heading}} (str "host=" (:hostname d))]
            [:span (str "phase=" (name (:phase d)))]
            [:span (str "pid1=" (:pid1 d))]
            [:span (str "up=" (quot (:uptime-ms d) 1000) "s")]
            [:span (str "tx=#" (:tx d))]
            (when (:boot-blessed d) [:span {:look {:tone :success}} "blessed"])
            (when-let [psi (:psi d)]
              [:span {:look {:ink :muted}} (str "psi(mem=" (:mem psi) "% cpu=" (:cpu psi) "%)")])]
           [:row {:look [:row :gap :none :ink :muted]}
            [:span {:width 18} "SERVICE"]
            [:span {:width 11} "STATUS"]
            [:span {:width 8}  "PID"]
            [:span {:width 14} "RAM"]
            [:span {:width 8}  "PIDS"]
            [:span {:width 8}  "UP"]
            [:span {:width 9}  "RESTARTS"]
            [:span "LAST"]]
           (for [[n s] (:services d)]
             (let [cg (:cgroup s {})
                   ram (if (:mem-bytes cg)
                         (str (fmt-bytes (:mem-bytes cg)) "/" (or (:mem-max cg) "max"))
                         "-")
                   pids (if (:pids cg) (str (:pids cg) "/" (or (:pids-max cg) "max")) "-")
                   st-lbl (if (:frozen s) "frozen" (name (:status s)))
                   st-tone (if (:frozen s) :info (status-tone (:status s)))]
               [:row {:look [:row :gap :none]}
                [:span {:width 18} (str n)]
                [:span {:look {:tone st-tone} :width 11} st-lbl]
                [:span {:width 8}  (str (or (:pid s) (if (:in-vm s) "in-vm" "-")))]
                [:span {:width 14} ram]
                [:span {:width 8}  pids]
                [:span {:width 8}  (if (:up-ms s) (str (quot (:up-ms s) 1000) "s") "-")]
                [:span {:width 9}  (str (:restarts s))]
                [:span (if (:last s) (pr-str (:last s)) "")]]))])))))

(defn cmd-timers []
  (let [resp (rpc! {:op :status})]
    (when-not (:ok resp) (println (:error resp)) (ec.sys/exit 1))
    (let [ts (get-in resp [:data :timers] {})]
      (if (empty? ts)
        (println "no timers configured")
        (doseq [[k v] (sort-by first ts)]
          (println (str (pad k 34) " -> " (pad (:service v) 34)
                        " every=" (quot (or (:every-ms v) 0) 1000) "s"
                        (when (:last-fired v) (str " last=+" (:last-fired v) "ms")))))))))

(defn cmd-facts [lim]
  (let [resp (rpc! {:op :facts :limit (or (some-> lim to-int) 30)})]
    (when-not (:ok resp) (println (:error resp)) (ec.sys/exit 1))
    (println-loom
      [:div {:look [:stack]}
       [:row {:look [:row :gap :none :ink :muted]}
        [:span {:width 6}  "TX"]
        [:span {:width 10} "TIME"]
        [:span {:width 18} "ENTITY"]
        [:span {:width 20} "ATTR"]
        [:span "VALUE"]]
       (for [f (:facts resp)]
         [:row {:look [:row :gap :none]}
          [:span {:look {:tone :info} :width 6} (str "#" (:tx f))]
          [:span {:width 10} (str "+" (:ts f) "ms")]
          [:span {:width 18} (str (:e f))]
          [:span {:width 20} (str (:a f))]
          [:span (pr-str (:v f))]])])))

(defn parse-run-args [args]
  (loop [xs args opts {}]
    (if (empty? xs)
      opts
      (let [[a b & more] xs]
        (cond
          (= a "--") (assoc opts :argv (vec (rest xs)))
          (= a "--name") (recur more (assoc opts :name b))
          (= a "--mem") (recur more (assoc opts :memory-max b))
          (= a "--pids") (recur more (assoc opts :pids-max (to-int b)))
          (= a "--cwd") (recur more (assoc opts :cwd b))
          (= a "--env") (let [idx (str/index-of (str b) "=")]
                          (if idx
                            (recur more (assoc-in opts [:env (subs b 0 idx)] (subs b (inc idx))))
                            (recur more opts)))
          (= a "--uid") (recur more (assoc opts :uid (to-int b)))
          (= a "--gid") (recur more (assoc opts :gid (to-int b)))
          :else (assoc opts :argv (vec xs)))))))

(defn parse-limit-args [name args]
  (loop [xs args opts {:op :limit :name name}]
    (if (empty? xs)
      opts
      (let [[a b & more] xs]
        (cond
          (= a "--mem") (recur more (assoc opts :memory-max b))
          (= a "--pids") (recur more (assoc opts :pids-max (to-int b)))
          (= a "--cpu") (recur more (assoc opts :cpu-max b))
          :else (recur (rest xs) opts))))))

(defn cmd-nix [args]
  (let [[file sub k] args]
    (when-not file (println "usage: ecctl nix <file.nix> [get a.b | emit]") (ec.sys/exit 2))
    (let [data (nix/parse (ec.io.files/read file))]
      (case sub
        "get" (println (nix/emit (get-in data (str/split (or k "") #"\."))))
        "emit" (println (nix/emit data))
        (println (pr-str data))))))


(defn cmd-compile [args]
  (let [src (first args)
        out-idx (first (keep-indexed (fn [i x] (when (= x "-o") i)) args))
        out-path (when out-idx (nth args (inc out-idx) nil))]
    (when-not src
      (println "usage: ecctl compile <host.ec|host.ec.org> [-o <out.nix>]")
      (ec.sys/exit 2))
    (let [spec (comp/load-host-spec src)
          errs (comp/verify-host spec)]
      (if (seq errs)
        (do
          (println-loom [:div {:look [:stack]}
                         [:div {:look {:type :heading :tone :danger}} (str "✗ Verification failed (" (count errs) " error(s)):")]
                         (for [e errs] [:div {:look {:tone :danger}} (str "  - " e)])])
          (ec.sys/exit 1))
        (let [nix-out (comp/emit-nixos-module spec src)]
          (if out-path
            (do
              (ec.io.files/write out-path nix-out)
              (println-loom [:row {:look [:row :gap :none]}
                             [:span {:look {:tone :success}} "✓ Verified & compiled "]
                             [:span {:look {:type :heading :tone :success}} src]
                             [:span {:look {:tone :success}} (str " -> " out-path)]
                             [:span (str " (" (count (:services spec {})) " services, 0 errors)")]]))
            (print nix-out)))))))

(defn cmd-serve-fd3 [svc-name]
  (let [pid (ec.sys/pid)
        sname (or svc-name (ec.sys/env "ECINIT_SERVICE") "api-zero-drop")
        body (str "ok enchant-pid=" pid "\n")
        resp (str "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: " (count body)
                  "\r\nConnection: close\r\n\r\n" body)]
    (ec.os/dgram-send (notify-sock) (str "SERVICE=" sname "\nREADY=1\nSTATUS=enchant-fd3 pid=" pid))
    (loop []
      (let [ready (ec.os/poll [3] 1000)]
        (when (seq ready)
          (loop []
            (when-let [cfd (ec.tcp/accept 3)]
              (ec.os/poll [cfd] 50)
              (let [_ (ec.unix/read cfd 4096)]
                (ec.unix/write cfd resp)
                (ec.unix/close cfd))
              (recur)))))
      (recur))))

(defn cmd-bar []
  (loop []
    (let [r (try (rpc! {:op :status}) (catch e nil))
          d (:data r)
          svcs (:services d {})
          running (count (filter (fn [[_ s]] (contains? #{:running :in-vm} (:status s))) svcs))]
      (println (str "✦ EnchantOS | " (or (:hostname d) "ecinit")
                    " | pid1=" (:pid1 d)
                    " | " running "/" (count svcs) " active"
                    " | tx=#" (or (:tx d) 0)
                    " | up=" (quot (or (:uptime-ms d) 0) 1000) "s"))
      (ec.system.process/sleep 2000)
      (recur))))

(defn main []
  (let [raw-argv (ec.sys/argv)
        user? (= "--user" (first raw-argv))
        _ (when user? (protocol/set-user-mode! true))
        argv (if user? (vec (rest raw-argv)) raw-argv)
        op (first argv)
        rest-args (vec (rest argv))]
    (cond
      (= op "status") (cmd-status rest-args)
      (= op "timers") (cmd-timers)
      (= op "vm") (vm/cmd-vm rest-args)
      (or (= op "start") (= op "stop") (= op "restart") (= op "freeze") (= op "thaw"))
      (if-let [n (first rest-args)]
        (let [r (rpc! {:op (keyword op) :name n})]
          (println (if (:ok r) (:msg r) (str "error: " (:error r))))
          (when-not (:ok r) (ec.sys/exit 1)))
        (do (println "usage: ecctl" op "NAME") (ec.sys/exit 2)))
      (= op "limit")
      (if-let [n (first rest-args)]
        (let [r (rpc! (parse-limit-args n (rest rest-args)))]
          (println (if (:ok r) (:msg r) (str "error: " (:error r))))
          (when-not (:ok r) (ec.sys/exit 1)))
        (do (println "usage: ecctl limit NAME [--mem 64M] [--pids 16]") (ec.sys/exit 2)))
      (= op "run")
      (let [opts (parse-run-args rest-args)]
        (if (empty? (:argv opts))
          (do (println "usage: ecctl run [--name x] [--mem 64M] [--pids 16] -- CMD...") (ec.sys/exit 2))
          (let [r (rpc! (assoc opts :op :run))]
            (if (:ok r)
              (println-loom [:row {:look [:row :gap :none]}
                             [:span {:look {:tone :success}} "started transient unit "]
                             [:span {:look {:type :heading :tone :success}} (str (:name r))]
                             [:span (str " pid=" (:pid r) " log=" (:log r))]])
              (do (println "error:" (:error r)) (ec.sys/exit 1))))))
      (= op "facts") (cmd-facts (first rest-args))
      (= op "logs") (if-let [n (first rest-args)]
                      (let [p (str (log-dir) "/" n ".log")]
                        (if (ec.io.files/exists? p)
                          (print (ec.io.files/read p))
                          (println "no log file:" p)))
                      (do (println "usage: ecctl logs NAME") (ec.sys/exit 2)))
      (= op "nix") (cmd-nix rest-args)
      (= op "compile") (cmd-compile rest-args)
      (= op "serve-fd3") (cmd-serve-fd3 (first rest-args))
      (= op "bar") (cmd-bar)
      (= op "wm")
      (let [expr (if (seq rest-args) (str/join " " rest-args) "(status)")
            sock (or (ec.sys/env "ECWM_SOCKET") "/run/ecinit/wm.sock")
            fd   (ec.unix/connect sock)]
        (if (and fd (>= fd 0))
          (do (ec.unix/write fd expr)
              (ec.os/poll [fd] 500)
              (let [resp (ec.unix/read fd 16384)]
                (when resp (print (str resp))))
              (ec.os/close-fd fd))
          (do (println "ecwm socket unavailable:" sock) (ec.sys/exit 1))))
      (= op "notify") (let [[svc & kvs] rest-args
                            msg (str/join "\n" (cons (str "SERVICE=" (or svc (ec.sys/env "ECINIT_SERVICE"))) kvs))]
                        (ec.os/dgram-send (notify-sock) msg))
      (or (= op "reload") (= op "poweroff") (= op "reboot"))
      (let [r (rpc! {:op (keyword op)})]
        (println (if (:ok r) (:msg r) (str "error: " (:error r))))
        (when-not (:ok r) (ec.sys/exit 1)))
      (= op "freeze-idle")
      (let [mins (if-let [m (first rest-args)] (to-int m) 10)
            r (rpc! {:op :freeze-idle :minutes mins})]
        (println (if (:ok r) (:msg r) (str "error: " (:error r))))
        (when-not (:ok r) (ec.sys/exit 1)))
      (= op "confirm")
      (if-let [tok (first rest-args)]
        (let [r (rpc! {:op :confirm :token tok})]
          (println (if (:ok r) (:msg r) (str "error: " (:error r))))
          (when-not (:ok r) (ec.sys/exit 1)))
        (do (println "usage: ecctl confirm TOKEN") (ec.sys/exit 2)))
      (= op "switch")
      (if-let [toplevel (first rest-args)]
        (let [timeout-s (if (and (= (second rest-args) "--confirm-timeout") (nth rest-args 2 nil))
                          (to-int (nth rest-args 2))
                          30)
              r (rpc! {:op :switch :toplevel toplevel :confirm-timeout-ms (* 1000 timeout-s)})]
          (println (if (:ok r) (:msg r) (str "error: " (:error r))))
          (when-not (:ok r) (ec.sys/exit 1)))
        (do (println "usage: ecctl switch TOPLEVEL [--confirm-timeout 30]") (ec.sys/exit 2)))
      :else
      (do
        (println "usage: ecctl <status|start|stop|restart|freeze|thaw|freeze-idle|limit|run|facts|logs|nix|wm|reload|switch|confirm|poweroff|reboot|vm>")
        (ec.sys/exit 2)))))

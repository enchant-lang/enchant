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
(ns ecinit.ctl
  (:require [clojure.string :as str]
            [ecinit.nix :as nix]
            [ecinit.compile :as comp]))


(defn to-int [s]
  (let [v (try (read-string (str/trim (str s))) (catch e nil))]
    (when (number? v) v)))

(defn run-dir [] (or (ec.sys/env "ECINIT_RUN_DIR") "/run/ecinit"))
(defn ctl-sock [] (str (run-dir) "/ctl.sock"))
(defn notify-sock [] (str (or (ec.sys/env "NOTIFY_SOCKET") (str (run-dir) "/notify.sock"))))
(defn log-dir [] (or (ec.sys/env "ECINIT_LOG_DIR") "/var/log/ecinit"))

(def C-RESET "\u001b[0m")
(def C-BOLD "\u001b[1m")
(def C-DIM "\u001b[2m")
(def C-GREEN "\u001b[38;5;77m")
(def C-PURPLE "\u001b[38;5;177m")
(def C-CYAN "\u001b[38;5;81m")
(def C-YELLOW "\u001b[38;5;221m")
(def C-RED "\u001b[38;5;203m")

(defn rpc! [req]
  (let [fd (ec.unix/try-connect (ctl-sock))]
    (when-not fd
      (println (str C-RED "ecctl: cannot connect to " (ctl-sock) C-RESET))
      (ec.sys/exit 1))
    (ec.unix/write fd (str (pr-str req) "\n"))
    (let [raw (loop [acc "" tries 0]
                (if (>= tries 100)
                  acc
                  (let [ch (ec.unix/read fd 65536)]
                    (cond
                      (or (= ch :eof) (= ch :closed)) acc
                      (and (some? ch) (> (count (str ch)) 0))
                      (let [next (str acc ch)]
                        (if (str/includes? next "\n") next (recur next (inc tries))))
                      :else (do (ec.os/poll [fd] 25) (recur acc (inc tries)))))))]
      (ec.unix/close fd)
      (try (read-string raw)
           (catch e {:ok false :error (str "bad response: " raw)})))))

(defn pad [s n]
  (let [s (str s)]
    (if (< (count s) n) (str s (apply str (repeat (- n (count s)) " "))) s)))

(defn fmt-bytes [b]
  (cond
    (nil? b) "-"
    (>= b 1073741824) (str (quot b 1048576) "M")
    (>= b 1048576) (str (quot b 1048576) "M")
    (>= b 1024) (str (quot b 1024) "K")
    :else (str b "B")))

(defn status-color [st]
  (case st
    :running C-GREEN
    :in-vm C-PURPLE
    :done C-CYAN
    :backoff C-YELLOW
    :starting C-YELLOW
    C-RED))

(defn cmd-status []
  (let [resp (rpc! {:op :status})]
    (when-not (:ok resp)
      (println (str C-RED "error: " (:error resp) C-RESET))
      (ec.sys/exit 1))
    (let [d (:data resp)]
      (println (str C-PURPLE C-BOLD "✦ ecinit" C-RESET
                    "  host=" C-BOLD (:hostname d) C-RESET
                    "  phase=" (name (:phase d))
                    "  pid1=" (:pid1 d)
                    "  up=" (quot (:uptime-ms d) 1000) "s"
                    "  tx=#" (:tx d)
                    (when-let [psi (:psi d)]
                      (str "  psi(mem=" (:mem psi) "% cpu=" (:cpu psi) "%)"))))
      (println (str C-DIM (pad "SERVICE" 18) (pad "STATUS" 11) (pad "PID" 8)
                    (pad "RAM" 14) (pad "PIDS" 8) (pad "UP" 8) (pad "RESTARTS" 9) "LAST" C-RESET))
      (doseq [[n s] (:services d)]
        (let [cg (:cgroup s {})
              ram (if (:mem-bytes cg)
                    (str (fmt-bytes (:mem-bytes cg)) "/" (or (:mem-max cg) "max"))
                    "-")
              pids (if (:pids cg) (str (:pids cg) "/" (or (:pids-max cg) "max")) "-")]
          (let [st-lbl (if (:frozen s) "frozen" (name (:status s)))
                st-col (if (:frozen s) C-CYAN (status-color (:status s)))]
            (println (str (pad n 18)
                        st-col (pad st-lbl 11) C-RESET
                        (pad (or (:pid s) (if (:in-vm s) "in-vm" "-")) 8)
                        (pad ram 14)
                        (pad pids 8)
                        (pad (if (:up-ms s) (str (quot (:up-ms s) 1000) "s") "-") 8)
                        (pad (:restarts s) 9)
                        (if (:last s) (pr-str (:last s)) "")))))))))

(defn cmd-facts [lim]
  (let [resp (rpc! {:op :facts :limit (or (some-> lim to-int) 30)})]
    (when-not (:ok resp) (println (:error resp)) (ec.sys/exit 1))
    (println (str C-DIM (pad "TX" 6) (pad "TIME" 10) (pad "ENTITY" 18) (pad "ATTR" 20) "VALUE" C-RESET))
    (doseq [f (:facts resp)]
      (println (str C-CYAN (pad (str "#" (:tx f)) 6) C-RESET
                    (pad (str "+" (:ts f) "ms") 10)
                    (pad (str (:e f)) 18)
                    (pad (str (:a f)) 20)
                    (pr-str (:v f)))))))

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
    (let [data (nix/parse (ec.fs/read file))]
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
          (println (str C-RED C-BOLD "✗ Verification failed (" (count errs) " error(s)):" C-RESET))
          (doseq [e errs] (println (str C-RED "  - " e C-RESET)))
          (ec.sys/exit 1))
        (let [nix-out (comp/emit-nixos-module spec src)]
          (if out-path
            (do
              (ec.fs/write out-path nix-out)
              (println (str C-GREEN "✓ Verified & compiled " C-BOLD src C-RESET C-GREEN " -> " out-path C-RESET
                            " (" (count (:services spec {})) " services, 0 errors)")))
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
      (ec.proc/sleep 2000)
      (recur))))

(defn main []
  (let [argv (ec.sys/argv)
        op (first argv)
        rest-args (vec (rest argv))]
    (cond
      (= op "status") (cmd-status)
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
              (println (str C-GREEN "started transient unit " C-BOLD (:name r) C-RESET
                            " pid=" (:pid r) " log=" (:log r)))
              (do (println "error:" (:error r)) (ec.sys/exit 1))))))
      (= op "facts") (cmd-facts (first rest-args))
      (= op "logs") (if-let [n (first rest-args)]
                      (let [p (str (log-dir) "/" n ".log")]
                        (if (ec.fs/exists? p)
                          (print (ec.fs/read p))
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
        (println "usage: ecctl <status|start|stop|restart|freeze|thaw|freeze-idle|limit|run|facts|logs|nix|wm|reload|switch|confirm|poweroff|reboot>")
        (ec.sys/exit 2)))))

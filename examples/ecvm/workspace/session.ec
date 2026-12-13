(ns session (:require [clojure.string :as str] [ecvm.client :as c]
                      [ecvm.profile :as p] [images :as images]))

(def config (ec.data.codec.json/decode (ec.io.fs/read "config.json")))
(def services (get config "services" {}))
(def tree (images/worktree services))
(def state (atom {:rows {} :requests {} :queue [] :order []}))
(defn rows [] (:rows @state))
(defn row [id] (get (rows) id))
(defn listing []
  (let [{:keys [rows order]} @state]
    (mapv #(dissoc (get rows %) :vm :start) order)))

(defn mark! [id phase changes]
  (let [r (or (row id) (throw "Cancelled"))
        ms (- (c/now) (:start r))
        data (merge changes {:state phase :ms ms :events (conj (:events r) [phase ms])})]
    (swap! state (fn [s] (if (get-in s [:rows id]) (update-in s [:rows id] merge data) s)))))

(defn kill! [id]
  (let [r (row id)]
    (swap! state (fn [s] (-> s (update :rows dissoc id) (update :order #(vec (remove (fn [x] (= x id)) %))))))
    (when-let [vm (:vm r)] (c/close! vm))
    nil))

(defn launch! [req]
  (let [n (get req "count" 1)
        desktop (get req "desktop" (get config "desktop" "ecwm"))
        key (or (get req "request") (c/random-id 16))]
    (when-not (and (integer? n) (<= 1 n 64) (#{"ecwm" "labwc"} desktop))
      (throw "Invalid machine count or desktop"))
    (let [ids (mapv (fn [_] (c/random-id 5)) (range n))
          records (mapv (fn [i] {:id (nth ids i) :index (inc i) :state "queued"
                           :start (c/now) :events [] :output "" :desktop desktop
                           :packages (get req "packages" (get config "packages" []))
                           :task (get req "task" (get config "command" "uname -a"))}) (range n))
          after (swap! state
            (fn [s]
              (cond (get-in s [:requests key]) s
                    (> (+ n (count (:rows s))) 64) s
                    :else (-> s (update :rows merge (zipmap ids records))
                                (assoc-in [:requests key] ids)
                                (update :order into ids) (update :queue into ids)))))]
      (or (get-in after [:requests key]) (throw "Session limit is 64 machines")))))

(defn start! [id]
  (let [{:keys [packages desktop task index]} (row id)
        vm (c/machine)]
    (try
      (mark! id "provisioning" {})
      (let [names (if (= "labwc" desktop)
                    (into packages ["labwc" "wayvnc" "foot" "dejavu_fonts" "wtype" "grim" "swaybg"]) packages)
            pkg (p/profile images/release images/pin names)]
        (mark! id "restoring" {:cached (:cached pkg)})
        (mark! id "booting" {:vm vm})
        (let [{:keys [exit output]} (c/restore! vm (str images/base "/boot/snap") tree (:path pkg))]
          (when (or (not= 0 exit) (not (str/includes? output "(ecinit/main)"))) (throw output))
          (mark! id "binding" {:pid1 (str/trim (last (str/split output #"\}")))})))
      (doseq [svc (vals services)]
        (when (pos? (get svc "port" 0)) (ec.unix/close (c/connect vm (get svc "port") 15000))))
      (mark! id "running" {})
      (mark! id "ready" (c/exec! vm (str "export ECVM_INDEX=" index " ECVM_ID=" id "; " task)))
      (catch e (c/close! vm) (when (row id) (mark! id "failed" {:output (str e)}))))))

(defn dispatch! []
  (let [s @state
        running (count (filter #(#{"provisioning" "restoring" "booting" "binding" "running"} (:state %))
                               (vals (:rows s))))
        ids (vec (take (max 0 (- 6 running)) (:queue s)))]
    (when (seq ids)
      (swap! state update :queue #(vec (drop (count ids) %)))
      (doseq [id ids] (when (row id) (ec.runtime.process/spawn (fn [] (start! id))))))))

(defn http-get [vm port path]
  (let [fd (c/connect vm port 5000)]
    (try
      (ec.unix/write fd (str "GET " path " HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n"))
      (loop [parts [] size 0]
        (when (> size 2000000) (throw "Preview too large"))
        (when (empty? (ec.os/poll [fd] 5000)) (throw "Service timeout"))
        (let [data (ec.unix/read fd 65536)]
          (if (= :eof data)
            (second (str/split (ec.data.bytes/to-string (ec.data.bytes/from-iolist parts)) #"\r\n\r\n" 2))
            (recur (conj parts data) (+ size (ec.data.bytes/size data))))))
      (finally (ec.unix/close fd)))))

(defn service [vm op name]
  (let [svc (or (get services name) (throw "Unknown service"))]
    (case op
      "preview" (http-get vm (get svc "port") (get svc "path" "/"))
      "logs" (c/exec! vm (str "tail -c 8000 /var/log/ecinit/" name ".log"))
      (if (#{"restart" "start" "stop"} op)
        (ec.data.codec.json/decode (http-get vm 8080 (str "/api/" op "/" name)))
        (throw "Unknown operation")))))

(defn desktop! [vm full]
  (let [unit (if full "labwc" "desktop")
        res (c/exec! vm (str "cp .ecvm/" unit ".edn /run/services.edn && wget -qO- http://127.0.0.1:8080/api/reload"))]
    (when-not (zero? (:exit res)) (throw (:output res)))
    (when full (ec.unix/close (c/connect vm 6080 25000)))
    res))

(defn app! [vm full app]
  (when-not (and full (p/attribute? app)) (throw "Invalid Wayland executable"))
  (let [r (c/exec! vm (str "test -S /run/wayland-0 && command -v " app " || exit 1; "
                           "sh .ecvm/wayland.sh app " app " </dev/null >/tmp/" app ".log 2>&1 &"))]
    (when-not (zero? (:exit r)) (throw "Open Desktop and check that the app is installed"))
    r))

(defn handle [req]
  (let [op (get req "op") id (get req "id")
        {:keys [vm state packages desktop task]} (row id) full (= desktop "labwc")]
    (case op
      "config" config
      "list" (listing)
      "launch" (launch! req)
      "kill" (kill! id)
      (do
        (when-not (= state "ready") (throw "VM unavailable"))
        (case op
          "fork" (launch! (assoc req "packages" packages "desktop" desktop "task" (get req "task" task)))
          "exec" (c/exec! vm (get req "cmd"))
          "changes" (c/exec! vm "sh .ecvm/changes.sh")
          "app" (app! vm full (get req "app"))
          "desktop" (desktop! vm full)
          "status" (ec.data.codec.json/decode (http-get vm 8080 "/api/telemetry.json"))
          (service vm op (get req "service")))))))

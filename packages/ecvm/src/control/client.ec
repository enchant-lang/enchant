(ns ecvm.control.client (:require [clojure.string :as str]))

(defn now [] (quot (ec.kvm/now-ns) 1000000))
(defn random-id [n] (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes n)))
(defn machine [] (atom {:token (random-id 32) :seq 0 :phase :new}))

(defn lease [vm action data]
  (let [dir (str (ec.sys/env "HOME") "/.config/ecvm/")
        key (str/trim (ec.io.files/read (str dir "key")))
        url (str/trim (ec.io.files/read (str dir "url")))
        {:keys [status body]} (ec.http/request
          {:method "POST" :url (str url "/api/lease") :timeout-ms 10000
           :headers {"content-type" "application/json" "x-ecvm-key" key "x-ecvm-local" key}
           :body (ec.data.json/encode (merge (select-keys @vm [:token :seq]) {:action action} data))})]
    (when-not (= status 200) (throw (str "Lease " action " failed (" status ")")))
    (ec.data.json/decode body)))

(defn close! [vm]
  (swap! vm assoc :phase :closed)
  (try (lease vm "close" {}) (catch _ nil)))

(defn renew! [vm]
  (when (= :live (:phase @vm)) (lease vm "renew" {})))

(defn console [cmd]
  (let [wire (str "cd /work 2>/dev/null || :; echo " (ec.io.crypto/b64-encode cmd)
                  " | base64 -d | sh >/tmp/.out 2>&1; r=$?; base64 /tmp/.out; exit $r")]
    (when (>= (count wire) 3800) (throw "Put longer commands in a project script"))
    wire))

(defn wait-result [vm timeout]
  (let [start (now)
        expected (inc (:seq @vm))]
    (loop [delay 5]
      (when (or (= :closed (:phase @vm)) (> (- (now) start) timeout))
        (throw "VM closed or deadline exceeded"))
      (ec.os/poll [] delay)
      (let [r (lease vm "status" {})
            state (get r "state")]
        (cond
          (or (#{"lost" "overflow"} state)
              (and (= state "absent") (> (- (now) start) 2000)))
          (throw (str "ECVM " state))
          (= expected (get r "runs"))
          (do (swap! vm assoc :seq expected :cid (get r "cid"))
              {:exit (get r "exit")
               :output (ec.data.bytes/to-string (ec.io.crypto/b64-decode (get r "output")))})
          :else (recur (min 200 (* 2 delay))))))))

;; Claim a sequence before submitting. An ambiguous reply invalidates the
;; lease, so no later command can consume it or repeat a side effect.
(defn request! [vm action cmd data timeout]
  (let [wire (console cmd)
        id (random-id 8)
        expected (if (= action "open") :new :live)
        state (swap! vm (fn [s] (if (and (= expected (:phase s)) (not (:busy s)))
                                  (assoc s :busy id :phase :live) s)))]
    (when-not (= id (:busy state))
      (throw "VM closed or busy"))
    (try
      (lease vm action (assoc data :cmd wire))
      (let [result (wait-result vm timeout)]
        (swap! vm dissoc :busy)
        result)
      (catch e (close! vm) (throw e)))))

(defn restore! [vm snap work profile]
  (request! vm "open"
    (str "hostname vm-" (random-id 5) "; echo " (random-id 32)
         " > /dev/urandom; sh /store/guest/restore")
    {:snap snap :work work :profile profile} 30000))

(defn exec! [vm cmd] (request! vm "exec" cmd {} 600000))

(defn dial [cid port]
  (when-let [fd (try (ec.kvm/vsock-connect cid 5000) (catch _ nil))]
    (ec.unix/write fd (ec.data.bytes/from-iolist [(quot port 256) (mod port 256)]))
    (ec.os/poll [fd] 5000)
    (let [ack (ec.unix/read fd 1)]
      (if (and ack (not= :eof ack) (= 43 (ec.data.bytes/at ack 0)))
        fd
        (do (ec.unix/close fd) nil)))))

(defn connect [vm port timeout]
  (let [cid (:cid @vm) end (+ (now) timeout)]
    (when-not (and cid (= cid (get (lease vm "status" {}) "cid"))) (throw "Lease lost"))
    (loop []
      (when (or (= :closed (:phase @vm)) (> (now) end))
        (throw (str "Port " port " unavailable")))
      (or (dial cid port) (do (ec.os/poll [] 20) (recur))))))

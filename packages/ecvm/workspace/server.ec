(ns server (:require [clojure.string :as str] [wire :as w] [session :as s]
                     [images :as images] [ecvm.control.client :as c]))
(def secret (str/trim (ec.io/read-line)))
(when-not (re-matches #"[0-9a-f]{64}" secret) (throw "Missing session secret"))

(defn handler [{:keys [method path headers body sock] :as req}]
  (cond
    (= method "POST")
    (if (= (str "Bearer " secret) (get headers "authorization"))
      (w/json req 200 (s/handle (ec.data.json/decode body)))
      (w/json req 403 {:error "Unauthorized"}))
    (= path "/") (w/reply req 200 "text/html; charset=utf-8" (ec.io.files/read "index.html") "")
    (= path "/delta.js") (w/reply req 200 "text/javascript" (ec.io.files/read "delta.js") "")
    (= path "/viewer.js") (w/reply req 200 "text/javascript" (images/viewer) "")
    :else
    (let [[_ id token] (re-matches #"/ws/([0-9a-f]{10})\?([0-9a-f]{64})" path)]
      (if (= token secret)
        (let [hs (w/upgrade req "/")]
          (w/tunnel sock (c/connect (:vm (s/row id)) 6080 5000) hs))
        (w/json req 403 {})))))

(let [port (w/serve (ec.sys/env "BIND") 0 handler)
      end (+ (c/now) 14400000)]
  (ec.unix/write 1 (str "READY " port "\n"))
  (try
    (loop [renew 0]
      (when (and (empty? (ec.os/poll [0] 10)) (< (c/now) end))
        (s/dispatch!)
        (if (> (c/now) renew)
          (do (doseq [r (vals (s/rows))]
                (when-let [vm (:vm r)] (try (c/renew! vm) (catch _ nil))))
              (recur (+ (c/now) 20000)))
          (recur renew))))
    (finally (doseq [id (keys (s/rows))] (s/kill! id)))))

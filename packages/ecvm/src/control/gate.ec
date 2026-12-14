;; ecvm/control/gate.ec — Work's door to ecvmd on Build.
;;
;;   work serve ecvm --http auto --access private -- packages/ecvm/scripts/gate.sh
;;
;; The station's gateway has already checked who is calling (private access);
;; this adds the control plane's key and forwards to ecvmd on Build's tailnet
;; address. ecvmd refuses anything without the key, so Build is never open to
;; the rest of the tailnet.
(ns ecvm.control.gate
  (:require [clojure.string :as str]
            [ecvm.guest.cpio :as cpio]))

(defn env [k d] (or (ec.sys/env k) d))

(def upstream (env "ECVMD_URL" "http://100.66.112.86:8790"))
(def key-file (env "ECVM_KEY_FILE" (str (env "HOME" "") "/.config/ecvm/key")))
(def the-key (str/trim (ec.io.files/read key-file)))
(def film (env "ECVM_FILM" (str (ec.sys/cwd) "/../../../examples/ecvm/recordings/ecvm.mp4")))

(defn forward [conn]
  (let [qs (:query-string conn)
        url (str upstream (:path conn) (when (and qs (not= qs "")) (str "?" qs)))
        r (try (ec.http/request {:method (:method conn) :url url :timeout-ms 30000
                                 :body (or (:body conn) "")
                                 :headers {"x-ecvm-key" the-key
                                           "content-type" (get-in conn [:headers "content-type"] "application/json")}})
               (catch e {:status 502 :body (str "ecvmd unreachable: " (ex-message e))}))]
    {:status (:status r)
     :headers {"content-type" (get-in r [:headers "content-type"] "text/plain") "cache-control" "no-store"}
     :resp-body (:body r)}))

(defn handler [conn]
  (if (and (= (:method conn) "GET") (= (:path conn) "/film.mp4") (ec.io.files/exists? film))
    {:status 200 :headers {"content-type" "video/mp4"} :resp-body (cpio/file-bytes film)}
    (forward conn)))

(let [port (read-string (env "PORT" "8791"))]
  (ec.http/serve! (env "HOST" "127.0.0.1") port handler)
  (println (str "ecvm gate on :" port " -> " upstream))
  (loop [] (ec.os/poll [] 60000) (recur)))

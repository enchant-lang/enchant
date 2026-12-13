(ns ecvm.workspace (:require [clojure.string :as str]))

(defn config [path]
  (let [text (ec.io.fs/read path)
        data (cond
               (str/ends-with? path ".ec") (ec.data.codec.json/decode (ec.data.codec.json/encode (read-string text)))
               (str/ends-with? path ".nix")
               (let [[out rc] (ec.sys/cmd "nix-instantiate" ["--restrict-eval" "--eval" "--strict" "--json" "--expr" text])]
                 (when-not (= 0 rc) (throw "Invalid Nix config"))
                 (ec.data.codec.json/decode out))
               :else (throw "Select an ecvm.ec or ecvm.nix"))]
    (when-not (and (map? data) (vector? (get data "packages" [])) (map? (get data "services" {}))
                   (every? #{"name" "services" "packages" "command" "desktop"} (keys data)))
      (throw "Invalid workspace configuration"))
    data))

(defn endpoint []
  (str/split (str/trim (ec.io.fs/read (ec.sys/env "ECVM_SESSION"))) #"#" 2))

(defn api [request]
  (let [[url key] (endpoint)
        response (ec.http/request {:method "POST" :url url :timeout-ms 620000
                   :headers {"authorization" (str "Bearer " key) "content-type" "application/json"}
                   :body (ec.data.codec.json/encode request)})]
    (when-not (= 200 (:status response)) (throw (:body response)))
    (ec.data.codec.json/decode (:body response))))

(defn wait-for [seconds pred]
  (let [end (+ (ec.kvm/now-ns) (* seconds 1000000000))]
    (loop []
      (or (pred)
          (if (> (ec.kvm/now-ns) end) (throw "Workspace timeout")
              (do (ec.os/poll [] 200) (recur)))))))

(ns ecvm.guest.profile (:require [clojure.string :as str]))

(defn command [program args]
  (let [[out status] (ec.sys/cmd program args {:stderr_to_stdout true})]
    (when-not (zero? status) (throw (subs out (max 0 (- (count out) 900)))))
    out))

(defn attribute? [s]
  (and (string? s) (re-matches #"[a-zA-Z0-9_][a-zA-Z0-9_.+-]*" s)))

(defn registry []
  (or (some (fn [line] (second (re-matches #"system flake:nixpkgs path:(/nix/store/[^ ]+)" line)))
            (str/split-lines (command "nix" ["registry" "list"])))
      (throw "Missing system nixpkgs registry pin")))

(defn digest [x] (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (pr-str x))))

(defn build [release dest args]
  (str/trim (command "bash" (into [(str release "/init/ecvm/build-disk") dest] args))))

(defn profile [release pin packages]
  (when-not (and (vector? packages) (<= (count packages) 48) (every? attribute? packages))
    (throw "Expected up to 48 nixpkgs attributes"))
  (let [names (if (seq packages) (vec (distinct packages)) ["coreutils"])
        key (digest [release pin names])
        path (str (ec.sys/env "HOME") "/.cache/ecvm/disks/pkg-" key)]
    {:path path :cached (or (ec.io.files/exists? path)
                             (= "hit" (build release path (into ["profile" pin] names))))}))

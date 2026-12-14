;; Regenerate the pin from the release assets. --check works offline.
(ns update-nix-install
  (:require [dev.build.nix.release :as release] [clojure.string :as s]))

(defn output! [tool args]
  (let [[out status] (ec.sys/cmd tool args {})]
    (assert (zero? status) (str tool " failed with status " status))
    (s/trim out)))

(defn pin! [repo tag dir]
  (let [rev (s/trim (ec.io.files/read (str dir "/revision")))
        sums (ec.io.files/read (str dir "/SHA256SUMS"))]
    (release/validate-pin tag rev)
    (assert (= rev (output! "git" ["rev-parse" (str "refs/tags/" tag "^{commit}")]))
            "Release revision differs from tag")
    (let [cargo (output! "git" ["show" (str rev ":runtime/Cargo.toml")])
          version (second (re-find #"version *= *\"([0-9.]+)\"" cargo))
          url (str "https://github.com/" repo "/archive/" rev ".tar.gz")
          info (ec.data.json/decode (output! "nix" ["store" "prefetch-file" "--unpack" "--json" url]))]
      (release/manifest repo tag rev version (get info "hash") sums))))

(let [file "nix/release.json"
      doc (ec.io.files/read "README.md")
      args (ec.sys/argv)]
  (if (= ["--check"] args)
    (let [pin (ec.data.json/decode (ec.io.files/read file))]
      (assert (= doc (release/update-readme doc pin)) "Nix install instructions are stale"))
    (do
      (assert (= 3 (count args)) "Expected OWNER/REPO TAG ASSET_DIR or --check")
      (let [pin (apply pin! args) updated (release/update-readme doc pin)]
        (ec.io.files/write file (str (ec.data.json/encode pin) "\n"))
        (ec.io.files/write "README.md" updated)))))

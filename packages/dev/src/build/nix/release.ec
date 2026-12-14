(ns dev.build.nix.release
  (:require [clojure.string :as s]))

(def assets {"enchant-linux-x86_64.tar.gz" "x86_64-linux"
             "enchant-linux-aarch64.tar.gz" "aarch64-linux"
             "enchant-darwin-aarch64.tar.gz" "aarch64-darwin"})

(defn sri [digest]
  (assert (re-matches #"[a-fA-F0-9]{64}" digest) "Expected a SHA-256 digest")
  (str "sha256-" (ec.io.crypto/b64-encode (ec.data.bytes/hex-decode digest))))

(defn checksums [text]
  (reduce (fn [entries line]
            (let [[_ digest file] (re-matches #"([a-fA-F0-9]{64}) +[*]?([^ ]+)" line)]
              (assert file "Invalid SHA256SUMS entry")
              (assert (not (contains? entries file)) (str "Duplicate checksum for " file))
              (assoc entries file (sri digest))))
          {} (remove s/blank? (s/split-lines text))))

(defn validate-pin [tag rev]
  (assert (re-matches #"v[0-9][A-Za-z0-9._-]*" tag) "Expected an immutable version tag")
  (assert (re-matches #"[a-f0-9]{40}" rev) "Expected the release commit SHA"))

(defn manifest [repo tag rev version source-hash sums]
  (validate-pin tag rev)
  (assert (re-matches #"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+" repo) "Expected owner/repository")
  (assert (re-matches #"[0-9]+\.[0-9]+\.[0-9]+" version) "Invalid Cargo version")
  (assert (re-matches #"sha256-[A-Za-z0-9+/]{43}=" source-hash) "Invalid source hash")
  (let [base (str "https://github.com/" repo)
        binaries (reduce (fn [m [file hash]]
                           (if-let [system (get assets file)]
                             (assoc m system {"url" (str base "/releases/download/" tag "/" file)
                                              "hash" hash})
                             m))
                         {} (checksums sums))]
    (assert (seq binaries) "No supported native release assets")
    {"schemaVersion" 1 "repository" repo "tag" tag "rev" rev "version" version
     "source" {"url" (str base "/archive/" rev ".tar.gz") "narHash" source-hash}
     "binaries" binaries}))

(defn instructions [pin]
  (if-let [tag (get pin "tag")]
    (let [repo (get pin "repository")
          source (get pin "source")]
      (str "Release `" tag "` uses Enchant `" (get pin "version") "`.\n\n"
           "Build the pinned source with `nix build github:" repo "/" (get pin "rev") "#enchant`.\n\n"
           "Install the prebuilt package on " (s/join ", " (sort (keys (get pin "binaries"))))
           " with `nix profile install github:" repo "#enchant-bin`.\n\n"
           "Pinned source for non-flake consumers\n\n```nix\n"
           "builtins.fetchTarball {\n  url = \"" (get source "url") "\";\n"
           "  sha256 = \"" (get source "narHash") "\";\n}\n```"))
    "The source package is available now. Tagged releases with qualified binaries enable `#enchant-bin`."))

(defn update-readme [doc pin]
  (let [start "<!-- nix-install:start -->"
        end "<!-- nix-install:end -->"
        a (s/index-of doc start)
        b (s/index-of doc end)]
    (assert (and a b (< a b)) "Missing Nix installation section")
    (str (subs doc 0 (+ a (count start))) "\n" (instructions pin) "\n" (subs doc b))))

;; dev.mcp.workbench.env — Zero-Config Polyglot Stack Detection & Nix Tool Resolver.
;;
;; Detects a repository's language stack from root markers (`tsconfig.json`,
;; `package.json`, `pyproject.toml`, `Cargo.toml`, `go.mod`, `env.ec`) and
;; resolves linters, verifiers, and LSP servers in order:
;;   1. Project-local binaries (`node_modules/.bin`, `.venv/bin`)
;;   2. System PATH
;;   3. Optional zero-link ephemeral `nix shell nixpkgs#<pkg> --command <bin>`
;;
;; Zero native linking required: Enchant drives polyglot toolchains directly
;; as pure data.

(ns ^:native dev.mcp.workbench.env
  "Repo stack detection, source file discovery, and PATH/local/Nix tool resolution."
  (:require [clojure.string :as str]
            [dev.source.polyglot :as poly]))

(defn- join-path [a b]
  (cond
    (str/blank? (str a)) (str b)
    (str/ends-with? (str a) "/") (str a b)
    :else (str a "/" b)))

(defn- path-dirs []
  (let [p (or (try (ec.sys/env "PATH") (catch _ "")) "")]
    (vec (remove str/blank? (str/split p #":")))))

(defn which
  "Find executable `bin` on system PATH without spawning a subprocess."
  [bin]
  (let [b (str (or bin ""))]
    (when (seq b)
      (first (keep (fn [d]
                     (let [cand (join-path d b)]
                       (when (and (ec.io.files/exists? cand) (not (ec.io.files/dir? cand)))
                         cand)))
                   (path-dirs))))))

(defn nix-available?
  "True when `nix` is installed on this machine."
  []
  (some? (which "nix")))

(defn resolve-tool
  "Resolve `bin` for `root`: checks project-local bins, then system PATH, then
   (when `:allow-nix? true` and `nix-pkg` is provided) returns a zero-link
   `nix shell nixpkgs#<pkg> --command <bin>` argv prefix."
  ([root bin nix-pkg] (resolve-tool root bin nix-pkg {}))
  ([root bin nix-pkg opts]
   (let [r (ec.io.files/expand-path (or root ".") (ec.sys/cwd))
         local-cands [(join-path r (str "node_modules/.bin/" bin))
                      (join-path r (str ".venv/bin/" bin))
                      (join-path r (str "venv/bin/" bin))]
         local-hit (first (filter #(and (ec.io.files/exists? %) (not (ec.io.files/dir? %))) local-cands))
         path-hit (when-not local-hit (which bin))]
     (cond
       local-hit {:argv [local-hit] :source :local}
       path-hit  {:argv [path-hit]  :source :path}
       (and (:allow-nix? opts) nix-pkg (nix-available?))
       {:argv ["nix" "shell" (str "nixpkgs#" nix-pkg) "--command" bin] :source :nix}
       :else nil))))

(defn detect-stack
  "Inspect `root` markers and return detected languages, available verifiers,
   LSP candidates, and whether zero-link Nix provisioning is available."
  ([root] (detect-stack root {}))
  ([root opts]
   (let [r (ec.io.files/expand-path (or root ".") (ec.sys/cwd))
         has? (fn [rel] (ec.io.files/exists? (join-path r rel)))
         ts? (or (has? "tsconfig.json") (has? "package.json"))
         py? (or (has? "pyproject.toml") (has? "setup.py") (has? "requirements.txt"))
         rs? (has? "Cargo.toml")
         go? (has? "go.mod")
         ec? (has? "env.ec")
         langs (vec (remove nil? [(when ts? :ts) (when py? :python) (when rs? :rust)
                                  (when go? :go) (when ec? :enchant)]))
         primary (first langs)
         nix? (nix-available?)
         lsp-spec (case primary
                    :ts      ["typescript-language-server" "typescript-language-server" ["--stdio"]]
                    :python  ["pyright-langserver" "pyright" ["--stdio"]]
                    :rust    ["rust-analyzer" "rust-analyzer" []]
                    :go      ["gopls" "gopls" []]
                    :enchant ["ec" nil ["lsp"]]
                    nil)
         lsp-res (when lsp-spec
                   (when-let [t (resolve-tool r (nth lsp-spec 0) (nth lsp-spec 1) opts)]
                     (assoc t :argv (vec (concat (:argv t) (nth lsp-spec 2))))))
         verify-res
         (case primary
           :ts (when-let [t (resolve-tool r "tsc" "typescript" opts)]
                 (assoc t :argv (conj (:argv t) "--noEmit")))
           :python (or (when-let [t (resolve-tool r "ruff" "ruff" opts)]
                         (assoc t :argv (conj (:argv t) "check" ".")))
                       (when-let [t (resolve-tool r "python3" "python3" opts)]
                         (assoc t :argv (conj (:argv t) "-m" "compileall" "-q" "."))))
           :rust (when-let [t (resolve-tool r "cargo" "cargo" opts)]
                   (assoc t :argv (conj (:argv t) "check" "--quiet")))
           :go (when-let [t (resolve-tool r "go" "go" opts)]
                 (assoc t :argv (conj (:argv t) "vet" "./...")))
           :enchant (when-let [t (resolve-tool r "ec" nil opts)]
                      (assoc t :argv (conj (:argv t) "migrate" "--check")))
           nil)]
     {:root r
      :name (let [parts (remove str/blank? (str/split r #"/"))]
              (or (last parts) "workspace"))
      :languages (mapv name langs)
      :primary (when primary (name primary))
      :nix_available? nix?
      :lsp lsp-res
      :verify verify-res})))

(def ^:private ignored-dirs
  #{".git" "node_modules" "target" "dist" "build" ".venv" "venv" "__pycache__"
    ".next" ".nuxt" ".turbo" ".cache" ".enchant" ".enchant-cache" "vendor"
    "coverage" ".mypy_cache" ".pytest_cache" ".ruff_cache"})

(def ^:private indexable-langs
  #{:ts :js :rust :go :python :json :enchant :org})

(defn discover-files
  "Walk `root` (skipping build/vendor directories) and return up to `max-files`
   relative paths of supported source files."
  ([root] (discover-files root {}))
  ([root opts]
   (let [r (ec.io.files/expand-path (or root ".") (ec.sys/cwd))
         limit (or (:max-files opts) 60)
         max-depth (or (:max-depth opts) 5)
         found (atom [])]
     (letfn [(walk [dir rel depth]
               (when (and (<= depth max-depth) (< (count @found) limit))
                 (let [raw (try (ec.io.files/ls dir) (catch _ nil))
                       entries (cond
                                 (and (vector? raw) (= :ok (first raw))) (second raw)
                                 (vector? raw) raw
                                 :else [])]
                   (doseq [e (sort (map #(if (map? %) (:name %) (str %)) entries))]
                     (when (< (count @found) limit)
                       (let [base (last (str/split e #"/"))
                             abs (if (str/starts-with? e "/") e (join-path dir base))
                             rel-p (if (str/blank? rel) base (str rel "/" base))]
                         (cond
                           (or (contains? ignored-dirs base) (str/starts-with? base ".")) nil
                           (ec.io.files/dir? abs) (walk abs rel-p (inc depth))
                           (contains? indexable-langs (poly/detect-lang base))
                           (swap! found conj rel-p))))))))]
       (walk r "" 0)
       @found))))

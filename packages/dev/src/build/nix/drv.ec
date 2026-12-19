;; dev.build.nix.drv.ec — Express any Nix derivation in pure Enchant data.
;;
;; Statically validates derivation specs and compiles them into hermetic,
;; idiomatic Nix derivations (`runCommand`, `writeText`, `writeShellScript`,
;; `writeShellScriptBin`, `writeShellApplication`, `symlinkJoin`,
;; `stdenv.mkDerivation`, and raw `builtins.derivation`).
(ns dev.build.nix.drv
  (:require [clojure.string :as str]
            [dev.build.nix.data :as nix]))

(def valid-kinds
  #{:run-command :write-text :write-script :write-script-bin
    :write-shell-app :symlink-join :stdenv :raw})

(defn verify-drv
  "Statically validate a pure-Enchant Nix derivation specification. Returns a vector of error strings."
  [spec]
  (let [errs []
        kind (:kind spec)
        name-val (or (:name spec) (:pname spec))]
    (cond-> errs
      (not (map? spec))
      (conj "derivation spec must be a map")

      (not (contains? valid-kinds kind))
      (conj (str "invalid derivation :kind '" kind "' (expected one of " (str/join ", " (sort (map name valid-kinds))) ")"))

      (not (and (string? name-val) (> (count name-val) 0)))
      (conj "derivation must specify non-empty :name (or :pname)")

      (and (#{:run-command} kind) (not (string? (:script spec))))
      (conj (str "run-command derivation '" name-val "' requires string :script"))

      (and (#{:write-text :write-script :write-script-bin :write-shell-app} kind)
           (not (string? (:text spec))))
      (conj (str (name kind) " derivation '" name-val "' requires string :text"))

      (and (= :symlink-join kind) (not (seq (:paths spec))))
      (conj (str "symlink-join derivation '" name-val "' requires non-empty :paths"))

      (and (= :raw kind) (nil? (:builder spec)))
      (conj (str "raw derivation '" name-val "' requires :builder")))))

(defn- pkg-ref [x]
  (cond
    (keyword? x) {:nix/pkg x}
    (string? x) {:nix/pkg x}
    (map? x) x
    :else (throw (ex-info "Invalid package reference in derivation" {:value x}))))

(defn- multiline-node [s raw?]
  (if raw? {:nix/raw-multiline s} {:nix/multiline s}))

(defn emit-drv
  "Compile a verified pure-Enchant derivation spec into a Nix expression."
  ([spec] (emit-drv spec 0))
  ([spec indent]
   (let [errs (verify-drv spec)]
     (when (seq errs)
       (throw (ex-info (str/join "\n" errs) {:errors errs})))
     (let [kind (:kind spec)
           raw? (boolean (:interpolate? spec))]
       (case kind
         :run-command
         (let [env (or (:env spec) {})]
           (str "(pkgs.runCommand " (nix/emit (:name spec) indent) " "
                (nix/emit env indent) " "
                (nix/emit (multiline-node (:script spec) raw?) indent) ")"))

         :write-text
         (str "(pkgs.writeText " (nix/emit (:name spec) indent) " "
              (nix/emit (multiline-node (:text spec) raw?) indent) ")")

         :write-script
         (str "(pkgs.writeShellScript " (nix/emit (:name spec) indent) " "
              (nix/emit (multiline-node (:text spec) raw?) indent) ")")

         :write-script-bin
         (str "(pkgs.writeShellScriptBin " (nix/emit (:name spec) indent) " "
              (nix/emit (multiline-node (:text spec) raw?) indent) ")")

         :write-shell-app
         (let [attrs (cond-> {"name" (:name spec)
                              "text" (multiline-node (:text spec) raw?)}
                       (seq (:runtime-inputs spec))
                       (assoc "runtimeInputs" (mapv pkg-ref (:runtime-inputs spec)))
                       (seq (:runtime-env spec))
                       (assoc "runtimeEnv" (:runtime-env spec))
                       (contains? spec :check-phase)
                       (assoc "checkPhase" (:check-phase spec)))]
           (str "(pkgs.writeShellApplication " (nix/emit attrs indent) ")"))

         :symlink-join
         (let [attrs (cond-> {"name" (:name spec)
                              "paths" (mapv pkg-ref (:paths spec))}
                       (:post-build spec)
                       (assoc "postBuild" (multiline-node (:post-build spec) raw?)))]
           (str "(pkgs.symlinkJoin " (nix/emit attrs indent) ")"))

         :stdenv
         (let [attrs (cond-> {"pname" (or (:pname spec) (:name spec))
                              "version" (or (:version spec) "0.1.0")}
                       (:src spec) (assoc "src" (:src spec))
                       (not (:src spec)) (assoc "dontUnpack" true)
                       (seq (:native-build-inputs spec))
                       (assoc "nativeBuildInputs" (mapv pkg-ref (:native-build-inputs spec)))
                       (seq (:build-inputs spec))
                       (assoc "buildInputs" (mapv pkg-ref (:build-inputs spec)))
                       (:configure-phase spec)
                       (assoc "configurePhase" (multiline-node (:configure-phase spec) raw?))
                       (:build-phase spec)
                       (assoc "buildPhase" (multiline-node (:build-phase spec) raw?))
                       (:install-phase spec)
                       (assoc "installPhase" (multiline-node (:install-phase spec) raw?))
                       (:meta spec)
                       (assoc "meta" (:meta spec)))]
           (str "(pkgs.stdenv.mkDerivation " (nix/emit attrs indent) ")"))

         :raw
         (let [attrs (cond-> {"name" (:name spec)
                              "system" (or (:system spec) {:nix/expr "pkgs.stdenv.hostPlatform.system"})
                              "builder" (:builder spec)}
                       (seq (:args spec)) (assoc "args" (:args spec))
                       (seq (:env spec)) (merge (:env spec)))]
           (str "(builtins.derivation " (nix/emit attrs indent) ")")))))))

(defn emit-drv-file
  "Compile a derivation set `{:params [...] :lets {...} :drvs {...}}` or single derivation into a `.nix` file."
  [spec source-name]
  (let [header (str "# AUTO-GENERATED by `ec nix drv` from " source-name "\n"
                    "# Pure-Enchant Nix derivation expression (statically validated).\n")]
    (if (:kind spec)
      (str header "{ pkgs, lib ? pkgs.lib, ... }:\n" (emit-drv spec 0) "\n")
      (let [params (or (:params spec) ["pkgs" "lib ? pkgs.lib"])
            param-str (str "{ " (str/join ", " (conj (vec params) "...")) " }:")
            lets (or (:lets spec) {})
            drvs (or (:drvs spec) {})
            _ (doseq [[k d] drvs]
                (let [errs (verify-drv (assoc d :name (or (:name d) (:pname d) (name k))))]
                  (when (seq errs)
                    (throw (ex-info (str "derivation '" (name k) "': " (str/join "; " errs))
                                    {:derivation k :errors errs})))))
            let-lines (map (fn [[k v]]
                             (str "  " (name k) " = "
                                  (if (and (map? v) (:kind v))
                                    (emit-drv v 1)
                                    (nix/emit v 1))
                                  ";"))
                           (sort-by (comp str first) lets))
            drv-lines (map (fn [[k d]]
                             (let [d2 (assoc d :name (or (:name d) (:pname d) (name k)))]
                               (str "  " (nix/emit {:nix/expr (if (keyword? k) (name k) (str k))} 0)
                                    " = " (emit-drv d2 1) ";")))
                           (sort-by (comp str first) drvs))]
        (str header
             param-str "\n"
             (when (seq let-lines)
               (str "let\n" (str/join "\n" let-lines) "\nin\n"))
             "{\n"
             (str/join "\n" drv-lines)
             "\n}\n")))))

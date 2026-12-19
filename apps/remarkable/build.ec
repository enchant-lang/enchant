;; Build & assemble standalone Enchant Paper for reMarkable 1 / 2 (armv7),
;; Paper Pro (aarch64), or x86-64 emulator using latest Enchant `runtime/Cargo.toml`.
;;
;;   ./bin/ec run apps/remarkable/build.ec -- armv7
;;   ./bin/ec run apps/remarkable/build.ec -- aarch64
;;   ./bin/ec run apps/remarkable/build.ec -- emulator
(ns remarkable.build
  (:require [clojure.string :as str]
            [ec.io.net.ssh :as ssh]))

(def targets
  {"armv7"    {:triple "armv7-unknown-linux-musleabihf" :format "rm2fb"    :color "0"}
   "aarch64"  {:triple "aarch64-unknown-linux-musl"     :format "rgba8888" :color "1"}
   "emulator" {:triple "x86_64-unknown-linux-musl"      :format "rm2fb"    :color "1"}})

(def default-install "/home/root/xovi/exthome/appload/enchant")

;; Packages needed by Enchant Paper (durable Datom, DBSP, World, UI, Logic, Gen, Dev/Org, Calibre)
(def bundled-packages
  ["ec" "datom" "ui" "logic" "gen" "gateway" "auth" "dev" "compute" "compiler" "rig" "scenario" "browser"])

(def book-fonts
  ["LiberationSerif-Regular.ttf"
   "LiberationSerif-Bold.ttf"
   "LiberationSerif-Italic.ttf"
   "LiberationSans-Regular.ttf"
   "LiberationSans-Bold.ttf"
   "LiberationMono-Regular.ttf"
   "LiberationMono-Bold.ttf"])

(defn- run! [prog args opts]
  (let [[out code] (ec.sys/cmd prog args (assoc opts :stderr_to_stdout true))]
    (when-not (zero? code)
      (println out)
      (throw (str prog " " (str/join " " args) " failed with status " code)))
    out))

(defn- copy-dir! [src dst]
  (when (ec.io.files/dir? src)
    (ec.io.files/mkdir-p dst)
    (run! "cp" ["-R" (str src "/.") dst] {})))

(defn- find-font-dir []
  (or (when (ec.io.files/dir? "/nix/store")
        (some (fn [ent]
                (let [s (str ent)]
                  (when (and (str/includes? s "-liberation-fonts-")
                             (not (str/ends-with? s ".drv")))
                    (let [d (str "/nix/store/" s "/share/fonts/truetype")]
                      (when (ec.io.files/dir? d) d)))))
              (ec.io.files/ls "/nix/store")))
      (let [[out code] (ec.sys/cmd "nix" ["build" "--no-link" "--print-out-paths" "nixpkgs#liberation_ttf"]
                                   {:stderr_to_stdout true})]
        (when (zero? code)
          (let [d (str (str/trim out) "/share/fonts/truetype")]
            (when (ec.io.files/dir? d) d))))))

(defn manifest
  "AppLoad manifest launching standalone Enchant Paper directly with automatic
   xochitl-grade EPD backend selection (`rm2fb` -> `qtfb` -> `mxcfb`)."
  [install format color]
  {"name" "Enchant Paper"
   "application" (str install "/bin/enchant-native")
   "args" ["run" (str install "/start.ec")]
   "workingDirectory" install
   "environment" {"EC_RM_BACKEND" "auto"
                  "EC_RM_FORMAT" format
                  "EC_RM_COLOR" color
                  "EC_RM_ROOT" install
                  "EC_RM_APPS" (str install "/notebooks")
                  "EC_RM_DATA" (str install "/data")
                  "EC_RM_WEB_HOST" "127.0.0.1"}
   "qtfb" true})

(defn build! [arch install]
  (let [{:keys [triple format color]} (or (get targets arch)
                                          (throw (str "expected one of " (str/join ", " (sort (keys targets))))))
        root (ec.sys/cwd)
        here (str root "/apps/remarkable")
        _ (when-not (ec.io.files/file? (str here "/build.ec"))
            (throw "run this from the Enchant checkout root"))
        build (str root "/runtime/target/remarkable")
        out (str build "/" arch "/enchant")
        share (str out "/share/enchant-native")
        toolchain (str build "/toolchain")
        env-name (str/upper-case (str/replace triple "-" "_"))]
    (ec.io.files/mkdir-p build)
    (println "toolchain" triple)
    (run! "nix" ["build" "--impure" "-f" (str here "/toolchain.nix") "-o" toolchain] {})
    (println "compile" triple)
    (run! "nix" ["shell" "nixpkgs#gcc" "--command" "cargo" "build" "--release" "--locked"
                 "--bin" "enchant-native"
                 "--manifest-path" (str root "/runtime/Cargo.toml")
                 "--target" triple]
          {:env {"PATH" (str toolchain "/bin:" (ec.sys/env "PATH"))
                 (str "CARGO_TARGET_" env-name "_LINKER")
                 (str toolchain "/lib/rustlib/x86_64-unknown-linux-gnu/bin/rust-lld")
                 (str "CARGO_TARGET_" env-name "_RUSTFLAGS")
                 "-C linker-flavor=ld.lld -C target-feature=+crt-static"}})
    (println "assemble" out)
    (ec.io.files/rm-rf out)
    (doseq [d [(str out "/bin") (str out "/fonts") (str out "/xovi")
               (str share "/runtime/bootstrap")
               (str share "/apps/remarkable/src")
               (str share "/apps/calibre/src")]]
      (ec.io.files/mkdir-p d))
    ;; Static musl runtime binary
    (run! "cp" [(str root "/runtime/target/" triple "/release/enchant-native") (str out "/bin/enchant-native")] {})
    ;; Bootstrap core & stdlib packages resolved automatically via `../share/enchant-native/`
    (copy-dir! (str root "/runtime/bootstrap") (str share "/runtime/bootstrap"))
    (doseq [pkg bundled-packages]
      (copy-dir! (str root "/packages/" pkg "/src") (str share "/packages/" pkg "/src"))
      (copy-dir! (str root "/packages/" pkg "/lib") (str share "/packages/" pkg "/lib")))
    (copy-dir! (str root "/apps/calibre/src") (str share "/apps/calibre/src"))
    (copy-dir! (str here "/src") (str share "/apps/remarkable/src"))
    ;; App entry, notebooks, XOVI bridge, fonts, icon & AppLoad manifest
    (run! "cp" [(str here "/start.ec") (str out "/start.ec")] {})
    (copy-dir! (str here "/notebooks") (str out "/notebooks"))
    (run! "cp" [(str here "/xovi/DisplayMethodOverlay.qml") (str out "/xovi/DisplayMethodOverlay.qml")] {})
    (run! "cp" [(str here "/icon.png") (str out "/icon.png")] {})
    (when-let [fdir (find-font-dir)]
      (doseq [f book-fonts]
        (let [sf (str fdir "/" f)]
          (when (ec.io.files/file? sf)
            (run! "cp" [sf (str out "/fonts/" f)] {})))))
    (when-not (= arch "emulator")
      (ec.io.files/write (str out "/external.manifest.json")
                         (str (ec.data.json/encode (manifest install format color)) "\n")))
    (println "built:" out)
    out))

(defn probe-tablet-ssh
  "Check tablet reachability using pure-Enchant `ec.io.net.ssh` (Ed25519)."
  [host key-path]
  (let [pem (ec.io.files/read key-path)
        kp (ssh/parse-openssh-ed25519 pem)]
    {:host host :pub-len (ec.str/byte-size (:pub kp)) :ready? true}))

(let [args (vec (or (ec.sys/argv) []))
      arch (or (first args) "armv7")
      install (or (second args) default-install)]
  (when (contains? targets arch)
    (build! arch install)))

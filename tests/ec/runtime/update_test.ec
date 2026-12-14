(ns update-test
  (:require [dev.install.update :as u]))

;; Platform asset selection
(assert (= "enchant-linux-x86_64.tar.gz" (u/asset-name "linux" "x86_64")))
(assert (= "enchant-linux-x86_64.tar.gz" (u/asset-name "Linux" "amd64")))
(assert (= "enchant-linux-aarch64.tar.gz" (u/asset-name "linux" "aarch64")))
(assert (= "enchant-darwin-aarch64.tar.gz" (u/asset-name "macos" "aarch64")))
(assert (= "enchant-darwin-aarch64.tar.gz" (u/asset-name "darwin" "arm64")))
(assert (nil? (u/asset-name "windows" "x86_64")))
(assert (nil? (u/asset-name "linux" "riscv64")))

;; Version & tag parsing
(assert (= [0 69 0] (u/parse-semver "0.69.0")))
(assert (= [0 70 1] (u/parse-semver "v0.70.1")))
(assert (= [0 69 0] (u/parse-semver "0.69.0-5c25c171e305")))
(assert (nil? (u/parse-semver "v2026.13")))
(assert (= [2026 13] (u/parse-numeric-tag "v2026.13")))
(assert (= [0 70 0] (u/parse-numeric-tag "v0.70.0")))
(assert (nil? (u/parse-numeric-tag "latest")))
(assert (= "5c25c171e305" (u/extract-short-rev "0.69.0-5c25c171e305")))
(assert (nil? (u/extract-short-rev "0.69.0")))

;; Version comparison matrix
(let [base-remote {:tag "v2026.14"
                   :rev "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
                   :asset "enchant-linux-x86_64.tar.gz"
                   :asset-url "https://example.test/enchant-linux-x86_64.tar.gz"}]
  ;; Matching commit revision -> up-to-date
  (let [r (u/compare-versions {:pkg-version "0.69.0" :build-version "0.69.0-aaaaaaaaaaaa"} base-remote)]
    (assert (= :up-to-date (:status r)))
    (assert (false? (:update-available r))))

  ;; Older CalVer installed tag + different rev -> update-available
  (let [r (u/compare-versions {:pkg-version "0.69.0" :build-version "0.69.0-bbbbbbbbbbbb"
                               :installed-tag "v2026.13"
                               :installed-rev "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}
                              base-remote)]
    (assert (= :update-available (:status r)))
    (assert (true? (:update-available r))))

  ;; Same tag, rolling `latest` moved to a new rev -> update-available
  (let [r (u/compare-versions {:pkg-version "0.69.0"
                               :installed-tag "latest"
                               :installed-rev "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}
                              (assoc base-remote :tag "latest"))]
    (assert (= :update-available (:status r)))
    (assert (true? (:update-available r))))

  ;; SemVer comparison: newer, equal, ahead
  (let [r-new (u/compare-versions {:pkg-version "0.69.0"} (assoc base-remote :tag "v0.70.0" :rev nil))
        r-eq  (u/compare-versions {:pkg-version "0.69.0"} (assoc base-remote :tag "v0.69.0" :rev nil))
        r-ahd (u/compare-versions {:pkg-version "0.71.0"} (assoc base-remote :tag "v0.70.0" :rev nil))]
    (assert (= :update-available (:status r-new)))
    (assert (= :up-to-date (:status r-eq)))
    (assert (= :ahead (:status r-ahd))))

  ;; Missing platform asset -> unavailable
  (let [r (u/compare-versions {:pkg-version "0.69.0"} (assoc base-remote :asset-url nil))]
    (assert (= :unavailable (:status r)))
    (assert (false? (:update-available r)))))

;; SHA256SUMS parsing and verification
(let [abc-sha "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
      sums (u/parse-sha256sums (str abc-sha "  enchant-linux-x86_64.tar.gz\n"
                                    (clojure.string/upper-case abc-sha) " *revision\n"))]
  (assert (= abc-sha (get sums "enchant-linux-x86_64.tar.gz")))
  (assert (= abc-sha (get sums "revision")))
  (assert (true? (:ok (u/verify-sha256 "abc" abc-sha))))
  (assert (false? (:ok (u/verify-sha256 "xyz" abc-sha)))))

(assert (= :bad (try (u/parse-sha256sums "not-a-hash  file.tar.gz") (catch _ :bad))))
(assert (= :dup (try (u/parse-sha256sums
                       (str "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  a\n"
                            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  a\n"))
                     (catch _ :dup))))

;; Tar path safety checks
(assert (:ok (u/validate-tar-entries ["enchant/" "enchant/bin/ec" "./enchant/share/enchant-native/a.ec"])))
(assert (= :unsafe (try (u/validate-tar-entries ["/etc/passwd"]) (catch _ :unsafe))))
(assert (= :unsafe (try (u/validate-tar-entries ["enchant/../evil"]) (catch _ :unsafe))))
(assert (= :unsafe (try (u/validate-tar-entries ["other/bin/ec"]) (catch _ :unsafe))))

;; Tag validation
(assert (= "v2026.14" (u/validate-tag "v2026.14")))
(assert (= :bad (try (u/validate-tag "../evil") (catch _ :bad))))
(assert (= :bad (try (u/validate-tag "v1/foo") (catch _ :bad))))

;; Target resolution safety guards
(let [env {"HOME" "/home/tester"}]
  (assert (= {:bin "/opt/ec/bin" :share "/opt/ec/share" :man "/opt/ec/share/man/man1/ec.1"}
             (u/resolve-target {:prefix "/opt/ec"} "/nix/store/abc-enchant/bin/enchant-native" env)))
  (assert (some? (:error (u/resolve-target {} "/nix/store/abc-enchant/bin/enchant-native" env))))
  (assert (some? (:error (u/resolve-target {} "/repo/runtime/target/release/enchant-native" env))))
  (let [t (u/resolve-target {} "/home/tester/.local/bin/enchant-native" env)]
    (assert (= "/home/tester/.local/bin" (:bin t)))
    (assert (= "/home/tester/.local/share" (:share t)))))

;; CLI argument parsing
(let [cfg (u/parse-args ["--check" "--channel" "nightly" "--prefix" "/tmp/p" "--json"] false)]
  (assert (true? (:check cfg)))
  (assert (= "nightly" (:channel cfg)))
  (assert (= "/tmp/p" (:prefix cfg)))
  (assert (true? (:json cfg))))
(assert (:usage? (u/parse-args ["--bogus"] false)))
(assert (:usage? (u/parse-args ["--version"] false)))

;; Cached update notification helpers for agents & MCP
(let [tmp (str (ec.sys/tmp-dir) "/ec-update-cache-test-" (ec.sys/pid) "-" (ec.sys/unique-id))
      env {"XDG_CACHE_HOME" tmp}]
  (try
    (u/write-update-cache! env
      {"schema_version" 1
       "checked_at" 100
       "update_available" true
       "latest_tag" "v2026.99"
       "latest_rev" "cccccccccccccccccccccccccccccccccccccccc"
       "current_version" "0.69.0-111111111111"
       "release_url" "https://example.test/releases/tag/v2026.99"})
    (let [info (u/cached-update-info {:pkg-version "0.69.0" :build-version "0.69.0-111111111111"
                                      :git-rev "1111111111111111111111111111111111111111"} env)]
      (assert (= "v2026.99" (get info "latest_tag")))
      (assert (= "ec update" (get info "command")))
      (assert (clojure.string/includes? (get info "notice") "v2026.99")))
    ;; Already on matching rev -> suppressed
    (assert (nil? (u/cached-update-info {:pkg-version "0.69.0" :build-version "0.69.0-cccccccccccc"
                                         :git-rev "cccccccccccccccccccccccccccccccccccccccc"} env)))
    ;; Opt-out & CI -> suppressed
    (assert (nil? (u/cached-update-info {:pkg-version "0.69.0"} (assoc env "ENCHANT_NO_UPDATE_CHECK" "1"))))
    (assert (nil? (u/cached-update-info {:pkg-version "0.69.0"} (assoc env "CI" "true"))))
    (finally
      (try (ec.io.files/rm-rf tmp) (catch _ nil)))))


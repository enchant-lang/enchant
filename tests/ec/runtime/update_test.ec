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
(let [cfg (u/parse-args ["--check" "--channel" "nightly" "--prefix" "/tmp/p" "--json"
                         "--ref" "v0.75.1" "--source" "/tmp/src" "--binary"] false)]
  (assert (true? (:check cfg)))
  (assert (= "nightly" (:channel cfg)))
  (assert (= "/tmp/p" (:prefix cfg)))
  (assert (= "v0.75.1" (:ref cfg)))
  (assert (= "/tmp/src" (:source cfg)))
  (assert (true? (:binary cfg)))
  (assert (true? (:json cfg))))
(assert (:usage? (u/parse-args ["--bogus"] false)))
(assert (:usage? (u/parse-args ["--version"] false)))
(assert (:usage? (u/parse-args ["--ref"] false)))
(assert (:usage? (u/parse-args ["--source"] false)))

;; Source URL, ref validation, ls-remote parsing & rev comparison
(assert (= "https://github.com/enchant-lang/enchant.git" (u/source-repo-url nil {})))
(assert (= "https://github.com/acme/ec.git" (u/source-repo-url "acme/ec" {})))
(assert (= "git@github.com:acme/ec.git" (u/source-repo-url "git@github.com:acme/ec.git" {})))
(assert (= "/tmp/local-repo" (u/source-repo-url "/tmp/local-repo" {})))
(assert (= "https://mirror.test/ec.git"
           (u/source-repo-url nil {"ENCHANT_REPO_URL" "https://mirror.test/ec.git"})))

(assert (= "main" (u/validate-ref "main")))
(assert (= "feat/my-branch_1" (u/validate-ref "feat/my-branch_1")))
(assert (true? (u/full-sha? "75c071a4e0204baebef36df9ad5ca0a68bffd2c6")))
(assert (false? (u/full-sha? "main")))
(assert (= :bad (try (u/validate-ref "--upload-pack=evil") (catch _ :bad))))
(assert (= :bad (try (u/validate-ref "a..b") (catch _ :bad))))
(assert (= :bad (try (u/validate-ref "main@{0}") (catch _ :bad))))

(let [sha-a "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      sha-b "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      sha-c "cccccccccccccccccccccccccccccccccccccccc"
      ls-out (str sha-a "\tHEAD\n"
                  sha-b "\trefs/heads/main\n"
                  sha-a "\trefs/tags/v0.75.1\n"
                  sha-c "\trefs/tags/v0.75.1^{}\n")]
  ;; Peeled annotated tag wins over tag object SHA
  (assert (= {:rev sha-c :matched-ref "refs/tags/v0.75.1^{}"}
             (u/parse-ls-remote ls-out "v0.75.1" true)))
  ;; Branch match
  (assert (= {:rev sha-b :matched-ref "refs/heads/main"}
             (u/parse-ls-remote ls-out "main" false)))
  ;; Implicit fallback to HEAD when default branch is not main
  (assert (= {:rev sha-a :matched-ref "HEAD"}
             (u/parse-ls-remote (str sha-a "\tHEAD\n") "main" false)))
  ;; Explicit nonexistent ref does NOT fall back to HEAD
  (assert (nil? (u/parse-ls-remote (str sha-a "\tHEAD\n") "no-such-tag" true))))

(let [sha-old "1111111111111111111111111111111111111111"
      sha-new "2222222222222222222222222222222222222222"]
  (assert (= :up-to-date
             (:status (u/compare-source-rev {:rev sha-new} {:rev sha-new :ref "main"}))))
  (assert (= :update-available
             (:status (u/compare-source-rev {:rev sha-old} {:rev sha-new :ref "main"}))))
  (assert (= :unavailable
             (:status (u/compare-source-rev {:rev sha-old} {:rev nil :ref "main"})))))

(assert (= "/tmp/cache/enchant/src" (u/source-cache-dir {"XDG_CACHE_HOME" "/tmp/cache"})))
(assert (= "/custom/src" (u/source-cache-dir {"ENCHANT_UPDATE_CACHE_DIR" "/custom/src"
                                              "XDG_CACHE_HOME" "/tmp/cache"})))

;; Mode selection: source-first by default; binary with --binary or explicit release mirror URLs
(assert (false? (u/binary-mode? {} {})))
(assert (true?  (u/binary-mode? {:binary true} {})))
(assert (true?  (u/binary-mode? {} {"ENCHANT_RELEASE_BASE_URL" "http://127.0.0.1:9999"})))
(assert (true?  (u/binary-mode? {} {"ENCHANT_API_BASE_URL" "http://127.0.0.1:9999/api"})))
(assert (false? (u/binary-mode? {:source "/tmp/src"} {"ENCHANT_RELEASE_BASE_URL" "http://127.0.0.1:9999"})))
(assert (false? (u/binary-mode? {:ref "main"} {"ENCHANT_API_BASE_URL" "http://127.0.0.1:9999/api"})))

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

;; End-to-end local-compile self-update against a local Git repo (no network, no CI)
(let [tmp     (str (ec.sys/tmp-dir) "/ec-update-e2e-" (ec.sys/pid) "-" (ec.sys/unique-id))
      origin  (str tmp "/origin")
      cache   (str tmp "/cache")
      state   (str tmp "/state")
      prefix  (str tmp "/prefix")
      ec-bin  (or (ec.sys/env "ENCHANT_NATIVE_BIN")
                  (let [local (str (ec.sys/cwd) "/runtime/target/release/enchant-native")]
                    (when (ec.io.files/file? local) local))
                  (ec.sys/find-exec "ec"))
      core-p  (str (ec.sys/cwd) "/runtime/bootstrap/core.ec")]
  (when (and ec-bin (ec.io.files/file? core-p))
    (try
      (ec.io.files/mkdir-p (str origin "/runtime/bootstrap"))
      (ec.io.files/mkdir-p (str origin "/scripts"))
      (ec.io.files/write (str origin "/runtime/Cargo.toml") "[package]\nname = \"enchant-native\"\n")
      (ec.io.files/write (str origin "/runtime/bootstrap/core.ec") (ec.io.files/read core-p))
      (ec.io.files/write (str origin "/scripts/distribution.ec")
                         "(ns scripts.distribution)\n(println \"runtime/bootstrap/core.ec\")\n")
      (let [git! (fn [args]
                   (let [[o c] (ec.sys/cmd "git" (vec (concat ["-C" origin] args))
                                           {:stderr_to_stdout true
                                            :env {"GIT_DIR" nil
                                                  "GIT_WORK_TREE" nil
                                                  "GIT_INDEX_FILE" nil
                                                  "GIT_COMMON_DIR" nil
                                                  "GIT_PREFIX" nil
                                                  "GIT_OBJECT_DIRECTORY" nil
                                                  "GIT_ALTERNATE_OBJECT_DIRECTORIES" nil
                                                  "GIT_AUTHOR_NAME" "Test"
                                                  "GIT_AUTHOR_EMAIL" "test@enchant.local"
                                                  "GIT_COMMITTER_NAME" "Test"
                                                  "GIT_COMMITTER_EMAIL" "test@enchant.local"}})]
                     (assert (zero? c) (str "git failed: " o))
                     (clojure.string/trim o)))]
        (git! ["init" "-b" "main"])
        (git! ["add" "."])
        (git! ["commit" "-m" "initial"])
        (let [head-rev  (git! ["rev-parse" "HEAD"])
              build-cmd (str "mkdir -p \"$(dirname \"$ENCHANT_BUILT_BIN\")\" && cp \"" ec-bin "\" \"$ENCHANT_BUILT_BIN\" && chmod +x \"$ENCHANT_BUILT_BIN\"")
              env       {"HOME" tmp
                         "XDG_CACHE_HOME" cache
                         "XDG_STATE_HOME" state
                         "ENCHANT_UPDATE_BUILD_CMD" build-cmd}
              old-ctx   {:os "linux" :arch "x86_64"
                         :pkg-version "0.75.0"
                         :build-version "0.75.0-000000000000"
                         :git-rev "0000000000000000000000000000000000000000"
                         :exe-path (str prefix "/bin/enchant-native")
                         :env env}
              cfg       (u/parse-args ["--repo" origin "--prefix" prefix "--no-man" "--json"] true)
              chk       (u/check! old-ctx cfg)]
          (assert (true? (:ok chk)))
          (assert (= "source" (:mode chk)))
          (assert (= "update-available" (:status chk)))
          (assert (= head-rev (:latest_rev chk)))

          ;; Full local-compile update from git repo into prefix
          (let [upd (u/update! old-ctx cfg)]
            (assert (true? (:ok upd)) (str "update failed: " upd))
            (assert (true? (:updated upd)))
            (assert (= "source" (:mode upd)))
            (assert (= "custom" (:compiler upd)))
            (assert (= head-rev (:rev upd)))
            (assert (ec.io.files/file? (str prefix "/bin/enchant-native")))
            (assert (ec.io.files/exists? (str prefix "/bin/ec")))
            (assert (ec.io.files/file? (str prefix "/share/enchant-native/runtime/bootstrap/core.ec")))
            (let [receipt (u/read-install-receipt (str prefix "/share") env)]
              (assert (= head-rev (get receipt "rev"))))
            (let [cached (u/read-update-cache env)]
              (assert (false? (get cached "update_available")))))

          ;; Re-running at the same rev is a fast up-to-date no-op
          (let [same-ctx (assoc old-ctx :git-rev head-rev :build-version (str "0.75.1-" (subs head-rev 0 12)))
                noop     (u/update! same-ctx cfg)]
            (assert (true? (:ok noop)))
            (assert (false? (:updated noop)))
            (assert (= "up-to-date" (:status noop))))

          ;; Direct --source DIR --force compiles and installs from local checkout
          (let [src-cfg (u/parse-args ["--source" origin "--prefix" prefix "--force" "--no-man" "--json"] true)
                src-upd (u/update! (assoc old-ctx :git-rev head-rev) src-cfg)]
            (assert (true? (:ok src-upd)) (str "source update failed: " src-upd))
            (assert (true? (:updated src-upd)))
            (assert (= (ec.io.files/expand-path origin) (:source_dir src-upd))))))
      (finally
        (try (ec.io.files/rm-rf tmp) (catch _ nil))))))


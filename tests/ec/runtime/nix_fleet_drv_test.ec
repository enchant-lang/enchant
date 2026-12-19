(ns ec.system.nix-fleet-drv-test
  (:require [clojure.test :refer [deftest is run-tests]]
            [clojure.string :as str]
            [dev.build.nix :as nix]
            [dev.build.nix.drv :as drv]
            [dev.build.nix.host :as host]))

(deftest tagged-nix-ast-emits-cleanly
  (is (= "pkgs.coreutils" (nix/emit {:nix/pkg :coreutils})))
  (is (= "\"${pkgs.coreutils}/bin/sleep\"" (nix/emit {:nix/bin [:coreutils "sleep"]})))
  (is (= "./ecinit/module.nix" (nix/emit {:nix/path "./ecinit/module.nix"})))
  (is (= "(lib.mkForce \"pid1\")" (nix/emit {:nix/mk-force "pid1"})))
  (is (= "\"exec ${pkgs.bash}/bin/bash -ec hi\""
         (nix/emit {:nix/interp ["exec " {:nix/bin [:bash "bash"]} " -ec hi"]})))
  ;; Raw code lists remain strictly forbidden
  (is (try (nix/emit '(println "nope")) false (catch _ true))))

(deftest pure-enchant-derivations
  (let [d1 (drv/emit-drv {:kind :write-shell-app
                          :name "stellar-session"
                          :runtime-inputs [:coreutils :bash]
                          :text "echo hello"})
        d2 (drv/emit-drv {:kind :run-command
                          :name "stellar-cfg"
                          :script "mkdir -p $out"})
        d3 (drv/emit-drv {:kind :symlink-join
                          :name "workspace-bundle"
                          :paths [:coreutils {:nix/expr "stellarPkg"}]})
        f (drv/emit-drv-file
           {:params ["pkgs" "lib ? pkgs.lib"]
            :drvs {:cfg {:kind :write-text :text "hello"}}}
           "test.ec")]
    (is (str/includes? d1 "pkgs.writeShellApplication"))
    (is (str/includes? d1 "pkgs.coreutils"))
    (is (str/includes? d2 "pkgs.runCommand \"stellar-cfg\""))
    (is (str/includes? d3 "pkgs.symlinkJoin"))
    (is (str/includes? f "pkgs.writeText \"cfg\""))
    ;; Validation catches invalid kind and missing script
    (is (seq (drv/verify-drv {:kind :bogus :name "x"})))
    (is (seq (drv/verify-drv {:kind :run-command :name "x"})))))

(deftest fleet-policy-and-split-brain-verification
  (let [good-fleet
        {:fleet "ora-hub"
         :policy {:require-pid1-safety? true :forbid-workspace-split? true}
         :defaults {:mode :pid1 :web-host "127.0.0.1" :web-port 8085
                    :systemd-initrd-bridge true
                    :rescue-sshd {:enable true :port 2222}
                    :work-infra {:enable true}
                    :overlay? true}
         :workspace {:enable true :provider :stellar :session "loom" :web-port 7744}
         :hosts {"work" {:adopt-systemd ["station-secrets" "service-gateway"]
                         :user-supervisors
                         {"othman" {:uid 1000 :gid 100 :workspace-port 7744 :daemon-port 7420 :services {}}
                          "ahmed"  {:uid 1001 :gid 100 :workspace-port 7745 :daemon-port 7421 :services {}}}}
                 "build" {:adopt-systemd ["netbird-build"]}}
         :derivations {:stellar-config {:kind :write-text :text "ok"}}}
        bad-split (assoc-in good-fleet [:workspace :provider] :loom-mux)
        bad-port (assoc-in good-fleet [:hosts "work" :user-supervisors "ahmed" :workspace-port] 7744)
        bad-safety (assoc-in good-fleet [:hosts "build" :rescue-sshd :enable] false)]
    (is (empty? (host/verify-fleet good-fleet)))
    (is (some #(str/includes? % "forbid-workspace-split?") (host/verify-fleet bad-split)))
    (is (some #(str/includes? % "port collision on :7744") (host/verify-fleet bad-port)))
    (is (some #(str/includes? % "rescue-sshd") (host/verify-fleet bad-safety)))
    (let [work-nix (host/emit-fleet-host good-fleet "work" "intranet.ec.org")
          drvs-nix (host/emit-fleet-drvs good-fleet "intranet.ec.org")]
      (is (str/includes? work-nix "systemdInitrdBridge = true;"))
      (is (str/includes? work-nix "rescueSshd = {"))
      (is (str/includes? work-nix "webHost = \"127.0.0.1\";"))
      (is (str/includes? drvs-nix "pkgs.writeText \"stellar-config\"")))))

(let [res (run-tests 'ec.system.nix-fleet-drv-test)]
  (when (or (pos? (:fail res 0)) (pos? (:error res 0)))
    (ec.sys/exit 1)))

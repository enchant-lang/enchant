;; priv/std/ec/app_cli.ec — Dogfooded standalone pure-Enchant CLI entrypoint.
;; Proves Tier-2 collapse: `ec` itself can run as `enchant-kernel` + an embedded shaken `.ecimg`
;; booting in ~1 ms with Call-#1 Pre-JIT and zero Rust subcommand dispatch boilerplate.
;;
;; Build:
;;   ec image build --standalone priv/std/ec/app_cli.ec --root=ec.app-cli/main -o ec-mini
(ns ^:native ec.app-cli
  (:require [ec.cli :as cli]
            [ec.repl :as repl]
            [ec.verify :as verify]
            [ec.watch :as watch]))

(defn main []
  (let [argv (ec.sys/argv)
        cmd (first argv)
        rest-args (rest argv)]
    (cond
      (or (nil? cmd) (= cmd "help") (= cmd "--help") (= cmd "-h"))
      (cli/print-root-help! "ec-mini" {:palette :workstation})

      (= cmd "repl-banner")
      (repl/print-banner! "0.1.0-ecimg" "user" {:palette :workstation})

      (= cmd "repl-help")
      (repl/print-help! {:palette :workstation})

      (= cmd "verify")
      (let [path (first rest-args)]
        (if (nil? path)
          (println "usage: ec-mini verify <file.ec>")
          (let [src (ec.fs/read path)]
            (if (not (string? src))
              (println (str "ec-mini verify: cannot read " path))
              (let [rep (verify/audit-source path src)]
                (verify/print-report! rep {:palette :workstation}))))))

      (= cmd "watch-once")
      (let [root (or (first rest-args) ".")
            t0 (ec.time/monotonic :microsecond)
            res (watch/scan-and-verify (watch/new-watcher) root)
            dt (- (ec.time/monotonic :microsecond) t0)]
        (watch/print-watch-pass! root res dt))

      (= cmd "pre-jit-stats")
      (println (pr-str (ec.jit/pre-jit-stats)))

      :else
      (println (str "ec-mini: unknown command '" cmd "' (try help, verify, watch-once, repl-banner, pre-jit-stats)")))))

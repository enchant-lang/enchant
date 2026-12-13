;; examples/coreutils/ecwatch.ec — Zero-CPU Linux inotify + DBSP incremental verifier CLI.
;; Install to ~/.local/bin/ecwatch in one command:
;;   ec install --verify examples/coreutils/ecwatch.ec
(ns coreutils.ecwatch
  (:require [dev.build.watch :as watch]))

(defn run-once! [root]
  (let [t0 (ec.core.time/monotonic :microsecond)
        res (watch/scan-and-verify (watch/new-watcher) root)
        dt (- (ec.core.time/monotonic :microsecond) t0)]
    (watch/print-watch-pass! root res dt)
    res))

(defn main []
  (let [argv (ec.sys/argv)
        once? (some #(= % "--once") argv)
        root (or (first (remove #(ec.str/starts-with? % "-") argv)) ".")]
    (if once?
      (run-once! root)
      (let [[st fd] (ec.io.files/watch-open)]
        (let [w0 (run-once! root)]
          (if (= st :ok)
            (do
              (ec.io.files/watch-add fd root)
              (let [evs (ec.io.files/watch-poll fd)]
                (when (seq evs)
                  (let [t0 (ec.core.time/monotonic :microsecond)
                        w1 (watch/scan-and-verify w0 root)
                        dt (- (ec.core.time/monotonic :microsecond) t0)]
                    (watch/print-watch-pass! root w1 dt))))
              (ec.io.files/watch-close fd))
            w0))))))

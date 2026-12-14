;; Structural zombie-impossibility & process-tree supervision tests for ecvm.
(ns ecvm.zombie-test
  (:require [clojure.string :as str]
            [ecvm.control.fleet :as fleet]))

(defn proc-state [pid]
  (let [p (str "/proc/" pid "/stat")]
    (when (ec.io.files/exists? p)
      (try
        (let [s (ec.io.files/read p)
              rp (str/last-index-of s ")")]
          (when rp (subs s (+ rp 2) (+ rp 3))))
        (catch _ nil)))))

(defn wait-until [ms pred]
  (let [end (+ (ec.kvm/mono-ns) (* ms 1000000))]
    (loop []
      (or (pred)
          (if (> (ec.kvm/mono-ns) end)
            false
            (do (ec.os/poll [] 10) (recur)))))))

(defn test-no-zombies-without-reap []
  (let [procs (mapv (fn [_]
                      (let [[pid in out] (ec.kvm/spawn ["/bin/sh" "-c" "exit 0"])]
                        (ec.kvm/close in)
                        (ec.kvm/close out)
                        pid))
                    (range 10))]
    ;; Never call ec.kvm/reap on any of these PIDs; ecvm-reaper must eliminate
    ;; every single zombie in the kernel automatically.
    (assert (wait-until 2000 (fn [] (= 0 (ec.kvm/spawned-count))))
            (str "Expected 0 active spawned children, got " (ec.kvm/spawned-count)))
    (doseq [pid procs]
      (let [st (proc-state pid)]
        (assert (not= "Z" st) (str "Found zombie process pid=" pid))
        (assert (nil? st) (str "Process should be completely reaped pid=" pid " state=" st))))))

(defn test-reap-returns-cached-exit-status []
  (let [[pid in out] (ec.kvm/spawn ["/bin/sh" "-c" "exit 42"])]
    (ec.kvm/close in)
    (ec.kvm/close out)
    (assert (wait-until 2000 (fn [] (= 0 (ec.kvm/spawned-count)))))
    ;; Even though the kernel zombie is already gone, ec.kvm/reap still returns status.
    (let [st (ec.kvm/reap pid)]
      (assert (some? st) "Expected cached wait status from ec.kvm/reap")
      (assert (= 42 (bit-and (bit-shift-right st 8) 0xff))
              (str "Expected exit code 42, got raw status " st)))))

(defn test-kill-tree-eliminates-grandchildren []
  (let [[pid in out] (ec.kvm/spawn ["/bin/sh" "-c" "sleep 60 & echo $!; wait"])
        gpid (loop [acc "" tries 0]
               (if (str/includes? acc "\n")
                 (read-string (str/trim acc))
                 (do
                   (assert (< tries 200) "Timed out waiting for grandchild pid")
                   (ec.os/poll [out] 20)
                   (let [b (ec.kvm/read-nb out 256)]
                     (recur (if (and (not= b :eof) (pos? (count b)))
                              (str acc (ec.data.bytes/to-string b))
                              acc)
                            (inc tries))))))]
    (assert (ec.kvm/kill-tree pid 9) "kill-tree should report true for live child")
    (ec.kvm/close in)
    (ec.kvm/close out)
    (assert (wait-until 2000 (fn [] (and (nil? (proc-state pid)) (nil? (proc-state gpid)))))
            (str "Expected both child " pid " (" (proc-state pid) ") and grandchild " gpid " (" (proc-state gpid) ") dead"))
    ;; Re-calling kill-tree on an already-reaped pid must return false (never touch reused PID).
    (assert (not (ec.kvm/kill-tree pid 9)))))

(defn test-fleet-clear-kills-and-leaves-zero-zombies []
  (let [[pid in out] (ec.kvm/spawn ["/bin/sh" "-c" "sleep 60"])
        id "vm-clear-test"]
    (swap! fleet/fleet assoc-in [:vms id]
           {:id id :kind :vm :pid pid :in in :out out :state :restoring :buf "" :output "" :timeline []})
    (fleet/cmd-clear {})
    (assert (nil? (get-in @fleet/fleet [:vms id])))
    (assert (wait-until 2000 (fn [] (and (= 0 (ec.kvm/spawned-count)) (nil? (proc-state pid)))))
            (str "Cleared :restoring VM left alive or zombie: pid=" pid " state=" (proc-state pid)))))

(test-no-zombies-without-reap)
(test-reap-returns-cached-exit-status)
(test-kill-tree-eliminates-grandchildren)
(test-fleet-clear-kills-and-leaves-zero-zombies)
(println "ECVM zombie-impossibility tests passed")

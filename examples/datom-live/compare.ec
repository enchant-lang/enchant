(ns example.compare
  (:require [clojure.string :as str]))

(defn measurement [line]
  (if-let [[_ mode us] (re-matches #":(field|entity) :commits 128 :elapsed-us ([0-9]+) .*" line)]
    [(str "mixed " mode) (parse-long us)]
    (when-let [[_ mode width us] (re-matches #":(fresh|checked) :rows 96 :batch (16|96) :write-us ([0-9]+) .*" line)]
      [(str mode " batch " width) (parse-long us)])))

(defn collect-block [samples block]
  (let [lines (str/split block #"\n")
        stack (first (str/split (first lines) #"/"))]
    (transduce (keep measurement)
               (completing (fn [acc [case-name us]]
                             (let [k [stack case-name]]
                               (assoc acc k (conj (get acc k []) us)))))
               samples (rest lines))))

(defn median-six [values]
  (when-not (= 6 (count values))
    (throw (ex-info "Incomplete benchmark" {:samples (count values)})))
  (let [ordered (vec (sort values))]
    (/ (+ (nth ordered 2) (nth ordered 3)) 2.0)))

(defn report [raw]
  (let [[header & blocks] (str/split raw #"Measuring ")
        samples (reduce collect-block {} blocks)]
    (println header)
    (println "Median microseconds across six trials in both orders")
    (println "Mixed times include synced edits and reads. Batch times include synced writes.")
    (doseq [label ["mixed field" "mixed entity" "fresh batch 16" "fresh batch 96"
                   "checked batch 16" "checked batch 96"]]
      (println label :native (median-six (get samples ["native" label]))
                     :sdk-fjall (median-six (get samples ["legacy" label]))))))

;; Nix supplies the VM. Legacy source is generated from the same two
;; examples in nix/datom-comparison.nix. No provider accounts are used.
(let [sdk (ec.sys/env "DATOM_FJALL_SDK")]
  (when-not (and (string? sdk) (str/starts-with? sdk "/nix/store/"))
    (throw (ex-info "Set DATOM_FJALL_SDK to a trusted pre-cutover SDK store path" {})))
  (println "Building the paired Datom benchmark on a remote KVM builder.")
  (let [[log code] (ec.sys/cmd "nix" ["build" "-j0" "--impure" "--no-link" "--print-out-paths"
                                      "-f" "nix/datom-comparison.nix" "--argstr" "sdk" sdk]
                               {:stderr_to_stdout true})]
    (when-not (zero? code)
      (println log)
      (throw (ex-info "Datom comparison failed" {:exit code})))
    (let [path (first (str/split log #"\n"))]
      (println "Results in" path)
      (report (ec.io.files/read (str path "/measurements"))))))

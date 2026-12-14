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

(defn order-ratio [native sdk start]
  (let [middle (fn [xs] (nth (vec (sort (subvec xs start (+ start 3)))) 1))]
    (/ (* 1.0 (middle sdk)) (middle native))))

(defn report-tracking [raw]
  (println "Native tracking medians for 64 edits. Resume gaps are [1 8 32 33 64].")
  (doseq [mode ["false" "true"]]
    (let [prefix (str ":tracking " mode " ")
          rows (into [] (comp (filter #(str/starts-with? % prefix))
                              (map #(mapv parse-long (re-seq #"[0-9]+" %))))
                     (str/split raw #"\n"))]
      (when-not (and (= 6 (count rows)) (every? #(= 9 (count %)) rows))
        (throw (ex-info "Incomplete tracking benchmark" {:tracking mode :rows rows})))
      (let [values (mapv (fn [i] (median-six (mapv #(nth % i) rows))) (range 9))
            [write bytes keys frames] values]
        (println :tracking mode :write-us write :wal-bytes bytes :new-keys keys
                 :frames frames :resume-us (subvec values 4))))))

(defn report [raw]
  (let [[header & blocks] (str/split raw #"Measuring ")
        samples (reduce collect-block {} blocks)]
    (println header)
    (println "Median microseconds across six trials in both orders")
    (println "Mixed times include synced edits and reads. Batch times include synced writes.")
    (println "SDK/native median ratios in first and reverse order. Above one favors native.")
    (doseq [label ["mixed field" "mixed entity" "fresh batch 16" "fresh batch 96"
                   "checked batch 16" "checked batch 96"]]
      (let [native (get samples ["native" label]) sdk (get samples ["legacy" label])]
        (println label :native (median-six native) :sdk-fjall (median-six sdk)
                 :by-order [(order-ratio native sdk 0) (order-ratio native sdk 3)])))
    (report-tracking raw)))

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
    ;; Build progress and dirty-tree warnings may precede the output path.
    (let [path (first (filter #(re-matches #"/nix/store/[^/ ]+" %) (str/split log #"\n")))]
      (when-not path (throw (ex-info "Missing comparison output path" {})))
      (println "Results in" path)
      (report (ec.io.files/read (str path "/measurements"))))))

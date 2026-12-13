;; Enchant-native Clojure compatibility test runner helper.
;; Drives unmodified upstream .clj/.cljc/.cljs suites and Jolt's EDN corpus
;; with explicit :xfail / :skip manifests so regressions fail immediately
;; while known gaps remain tracked and ratchetable.

(ns ^:native ec.system.internal.compat.runner
  (:require [clojure.test :as t]))

(defn run-upstream-file!
  "Load an unmodified upstream test file, run its registered deftests with
   optional {:xfail #{...} :skip #{...}}, and assert zero unexpected failures."
  [{:keys [path ns xfail skip]}]
  (t/reset-registry! ns)
  (ec.sys/load-file path)
  (let [r (t/run-ns-report ns {:xfail (or xfail #{})
                               :skip (or skip #{})})
        failed (:failed r)
        xpass (:xpass r)]
    (when (seq xpass)
      (println (str "  [XPASS] " ns " -> remove from :xfail: " (pr-str xpass))))
    (when (seq failed)
      (throw (ex-info (str "Unexpected failure in " ns ": " (pr-str failed))
                      {:ns ns :path path :failed failed :details (:failure-details r)})))
    r))

(defn run-upstream-batch!
  "Run a vector of upstream file specs and return aggregate stats."
  [specs]
  (let [summary
        (reduce
          (fn [acc spec]
            (let [r (run-upstream-file! spec)]
              (-> acc
                  (update :files inc)
                  (update :passed + (count (:passed r)))
                  (update :xfail + (count (:xfail r)))
                  (update :xpass + (count (:xpass r)))
                  (update :skipped + (count (:skipped r)))
                  (update :assertions + (:assertions r)))))
          {:files 0 :passed 0 :xfail 0 :xpass 0 :skipped 0 :assertions 0}
          specs)]
    (println (str "__EC_TEST_DETAIL__\t"
                  (:files summary) " files, "
                  (:passed summary) " pass, "
                  (:assertions summary) " asserts"))
    summary))

(defn run-jolt-corpus!
  "Run selected suites from Jolt's JVM-certified `:common` EDN corpus.
   `suite-specs` is a map of {suite-name #{passing-label ...}} or vector of
   {:suite name :require-labels #{...}}."
  [corpus-path suite-specs]
  (let [all-rows (read-string (ec.io.files/read corpus-path))
        by-suite (group-by :suite all-rows)
        acc (atom {:suites 0 :passed 0 :xfail 0 :xpass 0 :total 0})]
    (doseq [{:keys [suite required]} suite-specs]
      (let [rows (or (get by-suite suite) [])
            req-set (set required)]
        (swap! acc update :suites inc)
        (doseq [r rows]
          (let [lbl (:label r)
                must-pass? (contains? req-set lbl)
                res (try
                      (let [got (pr-str (ec.sys/eval-string (:actual r)))
                            exp (:expected r)]
                        (if (= got exp)
                          {:ok true}
                          {:ok false :got got :expected exp}))
                      (catch e
                        {:ok false :error (str e)}))]
            (swap! acc update :total inc)
            (cond
              (and (:ok res) must-pass?)
              (swap! acc update :passed inc)

              (and (:ok res) (not must-pass?))
              (swap! acc update :xpass inc)

              (and (not (:ok res)) must-pass?)
              (throw (ex-info (str "Jolt regression in [" suite "] / " lbl)
                              (assoc res :suite suite :label lbl :actual (:actual r))))

              :else
              (swap! acc update :xfail inc))))))
    (let [summary @acc]
      (println (str "__EC_TEST_DETAIL__\t"
                    (:suites summary) " suites, "
                    (:passed summary) " rows"))
      summary)))

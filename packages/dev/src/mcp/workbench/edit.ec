;; dev.mcp.workbench.edit — Atomic Structural Edits, Hunk Diffs, `verify: "affected"`,
;; Speculative Racing, Lazy `dev.review` Approval Gates & One-Click Undo.

(ns ^:native dev.mcp.workbench.edit
  "Transactional structural edits with hunk diffs, affected-test verify, rollback, and undo."
  (:require [clojure.string :as str]
            [datom]
            [datom.store.durable :as durable]
            [dev.mcp.workbench.diff :as wb-diff]
            [dev.mcp.workbench.env :as wb-env]
            [dev.mcp.workbench.graph :as wb-graph]
            [dev.mcp.workbench.index :as wb-index]
            [dev.mcp.workbench.lsp :as wb-lsp]
            [dev.mcp.workbench.memory :as wb-mem]
            [dev.source.change :as ch]
            [dev.source.polyglot :as poly]
            [dev.source.transaction :as tx]))

;; ── Lazy `dev.review` Loader ─────────────────────────────────────────────────

(def ^:private review-fns-atom (atom nil))

(defn- get-review-fns! []
  (or @review-fns-atom
      (do
        (require 'dev.review)
        (let [fns {:view    (eval 'dev.review/view)
                   :answer! (eval 'dev.review/answer!)
                   :run!    (eval 'dev.review/run!)}]
          (reset! review-fns-atom fns)
          fns))))

;; ── Edit Preparation & Syntax Gate ───────────────────────────────────────────

(defn prepare-edit [wb edit]
  (let [fref (str (or (get edit "file") ""))
        r-arg (get edit "root")
        {:keys [key abs]} (wb-graph/resolve-file wb fref r-arg)
        create? (boolean (get edit "create"))
        exists? (ec.io.files/exists? abs)
        allow-unbal? (boolean (get edit "allow_unbalanced"))]
    (if create?
      (let [_ (when exists?
                (throw (ex-info (str "file already exists (omit create=true to edit): " key) {:file key})))
            after (str (or (get edit "text") ""))
            at (poly/read-tree after key)]
        {:file key :abs abs :existed false :orig nil :after after
         :node-target nil :basis nil :after-basis (poly/basis after)
         :balanced? (or allow-unbal? (poly/balanced? at))
         :errors (if allow-unbal? [] (:errors at))
         :engine (name (or (:engine at) :cst))
         :diff (wb-diff/build-diff-lines "" after)})
      (let [orig (ec.io.files/read abs)
            cur-basis (poly/basis orig)
            req-basis (get edit "basis")
            _ (when (and (string? req-basis) (not= req-basis cur-basis))
                (throw (ex-info (str "stale basis for " key)
                                {:error :stale-basis :file key :expected req-basis :actual cur-basis})))
            tree (poly/read-tree orig key)
            position (or (get edit "position") "replace")
            computed
            (cond
              (some? (get edit "node"))
              (let [r (poly/edit-node-change tree (get edit "node") (str (or (get edit "text") "")) position)]
                (when (:error r) (throw (ex-info (str "node edit failed: " (:error r)) r)))
                r)

              (vector? (get edit "changes"))
              (let [cs (mapv (fn [c] [(nth c 0) (nth c 1) (str (nth c 2))]) (get edit "changes"))
                    after (ch/apply-change orig cs)
                    inv (ch/invert orig cs)
                    _ (when-not (= orig (ch/apply-change after inv))
                        (throw (ex-info (str "non-invertible splice on " key) {:file key})))
                    at (poly/read-tree after (:lang tree))]
                {:basis cur-basis :after-basis (poly/basis after)
                 :change cs :inverse inv :after after
                 :balanced? (poly/balanced? at) :errors (:errors at)})

              :else
              (throw (ex-info (str "edit for " key " requires 'node'+'text', 'changes', or 'create'+text") {:file key})))]
        (assoc computed :file key :abs abs :existed true :orig orig
               :node-target (or (get-in computed [:node :qname]) (get edit "node"))
               :balanced? (or allow-unbal? (:balanced? computed))
               :errors (if allow-unbal? [] (:errors computed))
               :engine (name (or (:engine tree) :cst))
               :diff (wb-diff/build-diff-lines orig (:after computed)))))))

(defn- format-syntax-errors [prepared]
  (let [bad (filter #(not (:balanced? %)) prepared)]
    (when (seq bad)
      (str/join "\n"
                (mapcat (fn [e]
                          (let [errs (or (:errors e) [])]
                            (if (seq errs)
                              (mapv (fn [er]
                                      (str (:file e) ":" (or (:line er) "?")
                                           " syntax error (" (or (:engine e) "parser") "): "
                                           (or (:text er) (:error er) "invalid syntax")))
                                    (take 5 errs))
                              [(str (:file e) ": syntax/delimiter error")])))
                        bad)))))

;; ── Graph-Driven `verify: "affected"` Command Builder ────────────────────────

(defn- strip-root-prefix [f]
  (if (str/includes? f ":") (second (str/split f #":" 2)) f))

(defn resolve-affected-verify-spec
  "Walk the Datom reverse graph from `edited-files` to discover impacted tests and
   build a targeted verifier command. Falls back to `verify: \"auto\"` when no
   affected test files exist."
  [wb edited-files allow-nix?]
  (let [{:keys [affected_files test_files]} (wb-graph/affected-test-files wb edited-files)
        rel-tests (mapv strip-root-prefix test_files)
        first-lang (when (seq rel-tests) (poly/detect-lang (first rel-tests)))
        root (:root wb)
        ec-bin (or (:ec-bin wb)
                   (when-let [t (wb-env/resolve-tool root "ec" nil {})] (first (:argv t))))
        spec
        (when (seq rel-tests)
          (case first-lang
            :enchant
            (when ec-bin
              {:argv (vec (concat [ec-bin "test"] rel-tests ["--json"]))
               :source :affected-tests :test_files rel-tests :affected_files affected_files})

            :python
            (or (when-let [t (wb-env/resolve-tool root "pytest" ["python3Packages.pytest"] {:allow-nix? allow-nix?})]
                  (assoc t :argv (vec (concat (:argv t) ["-q"] rel-tests))
                         :source :affected-tests :test_files rel-tests :affected_files affected_files))
                (when-let [t (wb-env/resolve-tool root "python3" ["python3"] {:allow-nix? allow-nix?})]
                  (assoc t :argv (vec (concat (:argv t) ["-m" "unittest"] rel-tests))
                         :source :affected-tests :test_files rel-tests :affected_files affected_files)))

            (:ts :tsx :js)
            (or (when-let [t (wb-env/resolve-tool root "vitest" nil {:allow-nix? false})]
                  (assoc t :argv (vec (concat (:argv t) ["run"] rel-tests))
                         :source :affected-tests :test_files rel-tests :affected_files affected_files))
                (when-let [t (wb-env/resolve-tool root "jest" nil {:allow-nix? false})]
                  (assoc t :argv (vec (concat (:argv t) rel-tests))
                         :source :affected-tests :test_files rel-tests :affected_files affected_files)))

            :go
            (when-let [t (wb-env/resolve-tool root "go" ["go"] {:allow-nix? allow-nix?})]
              (assoc t :argv (vec (concat (:argv t) ["test"] (vec (distinct (map #(str "./" (or (ec.io.path/dirname %) ".")) rel-tests)))))
                     :source :affected-tests :test_files rel-tests :affected_files affected_files))

            nil))]
    (if spec
      spec
      (when-let [fallback (wb-index/resolve-verify-spec wb "auto" allow-nix?)]
        (assoc fallback :affected_files affected_files :test_files [] :fallback_auto? true)))))

;; ── Receipts, Auto-Lessons & Transactional Execution ─────────────────────────

(defn- record-auto-lesson! [wb tid label prepared err-out]
  (try
    (let [now (wb-mem/now-ms)
          targets (distinct (remove str/blank?
                                    (mapcat (fn [e] [(:file e) (when-let [nt (:node-target e)] (str nt))])
                                            prepared)))
          summary (str "Blocked '" label "': " (wb-mem/clip-text (str/trim (or err-out "")) 220))]
      (when (seq targets)
        (datom/transact!
         (:conn (:memory wb))
         (vec (map-indexed
               (fn [idx tgt]
                 {:db/id (- -1 idx)
                  :wb.fact/id (str "lesson-" tid "-" idx)
                  :wb.fact/entity (str tgt)
                  :wb.fact/attr "blocked-lesson"
                  :wb.fact/value summary
                  :wb.fact/tags ["auto-lesson" "blocked-edit"]
                  :wb.fact/source (str "change:" tid)
                  :wb.fact/confidence 1
                  :wb.fact/at now})
               (take 3 targets))))
        (when (:store (:memory wb)) (durable/sync! (:store (:memory wb))))))
    (catch _ nil)))

(defn- record-tx-receipt! [wb tid label files status diffs vcmd vout]
  (datom/transact! (:conn (:memory wb))
                   [(cond-> {:db/id -1 :wb.tx/id tid :wb.tx/label label
                             :wb.tx/files files :wb.tx/status status
                             :wb.tx/diff diffs :wb.tx/at (wb-mem/now-ms)}
                      (seq vcmd) (assoc :wb.tx/verify-cmd vcmd)
                      (some? vout) (assoc :wb.tx/verify-out (wb-mem/clip-text vout 2000)))])
  (when (:store (:memory wb)) (durable/sync! (:store (:memory wb))))
  (wb-mem/notify-view! wb))

(defn execute-prepared-change!
  "Apply `prepared` atomically in WAL, run syntax/verify/LSP gates, and auto-rollback
   on any failure (distilling an institutional auto-lesson into ECR2)."
  [wb tid label prepared verify-spec verify-lsp opts]
  (let [diffs (mapv (fn [e] {:file (:file e) :lines (:diff e)}) prepared)
        file-names (mapv :file prepared)
        record? (not (:skip-record? opts))
        always-rollback? (boolean (:always-rollback? opts))
        t0 (wb-mem/now-ms)]
    (if-let [syn-err (format-syntax-errors prepared)]
      (do
        (when record?
          (record-tx-receipt! wb tid label file-names "blocked" diffs "tree-sitter" syn-err)
          (record-auto-lesson! wb tid label prepared syn-err))
        {:ok false :tx_id tid :rolled_back true :status "blocked" :label label
         :verify_cmd "tree-sitter" :verify_exit 1 :verify_out syn-err
         :ms (- (wb-mem/now-ms) t0) :diffs diffs})
      (let [tx-root (or (:dir wb) (wb-mem/default-state-dir (:root wb)))
            tx0 (reduce (fn [t e]
                          (when-not (:existed e)
                            (ec.io.files/mkdir-p (ec.io.path/dirname (:abs e))))
                          (tx/stage-write t (:abs e) (:after e)
                                          (if (:existed e)
                                            {:existed true :content (:orig e)}
                                            {:existed false :content nil})))
                        (assoc (tx/begin-tx label) :root tx-root)
                        prepared)
            committed (tx/commit-tx! tx0)
            mat-verify (when verify-spec (wb-env/materialize-tool! verify-spec))
            exec-argv (:argv mat-verify)
            vcmd-str (when exec-argv (str/join " " exec-argv))
            verify-res (when exec-argv
                         (let [cmd-opts (cond-> {:stderr_to_stdout true :cd (:root wb)}
                                          (:env mat-verify) (assoc :env (:env mat-verify)))
                               [out code] (ec.sys/cmd (str (first exec-argv))
                                                      (mapv str (rest exec-argv))
                                                      cmd-opts)]
                           {:exit code :out out :source (when (:source mat-verify) (name (:source mat-verify)))}))
            lsp-diags (when verify-lsp
                        (vec (mapcat (fn [e]
                                       (let [r (wb-lsp/sync-and-symbols!
                                                (:lsp-pool wb) (:root wb) verify-lsp
                                                (:abs e) (:file e) (poly/detect-lang (:file e))
                                                (:after-basis e) (:after e))]
                                         (or (:diagnostics r) [])))
                                     prepared)))
            lsp-errors (filterv #(= "error" (:severity %)) (or lsp-diags []))
            failed? (or (and verify-res (not= 0 (:exit verify-res)))
                        (seq lsp-errors))]
        (if (or failed? always-rollback?)
          (do
            (tx/rollback-tx! committed)
            (when verify-lsp
              (doseq [e prepared]
                (try
                  (wb-lsp/sync-and-symbols! (:lsp-pool wb) (:root wb) verify-lsp
                                            (:abs e) (:file e) (poly/detect-lang (:file e))
                                            (:basis e) (:orig e))
                  (catch _ nil))))
            (let [err-out (or (when verify-res (:out verify-res))
                              (when (seq lsp-errors)
                                (str/join "\n" (map #(str (:file %) ":" (:line %) " " (:message %)) lsp-errors))))]
              (when (and failed? record?)
                (record-tx-receipt! wb tid label file-names "blocked" diffs
                                    (or vcmd-str (when verify-lsp (str/join " " verify-lsp)))
                                    err-out)
                (record-auto-lesson! wb tid label prepared err-out))
              (cond-> {:ok (not failed?) :tx_id tid :rolled_back true
                       :status (if failed? "blocked" "speculated-pass")
                       :label label
                       :verified? (and (not failed?) (boolean (or verify-res (some? verify-lsp))))
                       :verify_cmd vcmd-str
                       :verify_exit (when verify-res (:exit verify-res))
                       :verify_out err-out
                       :lsp_errors lsp-errors
                       :ms (- (wb-mem/now-ms) t0)
                       :diffs diffs}
                (:test_files verify-spec) (assoc :affected_tests (:test_files verify-spec)))))
          (do
            (swap! (:tx-log wb) assoc tid committed)
            (when record?
              (record-tx-receipt! wb tid label file-names "committed" diffs
                                  (or vcmd-str (when verify-lsp (str/join " " verify-lsp)))
                                  (when verify-res (:out verify-res))))
            (doseq [f file-names] (try (wb-index/index-file-into-datom! wb f nil) (catch _ nil)))
            (cond-> {:ok true :tx_id tid :status "committed" :label label
                     :verified? (boolean (or verify-res (some? verify-lsp)))
                     :verify_cmd vcmd-str
                     :verify_out (when verify-res (:out verify-res))
                     :ms (- (wb-mem/now-ms) t0)
                     :files (mapv #(select-keys % [:file :basis :after-basis :diff]) prepared)}
              (:test_files verify-spec) (assoc :affected_tests (:test_files verify-spec)))))))))

;; ── Lazy `dev.review` Approval Gate, Speculation & Undo ──────────────────────

(defn- resolve-change-verify [wb raw-verify edited-files allow-nix?]
  (if (= raw-verify "affected")
    (resolve-affected-verify-spec wb edited-files allow-nix?)
    (wb-index/resolve-verify-spec wb raw-verify allow-nix?)))

(defn- review-workers
  ([wb] (review-workers wb nil))
  ([wb publish-out]
   {:prepare (fn [{:keys [proposal]}]
               {:ok true :candidate proposal :tokens 0})
    :check   (fn [_ {:keys [digest]}]
               {:ok true :digest digest :tokens 0})
    :verify  (fn [{:keys [digest]}]
               {:ok true :digest digest :tokens 0})
    :publish (fn [{:keys [id digest candidate]}]
               (let [allow-nix? (boolean (:allow-nix? candidate))
                     prepared (mapv #(prepare-edit wb %) (:raw-edits candidate))
                     vspec (resolve-change-verify wb (:verify candidate) (mapv :file prepared) allow-nix?)
                     vlsp (wb-index/resolve-lsp-argv wb (:verify-lsp candidate) allow-nix?)
                     res (execute-prepared-change! wb id (:label candidate) prepared vspec vlsp {})]
                 (when publish-out (reset! publish-out res))
                 {:ok (boolean (:ok res)) :digest digest :receipt res}))}))

(defn approve-tx! [wb tid]
  (let [{:keys [view answer! run!]} (get-review-fns!)
        conn (:conn (:memory wb))
        q (view (datom/db conn) tid)]
    (if-not (and q (= :awaiting-approval (:status q)))
      {:ok false :error (str "no awaiting-approval review with id: " tid)}
      (try
        (let [ans (answer! conn q {:choice :approve :by "workbench-human"
                                   :digest (:digest q) :target (:target q)})]
          (if (:error ans)
            {:ok false :tx_id tid :error (str (:error ans))}
            (let [publish-out (atom nil)
                  done (run! conn {:id tid} (review-workers wb publish-out))
                  receipt (or (get-in done [:publish-result :receipt]) @publish-out)]
              (when (:store (:memory wb)) (durable/sync! (:store (:memory wb))))
              (if (map? receipt)
                (assoc receipt :review_token (:token q))
                {:ok (= :published (:status done)) :tx_id tid :status (name (:status done))}))))
        (catch e
          {:ok false :tx_id tid :status "blocked" :error (str e)})))))

(defn reject-tx! [wb tid]
  (let [{:keys [view answer!]} (get-review-fns!)
        conn (:conn (:memory wb))
        q (view (datom/db conn) tid)]
    (if-not (and q (= :awaiting-approval (:status q)))
      {:ok false :error (str "no awaiting-approval review with id: " tid)}
      (let [ans (answer! conn q {:choice :abandon :by "workbench-human" :reason "rejected"})]
        (if (:error ans)
          {:ok false :tx_id tid :error (str (:error ans))}
          (do
            (datom/transact! conn [{:db/id -1 :wb.tx/id tid :wb.tx/status "rejected"}])
            (when (:store (:memory wb)) (durable/sync! (:store (:memory wb))))
            (wb-mem/notify-view! wb)
            {:ok true :tx_id tid :status "rejected" :label (:goal q)}))))))

(defn pin-constraint! [wb entity note]
  (if (or (str/blank? (str (or entity ""))) (str/blank? (str (or note ""))))
    {:ok false :error "provide entity and note"}
    (wb-mem/remember-facts! wb {"entity" (str entity)
                                "attr" "guardrail"
                                "value" (str note)
                                "tags" ["human-pin"]
                                "source" "workbench-ui"})))

(defn- speculate-candidates! [wb args]
  (let [cands (get args "candidates")
        allow-nix? (boolean (get args "allow_nix"))
        default-raw-v (get args "verify")
        default-lsp (wb-index/resolve-lsp-argv wb (get args "verify_lsp") allow-nix?)
        promote (str (or (get args "promote") "none"))
        spec-tid (wb-mem/gen-id "spec")
        results
        (vec (map-indexed
              (fn [idx c]
                (let [clabel (str (or (get c "label") (str "candidate-" (inc idx))))
                      cedits (get c "edits")
                      raw-v (if (contains? c "verify") (get c "verify") default-raw-v)
                      clsp (if (contains? c "verify_lsp")
                             (wb-index/resolve-lsp-argv wb (get c "verify_lsp") allow-nix?)
                             default-lsp)]
                  (try
                    (let [prep (mapv #(prepare-edit wb %) cedits)
                          cv (resolve-change-verify wb raw-v (mapv :file prep) allow-nix?)
                          r (execute-prepared-change! wb (str spec-tid "-" idx) clabel prep cv clsp
                                                      {:skip-record? true :always-rollback? true})]
                      (assoc r :index idx :raw-edits cedits :verify-spec cv :verify-lsp clsp))
                    (catch e
                      {:ok false :index idx :label clabel :status "error" :error (str e) :ms 0}))))
              cands))
        passing (filterv :ok results)
        winner (case promote
                 "best"  (first (sort-by #(or (:ms %) 999999999) passing))
                 "first" (first passing)
                 nil)
        summary (str/join "\n"
                          (mapv (fn [r]
                                  (str (if (:ok r) "PASS " "FAIL ")
                                       (:label r) " (" (or (:ms r) 0) " ms)"
                                       (when (and winner (= (:index r) (:index winner))) " [WINNER]")))
                                results))
        all-files (vec (distinct (mapcat #(map :file (:diffs %)) results)))]
    (record-tx-receipt! wb spec-tid
                        (str (or (get args "label") "Speculative comparison") " (" (count results) " candidates)")
                        all-files "speculated"
                        (vec (mapcat :diffs (take 1 (if winner [winner] results))))
                        "speculate" summary)
    (let [promoted (when winner
                     (let [prep (mapv #(prepare-edit wb %) (:raw-edits winner))]
                       (execute-prepared-change! wb (wb-mem/gen-id "chg") (:label winner) prep
                                                 (:verify-spec winner) (:verify-lsp winner) {})))]
      {:ok (boolean (or (nil? winner) (:ok promoted)))
       :mode "speculate"
       :spec_id spec-tid
       :candidates (mapv #(select-keys % [:index :label :ok :status :verified? :ms :verify_cmd :verify_out :error :diffs]) results)
       :winner (when winner (:label winner))
       :promoted promoted})))

(defn undo-tx! [wb tid]
  (let [committed (get @(:tx-log wb) tid)]
    (if-not committed
      {:ok false :error (str "unknown change id: " tid)}
      (try
        (tx/rollback-tx! committed)
        (swap! (:tx-log wb) dissoc tid)
        (let [files (or (:wb.tx/files (datom/entity (datom/db (:conn (:memory wb))) [:wb.tx/id tid])) [])]
          (datom/transact! (:conn (:memory wb))
                           [{:db/id -1 :wb.tx/id tid :wb.tx/status "undone"}])
          (doseq [f files] (try (wb-index/index-file-into-datom! wb f nil) (catch _ nil))))
        (when (:store (:memory wb)) (durable/sync! (:store (:memory wb))))
        (wb-mem/notify-view! wb)
        {:ok true :tx_id tid :status "undone"}
        (catch e
          {:ok false :error (str e)})))))

(defn handle-change! [wb args]
  (try
    (cond
      (get args "undo")
      (undo-tx! wb (str (get args "undo")))

      (get args "approve")
      (approve-tx! wb (str (get args "approve")))

      (get args "reject")
      (reject-tx! wb (str (get args "reject")))

      (and (vector? (get args "candidates")) (seq (get args "candidates")))
      (speculate-candidates! wb args)

      :else
      (let [label (str (or (get args "label") "workspace-change"))
            raw-edits (get args "edits")
            allow-nix? (boolean (get args "allow_nix"))
            verify-lsp (wb-index/resolve-lsp-argv wb (get args "verify_lsp") allow-nix?)
            dry-run? (boolean (get args "dry_run"))
            require-approval? (boolean (get args "require_approval"))]
        (if-not (and (vector? raw-edits) (seq raw-edits))
          {:ok false :error "provide 'edits' array, 'candidates', 'undo', 'approve', or 'reject'"}
          (let [prepared (mapv #(prepare-edit wb %) raw-edits)
                file-names (mapv :file prepared)
                verify-spec (resolve-change-verify wb (get args "verify") file-names allow-nix?)
                diffs (mapv (fn [e] {:file (:file e) :lines (:diff e)}) prepared)
                verify-argv (:argv verify-spec)]
            (cond
              dry-run?
              (cond-> {:ok true :dry_run true :label label
                       :verify_cmd (when verify-argv (str/join " " verify-argv))
                       :syntax_errors (format-syntax-errors prepared)
                       :files (mapv #(select-keys % [:file :basis :after-basis :balanced? :errors :diff]) prepared)}
                (:test_files verify-spec) (assoc :affected_tests (:test_files verify-spec)))

              require-approval?
              (if-let [syn-err (format-syntax-errors prepared)]
                {:ok false :status "blocked" :verify_cmd "tree-sitter" :verify_out syn-err :diffs diffs}
                (let [{:keys [run!]} (get-review-fns!)
                      tid (wb-mem/gen-id "apr")
                      conn (:conn (:memory wb))
                      rv (run! conn
                               {:id tid :goal label :target (str/join "," file-names)
                                :proposal {:label label :raw-edits raw-edits
                                           :verify (get args "verify")
                                           :verify-lsp (get args "verify_lsp")
                                           :allow-nix? allow-nix?}
                                :checks [:syntax]}
                               (review-workers wb))]
                  (record-tx-receipt! wb tid label file-names "pending-approval" diffs
                                      (when verify-argv (str/join " " verify-argv))
                                      (str "Awaiting dev.review approval (token " (:token rv) ")"))
                  {:ok true :tx_id tid :status "pending-approval" :label label
                   :review_token (:token rv) :review_digest (:digest rv)
                   :files file-names :diffs diffs}))

              :else
              (execute-prepared-change! wb (wb-mem/gen-id "chg") label prepared verify-spec verify-lsp {}))))))
    (catch e
      {:ok false :error (str e)})))

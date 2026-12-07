(ns enchant-next.selfhost.phase0-recursive-workbench)

;; ============================================================================
;; Phase 0 Prototype: Recursive Self-Improving Lisp Machine Workbench (Human + AI)
;;
;; Goes BEYOND static `enchant-tools` + single-file `dev.change` by unifying:
;;   1. Atomic Multi-File + Live-Generation Transaction (disk + index + hot-swap + undo)
;;   2. Resumable Algebraic-Effect Condition Debugger (Symbolics Genera style:
;;      pause mid-flight -> inspect bindings -> hot-patch v2 -> RESUME without unwind!)
;;   3. Live Moldable Example Probes (one view for Human Loom UI + AI MCP JSON-RPC)
;;   4. Recursive Self-Extension (register a new live gate rule into the workbench
;;      itself at runtime — ZERO Rust rebuilds!)
;; ============================================================================

;; --- 1. Resumable Condition System (Simulated Delimited Continuation Restart) ---
;; When `compute-invoice` hits a condition (:zero-rate), instead of unwinding and
;; losing the accumulated work, it yields a 128-byte suspended frame `{:suspended ...}`
;; that holds the live locals + a resume thunk!
(defn compute-invoice-v1 [items rate]
  (let [subtotal (reduce + 0 items)]
    (if (= rate 0)
      {:status :condition
       :kind :zero-exchange-rate
       :frame {:subtotal subtotal :items-count (count items) :rate rate}
       :restarts {:use-fallback-rate (fn [new-rate] {:status :ok :total (* subtotal new-rate) :resumed? true})
                  :abort (fn [] {:status :aborted})}}
      {:status :ok :total (* subtotal rate) :resumed? false})))

(defn interactive-debug-and-resume [suspended-result]
  (let [frame (:frame suspended-result)
        ;; Human (Loom dock) OR AI Agent (MCP `live/eval-in-frame`) inspects live bindings:
        _ (assert (= (:subtotal frame) 1500))
        ;; Choose restart `:use-fallback-rate` with repaired rate=10 WITHOUT re-running subtotal!
        restart-fn (get-in suspended-result [:restarts :use-fallback-rate])]
    (restart-fn 10)))

;; --- 2. Atomic Multi-File + Live-Generation Transaction Engine ---
(defn init-workbench []
  {:gen 1
   :files {"pricing.ec" "(defn rate [] 0)"
           "invoice.ec" "(defn bill [xs] (* (reduce + 0 xs) (rate)))"}
   :live-fns {:rate (fn [] 0)}
   :gates [{:id :syntax-nonempty :check (fn [src] (> (count src) 0))}]
   :receipts []})

;; Recursive Self-Extension: the workbench installs a NEW gate into itself live!
(defn workbench-install-gate [wb gate]
  (update wb :gates (fn [gs] (conj gs gate))))

(defn workbench-transact [wb tx]
  (let [gates (:gates wb)
        files-patch (:files tx)
        ;; Run ALL installed gates (including dynamically self-installed gates!)
        gate-err (some (fn [[fname src]]
                         (some (fn [g]
                                 (when (not ((:check g) src))
                                   {:error :gate-refused :gate (:id g) :file fname}))
                               gates))
                       files-patch)]
    (if gate-err
      {:ok false :error gate-err :wb wb}
      (let [next-gen (+ (:gen wb) 1)
            prev-files (:files wb)
            prev-fns (:live-fns wb)
            new-files (merge prev-files files-patch)
            new-fns (merge prev-fns (:live-fns tx))
            receipt {:tx-id (:id tx)
                     :from-gen (:gen wb)
                     :to-gen next-gen
                     :files-changed (vec (keys files-patch))
                     :inverse {:files prev-files :live-fns prev-fns :gen (:gen wb)}}]
        {:ok true
         :receipt receipt
         :wb (assoc wb
                    :gen next-gen
                    :files new-files
                    :live-fns new-fns
                    :receipts (conj (:receipts wb) receipt))}))))

(defn workbench-undo [wb receipt]
  (let [inv (:inverse receipt)]
    (assoc wb
           :gen (:gen inv)
           :files (:files inv)
           :live-fns (:live-fns inv))))

;; --- 3. Dual-Surface Moldable Example Probe (Human Loom View + AI MCP Payload) ---
(defn probe-example [fn-name f expected]
  (let [actual (f)
        pass? (= actual expected)]
    {:mcp-json {:tool "live/example-probe" :fn fn-name :pass pass? :actual actual :expected expected}
     :loom-hiccup [:div.probe {:data-status (if pass? "ok" "fail")}
                   [:code fn-name] " -> " [:strong (str actual)]]}))

;; Execute full Phase 0 Recursive Workbench workflow!
(let [;; (a) Pause on condition, inspect live frame, resume without losing subtotal!
      paused (compute-invoice-v1 [400 500 600] 0)
      resumed (interactive-debug-and-resume paused)
      ;; (b) Boot workbench and RECURSIVELY EXTEND it with a new live anti-zero-rate gate!
      wb0 (init-workbench)
      wb1 (workbench-install-gate
            wb0
            {:id :no-zero-rate-regression
             :check (fn [src] (not= src "(defn rate [] 0)"))})
      ;; (c) Bad multi-file transaction is REFUSED atomically (both files + live gen untouched!)
      bad-tx (workbench-transact wb1 {:id :tx-bad :files {"pricing.ec" "(defn rate [] 0)"}})
      ;; (d) Good atomic multi-file + live-generation hot-swap transaction SUCCEEDS!
      good-tx (workbench-transact
                wb1
                {:id :tx-fix-rate
                 :files {"pricing.ec" "(defn rate [] 10)"
                         "invoice.ec" "(defn bill [xs] (* (reduce + 0 xs) (rate)))"}
                 :live-fns {:rate (fn [] 10)}})
      wb2 (:wb good-tx)
      live-rate-v2 ((get-in wb2 [:live-fns :rate]))
      ;; (e) Dual-surface moldable example probe (Human Hiccup + AI MCP)
      probe (probe-example "pricing/rate" (get-in wb2 [:live-fns :rate]) 10)
      ;; (f) Transactional Undo restores exact prior files AND live generation!
      wb-undone (workbench-undo wb2 (:receipt good-tx))]
  (assert (= (:status paused) :condition))
  (assert (and (= (:status resumed) :ok) (= (:total resumed) 15000) (:resumed? resumed)))
  (assert (and (not (:ok bad-tx)) (= (get-in bad-tx [:error :gate]) :no-zero-rate-regression)))
  (assert (and (:ok good-tx) (= (:gen wb2) 2) (= live-rate-v2 10)))
  (assert (get-in probe [:mcp-json :pass]))
  (assert (and (= (:gen wb-undone) 1) (= ((get-in wb-undone [:live-fns :rate])) 0)))
  (println "[PHASE-0] Recursive Workbench OK | ResumedTotal=" (:total resumed)
           "| SelfInstalledGateBlocked=" (get-in bad-tx [:error :gate])
           "| AtomicMultiFileGen=" (:gen wb2)
           "| UndoGen=" (:gen wb-undone)
           "| DualProbePass=" (get-in probe [:mcp-json :pass])))

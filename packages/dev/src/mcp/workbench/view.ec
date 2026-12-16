;; dev.mcp.workbench.view — Live Reactive Workbench UI (`ui.render.portable`).
;;
;; Mounts an interactive browser view over the live workbench Datom DB, code
;; graph (with clickable inline structural source preview), LSP diagnostics,
;; 2D bitemporal memory (tx-time as-of + valid-time), atomic transactions (with
;; one-click rollback), and `.ec.org` session transcript (code + #+RESULTS:).
;;
;; Uses `ui.render.session` + `ui.render.portable/start-web!` with
;; `:web-clicks :offered` and `:web-inputs true` (zero inline JS, zero raw TCP
;; HTML loops, safe to expose on a Tailnet interface).

(ns ^:native dev.mcp.workbench.view
  "Live reactive multi-tab web inspector for the polyglot Enchant Workbench."
  (:require [clojure.string :as str]
            [datom]
            [dev.notebook :as book]
            [dev.source.change :as ch]
            [ui.render.portable :as portable]
            [ui.render.session :as live]))

(defn- pull-all [db attr]
  (let [eids (mapv first (datom/q [:find '?e :where ['?e attr '_]] db))]
    (if (seq eids) (datom/pull-many db '[*] eids) [])))

(defn- parse-org-results
  "Extract map of cell-id -> result text from `#+RESULTS: cid` blocks."
  [txt]
  (let [lines (str/split-lines (or txt ""))]
    (loop [xs lines cur nil buf [] acc {}]
      (if (empty? xs)
        (if cur (assoc acc cur (str/join "\n" buf)) acc)
        (let [ln (first xs)]
          (cond
            (str/starts-with? ln "#+RESULTS:")
            (let [cid (str/trim (subs ln 10))
                  acc2 (if cur (assoc acc cur (str/join "\n" buf)) acc)]
              (recur (rest xs) cid [] acc2))

            (and cur (str/starts-with? ln ": "))
            (recur (rest xs) cur (conj buf (subs ln 2)) acc)

            cur
            (recur (rest xs) nil [] (assoc acc cur (str/join "\n" buf)))

            :else
            (recur (rest xs) nil [] acc)))))))

(defn- valid-time-points [base-db]
  (let [rows (datom/q '[:find ?v :where [_ :db.valid/from ?v]] base-db)]
    (vec (sort (distinct (filter int? (map first rows)))))))

(defn- read-symbol-snippet [root sym]
  (try
    (let [r-abs (ec.io.files/expand-path (or root ".") (ec.sys/cwd))
          abs (ec.io.files/expand-path (:code.sym/file sym) r-abs)
          src (ec.io.files/read abs)
          s (:code.sym/start sym)
          e (:code.sym/end sym)]
      (if (and (int? s) (int? e) (> e s) (<= e (count src)))
        (ch/slice src s e)
        (let [lines (str/split-lines src)
              ln (max 0 (dec (or (:code.sym/line sym) 1)))
              end-ln (min (count lines) (+ ln 14))]
          (str/join "\n" (subvec (vec lines) ln end-ln)))))
    (catch _ "(source unavailable)")))

(defn- snapshot-workbench [wb ui-state]
  (let [base-db (datom/db (:conn (:memory wb)))
        latest-t (datom/basis-t base-db)
        as-of-t (:as-of ui-state)
        db1 (if (and (int? as-of-t) (> as-of-t 0) (< as-of-t latest-t))
              (datom/as-of base-db as-of-t)
              base-db)
        vt (:valid-at ui-state)
        db (if (int? vt) (datom/valid-at db1 vt) db1)
        facts (vec (sort-by #(or (:wb.fact/at %) 0) (pull-all db :wb.fact/id)))
        syms (vec (sort-by (fn [s] [(:code.sym/file s) (or (:code.sym/line s) 0)])
                           (pull-all db :code.sym/key)))
        diags (vec (sort-by (fn [d] [(:code.diag/file d) (or (:code.diag/line d) 0)])
                            (pull-all db :code.diag/key)))
        txs (vec (reverse (sort-by #(or (:wb.tx/at %) 0) (pull-all db :wb.tx/id))))
        tr-txt (if-let [p (:transcript-path wb)]
                 (if (ec.io.files/exists? p) (ec.io.files/read p) @(:transcript-buf wb))
                 @(:transcript-buf wb))
        doc (book/document tr-txt)]
    {:latest-t latest-t
     :view-t (datom/basis-t db)
     :time-travel? (and (int? as-of-t) (< as-of-t latest-t))
     :valid-at vt
     :valid-points (valid-time-points base-db)
     :layout (name (or (:layout (:memory wb)) :memory))
     :root (:root wb)
     :lsp-count (count (filter (fn [entry] @(:alive? (second entry))) (seq @(:lsp-pool wb))))
     :facts facts
     :syms syms
     :diags diags
     :txs txs
     :live-tx-ids (set (keys @(:tx-log wb)))
     :cells (:cells doc)
     :results-by-id (parse-org-results tr-txt)
     :transcript-path (:transcript-path wb)
     :transcript-basis (:basis doc)}))

(defn- matches-filter? [q & parts]
  (if (str/blank? (or q ""))
    true
    (let [needle (str/lower-case q)]
      (str/includes? (str/lower-case (str/join " " (map #(if (string? %) % (pr-str %)) parts)))
                     needle))))

(defn- badge [label bg fg]
  [:span {:style (str "display:inline-block;padding:2px 8px;border-radius:999px;font-size:11px;font-weight:600;"
                      "background:" bg ";color:" fg ";margin-right:6px;white-space:nowrap")}
   label])

(defn- metric-card [label value sub tab-kw]
  [:div {:on-click [:wb/tab tab-kw]
         :style "flex:1;min-width:150px;padding:14px 16px;border-radius:10px;background:#161b22;border:1px solid #30363d;cursor:pointer"}
   [:div {:style "font-size:11px;text-transform:uppercase;letter-spacing:0.06em;color:#8b949e"} label]
   [:div {:style "font-size:28px;font-weight:800;margin:4px 0 2px 0;color:#f0f6fc;font-variant-numeric:tabular-nums"} (str value)]
   [:div {:style "font-size:12px;color:#8b949e"} sub]])

(defn- tab-btn [active-tab tab-kw label]
  (let [active? (= active-tab tab-kw)]
    [:button {:on-click [:wb/tab tab-kw]
              :style (str "padding:7px 14px;border-radius:8px;border:1px solid "
                          (if active? "#8b5cf6" "#30363d")
                          ";background:" (if active? "#6d28d9" "#161b22")
                          ";color:" (if active? "#ffffff" "#c9d1d9")
                          ";font-weight:" (if active? "700" "500")
                          ";font-size:13px;cursor:pointer;margin-right:6px")}
     label]))

(defn- render-overview [snap]
  [:div {:style "display:flex;flex-direction:column;gap:18px"}
   [:div {:style "display:flex;flex-wrap:wrap;gap:12px"}
    (metric-card "Code Symbols" (count (:syms snap)) (str (:lsp-count snap) " warm LSP server(s)") :code)
    (metric-card "Diagnostics" (count (:diags snap))
                 (str (count (filter #(= "error" (:code.diag/severity %)) (:diags snap))) " error(s)") :code)
    (metric-card "Datom Facts" (count (:facts snap)) (str "ECR2 " (:layout snap) " · t=" (:view-t snap)) :memory)
    (metric-card "Atomic Txs" (count (:txs snap)) (str (count (:live-tx-ids snap)) " undoable live") :txs)
    (metric-card ".ec.org Cells" (count (:cells snap)) "Living REPL transcript" :transcript)]
   [:div {:style "padding:16px 18px;border-radius:10px;background:#161b22;border:1px solid #30363d"}
    [:div {:style "font-weight:700;margin-bottom:10px;font-size:14px;color:#f0f6fc"} "Latest Activity"]
    (if (and (empty? (:txs snap)) (empty? (:facts snap)) (empty? (:cells snap)))
      [:div {:style "color:#8b949e;font-size:13px"} "No activity yet. Evaluate in the REPL or run wb_code / wb_memory."]
      (into [:div {:style "display:flex;flex-direction:column;gap:8px;font-size:13px"}]
            (concat
             (mapv (fn [tx]
                     [:div {}
                      (badge (str "TX " (:wb.tx/status tx))
                             (if (= "committed" (:wb.tx/status tx)) "#14532d" "#7f1d1d")
                             "#f8fafc")
                      [:span {:style "font-weight:600;color:#f0f6fc"} (:wb.tx/label tx)]
                      [:span {:style "color:#8b949e;margin-left:8px;font-family:ui-monospace,monospace;font-size:12px"}
                       (str/join ", " (or (:wb.tx/files tx) []))]])
                   (take 5 (:txs snap)))
             (mapv (fn [f]
                     [:div {}
                      (badge "FACT" "#1e3a8a" "#dbeafe")
                      [:span {:style "font-weight:600;color:#f0f6fc"} (str (:wb.fact/entity f) " / " (:wb.fact/attr f))]
                      [:span {:style "color:#a5b4fc;margin-left:8px;font-family:ui-monospace,monospace"} (pr-str (:wb.fact/value f))]])
                   (take 6 (reverse (:facts snap)))))))]])

(defn- render-code [wb snap q selected-key]
  (let [syms (filterv #(matches-filter? q (:code.sym/file %) (:code.sym/name %) (:code.sym/kind %) (:code.sym/lang %))
                      (:syms snap))
        diags (filterv #(matches-filter? q (:code.diag/file %) (:code.diag/message %) (:code.diag/severity %))
                       (:diags snap))
        selected (when selected-key (first (filter #(= selected-key (:code.sym/key %)) syms)))]
    [:div {:style "display:flex;flex-direction:column;gap:16px"}
     (when (seq diags)
       [:div {:style "padding:14px 16px;border-radius:10px;background:#1c1215;border:1px solid #991b1b"}
        [:div {:style "font-weight:700;margin-bottom:8px;font-size:14px;color:#fecaca"}
         (str "Live LSP Diagnostics (" (count diags) ")")]
        (into [:div {:style "display:flex;flex-direction:column;gap:6px;font-size:13px"}]
              (mapv (fn [d]
                      [:div {}
                       (badge (str/upper-case (or (:code.diag/severity d) "info"))
                              (if (= "error" (:code.diag/severity d)) "#991b1b" "#92400e")
                              "#ffffff")
                       [:span {:style "font-family:ui-monospace,monospace;font-weight:600;color:#f0f6fc"}
                        (str (:code.diag/file d) ":" (:code.diag/line d))]
                       [:span {:style "margin-left:8px;color:#fca5a5"} (:code.diag/message d)]])
                    diags))])
     (when selected
       [:div {:style "padding:14px 16px;border-radius:10px;background:#161b22;border:1px solid #6d28d9"}
        [:div {:style "display:flex;justify-content:space-between;align-items:center;margin-bottom:8px"}
         [:div {:style "font-size:13px"}
          (badge (or (:code.sym/kind selected) "sym") "#4c1d95" "#ede9fe")
          [:span {:style "font-weight:700;color:#f0f6fc;font-family:ui-monospace,monospace"}
           (str (:code.sym/file selected) " :: " (:code.sym/name selected) " (line " (:code.sym/line selected) ")")]
          [:span {:style "margin-left:10px;font-size:11px;color:#8b949e;font-family:ui-monospace,monospace"}
           (str "basis " (subs (str (or (:code.sym/basis selected) "")) 0 (min 12 (count (str (or (:code.sym/basis selected) ""))))))]]
         [:button {:on-click [:wb/select-sym nil]
                   :style "padding:3px 9px;border-radius:6px;border:1px solid #30363d;background:#0d1117;color:#c9d1d9;cursor:pointer;font-size:12px"}
          "Close"]]
        [:pre {:style "margin:0;padding:12px;border-radius:8px;background:#0d1117;color:#e6edf3;overflow-x:auto;font-family:ui-monospace,monospace;font-size:12.5px;line-height:1.45"}
         (read-symbol-snippet (:root wb) selected)]])
     [:div {:style "overflow-x:auto;border-radius:10px;border:1px solid #30363d;background:#161b22"}
      [:table {:style "border-collapse:collapse;width:100%;font-size:13px"}
       [:thead
        [:tr {:style "background:#0d1117;text-align:left;color:#8b949e"}
         [:th {:style "padding:9px 10px"} "File"]
         [:th {:style "padding:9px 10px"} "Symbol (click to inspect)"]
         [:th {:style "padding:9px 10px"} "Kind"]
         [:th {:style "padding:9px 10px"} "Line"]
         [:th {:style "padding:9px 10px"} "Source"]
         [:th {:style "padding:9px 10px"} "Basis"]]]
       (into [:tbody]
             (if (empty? syms)
               [[:tr [:td {:colspan "6" :style "padding:14px;color:#8b949e"} "No indexed symbols match filter."]]]
               (mapv (fn [s]
                       (let [k (:code.sym/key s)
                             sel? (= k selected-key)]
                         [:tr {:on-click [:wb/select-sym k]
                               :style (str "border-top:1px solid #21262d;cursor:pointer;"
                                           (when sel? "background:#1e1b4b"))}
                          [:td {:style "padding:8px 10px;font-family:ui-monospace,monospace;color:#79c0ff"} (:code.sym/file s)]
                          [:td {:style "padding:8px 10px;font-weight:600;color:#f0f6fc"} (:code.sym/name s)]
                          [:td {:style "padding:8px 10px"} (badge (or (:code.sym/kind s) "") "#312e81" "#e0e7ff")]
                          [:td {:style "padding:8px 10px;font-variant-numeric:tabular-nums;color:#8b949e"} (str (:code.sym/line s))]
                          [:td {:style "padding:8px 10px"}
                           (badge (str/upper-case (or (:code.sym/source s) "cst"))
                                  (if (= "lsp" (:code.sym/source s)) "#065f46" "#374151")
                                  "#f9fafb")]
                          [:td {:style "padding:8px 10px;font-family:ui-monospace,monospace;font-size:11px;color:#8b949e"}
                           (subs (str (or (:code.sym/basis s) "")) 0 (min 10 (count (str (or (:code.sym/basis s) "")))))]]))
                     syms)))]]]))

(defn- render-memory [snap q]
  (let [facts (filterv #(matches-filter? q (:wb.fact/entity %) (:wb.fact/attr %) (:wb.fact/value %) (:wb.fact/tags %) (:wb.fact/source %))
                       (:facts snap))
        vpts (:valid-points snap)
        cur-vt (:valid-at snap)]
    [:div {:style "display:flex;flex-direction:column;gap:12px"}
     (when (seq vpts)
       [:div {:style "display:flex;align-items:center;flex-wrap:wrap;gap:6px;padding:10px 12px;border-radius:10px;background:#161b22;border:1px solid #30363d;font-size:12px"}
        [:span {:style "color:#8b949e;font-weight:600;margin-right:4px"} "Valid-Time Slice:"]
        [:button {:on-click [:wb/valid-at nil]
                  :style (str "padding:4px 10px;border-radius:6px;border:1px solid "
                              (if (nil? cur-vt) "#38bdf8" "#30363d")
                              ";background:" (if (nil? cur-vt) "#0c4a6e" "#0d1117")
                              ";color:#e6edf3;cursor:pointer;font-size:12px")}
         "All valid-time"]
        (into [:span {:style "display:inline-flex;gap:6px;flex-wrap:wrap"}]
              (mapv (fn [vp]
                      (let [active? (= cur-vt vp)]
                        [:button {:on-click [:wb/valid-at vp]
                                  :style (str "padding:4px 10px;border-radius:6px;border:1px solid "
                                              (if active? "#38bdf8" "#30363d")
                                              ";background:" (if active? "#0c4a6e" "#0d1117")
                                              ";color:#e6edf3;cursor:pointer;font-size:12px;font-family:ui-monospace,monospace")}
                         (str "vt=" vp)]))
                    vpts))])
     [:div {:style "overflow-x:auto;border-radius:10px;border:1px solid #30363d;background:#161b22"}
      [:table {:style "border-collapse:collapse;width:100%;font-size:13px"}
       [:thead
        [:tr {:style "background:#0d1117;text-align:left;color:#8b949e"}
         [:th {:style "padding:9px 10px"} "Entity"]
         [:th {:style "padding:9px 10px"} "Attribute"]
         [:th {:style "padding:9px 10px"} "Value"]
         [:th {:style "padding:9px 10px"} "Tags"]
         [:th {:style "padding:9px 10px"} "Source"]]]
       (into [:tbody]
             (if (empty? facts)
               [[:tr [:td {:colspan "5" :style "padding:14px;color:#8b949e"} "No facts at this bitemporal slice."]]]
               (mapv (fn [f]
                       [:tr {:style "border-top:1px solid #21262d"}
                        [:td {:style "padding:8px 10px;font-weight:600;color:#f0f6fc"} (:wb.fact/entity f)]
                        [:td {:style "padding:8px 10px;font-family:ui-monospace,monospace;color:#79c0ff"} (:wb.fact/attr f)]
                        [:td {:style "padding:8px 10px;font-family:ui-monospace,monospace;color:#a5f3fc"} (pr-str (:wb.fact/value f))]
                        [:td {:style "padding:8px 10px;color:#c9d1d9"} (str/join ", " (or (:wb.fact/tags f) []))]
                        [:td {:style "padding:8px 10px;color:#8b949e"} (:wb.fact/source f)]])
                     facts)))]]]))

(defn- render-txs [snap q]
  (let [txs (filterv #(matches-filter? q (:wb.tx/id %) (:wb.tx/label %) (:wb.tx/files %) (:wb.tx/status %))
                     (:txs snap))]
    [:div {:style "display:flex;flex-direction:column;gap:10px"}
     (if (empty? txs)
       [:div {:style "padding:16px;color:#8b949e;font-size:13px"} "No atomic transactions recorded yet."]
       (into [:div {:style "display:flex;flex-direction:column;gap:10px"}]
             (mapv (fn [t]
                     (let [tid (:wb.tx/id t)
                           undoable? (and (= "committed" (:wb.tx/status t))
                                          (contains? (:live-tx-ids snap) tid))]
                       [:div {:style "display:flex;justify-content:space-between;align-items:center;padding:12px 16px;border-radius:10px;background:#161b22;border:1px solid #30363d"}
                        [:div {}
                         [:div {:style "margin-bottom:4px"}
                          (badge (or (:wb.tx/status t) "unknown")
                                 (if (= "committed" (:wb.tx/status t)) "#14532d" "#7f1d1d")
                                 "#f8fafc")
                          [:span {:style "font-weight:700;font-size:14px;color:#f0f6fc"} (:wb.tx/label t)]]
                         [:div {:style "font-size:12px;font-family:ui-monospace,monospace;color:#8b949e"}
                          (str tid " · " (str/join ", " (or (:wb.tx/files t) [])))]]
                        (if undoable?
                          [:button {:on-click [:wb/undo-tx tid]
                                    :style "padding:6px 12px;border-radius:7px;border:1px solid #ef4444;background:#7f1d1d;color:#fff;font-size:12px;font-weight:600;cursor:pointer"}
                           "Undo Tx"]
                          [:span {:style "font-size:12px;color:#8b949e"}
                           (if (= "rolled-back" (:wb.tx/status t)) "Rolled back" "Archived")])]))
                   txs)))]))

(defn- render-transcript [snap q]
  (let [res-map (:results-by-id snap)
        cells (filterv (fn [c]
                         (let [cid (or (:explicit-id c) (:id c))]
                           (matches-filter? q cid (:code c) (get res-map cid))))
                       (:cells snap))]
    [:div {:style "display:flex;flex-direction:column;gap:10px"}
     [:div {:style "font-size:12px;color:#8b949e;font-family:ui-monospace,monospace"}
      (str (or (:transcript-path snap) "(in-memory session.ec.org)")
           " · basis " (subs (str (or (:transcript-basis snap) "")) 0 12))]
     (if (empty? cells)
       [:div {:style "padding:14px;color:#8b949e;font-size:13px"} "No REPL cells recorded yet."]
       (into [:div {:style "display:flex;flex-direction:column;gap:10px"}]
             (mapv (fn [c]
                     (let [cid (or (:explicit-id c) (:id c))
                           out (get res-map cid)]
                       [:div {:style "padding:12px 14px;border-radius:10px;background:#161b22;border:1px solid #30363d"}
                        [:div {:style "display:flex;justify-content:space-between;margin-bottom:8px;font-size:12px"}
                         (badge (str "cell " cid) "#4c1d95" "#ede9fe")
                         [:span {:style "color:#8b949e"} (str "line " (inc (or (:code-from c) 0)))]]
                        [:pre {:style "margin:0;padding:10px 12px;border-radius:7px;background:#0d1117;color:#e6edf3;white-space:pre-wrap;font-family:ui-monospace,monospace;font-size:12.5px;line-height:1.45"}
                         (:code c)]
                        (when (seq out)
                          [:pre {:style "margin:8px 0 0 0;padding:8px 12px;border-radius:7px;background:#0b192c;border-left:3px solid #38bdf8;color:#bae6fd;white-space:pre-wrap;font-family:ui-monospace,monospace;font-size:12px;line-height:1.4"}
                           (str "#+RESULTS: " cid "\n" out)])]))
                   (reverse cells))))]))

(defn- render-view [wb ui-state]
  (let [snap (snapshot-workbench wb ui-state)
        tab (or (:tab ui-state) :overview)
        q (or (:filter ui-state) "")
        notice (:notice ui-state)]
    [:div {:style "min-height:100vh;background:#0d1117;color:#e6edf3;font-family:system-ui,-apple-system,'Segoe UI',sans-serif;line-height:1.45"}
     [:div {:style "max-width:1180px;margin:0 auto;padding:24px 20px"}
      [:div {:style "display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:12px;margin-bottom:18px"}
       [:div {}
        [:div {:style "font-size:21px;font-weight:800;letter-spacing:-0.02em;color:#f0f6fc"}
         "✦ Enchant Polyglot Workbench"]
        [:div {:style "font-size:12px;font-family:ui-monospace,monospace;color:#8b949e;margin-top:2px"}
         (str (:root snap) " · ECR2 " (:layout snap) " · basis t=" (:view-t snap)
              (when (:time-travel? snap) (str " (TIME-TRAVEL, latest t=" (:latest-t snap) ")"))
              (when (:valid-at snap) (str " · valid-at=" (:valid-at snap))))]]
       [:div {:style "display:flex;align-items:center;gap:6px;flex-wrap:wrap"}
        [:button {:on-click [:wb/time-step -1]
                  :style "padding:6px 10px;border-radius:7px;border:1px solid #30363d;background:#161b22;color:#e6edf3;cursor:pointer;font-size:12px"}
         "◀ Prev t"]
        [:button {:on-click [:wb/time-live]
                  :style (str "padding:6px 11px;border-radius:7px;border:1px solid "
                              (if (:time-travel? snap) "#f59e0b" "#10b981")
                              ";background:#161b22;color:" (if (:time-travel? snap) "#fde68a" "#6ee7b7")
                              ";cursor:pointer;font-size:12px;font-weight:600")}
         (if (:time-travel? snap) (str "Jump Live (t=" (:latest-t snap) ")") (str "● Live t=" (:latest-t snap)))]
        [:button {:on-click [:wb/time-step 1]
                  :style "padding:6px 10px;border-radius:7px;border:1px solid #30363d;background:#161b22;color:#e6edf3;cursor:pointer;font-size:12px"}
         "Next t ▶"]
        [:button {:on-click [:wb/refresh]
                  :style "padding:6px 10px;border-radius:7px;border:1px solid #30363d;background:#161b22;color:#e6edf3;cursor:pointer;font-size:12px"}
         "↻ Refresh"]]]
      (when (seq notice)
        [:div {:style "padding:9px 12px;margin-bottom:14px;border-radius:8px;background:#0c2d48;border:1px solid #38bdf8;color:#e0f2fe;font-size:13px"}
         notice])
      [:div {:style "display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:10px;margin-bottom:18px"}
       [:div {:style "display:flex;flex-wrap:wrap;gap:2px"}
        (tab-btn tab :overview   "Overview")
        (tab-btn tab :code       (str "Code & LSP (" (count (:syms snap)) ")"))
        (tab-btn tab :memory     (str "Memory (" (count (:facts snap)) ")"))
        (tab-btn tab :txs        (str "Atomic Txs (" (count (:txs snap)) ")"))
        (tab-btn tab :transcript (str ".ec.org (" (count (:cells snap)) ")"))]
       [:input {:type "text"
                :value q
                :placeholder "Filter symbols, facts, txs, cells..."
                :on-input [:wb/filter]
                :style "padding:7px 12px;min-width:250px;border-radius:8px;border:1px solid #30363d;background:#161b22;color:#e6edf3;font-size:13px"}]]
      (case tab
        :code       (render-code wb snap q (:selected-sym ui-state))
        :memory     (render-memory snap q)
        :txs        (render-txs snap q)
        :transcript (render-transcript snap q)
        (render-overview snap))]]))

(defn start!
  "Launch (or return existing) live `ui.render.portable` Web server for `wb`.
   Binds `:host` (default `127.0.0.1`) and `:port` (default `0`, ephemeral).
   Uses `:web-clicks :offered` and `:web-inputs true` so browser clients can
   only invoke offered UI controls (never arbitrary HTTP eval)."
  [wb undo-fn opts]
  (if-let [existing @(:view-handle wb)]
    existing
    (let [host (or (:host opts) "127.0.0.1")
          port (if (int? (:port opts)) (:port opts) 0)
          state-atom (atom {:tab :overview :filter "" :as-of nil :valid-at nil
                            :selected-sym nil :notice nil :tick 0})
          on-event
          (fn [st ev]
            (let [tag (first ev)]
              (case tag
                :wb/tab        (assoc st :tab (second ev) :notice nil)
                :wb/filter     (assoc st :filter (str (or (second ev) "")))
                :wb/select-sym (assoc st :selected-sym (second ev))
                :wb/valid-at   (assoc st :valid-at (second ev) :notice nil)
                :wb/refresh    (update st :tick inc)
                :wb/time-live  (assoc st :as-of nil :valid-at nil :notice nil)
                :wb/time-step
                (let [delta (second ev)
                      latest (datom/basis-t (datom/db (:conn (:memory wb))))
                      cur (or (:as-of st) latest)
                      nxt (max 1 (min latest (+ cur delta)))]
                  (assoc st :as-of (if (= nxt latest) nil nxt) :notice nil))
                :wb/undo-tx
                (let [tid (second ev)
                      r (undo-fn tid)]
                  (assoc st :notice (if (:ok r)
                                      (str "Rolled back " tid " atomically.")
                                      (str "Undo refused for " tid ": " (:error r)))))
                st)))
          session (live/create-session
                   {:id (keyword (str "wb-view-" (ec.sys/unique-id)))
                    :title (or (:title opts) "Enchant Polyglot Workbench")
                    :state-atom state-atom
                    :target :web
                    :theme :loom
                    :color-mode :dark
                    :view (fn [st] (render-view wb st))
                    :on-event on-event})
          web (portable/start-web!
               session
               (cond-> {:host host
                        :port port
                        :web-clicks :offered
                        :web-inputs true}
                 (seq (:allow-logins opts)) (assoc :allow-logins (:allow-logins opts))))
          handle {:web web :session session :state state-atom
                  :host host :port (:port web) :url (:url web)}]
      (reset! (:view-handle wb) handle)
      handle)))

(defn notify!
  "Push a live repaint to any connected Workbench Web browsers."
  [wb]
  (when-let [h @(:view-handle wb)]
    ((:notify! (:session h)))))

(defn stop!
  "Stop the live Workbench Web server if running."
  [wb]
  (when-let [h @(:view-handle wb)]
    (portable/stop-web! (:web h))
    (reset! (:view-handle wb) nil))
  :ok)

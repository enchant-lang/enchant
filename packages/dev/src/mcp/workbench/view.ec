;; dev.mcp.workbench.view — Human-First Live Workbench UI (`ui.render.portable`).
;;
;; Uses compact stylesheet classes (no repeated inline CSS bloat), immutable
;; Datom `[view-t valid-at latest-t]` snapshot caching, Tree-sitter call-graph
;; context, `dev.review` Approve/Reject gates, and live Human Pin Guardrails.

(ns ^:native dev.mcp.workbench.view
  "Human-friendly live reactive web UI for the Enchant Polyglot Workbench."
  (:require [clojure.string :as str]
            [datom]
            [dev.notebook :as book]
            [dev.review :as review]
            [dev.source.change :as ch]
            [ui.render.portable :as portable]
            [ui.render.session :as live]))

(defn pull-all
  "Pull every entity carrying `attr` from `db`."
  [db attr]
  (let [eids (mapv first (datom/q [:find '?e :where ['?e attr '_]] db))]
    (if (seq eids) (datom/pull-many db '[*] eids) [])))

(defn- pad2 [n] (if (< n 10) (str "0" n) (str n)))

(defn format-date-ms
  "Convert epoch milliseconds `ms` to human ISO date `YYYY-MM-DD` (civil-from-days)."
  [ms]
  (if-not (int? ms)
    (str ms)
    (if (< ms 100000000)
      (str "t=" ms)
      (let [z (+ (quot ms 86400000) 719468)
            era (quot (if (>= z 0) z (- z 146096)) 146097)
            doe (- z (* era 146097))
            yoe (quot (- (+ (- doe (quot doe 1460)) (quot doe 36524)) (quot doe 146096)) 365)
            y (+ yoe (* era 400))
            doy (- doe (- (+ (* 365 yoe) (quot yoe 4)) (quot yoe 100)))
            mp (quot (+ (* 5 doy) 2) 153)
            d (+ (- doy (quot (+ (* 153 mp) 2) 5)) 1)
            m (+ mp (if (< mp 10) 3 -9))
            yr (+ y (if (<= m 2) 1 0))]
        (str yr "-" (pad2 m) "-" (pad2 d))))))

(defn- parse-org-results [txt]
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
            cur (recur (rest xs) nil [] (assoc acc cur (str/join "\n" buf)))
            :else (recur (rest xs) nil [] acc)))))))

(defn- valid-time-points [base-db]
  (vec (sort (distinct (filter int? (map first (datom/q '[:find ?v :where [_ :db.valid/from ?v]] base-db)))))))

(defn- read-symbol-snippet [root sym]
  (try
    (let [r-abs (ec.io.files/expand-path (or root ".") (ec.sys/cwd))
          abs (ec.io.files/expand-path (:code.sym/file sym) r-abs)
          src (ec.io.files/read abs)
          s (:code.sym/start sym) e (:code.sym/end sym)]
      (if (and (int? s) (int? e) (> e s) (<= e (count src)))
        (ch/slice src s e)
        (let [lines (str/split-lines src)
              ln (max 0 (dec (or (:code.sym/line sym) 1)))]
          (str/join "\n" (subvec (vec lines) ln (min (count lines) (+ ln 14)))))))
    (catch _ "(source unavailable)")))

(defn- repo-display-name [root]
  (or (last (remove str/blank? (str/split (str (or root ".")) #"/"))) "workspace"))

(defn all-edges
  "Flatten per-file Tree-sitter call & import edges stored on `:wb.file/path` entities."
  [db]
  (vec (mapcat #(or (:wb.file/edges %) []) (pull-all db :wb.file/path))))

(defn- load-db-slice [db base-db cache-atom view-t vt latest-t]
  (let [ck [view-t vt latest-t]
        slices (or (get @cache-atom :db-slices) {})]
    (if-let [hit (get slices ck)]
      hit
      (let [facts (vec (sort-by #(or (:wb.fact/at %) 0) (pull-all db :wb.fact/id)))
            syms  (vec (sort-by (fn [s] [(:code.sym/file s) (or (:code.sym/line s) 0)])
                                (pull-all db :code.sym/key)))
            edges (all-edges db)
            diags (vec (sort-by (fn [d] [(:code.diag/file d) (or (:code.diag/line d) 0)])
                                (pull-all db :code.diag/key)))
            txs   (vec (reverse (sort-by #(or (:wb.tx/at %) 0) (pull-all db :wb.tx/id))))
            pending-ids (set (keep (fn [t]
                                     (when (= "pending-approval" (:wb.tx/status t))
                                       (let [tid (:wb.tx/id t)
                                             rv (try (review/view base-db tid) (catch _ nil))]
                                         (when (= :awaiting-approval (:status rv)) tid))))
                                   txs))
            val {:facts facts :syms syms :edges edges :diags diags :txs txs
                 :pending-ids pending-ids
                 :valid-points (valid-time-points base-db)
                 :sym-count (count syms)
                 :edge-count (count edges)
                 :file-count (count (distinct (map :code.sym/file syms)))
                 :fact-count (count facts)
                 :tx-count (count txs)}
            next-slices (if (>= (count slices) 12) {ck val} (assoc slices ck val))]
        (swap! cache-atom assoc :db-slices next-slices)
        val))))

(defn- load-transcript [wb cache-atom]
  (let [tr-txt (if-let [p (:transcript-path wb)]
                 (if (ec.io.files/exists? p) (ec.io.files/read p) @(:transcript-buf wb))
                 @(:transcript-buf wb))
        ck [(count tr-txt) (if (> (count tr-txt) 32) (subs tr-txt (- (count tr-txt) 32)) tr-txt)]
        hit (get @cache-atom :transcript)]
    (if (= ck (:key hit))
      (:val hit)
      (let [doc (book/document tr-txt)
            val {:cells (:cells doc) :results-by-id (parse-org-results tr-txt) :basis (:basis doc)}]
        (swap! cache-atom assoc :transcript {:key ck :val val})
        val))))

(defn- snapshot-workbench [wb ui-state cache-atom]
  (let [base-db (datom/db (:conn (:memory wb)))
        latest-t (datom/basis-t base-db)
        as-of-t (:as-of ui-state)
        db1 (if (and (int? as-of-t) (> as-of-t 0) (< as-of-t latest-t))
              (datom/as-of base-db as-of-t) base-db)
        vt (:valid-at ui-state)
        db (if (int? vt) (datom/valid-at db1 vt) db1)
        view-t (datom/basis-t db)
        sliced (load-db-slice db base-db cache-atom view-t vt latest-t)
        tr (load-transcript wb cache-atom)]
    (assoc sliced
           :latest-t latest-t :view-t view-t
           :time-travel? (and (int? as-of-t) (< as-of-t latest-t))
           :valid-at vt :layout (name (or (:layout (:memory wb)) :memory))
           :root (:root wb) :repo-name (repo-display-name (:root wb))
           :lsp-count (count (filter (fn [e] @(:alive? (second e))) (seq @(:lsp-pool wb))))
           :live-tx-ids (set (keys @(:tx-log wb)))
           :cells (:cells tr) :results-by-id (:results-by-id tr)
           :transcript-path (:transcript-path wb) :transcript-basis (:basis tr))))

(def ^:private wb-css
  (str ".wb{min-height:100vh;background:#0d1117;color:#e6edf3;font-family:system-ui,-apple-system,'Segoe UI',sans-serif;line-height:1.45}"
       ".wb-in{max-width:1180px;margin:0 auto;padding:24px 20px}"
       ".wb-row{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:10px}"
       ".wb-col{display:flex;flex-direction:column;gap:12px}"
       ".wb-card{padding:14px 16px;border-radius:12px;background:#161b22;border:1px solid #30363d}"
       ".wb-card.blocked{border-color:#9a3412}.wb-card.pending{border-color:#d97706}.wb-card.spec{border-color:#6d28d9}.wb-card.sel{border-color:#8b5cf6}"
       ".wb-metric{flex:1;min-width:155px;padding:15px 16px;border-radius:12px;background:#161b22;border:1px solid #30363d;cursor:pointer}"
       ".wb-metric-v{font-size:28px;font-weight:800;margin:4px 0 2px;color:#f0f6fc;font-variant-numeric:tabular-nums}"
       ".wb-mut{color:#8b949e;font-size:12px}.wb-mono{font-family:ui-monospace,monospace}"
       ".wb-badge{display:inline-block;padding:2px 8px;border-radius:999px;font-size:11px;font-weight:600;margin-right:6px;white-space:nowrap}"
       ".wb-btn{padding:6px 11px;border-radius:7px;border:1px solid #30363d;background:#161b22;color:#e6edf3;cursor:pointer;font-size:12px;font-weight:500}"
       ".wb-btn.act{border-color:#8b5cf6;background:#6d28d9;color:#fff;font-weight:700}"
       ".wb-btn.ok{border-color:#22c55e;background:#14532d;color:#fff;font-weight:600}"
       ".wb-btn.bad{border-color:#ef4444;background:#7f1d1d;color:#fff;font-weight:600}"
       ".wb-btn.pin{border-color:#8b5cf6;background:#4c1d95;color:#fff;font-weight:600}"
       ".wb-input{padding:7px 12px;border-radius:8px;border:1px solid #30363d;background:#161b22;color:#e6edf3;font-size:13px}"
       ".wb-file{border-radius:10px;border:1px solid #30363d;background:#161b22;overflow:hidden}"
       ".wb-file-hd{display:flex;justify-content:space-between;align-items:center;padding:9px 14px;background:#0d1117;cursor:pointer}"
       ".wb-syms{display:flex;flex-wrap:wrap;gap:6px;padding:10px 14px;border-top:1px solid #21262d}"
       ".wb-sym{padding:4px 9px;border-radius:6px;border:1px solid #30363d;background:#0d1117;color:#f0f6fc;cursor:pointer;font-size:12px;font-family:ui-monospace,monospace}"
       ".wb-sym.sel{border-color:#8b5cf6;background:#2e1065}"
       ".wb-pre{margin:0;padding:11px 12px;border-radius:8px;background:#0d1117;color:#e6edf3;overflow-x:auto;font-family:ui-monospace,monospace;font-size:12.5px;line-height:1.45}"
       ".wb-diff{margin-top:8px;border-radius:8px;overflow:hidden;border:1px solid #21262d;background:#0d1117;font-family:ui-monospace,monospace;font-size:12px}"
       ".wb-diff-hd{padding:5px 10px;background:#161b22;color:#79c0ff;border-bottom:1px solid #21262d;font-size:11.5px}"
       ".wb-dl{padding:1px 10px;white-space:pre;color:#c9d1d9}.wb-dl.add{background:#0f2e1d;color:#86efac}.wb-dl.del{background:#341418;color:#fca5a5}.wb-dl.hunk{background:#161b22;color:#8b949e}"
       ".wb-tbl{border-collapse:collapse;width:100%;font-size:13px}.wb-tbl th{padding:9px 12px;background:#0d1117;text-align:left;color:#8b949e}.wb-tbl td{padding:8px 12px;border-top:1px solid #21262d}"))

(defn- matches-filter? [q & parts]
  (if (str/blank? (or q ""))
    true
    (str/includes? (str/lower-case (str/join " " (map #(if (string? %) % (pr-str %)) parts)))
                   (str/lower-case q))))

(defn- badge [label bg fg]
  [:span {:class "wb-badge" :style (str "background:" bg ";color:" fg)} label])

(defn- lang-pill [lang]
  (case (str lang)
    "ts"      (badge "TS"   "#1e3a8a" "#93c5fd")
    "js"      (badge "JS"   "#713f12" "#fef08a")
    "python"  (badge "PY"   "#14532d" "#86efac")
    "rust"    (badge "RS"   "#7c2d12" "#fdba74")
    "go"      (badge "GO"   "#164e63" "#67e8f9")
    "json"    (badge "JSON" "#374151" "#e5e7eb")
    "enchant" (badge "EC"   "#4c1d95" "#ddd6fe")
    (badge (str/upper-case (str (or lang "txt"))) "#374151" "#e5e7eb")))

(defn- status-badge [status]
  (case (str status)
    "committed"        (badge "Verified & Applied" "#14532d" "#bbf7d0")
    "blocked"          (badge "Blocked · Auto-Rolled Back" "#7c2d12" "#fed7aa")
    "pending-approval" (badge "Awaiting Approval" "#78350f" "#fde68a")
    "rejected"         (badge "Rejected" "#450a0a" "#fca5a5")
    "speculated"       (badge "Speculated (What-If)" "#4c1d95" "#ddd6fe")
    "undone"           (badge "Undone" "#374151" "#d1d5db")
    "rolled-back"      (badge "Undone" "#374151" "#d1d5db")
    (badge (str status) "#374151" "#e5e7eb")))

(defn- metric-card [label value sub tab-kw accent]
  [:div {:class "wb-metric" :on-click [:wb/tab tab-kw] :style (str "border-top:3px solid " accent)}
   [:div {:class "wb-mut" :style "text-transform:uppercase;letter-spacing:0.06em;font-size:11px"} label]
   [:div {:class "wb-metric-v"} (str value)]
   [:div {:class "wb-mut"} sub]])

(defn- tab-btn [active-tab tab-kw label]
  [:button {:class (if (= active-tab tab-kw) "wb-btn act" "wb-btn")
            :on-click [:wb/tab tab-kw] :style "margin-right:4px"}
   label])

(defn- render-overview [snap]
  (let [blocked-n (count (filter #(= "blocked" (:wb.tx/status %)) (:txs snap)))
        pending-n (count (filter #(= "pending-approval" (:wb.tx/status %)) (:txs snap)))
        applied-n (count (filter #(= "committed" (:wb.tx/status %)) (:txs snap)))]
    [:div {:class "wb-col" :style "gap:18px"}
     [:div {:style "display:flex;flex-wrap:wrap;gap:12px"}
      (metric-card "Codebase" (:sym-count snap) (str (:file-count snap) " files · " (:edge-count snap) " graph edges") :code "#38bdf8")
      (metric-card "Safe Changes" applied-n (str blocked-n " blocked" (when (pos? pending-n) (str " · " pending-n " pending"))) :txs "#22c55e")
      (metric-card "Knowledge" (:fact-count snap) (str "Saved · Step " (:view-t snap)) :memory "#a78bfa")
      (metric-card "Audit Log" (count (:cells snap)) "Verified calculations" :transcript "#f59e0b")]
     [:div {:class "wb-card"}
      [:div {:style "font-weight:700;margin-bottom:10px;font-size:14px;color:#f0f6fc"} "Recent Activity"]
      (if (and (empty? (:txs snap)) (empty? (:facts snap)) (empty? (:cells snap)))
        [:div {:class "wb-mut"} "Waiting for agent activity..."]
        (into [:div {:class "wb-col" :style "gap:8px;font-size:13px"}]
              (concat
               (mapv (fn [tx]
                       [:div {} (status-badge (:wb.tx/status tx))
                        [:span {:style "font-weight:600;color:#f0f6fc"} (:wb.tx/label tx)]
                        [:span {:class "wb-mut wb-mono" :style "margin-left:8px"} (str/join ", " (or (:wb.tx/files tx) []))]])
                     (take 5 (:txs snap)))
               (mapv (fn [f]
                       [:div {} (badge "Fact" "#1e3a8a" "#bfdbfe")
                        [:span {:style "font-weight:600;color:#f0f6fc"} (str (:wb.fact/entity f) " · " (:wb.fact/attr f))]
                        [:span {:class "wb-mono" :style "color:#a5f3fc;margin-left:8px"}
                         (if (string? (:wb.fact/value f)) (:wb.fact/value f) (pr-str (:wb.fact/value f)))]])
                     (take 6 (reverse (:facts snap)))))))]]))

(defn- symbol-graph-context [snap sym]
  (let [sname (str (:code.sym/name sym))
        sfile (str (:code.sym/file sym))
        short-n (if (str/includes? sname ".") (last (str/split sname #"\.")) sname)
        edges (:edges snap)]
    {:callers (vec (take 8 (filter (fn [e]
                                     (and (= "calls" (:code.edge/kind e))
                                          (let [to (str (:code.edge/to e))]
                                            (or (= to sname) (= to short-n)
                                                (str/ends-with? to (str "." short-n))
                                                (str/ends-with? to (str "::" short-n))))))
                                   edges)))
     :callees (vec (take 10 (filter #(and (= "calls" (:code.edge/kind %))
                                          (= sfile (:code.edge/file %))
                                          (= sname (:code.edge/from %)))
                                    edges)))
     :pins (filterv (fn [f]
                      (let [ent (str (or (:wb.fact/entity f) ""))]
                        (or (= ent sname) (= ent sfile) (str/includes? ent short-n))))
                    (:facts snap))}))

(defn- render-code [wb snap q selected-key expanded-files pin-draft]
  (let [searching? (not (str/blank? (or q "")))
        syms (filterv #(matches-filter? q (:code.sym/file %) (:code.sym/name %) (:code.sym/kind %) (:code.sym/lang %)) (:syms snap))
        diags (filterv #(matches-filter? q (:code.diag/file %) (:code.diag/message %) (:code.diag/severity %)) (:diags snap))
        selected (when selected-key (first (filter #(= selected-key (:code.sym/key %)) syms)))
        grouped (group-by :code.sym/file syms)
        files (vec (sort (keys grouped)))
        open-set (or (when (and (not searching?) (nil? expanded-files) (seq files))
                       (if (<= (count files) 3) (set files) #{(first files)}))
                     expanded-files #{})
        shown-files (if searching? (vec (take 25 files)) files)]
    [:div {:class "wb-col"}
     (when (seq diags)
       [:div {:class "wb-card blocked" :style "background:#1c1215"}
        [:div {:style "font-weight:700;margin-bottom:8px;color:#fecaca"} (str "Compiler & LSP Diagnostics (" (count diags) ")")]
        (into [:div {:class "wb-col" :style "gap:6px;font-size:13px"}]
              (mapv (fn [d]
                      [:div {}
                       (badge (str/upper-case (or (:code.diag/severity d) "info"))
                              (if (= "error" (:code.diag/severity d)) "#991b1b" "#92400e") "#fff")
                       [:span {:class "wb-mono" :style "font-weight:600;color:#f0f6fc"} (str (:code.diag/file d) ":" (:code.diag/line d))]
                       [:span {:style "margin-left:8px;color:#fca5a5"} (:code.diag/message d)]])
                    diags))])
     (when selected
       (let [ctx (symbol-graph-context snap selected)
             sname (:code.sym/name selected)]
         [:div {:class "wb-card sel"}
          [:div {:class "wb-row" :style "margin-bottom:8px"}
           [:div {:style "font-size:13px"}
            (lang-pill (:code.sym/lang selected))
            (badge (or (:code.sym/kind selected) "symbol") "#312e81" "#e0e7ff")
            (when (= "tree-sitter" (:code.sym/source selected)) (badge "Tree-sitter" "#064e3b" "#6ee7b7"))
            [:span {:class "wb-mono" :style "font-weight:700;color:#f0f6fc"}
             (str (:code.sym/file selected) " · " sname " (line " (:code.sym/line selected) ")")]]
           [:button {:class "wb-btn" :on-click [:wb/select-sym nil]} "Close"]]
          (when (or (seq (:callers ctx)) (seq (:callees ctx)))
            [:div {:class "wb-mut" :style "display:flex;flex-wrap:wrap;gap:12px;margin-bottom:8px"}
             (when (seq (:callers ctx))
               [:div {} [:span {:style "font-weight:600;color:#38bdf8;margin-right:6px"} "← Callers:"]
                [:span {:class "wb-mono" :style "color:#c9d1d9"}
                 (str/join ", " (map #(str (:code.edge/from %) " (" (:code.edge/file %) ":" (:code.edge/line %) ")") (:callers ctx)))]])
             (when (seq (:callees ctx))
               [:div {} [:span {:style "font-weight:600;color:#a78bfa;margin-right:6px"} "→ Calls:"]
                [:span {:class "wb-mono" :style "color:#c9d1d9"} (str/join ", " (map :code.edge/to (:callees ctx)))]])])
          (when (seq (:pins ctx))
            (into [:div {:class "wb-col" :style "gap:4px;margin-bottom:8px;padding:8px 10px;border-radius:8px;background:#1b1528;border-left:3px solid #a78bfa;font-size:12px"}]
                  (mapv (fn [p]
                          [:div {}
                           (badge (if (some #(= "human-pin" %) (or (:wb.fact/tags p) [])) "Human Pin" "Lesson") "#4c1d95" "#ede9fe")
                           [:span {:style "color:#f0f6fc"} (str (:wb.fact/value p))]])
                        (:pins ctx))))
          [:pre {:class "wb-pre"} (read-symbol-snippet (:root wb) selected)]
          [:div {:style "display:flex;gap:8px;margin-top:10px;align-items:center"}
           [:input {:type "text" :class "wb-input" :style "flex:1;background:#0d1117;font-size:12.5px"
                    :value (or pin-draft "")
                    :placeholder (str "Pin a human guardrail on " sname " (whispered to agent on inspect)...")
                    :on-input [:wb/pin-draft] :on-keydown.enter [:wb/pin-submit sname]}]
           [:button {:class "wb-btn pin" :on-click [:wb/pin-submit sname]} "Pin Guardrail"]]]))
     (if (empty? files)
       [:div {:class "wb-mut" :style "padding:16px"} "No mapped symbols match filter."]
       (into [:div {:class "wb-col" :style "gap:8px"}]
             (conj
              (mapv (fn [f]
                      (let [fsyms (get grouped f)
                            open? (or searching? (contains? open-set f))
                            visible-syms (if open? (vec (take 60 fsyms)) [])]
                        [:div {:class "wb-file"}
                         [:div {:class "wb-file-hd" :on-click [:wb/toggle-file f]}
                          [:div {}
                           [:span {:class "wb-mut" :style "margin-right:8px"} (if open? "▼" "▶")]
                           (lang-pill (:code.sym/lang (first fsyms)))
                           [:span {:class "wb-mono" :style "font-weight:700;font-size:13px;color:#79c0ff"} f]]
                          [:span {:class "wb-mut"} (str (count fsyms) " symbol(s)")]]
                         (when open?
                           (into [:div {:class "wb-syms"}]
                                 (conj
                                  (mapv (fn [s]
                                          (let [k (:code.sym/key s)]
                                            [:button {:class (if (= k selected-key) "wb-sym sel" "wb-sym")
                                                      :on-click [:wb/select-sym k]}
                                             (str (:code.sym/name s) " ")
                                             [:span {:class "wb-mut"} (str ":" (:code.sym/line s))]]))
                                        visible-syms)
                                  (when (> (count fsyms) (count visible-syms))
                                    [:span {:class "wb-mut" :style "padding:4px 6px"}
                                     (str "+" (- (count fsyms) (count visible-syms)) " more — use search box")]))))]))
                    shown-files)
              (when (> (count files) (count shown-files))
                [:div {:class "wb-mut"} (str "Showing " (count shown-files) " of " (count files) " matching files.")]))))]))

(defn- render-diff-block [diff-entry]
  [:div {:class "wb-diff"}
   [:div {:class "wb-diff-hd"} (:file diff-entry)]
   (into [:div {:style "padding:6px 0;overflow-x:auto"}]
         (mapv (fn [ln]
                 (let [s (str ln)
                       cls (cond (str/starts-with? s "+ ") "wb-dl add"
                                 (str/starts-with? s "- ") "wb-dl del"
                                 (str/starts-with? s "@@") "wb-dl hunk"
                                 :else "wb-dl")]
                   [:div {:class cls} s]))
               (or (:lines diff-entry) [])))])

(defn- render-txs [snap q]
  (let [txs (filterv #(matches-filter? q (:wb.tx/id %) (:wb.tx/label %) (:wb.tx/files %) (:wb.tx/status %)) (:txs snap))]
    [:div {:class "wb-col"}
     (if (empty? txs)
       [:div {:class "wb-mut" :style "padding:16px"} "No changes recorded yet."]
       (into [:div {:class "wb-col"}]
             (mapv (fn [t]
                     (let [tid (:wb.tx/id t) st (:wb.tx/status t)
                           undoable? (and (= "committed" st) (contains? (:live-tx-ids snap) tid))
                           approvable? (and (= "pending-approval" st) (contains? (:pending-ids snap) tid))
                           cls (case st "blocked" "wb-card blocked" "pending-approval" "wb-card pending" "speculated" "wb-card spec" "wb-card")]
                       [:div {:class cls}
                        [:div {:class "wb-row"}
                         [:div {}
                          [:div {:style "margin-bottom:4px"}
                           (status-badge st)
                           [:span {:style "font-weight:700;font-size:14px;color:#f0f6fc"} (:wb.tx/label t)]]
                          [:div {:class "wb-mut wb-mono"}
                           (str (str/join ", " (or (:wb.tx/files t) []))
                                (when-let [vc (:wb.tx/verify-cmd t)] (str " · gate: " vc)))]]
                         (cond
                           approvable?
                           [:div {:style "display:flex;gap:8px"}
                            [:button {:class "wb-btn ok" :on-click [:wb/approve-tx tid]} "Approve & Apply"]
                            [:button {:class "wb-btn bad" :on-click [:wb/reject-tx tid]} "Reject"]]
                           undoable?
                           [:button {:class "wb-btn bad" :on-click [:wb/undo-tx tid]} "Undo Change"]
                           :else
                           [:span {:class "wb-mut"}
                            (case st "blocked" "Working tree untouched" "rejected" "Rejected · tree untouched"
                                  "speculated" "Evaluated & rolled back" ("undone" "rolled-back") "Reverted bit-for-bit" "Archived")])]
                        (when (and (contains? #{"blocked" "speculated"} st) (seq (:wb.tx/verify-out t)))
                          [:pre {:class "wb-pre" :style (str "margin-top:10px;white-space:pre-wrap;background:#1c1215;border-left:3px solid "
                                                             (if (= "speculated" st) "#8b5cf6;color:#ddd6fe" "#f97316;color:#fed7aa"))}
                           (:wb.tx/verify-out t)])
                        (when (seq (:wb.tx/diff t))
                          (into [:div {}] (mapv render-diff-block (:wb.tx/diff t))))]))
                   txs)))]))

(defn- render-memory [snap q]
  (let [facts (filterv #(matches-filter? q (:wb.fact/entity %) (:wb.fact/attr %) (:wb.fact/value %) (:wb.fact/tags %) (:wb.fact/source %)) (:facts snap))
        vpts (:valid-points snap) cur-vt (:valid-at snap)]
    [:div {:class "wb-col"}
     (when (seq vpts)
       [:div {:class "wb-card" :style "display:flex;align-items:center;flex-wrap:wrap;gap:6px;padding:10px 14px"}
        [:span {:class "wb-mut" :style "font-weight:600;margin-right:4px"} "Effective Date:"]
        [:button {:class (if (nil? cur-vt) "wb-btn act" "wb-btn") :on-click [:wb/valid-at nil]} "Latest"]
        (into [:span {:style "display:inline-flex;gap:6px;flex-wrap:wrap"}]
              (mapv (fn [vp]
                      [:button {:class (if (= cur-vt vp) "wb-btn act wb-mono" "wb-btn wb-mono")
                                :on-click [:wb/valid-at vp]}
                       (format-date-ms vp)])
                    vpts))])
     [:div {:class "wb-card" :style "padding:0;overflow-x:auto"}
      [:table {:class "wb-tbl"}
       [:thead [:tr [:th "Topic"] [:th "Field"] [:th "Value"] [:th "Tags"] [:th "Source"]]]
       (into [:tbody]
             (if (empty? facts)
               [[:tr [:td {:colspan "5" :class "wb-mut"} "No saved knowledge at this point in time."]]]
               (mapv (fn [f]
                       [:tr
                        [:td {:style "font-weight:600;color:#f0f6fc"} (:wb.fact/entity f)]
                        [:td {:style "color:#79c0ff"} (:wb.fact/attr f)]
                        [:td {:class "wb-mono" :style "color:#a5f3fc"}
                         (if (string? (:wb.fact/value f)) (:wb.fact/value f) (pr-str (:wb.fact/value f)))]
                        [:td {:style "color:#c9d1d9"} (str/join ", " (or (:wb.fact/tags f) []))]
                        [:td {:class "wb-mut"} (:wb.fact/source f)]])
                     facts)))]]]))

(defn- render-transcript [snap q expanded-cells]
  (let [res-map (:results-by-id snap)
        cells (filterv (fn [c] (let [cid (or (:explicit-id c) (:id c))]
                                 (matches-filter? q cid (:code c) (get res-map cid))))
                       (:cells snap))]
    [:div {:class "wb-col" :style "gap:10px"}
     (if (empty? cells)
       [:div {:class "wb-mut" :style "padding:14px"} "No scratchpad calculations recorded yet."]
       (into [:div {:class "wb-col" :style "gap:10px"}]
             (mapv (fn [c]
                     (let [cid (or (:explicit-id c) (:id c))
                           out (or (get res-map cid) "(no output)")
                           open? (contains? expanded-cells cid)]
                       [:div {:class "wb-card"}
                        [:div {:class "wb-row" :style "margin-bottom:8px"}
                         [:div {} (badge (str "Step " cid) "#4c1d95" "#ede9fe") [:span {:class "wb-mut"} "Verified result"]]
                         [:button {:class "wb-btn" :on-click [:wb/toggle-formula cid]} (if open? "Hide formula" "Show formula")]]
                        [:pre {:class "wb-pre" :style "background:#0b192c;border-left:3px solid #38bdf8;color:#e0f2fe;white-space:pre-wrap"} out]
                        (when open? [:pre {:class "wb-pre" :style "margin-top:8px;color:#9ca3af;white-space:pre-wrap"} (:code c)])]))
                   (reverse cells))))]))

(defn- render-view [wb ui-state cache-atom]
  (let [snap (snapshot-workbench wb ui-state cache-atom)
        tab (or (:tab ui-state) :overview)
        q (or (:filter ui-state) "")
        notice (:notice ui-state)
        engine? (boolean (:show-engine ui-state))]
    [:div {:class "wb"}
     [:style wb-css]
     [:div {:class "wb-in"}
      [:div {:class "wb-row" :style "margin-bottom:16px"}
       [:div {}
        [:div {:style "font-size:21px;font-weight:800;letter-spacing:-0.02em;color:#f0f6fc"}
         (str "✦ " (:repo-name snap) " Workbench")]
        [:div {:class "wb-mut" :style "margin-top:2px"}
         (str "Saved · Step " (:view-t snap)
              (when (:time-travel? snap) (str " (Time-Travel · latest is Step " (:latest-t snap) ")"))
              (when (:valid-at snap) (str " · Effective " (format-date-ms (:valid-at snap)))))]]
       [:div {:style "display:flex;align-items:center;gap:6px;flex-wrap:wrap"}
        [:button {:class "wb-btn" :on-click [:wb/time-step -1]} "◀ Earlier"]
        [:button {:class "wb-btn" :on-click [:wb/time-live]
                  :style (if (:time-travel? snap) "border-color:#f59e0b;color:#fde68a;font-weight:600" "border-color:#10b981;color:#6ee7b7;font-weight:600")}
         (if (:time-travel? snap) (str "Jump to Now (Step " (:latest-t snap) ")") "● Live")]
        [:button {:class "wb-btn" :on-click [:wb/time-step 1]} "Later ▶"]
        [:button {:class "wb-btn" :on-click [:wb/toggle-engine]} (if engine? "✕ Engine" "⚙ Engine")]]]
      (when engine?
        [:div {:class "wb-card wb-mono wb-mut" :style "margin-bottom:14px;padding:10px 14px"}
         (str "root=" (:root snap) " · store=ECR2:" (:layout snap)
              " · basis_t=" (:view-t snap) "/" (:latest-t snap)
              " · warm_lsp=" (:lsp-count snap)
              " · notebook=" (or (:transcript-path snap) "(in-memory)"))])
      (when (seq notice)
        [:div {:class "wb-card" :style "margin-bottom:14px;padding:9px 12px;background:#0c2d48;border-color:#38bdf8;color:#e0f2fe;font-size:13px"} notice])
      [:div {:class "wb-row" :style "margin-bottom:18px"}
       [:div {:style "display:flex;flex-wrap:wrap;gap:2px"}
        (tab-btn tab :overview   "Overview")
        (tab-btn tab :code       (str "Codebase (" (:sym-count snap) ")"))
        (tab-btn tab :txs        (str "Changes (" (:tx-count snap) ")"))
        (tab-btn tab :memory     (str "Knowledge (" (:fact-count snap) ")"))
        (tab-btn tab :transcript (str "Audit Log (" (count (:cells snap)) ")"))]
       [:input {:type "text" :class "wb-input" :style "min-width:250px" :value q
                :placeholder "Search files, symbols, changes, facts..." :on-input [:wb/filter]}]]
      (case tab
        :code       (render-code wb snap q (:selected-sym ui-state) (:expanded-files ui-state) (:pin-draft ui-state))
        :txs        (render-txs snap q)
        :memory     (render-memory snap q)
        :transcript (render-transcript snap q (or (:expanded-cells ui-state) #{}))
        (render-overview snap))]]))

(defn start!
  "Launch (or return existing) live `ui.render.portable` Web server for `wb`.
   `actions` may be a callback map `{:undo :approve :reject :pin}` or legacy `undo-fn`."
  [wb actions opts]
  (if-let [existing @(:view-handle wb)]
    existing
    (let [cbs (if (map? actions) actions {:undo actions})
          {:keys [undo approve reject pin]} cbs
          host (or (:host opts) "127.0.0.1")
          port (if (int? (:port opts)) (:port opts) 0)
          state-atom (atom {:tab :overview :filter "" :as-of nil :valid-at nil
                            :selected-sym nil :expanded-cells #{} :expanded-files nil
                            :pin-draft "" :show-engine false :notice nil :tick 0})
          cache-atom (atom {})
          on-event
          (fn [st ev]
            (case (first ev)
              :wb/tab           (assoc st :tab (second ev) :notice nil)
              :wb/filter        (assoc st :filter (str (or (second ev) "")))
              :wb/select-sym    (assoc st :selected-sym (second ev) :pin-draft "")
              :wb/pin-draft     (assoc st :pin-draft (str (or (second ev) "")))
              :wb/pin-submit    (let [ent (second ev) note (str/trim (or (:pin-draft st) ""))]
                                  (if (and pin (seq note))
                                    (let [r (pin ent note)]
                                      (assoc st :pin-draft "" :notice (if (:ok r) (str "Pinned guardrail on " ent ".") (str "Pin failed: " (:error r)))))
                                    st))
              :wb/toggle-file   (let [f (second ev)]
                                  (update st :expanded-files #(let [c (or % #{})] (if (contains? c f) (disj c f) (conj c f)))))
              :wb/valid-at      (assoc st :valid-at (second ev) :notice nil)
              :wb/toggle-engine (update st :show-engine not)
              :wb/toggle-formula (let [cid (second ev)]
                                   (update st :expanded-cells #(if (contains? (or % #{}) cid) (disj % cid) (conj (or % #{}) cid))))
              :wb/refresh       (update st :tick inc)
              :wb/time-live     (assoc st :as-of nil :valid-at nil :notice nil)
              :wb/time-step     (let [latest (datom/basis-t (datom/db (:conn (:memory wb))))
                                      nxt (max 1 (min latest (+ (or (:as-of st) latest) (second ev))))]
                                  (assoc st :as-of (if (= nxt latest) nil nxt) :notice nil))
              :wb/approve-tx    (let [tid (second ev) r (when approve (approve tid))]
                                  (assoc st :notice (if (:ok r) (str "Approved & applied " tid ".") (str "Approval failed: " (or (:verify_out r) (:error r))))))
              :wb/reject-tx     (let [tid (second ev) r (when reject (reject tid))]
                                  (assoc st :notice (if (:ok r) (str "Rejected " tid " (tree untouched).") (str "Reject failed: " (:error r)))))
              :wb/undo-tx       (let [tid (second ev) r (when undo (undo tid))]
                                  (assoc st :notice (if (:ok r) (str "Reverted " tid " bit-for-bit.") (str "Undo refused: " (:error r)))))
              st))
          session (live/create-session
                   {:id (keyword (str "wb-view-" (ec.sys/unique-id)))
                    :title (or (:title opts) (str (repo-display-name (:root wb)) " Workbench"))
                    :state-atom state-atom :target :web :theme :loom :color-mode :dark
                    :view (fn [st] (render-view wb st cache-atom))
                    :on-event on-event})
          web (portable/start-web!
               session
               (cond-> {:host host :port port :web-clicks :offered :web-inputs true}
                 (seq (:allow-logins opts)) (assoc :allow-logins (:allow-logins opts))))
          handle {:web web :session session :state state-atom :host host :port (:port web) :url (:url web)}]
      (reset! (:view-handle wb) handle)
      handle)))

(defn notify! [wb]
  (when-let [h @(:view-handle wb)] ((:notify! (:session h)))))

(defn stop! [wb]
  (when-let [h @(:view-handle wb)]
    (portable/stop-web! (:web h))
    (reset! (:view-handle wb) nil))
  :ok)

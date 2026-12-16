;; dev.mcp.workbench.view — Live Browser Workbench UI (Enchant Design System).
;;
;; Speaks Enchant's native OKLCH design language (`ui.style.systems` / `ui.style.color`)
;; automatically injected by `ui.render.portable`: every surface, ink, line, radius,
;; font ramp, and WCAG-proved semantic paint adapts live across Enchant's 4 design
;; systems (`UI`, `Ledger`, `Reactor`, `Pebble`) and both Light & Dark modes.

(ns ^:native dev.mcp.workbench.view
  "Human-first live browser Workbench UI built on Enchant's OKLCH design system."
  (:require [clojure.string :as str]
            [datom :as datom]
            [dev.notebook :as book]
            [dev.review :as review]
            [dev.source.change :as ch]
            [ui.render.portable :as portable]
            [ui.render.session :as live]))

;; ── Human Date & Org Result Formatting ──────────────────────────────────────

(defn format-date-ms
  "Convert Unix epoch milliseconds to a human-readable YYYY-MM-DD UTC date string."
  [ms]
  (if-not (int? ms)
    (str ms)
    (let [days (quot ms 86400000)
          z    (+ days 719468)
          era  (quot (if (>= z 0) z (- z 146096)) 146097)
          doe  (- z (* era 146097))
          yoe  (quot (+ (- doe (quot doe 1460)) (quot doe 36524) (- (quot doe 146096))) 365)
          y    (+ yoe (* era 400))
          doy  (- doe (+ (* 365 yoe) (quot yoe 4) (- (quot yoe 100))))
          mp   (quot (+ (* 5 doy) 2) 153)
          d    (+ (- doy (quot (+ (* 153 mp) 2) 5)) 1)
          m    (if (< mp 10) (+ mp 3) (- mp 9))
          yr   (if (<= m 2) (inc y) y)
          pad2 (fn [n] (if (< n 10) (str "0" n) (str n)))]
      (str yr "-" (pad2 m) "-" (pad2 d)))))

(defn- parse-org-results [org-text]
  (let [lines (str/split-lines (or org-text ""))]
    (loop [i 0 res {}]
      (if (>= i (count lines))
        res
        (let [ln (nth lines i)]
          (if-let [[_ cid] (re-matches #"^\s*#\+RESULTS:\s*(\S+)\s*$" ln)]
            (let [[out next-i]
                  (loop [j (inc i) acc []]
                    (if (>= j (count lines))
                      [(str/join "\n" acc) j]
                      (let [l (nth lines j)]
                        (if (str/starts-with? l ": ")
                          (recur (inc j) (conj acc (subs l 2)))
                          [(str/join "\n" acc) j]))))]
              (recur next-i (assoc res cid out)))
            (recur (inc i) res)))))))

(defn pull-all [db attr]
  (let [eids (mapv first (datom/q [:find '?e :where ['?e attr '_]] db))]
    (if (seq eids) (datom/pull-many db '[*] eids) [])))

(defn all-edges
  "Flatten per-file Tree-sitter call & import edges stored on `:wb.file/path` entities."
  [db]
  (vec (mapcat #(or (:wb.file/edges %) []) (pull-all db :wb.file/path))))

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

;; ── Enchant-Native OKLCH Design System Stylesheet ───────────────────────────
;; Uses ONLY Enchant's formally contrast-proved custom properties (`--s-*`,
;; `--i-*`, `--l-*`, `--p-*`, `--r-*`, `--f-*`, `--t-*`, `--d-*`, `--m-*`).
;; Note: never put inline `:style` on `[:span]` (normalized by `ui.render.web`);
;; always style spans via classes below.

(def ^:private wb-css
  (str
   ".wb,.wb *{box-sizing:border-box}"
   ".wb{min-height:100vh;background:var(--s-base);color:var(--i-text);font:var(--t-body);-webkit-font-smoothing:antialiased}"
   ".wb-in{max-width:1180px;margin:0 auto;padding:28px 28px 56px}"
   ;; Header & Brand
   ".wb-hd{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:14px;padding-bottom:18px;margin-bottom:20px;border-bottom:1px solid var(--l-subtle)}"
   ".wb-brand{display:flex;align-items:center;gap:11px}"
   ".wb-mark{width:34px;height:34px;border-radius:var(--r-control);background:var(--p-accent-soft-bg);border:1px solid var(--p-accent-soft-ln);color:var(--p-accent-soft-fg);display:flex;align-items:center;justify-content:center;font-size:17px;flex:none}"
   ".wb-title-row{display:flex;align-items:baseline;gap:9px;flex-wrap:wrap}"
   ".wb-title{font:var(--t-title);letter-spacing:var(--tr-title);color:var(--i-text);margin:0}"
   ".wb-sub{font:var(--t-label);letter-spacing:var(--tr-label);text-transform:var(--tc-label);color:var(--i-text-3)}"
   ".wb-meta{display:flex;align-items:center;gap:8px;margin-top:3px;font-size:12px;color:var(--i-text-3);font-variant-numeric:tabular-nums}"
   ".wb-dot{display:inline-block;width:7px;height:7px;border-radius:999px;flex:none}"
   ".wb-dot-ok{background:var(--p-success-solid-bg)}.wb-dot-warn{background:var(--p-warning-solid-bg)}.wb-dot-acc{background:var(--p-accent-solid-bg)}.wb-dot-bad{background:var(--p-danger-solid-bg)}"
   ;; Controls & Segmented Groups
   ".wb-controls{display:flex;align-items:center;gap:10px;flex-wrap:wrap}"
   ".wb-seg{display:inline-flex;align-items:center;background:var(--s-sunken);border:1px solid var(--l-subtle);border-radius:var(--r-control);padding:3px;gap:2px}"
   ".wb-seg-btn{appearance:none;border:0;background:transparent;color:var(--i-text-2);font:var(--t-small);font-weight:500;padding:5px 9px;border-radius:calc(var(--r-control) - 2px);cursor:pointer;white-space:nowrap;transition:background var(--m-fast) var(--m-ease),color var(--m-fast) var(--m-ease)}"
   ".wb-seg-btn:hover{background:var(--s-hover);color:var(--i-text)}"
   ".wb-seg-btn.on{background:var(--s-raised);color:var(--i-text);font-weight:600;box-shadow:var(--d-1)}"
   ".wb-seg-btn.live{color:var(--p-success-plain-fg);font-weight:600}"
   ".wb-seg-btn.past{background:var(--p-warning-soft-bg);color:var(--p-warning-soft-fg);font-weight:600}"
   ;; Navigation + Search Toolbar
   ".wb-toolbar{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:12px;padding-bottom:12px;margin-bottom:20px;border-bottom:1px solid var(--l-subtle)}"
   ".wb-tabs{display:flex;align-items:center;gap:4px;flex-wrap:wrap}"
   ".wb-tab{appearance:none;display:inline-flex;align-items:center;gap:7px;border:1px solid transparent;background:transparent;color:var(--i-text-2);font:var(--t-small);font-weight:500;padding:7px 12px;border-radius:var(--r-control);cursor:pointer;white-space:nowrap;transition:background var(--m-fast) var(--m-ease),color var(--m-fast) var(--m-ease),border-color var(--m-fast) var(--m-ease)}"
   ".wb-tab:hover{background:var(--s-hover);color:var(--i-text)}"
   ".wb-tab.on{background:var(--p-accent-soft-bg);border-color:var(--p-accent-soft-ln);color:var(--p-accent-soft-fg);font-weight:600}"
   ".wb-count{display:inline-block;padding:1px 6px;border-radius:var(--r-pill);background:var(--s-inset);color:var(--i-text-3);font:600 11px/1.4 var(--f-data);font-variant-numeric:tabular-nums}"
   ".wb-tab.on .wb-count{background:color-mix(in oklch,var(--p-accent-solid-bg) 18%,transparent);color:var(--p-accent-soft-fg)}"
   ".wb-input{appearance:none;padding:7px 12px;border-radius:var(--r-control);border:1px solid var(--l-normal);background:var(--s-field);color:var(--i-text);font:var(--t-small);width:270px;max-width:100%;transition:border-color var(--m-fast) var(--m-ease),box-shadow var(--m-fast) var(--m-ease)}"
   ".wb-input::placeholder{color:var(--i-text-3)}"
   ".wb-input:focus{outline:none;border-color:var(--i-accent);box-shadow:0 0 0 2px color-mix(in oklch,var(--i-accent) 22%,transparent)}"
   ;; Generic Buttons
   ".wb-btn{appearance:none;display:inline-flex;align-items:center;gap:6px;padding:7px 12px;border-radius:var(--r-control);border:1px solid var(--l-normal);background:var(--s-surface);color:var(--i-text);font:var(--t-small);font-weight:500;cursor:pointer;white-space:nowrap;transition:background var(--m-fast) var(--m-ease),border-color var(--m-fast) var(--m-ease)}"
   ".wb-btn:hover{background:var(--s-hover);border-color:var(--l-strong)}"
   ".wb-btn-acc{background:var(--p-accent-solid-bg);border-color:var(--p-accent-solid-ln);color:var(--p-accent-solid-fg);font-weight:600}"
   ".wb-btn-acc:hover{background:var(--p-accent-solid-bg-h);border-color:var(--p-accent-solid-ln)}"
   ".wb-btn-ok{background:var(--p-success-solid-bg);border-color:var(--p-success-solid-ln);color:var(--p-success-solid-fg);font-weight:600}"
   ".wb-btn-ok:hover{background:var(--p-success-solid-bg-h);border-color:var(--p-success-solid-ln)}"
   ".wb-btn-bad{background:var(--p-danger-soft-bg);border-color:var(--p-danger-soft-ln);color:var(--p-danger-soft-fg);font-weight:600}"
   ".wb-btn-bad:hover{background:var(--p-danger-soft-bg-h)}"
   ".wb-btn-warn{background:var(--p-warning-soft-bg);border-color:var(--p-warning-soft-ln);color:var(--p-warning-soft-fg);font-weight:600}"
   ".wb-btn-warn:hover{background:var(--p-warning-soft-bg-h)}"
   ;; Semantic Pills (WCAG-proved via Enchant OKLCH paints!)
   ".wb-pill{display:inline-flex;align-items:center;gap:5px;padding:2px 8px;border-radius:var(--r-pill);font:600 11px/1.45 var(--f-ui);letter-spacing:0.01em;white-space:nowrap;border:1px solid transparent;flex:none}"
   ".wb-pill-ok{background:var(--p-success-soft-bg);color:var(--p-success-soft-fg);border-color:var(--p-success-soft-ln)}"
   ".wb-pill-warn{background:var(--p-warning-soft-bg);color:var(--p-warning-soft-fg);border-color:var(--p-warning-soft-ln)}"
   ".wb-pill-bad{background:var(--p-danger-soft-bg);color:var(--p-danger-soft-fg);border-color:var(--p-danger-soft-ln)}"
   ".wb-pill-acc{background:var(--p-accent-soft-bg);color:var(--p-accent-soft-fg);border-color:var(--p-accent-soft-ln)}"
   ".wb-pill-info{background:var(--p-info-soft-bg);color:var(--p-info-soft-fg);border-color:var(--p-info-soft-ln)}"
   ".wb-pill-mut{background:var(--p-neutral-soft-bg);color:var(--p-neutral-soft-fg);border-color:var(--p-neutral-soft-ln)}"
   ;; Layout Primitives & Cards
   ".wb-col{display:flex;flex-direction:column;gap:14px}"
   ".wb-row{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:10px}"
   ".wb-inline{display:flex;align-items:center;gap:8px;flex-wrap:wrap}"
   ".wb-card{padding:16px 18px;border-radius:var(--r-surface);background:var(--s-surface);border:1px solid var(--l-subtle);box-shadow:var(--d-1)}"
   ".wb-card-raised{background:var(--s-raised);border-color:var(--l-accent);box-shadow:var(--d-2)}"
   ".wb-card-pending{border-left:3px solid var(--p-warning-solid-bg)}"
   ".wb-card-blocked{border-left:3px solid var(--p-danger-solid-bg)}"
   ".wb-card-spec{border-left:3px solid var(--p-accent-solid-bg)}"
   ".wb-card-ok{border-left:3px solid var(--p-success-solid-bg)}"
   ".wb-card-hd{font:var(--t-heading);color:var(--i-text);margin:0 0 12px;display:flex;align-items:center;justify-content:space-between;gap:8px}"
   ".wb-mut{color:var(--i-text-3);font-size:12.5px}.wb-text2{color:var(--i-text-2);font-size:13px}.wb-mono{font-family:var(--f-data);font-size:12.5px}"
   ".wb-strong{font-weight:600;color:var(--i-text)}"
   ".wb-file-chip{display:inline-block;padding:1px 7px;border-radius:var(--r-control);background:var(--s-sunken);border:1px solid var(--l-subtle);font-family:var(--f-data);font-size:11.5px;color:var(--i-text-2)}"
   ;; Attention Banner & Engine Strip
   ".wb-banner{display:flex;justify-content:space-between;align-items:center;gap:14px;padding:11px 16px;border-radius:var(--r-surface);background:var(--p-warning-soft-bg);border:1px solid var(--p-warning-soft-ln);color:var(--p-warning-soft-fg)}"
   ".wb-banner-msg{flex:1;min-width:0;display:flex;align-items:center;gap:8px;flex-wrap:wrap;font-size:13.5px}"
   ".wb-notice{padding:11px 15px;border-radius:var(--r-surface);background:var(--p-info-soft-bg);border:1px solid var(--p-info-soft-ln);color:var(--p-info-soft-fg);font-size:13px;margin-bottom:16px}"
   ".wb-engine{padding:10px 14px;border-radius:var(--r-control);background:var(--s-sunken);border:1px solid var(--l-subtle);color:var(--i-text-2);font:var(--t-data);font-size:12px;margin-bottom:16px;overflow-x:auto}"
   ;; Overview KPIs & 2-Column Activity Split
   ".wb-kpis{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:14px}"
   ".wb-kpi{padding:16px 18px;border-radius:var(--r-surface);background:var(--s-surface);border:1px solid var(--l-subtle);box-shadow:var(--d-1);cursor:pointer;transition:border-color var(--m-fast) var(--m-ease),transform var(--m-fast) var(--m-ease)}"
   ".wb-kpi:hover{border-color:var(--l-accent);transform:translateY(-1px)}"
   ".wb-kpi-lbl{display:flex;align-items:center;gap:7px;font:var(--t-label);letter-spacing:var(--tr-label);text-transform:var(--tc-label);color:var(--i-text-3)}"
   ".wb-kpi-val{font-family:var(--f-display,var(--f-ui,inherit));font-size:30px;font-weight:700;line-height:1.15;letter-spacing:-0.02em;color:var(--i-text);margin:8px 0 4px;font-variant-numeric:tabular-nums}"
   ".wb-kpi-sub{font-size:12px;color:var(--i-text-2)}"
   ".wb-split{display:grid;grid-template-columns:1.15fr 1fr;gap:16px;align-items:start}"
   ".wb-feed{display:flex;flex-direction:column}"
   ".wb-feed-row{display:flex;flex-direction:column;gap:5px;padding:11px 0;border-bottom:1px solid var(--l-subtle)}"
   ".wb-feed-row:first-child{padding-top:2px}.wb-feed-row:last-child{border-bottom:0;padding-bottom:2px}"
   ".wb-feed-val{font-size:13px;color:var(--i-text-2);line-height:1.45;word-break:break-word}"
   ;; Codebase Explorer & Inspector
   ".wb-file{border-radius:var(--r-surface);border:1px solid var(--l-subtle);background:var(--s-surface);overflow:hidden}"
   ".wb-file-hd{display:flex;justify-content:space-between;align-items:center;gap:10px;padding:10px 14px;cursor:pointer;transition:background var(--m-fast) var(--m-ease)}"
   ".wb-file-hd:hover{background:var(--s-hover)}"
   ".wb-file-path{font-family:var(--f-data);font-size:13px;font-weight:600;color:var(--i-text)}"
   ".wb-syms{display:flex;flex-wrap:wrap;gap:6px;padding:12px 14px;border-top:1px solid var(--l-subtle);background:var(--s-inset)}"
   ".wb-sym{appearance:none;display:inline-flex;align-items:center;gap:5px;padding:5px 10px;border-radius:var(--r-control);border:1px solid var(--l-subtle);background:var(--s-surface);color:var(--i-text);cursor:pointer;font-family:var(--f-data);font-size:12px;transition:border-color var(--m-fast) var(--m-ease),background var(--m-fast) var(--m-ease)}"
   ".wb-sym:hover{border-color:var(--l-strong);background:var(--s-hover)}"
   ".wb-sym.sel{background:var(--p-accent-soft-bg);border-color:var(--p-accent-solid-bg);color:var(--p-accent-soft-fg);font-weight:600}"
   ".wb-sym-ln{color:var(--i-text-3);font-size:11px}"
   ".wb-graph{display:flex;flex-direction:column;gap:6px;margin:10px 0;padding:10px 12px;border-radius:var(--r-control);background:var(--s-sunken);border:1px solid var(--l-subtle);font-size:12.5px}"
   ".wb-graph-row{display:flex;align-items:baseline;gap:8px;flex-wrap:wrap}"
   ".wb-graph-k{font-weight:600;font-size:11.5px;min-width:74px;color:var(--i-text-3);text-transform:uppercase;letter-spacing:0.06em}"
   ".wb-pin-box{display:flex;flex-direction:column;gap:6px;margin:10px 0;padding:10px 12px;border-radius:var(--r-control);background:var(--p-accent-soft-bg);border:1px solid var(--p-accent-soft-ln);color:var(--p-accent-soft-fg);font-size:12.5px}"
   ".wb-pin-form{display:flex;gap:8px;margin-top:12px;align-items:center;flex-wrap:wrap}"
   ".wb-pin-form .wb-input{flex:1;min-width:220px}"
   ;; Code Wells, Callouts & Diffs (OKLCH Light + Dark harmonious!)
   ".wb-pre{margin:0;padding:13px 15px;border-radius:var(--r-control);background:var(--s-sunken);border:1px solid var(--l-subtle);color:var(--i-text);overflow-x:auto;font:var(--t-data);line-height:1.55}"
   ".wb-pre-wrap{white-space:pre-wrap;word-break:break-word}"
   ".wb-out-warn{margin-top:10px;padding:11px 14px;border-radius:var(--r-control);background:var(--p-danger-soft-bg);border:1px solid var(--p-danger-soft-ln);color:var(--p-danger-soft-fg);font:var(--t-data);font-size:12px;white-space:pre-wrap;overflow-x:auto}"
   ".wb-out-spec{margin-top:10px;padding:11px 14px;border-radius:var(--r-control);background:var(--p-accent-soft-bg);border:1px solid var(--p-accent-soft-ln);color:var(--p-accent-soft-fg);font:var(--t-data);font-size:12px;white-space:pre-wrap;overflow-x:auto}"
   ".wb-result-pre{margin:0;padding:13px 15px;border-radius:var(--r-control);background:var(--s-sunken);border:1px solid var(--p-info-soft-ln);border-left:3px solid var(--p-info-solid-bg);color:var(--i-text);font:var(--t-data);white-space:pre-wrap;overflow-x:auto}"
   ".wb-diff{margin-top:10px;border-radius:var(--r-control);overflow:hidden;border:1px solid var(--l-subtle);background:var(--s-sunken);font:var(--t-data);font-size:12px}"
   ".wb-diff-hd{padding:6px 12px;background:var(--s-inset);color:var(--i-text-2);border-bottom:1px solid var(--l-subtle);font-weight:600;font-size:11.5px}"
   ".wb-diff-body{padding:6px 0;max-height:360px;overflow:auto}"
   ".wb-tx-hd{display:flex;justify-content:space-between;align-items:flex-start;gap:14px;flex-wrap:wrap}"
   ".wb-tx-meta{flex:1;min-width:260px;display:flex;flex-direction:column;gap:6px}"
   ".wb-tx-gate{color:var(--i-text-3);font-family:var(--f-data);font-size:11.5px;max-width:660px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;display:inline-block}"
   ".wb-dl{padding:1px 12px;white-space:pre;color:var(--i-text-2)}"
   ".wb-dl-add{background:color-mix(in oklch,var(--p-success-solid-bg) 16%,transparent);color:var(--p-success-plain-fg)}"
   ".wb-dl-del{background:color-mix(in oklch,var(--p-danger-solid-bg) 16%,transparent);color:var(--p-danger-plain-fg)}"
   ".wb-dl-hunk{background:var(--s-inset);color:var(--i-text-3);font-style:italic}"
   ;; Knowledge Table
   ".wb-tbl-wrap{padding:0;overflow-x:auto}"
   ".wb-tbl{border-collapse:collapse;width:100%;font-size:13px}"
   ".wb-tbl th{padding:10px 14px;background:var(--s-inset);text-align:left;font:var(--t-label);letter-spacing:var(--tr-label);text-transform:var(--tc-label);color:var(--i-text-3);border-bottom:1px solid var(--l-subtle)}"
   ".wb-tbl td{padding:11px 14px;border-top:1px solid var(--l-subtle);vertical-align:top}"
   ".wb-tbl tr:hover td{background:var(--s-hover)}"
   ".wb-td-attr{font-family:var(--f-data);font-size:12px;color:var(--p-info-plain-fg)}"
   ".wb-td-val{font-family:var(--f-data);font-size:12.5px;color:var(--i-text);word-break:break-word}"
   ".wb-tags{display:flex;flex-wrap:wrap;gap:4px}"
   "@media(max-width:960px){.wb-kpis{grid-template-columns:repeat(2,minmax(0,1fr))}.wb-split{grid-template-columns:1fr}}"
   "@media(max-width:600px){.wb-in{padding:18px 14px 40px}.wb-kpis{grid-template-columns:1fr}}"))

;; ── Pure-Class Semantic Badges (zero inline `:style` on spans!) ─────────────

(defn- matches-filter? [q & parts]
  (if (str/blank? (or q ""))
    true
    (str/includes? (str/lower-case (str/join " " (map #(if (string? %) % (pr-str %)) parts)))
                   (str/lower-case q))))

(defn- pill [tone label]
  [:span {:class (str "wb-pill wb-pill-" (name tone))} label])

(defn- lang-pill [lang]
  (case (str lang)
    "ts"      (pill :info "TS")
    "tsx"     (pill :info "TSX")
    "js"      (pill :warn "JS")
    "python"  (pill :ok   "PY")
    "rust"    (pill :bad  "RS")
    "go"      (pill :info "GO")
    "json"    (pill :mut  "JSON")
    "enchant" (pill :acc  "EC")
    (pill :mut (str/upper-case (str (or lang "txt"))))))

(defn- status-pill [status]
  (case (str status)
    "committed"        (pill :ok   "Verified & Applied")
    "blocked"          (pill :bad  "Blocked · Auto-Rolled Back")
    "pending-approval" (pill :warn "Awaiting Approval")
    "rejected"         (pill :bad  "Rejected")
    "speculated"       (pill :acc  "Speculated (What-If)")
    "undone"           (pill :mut  "Undone")
    "rolled-back"      (pill :mut  "Undone")
    (pill :mut (str status))))

(defn- fact-pill [f]
  (let [tags (set (or (:wb.fact/tags f) []))]
    (cond
      (contains? tags "human-pin")   (pill :acc  "Human Pin")
      (contains? tags "auto-lesson") (pill :bad  "Auto-Lesson")
      (contains? tags "proof")       (pill :ok   "Proof")
      (contains? tags "ci")          (pill :info "Verified")
      :else                          (pill :info "Fact"))))

(defn- kpi-card [label value sub tab-kw dot-tone]
  [:div {:class "wb-kpi" :on-click [:wb/tab tab-kw]}
   [:div {:class "wb-kpi-lbl"}
    [:span {:class (str "wb-dot wb-dot-" (name dot-tone))}]
    [:span {} label]]
   [:div {:class "wb-kpi-val"} (str value)]
   [:div {:class "wb-kpi-sub"} sub]])

;; ── Tab Renderers ───────────────────────────────────────────────────────────

(defn- render-overview [snap]
  (let [blocked-n (count (filter #(= "blocked" (:wb.tx/status %)) (:txs snap)))
        pending-txs (filterv #(and (= "pending-approval" (:wb.tx/status %))
                                   (contains? (:pending-ids snap) (:wb.tx/id %)))
                             (:txs snap))
        pending-n (count pending-txs)
        applied-n (count (filter #(= "committed" (:wb.tx/status %)) (:txs snap)))]
    [:div {:class "wb-col"}
     (when (pos? pending-n)
       (let [first-p (first pending-txs)]
         [:div {:class "wb-banner"}
          [:div {:class "wb-banner-msg"}
           [:span {:class "wb-dot wb-dot-warn"}]
           [:span {:class "wb-strong"}
            (str pending-n " change" (when (> pending-n 1) "s") " awaiting your approval:")]
           [:span {} (:wb.tx/label first-p)]]
          [:button {:class "wb-btn wb-btn-warn" :on-click [:wb/tab :txs]} "Review & Approve →"]]))
     [:div {:class "wb-kpis"}
      (kpi-card "Codebase" (:sym-count snap)
                (str (:file-count snap) " files · " (:edge-count snap) " graph edges") :code :acc)
      (kpi-card "Safe Changes" applied-n
                (str blocked-n " blocked" (when (pos? pending-n) (str " · " pending-n " pending")))
                :txs (if (pos? pending-n) :warn :ok))
      (kpi-card "Knowledge" (:fact-count snap)
                (str "Durable · Step " (:view-t snap)) :memory :acc)
      (kpi-card "Audit Log" (count (:cells snap))
                "Verified calculations" :transcript :ok)]
     [:div {:class "wb-split"}
      [:div {:class "wb-card"}
       [:div {:class "wb-card-hd"}
        [:span {} "Safety & Change Activity"]
        [:button {:class "wb-btn" :on-click [:wb/tab :txs]} "All changes →"]]
       (if (empty? (:txs snap))
         [:div {:class "wb-mut"} "No changes recorded yet."]
         (into [:div {:class "wb-feed"}]
               (mapv (fn [tx]
                       [:div {:class "wb-feed-row"}
                        [:div {:class "wb-inline"}
                         (status-pill (:wb.tx/status tx))
                         [:span {:class "wb-strong"} (:wb.tx/label tx)]]
                        (when (seq (:wb.tx/files tx))
                          [:div {:class "wb-inline"}
                           [:span {:class "wb-file-chip"} (str/join ", " (:wb.tx/files tx))]])])
                     (take 6 (:txs snap)))))]
      [:div {:class "wb-card"}
       [:div {:class "wb-card-hd"}
        [:span {} "Institutional Knowledge"]
        [:button {:class "wb-btn" :on-click [:wb/tab :memory]} "Explore →"]]
       (if (empty? (:facts snap))
         [:div {:class "wb-mut"} "No knowledge saved yet."]
         (into [:div {:class "wb-feed"}]
               (mapv (fn [f]
                       (let [v (if (string? (:wb.fact/value f)) (:wb.fact/value f) (pr-str (:wb.fact/value f)))
                             short-v (if (> (count v) 140) (str (subs v 0 137) "...") v)]
                         [:div {:class "wb-feed-row"}
                          [:div {:class "wb-inline"}
                           (fact-pill f)
                           [:span {:class "wb-strong"} (:wb.fact/entity f)]
                           [:span {:class "wb-mut wb-mono"} (str "· " (:wb.fact/attr f))]]
                          [:div {:class "wb-feed-val"} short-v]]))
                     (take 6 (reverse (:facts snap))))))]]]))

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
     :callees (vec (take 8 (filter (fn [e]
                                     (and (= "calls" (:code.edge/kind e))
                                          (= sfile (:code.edge/file e))
                                          (let [fr (str (:code.edge/from e))]
                                            (or (= fr sname) (= fr short-n)
                                                (str/ends-with? fr (str "." short-n))))))
                                   edges)))
     :imports (vec (take 6 (filter #(and (= "imports" (:code.edge/kind %)) (= sfile (:code.edge/file %))) edges)))
     :pins (vec (take 6 (filter (fn [f]
                                  (let [ent (str/lower-case (str (or (:wb.fact/entity f) "")))]
                                    (or (= ent (str/lower-case sfile))
                                        (str/includes? ent (str/lower-case short-n)))))
                                (:facts snap))))}))

(defn- render-code [wb snap q selected-key expanded-files pin-draft]
  (let [syms (filterv #(matches-filter? q (:code.sym/name %) (:code.sym/file %) (:code.sym/kind %) (:code.sym/lang %)) (:syms snap))
        grouped (group-by :code.sym/file syms)
        files (vec (sort (keys grouped)))
        searching? (not (str/blank? (or q "")))
        open-set (or expanded-files (set (take 2 files)))
        shown-files (vec (take 40 files))
        selected (when selected-key (first (filter #(= selected-key (:code.sym/key %)) (:syms snap))))]
    [:div {:class "wb-col"}
     (when selected
       (let [ctx (symbol-graph-context snap selected)
             sname (:code.sym/name selected)]
         [:div {:class "wb-card wb-card-raised"}
          [:div {:class "wb-row"}
           [:div {:class "wb-inline"}
            (lang-pill (:code.sym/lang selected))
            [:span {:class "wb-mono wb-strong"} sname]
            [:span {:class "wb-file-chip"} (str (:code.sym/file selected) ":" (:code.sym/line selected))]
            (when (= "treesitter" (:code.sym/source selected)) (pill :ok "Tree-sitter"))]
           [:button {:class "wb-btn" :on-click [:wb/select-sym nil]} "✕ Close"]]
          (when (or (seq (:callers ctx)) (seq (:callees ctx)) (seq (:imports ctx)))
            [:div {:class "wb-graph"}
             (when (seq (:callers ctx))
               [:div {:class "wb-graph-row"}
                [:span {:class "wb-graph-k"} "← Callers"]
                [:div {:class "wb-inline"}
                 (into [:div {:class "wb-inline"}]
                       (mapv (fn [c] [:span {:class "wb-file-chip"} (str (:code.edge/from c) " · " (:code.edge/file c) ":" (:code.edge/line c))])
                             (:callers ctx)))]])
             (when (seq (:callees ctx))
               [:div {:class "wb-graph-row"}
                [:span {:class "wb-graph-k"} "→ Callees"]
                (into [:div {:class "wb-inline"}]
                      (mapv (fn [c] [:span {:class "wb-file-chip"} (:code.edge/to c)]) (:callees ctx)))])
             (when (seq (:imports ctx))
               [:div {:class "wb-graph-row"}
                [:span {:class "wb-graph-k"} "↗ Imports"]
                (into [:div {:class "wb-inline"}]
                      (mapv (fn [im] [:span {:class "wb-file-chip"} (:code.edge/to im)]) (:imports ctx)))])])
          (when (seq (:pins ctx))
            (into [:div {:class "wb-pin-box"}]
                  (mapv (fn [p]
                          [:div {:class "wb-inline"}
                           (fact-pill p)
                           [:span {} (str (:wb.fact/value p))]])
                        (:pins ctx))))
          [:pre {:class "wb-pre"} (read-symbol-snippet (:root wb) selected)]
          [:div {:class "wb-pin-form"}
           [:input {:type "text" :class "wb-input"
                    :value (or pin-draft "")
                    :placeholder (str "Pin a human guardrail on " sname " (whispered to agent on inspect)...")
                    :on-input [:wb/pin-draft] :on-keydown.enter [:wb/pin-submit sname]}]
           [:button {:class "wb-btn wb-btn-acc" :on-click [:wb/pin-submit sname]} "Pin Guardrail"]]]))
     (if (empty? files)
       [:div {:class "wb-card wb-mut"} "No mapped symbols match filter."]
       (into [:div {:class "wb-col"}]
             (conj
              (mapv (fn [f]
                      (let [fsyms (get grouped f)
                            open? (or searching? (contains? open-set f))
                            visible-syms (if open? (vec (take 60 fsyms)) [])]
                        [:div {:class "wb-file"}
                         [:div {:class "wb-file-hd" :on-click [:wb/toggle-file f]}
                          [:div {:class "wb-inline"}
                           [:span {:class "wb-mut"} (if open? "▾" "▸")]
                           (lang-pill (:code.sym/lang (first fsyms)))
                           [:span {:class "wb-file-path"} f]]
                          [:span {:class "wb-count"} (str (count fsyms) " sym")]]
                         (when open?
                           (into [:div {:class "wb-syms"}]
                                 (conj
                                  (mapv (fn [s]
                                          (let [k (:code.sym/key s)]
                                            [:button {:class (if (= k selected-key) "wb-sym sel" "wb-sym")
                                                      :on-click [:wb/select-sym k]}
                                             [:span {} (:code.sym/name s)]
                                             [:span {:class "wb-sym-ln"} (str ":" (:code.sym/line s))]]))
                                        visible-syms)
                                  (when (> (count fsyms) (count visible-syms))
                                    [:span {:class "wb-mut"}
                                     (str "+" (- (count fsyms) (count visible-syms)) " more — filter to narrow")]))))]))
                    shown-files)
              (when (> (count files) (count shown-files))
                [:div {:class "wb-mut"} (str "Showing " (count shown-files) " of " (count files) " matching files.")]))))]))

(defn- render-diff-block [diff-entry]
  [:div {:class "wb-diff"}
   [:div {:class "wb-diff-hd"} (:file diff-entry)]
   (into [:div {:class "wb-diff-body"}]
         (mapv (fn [ln]
                 (let [s (str ln)
                       cls (cond (str/starts-with? s "+ ") "wb-dl wb-dl-add"
                                 (str/starts-with? s "- ") "wb-dl wb-dl-del"
                                 (str/starts-with? s "@@") "wb-dl wb-dl-hunk"
                                 :else "wb-dl")]
                   [:div {:class cls} s]))
               (or (:lines diff-entry) [])))])

(defn- render-txs [snap q]
  (let [txs (filterv #(matches-filter? q (:wb.tx/id %) (:wb.tx/label %) (:wb.tx/files %) (:wb.tx/status %)) (:txs snap))]
    [:div {:class "wb-col"}
     (if (empty? txs)
       [:div {:class "wb-card wb-mut"} "No changes recorded yet."]
       (into [:div {:class "wb-col"}]
             (mapv (fn [t]
                     (let [tid (:wb.tx/id t) st (:wb.tx/status t)
                           undoable? (and (= "committed" st) (contains? (:live-tx-ids snap) tid))
                           approvable? (and (= "pending-approval" st) (contains? (:pending-ids snap) tid))
                           cls (case st
                                 "blocked"          "wb-card wb-card-blocked"
                                 "pending-approval" "wb-card wb-card-pending"
                                 "speculated"       "wb-card wb-card-spec"
                                 "committed"        "wb-card wb-card-ok"
                                 "wb-card")]
                       [:div {:class cls}
                        [:div {:class "wb-tx-hd"}
                         [:div {:class "wb-tx-meta"}
                          [:div {:class "wb-inline"}
                           (status-pill st)
                           [:span {:class "wb-strong"} (:wb.tx/label t)]]
                          [:div {:class "wb-inline"}
                           (when (seq (:wb.tx/files t))
                             [:span {:class "wb-file-chip"} (str/join ", " (:wb.tx/files t))])
                           (when-let [vc (:wb.tx/verify-cmd t)]
                             [:span {:class "wb-tx-gate"} (str "gate: " vc)])]]
                         (cond
                           approvable?
                           [:div {:class "wb-inline"}
                            [:button {:class "wb-btn wb-btn-ok" :on-click [:wb/approve-tx tid]} "Approve & Apply"]
                            [:button {:class "wb-btn wb-btn-bad" :on-click [:wb/reject-tx tid]} "Reject"]]
                           undoable?
                           [:button {:class "wb-btn wb-btn-bad" :on-click [:wb/undo-tx tid]} "Undo Change"]
                           :else
                           [:span {:class "wb-mut"}
                            (case st "blocked" "Working tree untouched" "rejected" "Rejected · tree untouched"
                                  "speculated" "Evaluated & rolled back" ("undone" "rolled-back") "Reverted bit-for-bit" "Archived")])]
                        (when (and (contains? #{"blocked" "speculated"} st) (seq (:wb.tx/verify-out t)))
                          [:pre {:class (if (= "speculated" st) "wb-out-spec" "wb-out-warn")}
                           (:wb.tx/verify-out t)])
                        (when (seq (:wb.tx/diff t))
                          (into [:div {}] (mapv render-diff-block (:wb.tx/diff t))))]))
                   txs)))]))

(defn- render-memory [snap q]
  (let [facts (filterv #(matches-filter? q (:wb.fact/entity %) (:wb.fact/attr %) (:wb.fact/value %) (:wb.fact/tags %) (:wb.fact/source %)) (:facts snap))
        vpts (:valid-points snap) cur-vt (:valid-at snap)]
    [:div {:class "wb-col"}
     (when (seq vpts)
       [:div {:class "wb-card"}
        [:div {:class "wb-inline"}
         [:span {:class "wb-sub"} "Effective Date"]
         [:div {:class "wb-seg"}
          [:button {:class (if (nil? cur-vt) "wb-seg-btn on" "wb-seg-btn") :on-click [:wb/valid-at nil]} "Latest"]
          (into [:div {:class "wb-inline" :style "gap:2px"}]
                (mapv (fn [vp]
                        [:button {:class (if (= cur-vt vp) "wb-seg-btn on wb-mono" "wb-seg-btn wb-mono")
                                  :on-click [:wb/valid-at vp]}
                         (format-date-ms vp)])
                      vpts))]]])
     [:div {:class "wb-card wb-tbl-wrap"}
      [:table {:class "wb-tbl"}
       [:thead [:tr [:th "Topic"] [:th "Field"] [:th "Value"] [:th "Tags"] [:th "Source"]]]
       (into [:tbody]
             (if (empty? facts)
               [[:tr [:td {:colspan "5" :class "wb-mut"} "No saved knowledge at this point in time."]]]
               (mapv (fn [f]
                       [:tr
                        [:td {:class "wb-strong"} (:wb.fact/entity f)]
                        [:td {:class "wb-td-attr"} (:wb.fact/attr f)]
                        [:td {:class "wb-td-val"}
                         (if (string? (:wb.fact/value f)) (:wb.fact/value f) (pr-str (:wb.fact/value f)))]
                        [:td {}
                         (into [:div {:class "wb-tags"}]
                               (mapv #(pill (case % "human-pin" :acc "auto-lesson" :bad "proof" :ok :mut) %)
                                     (or (:wb.fact/tags f) [])))]
                        [:td {:class "wb-mut wb-mono"} (:wb.fact/source f)]])
                     facts)))]]]))

(defn- render-transcript [snap q expanded-cells]
  (let [res-map (:results-by-id snap)
        cells (filterv (fn [c] (let [cid (or (:explicit-id c) (:id c))]
                                 (matches-filter? q cid (:code c) (get res-map cid))))
                       (:cells snap))]
    [:div {:class "wb-col"}
     (if (empty? cells)
       [:div {:class "wb-card wb-mut"} "No scratchpad calculations recorded yet."]
       (into [:div {:class "wb-col"}]
             (mapv (fn [c]
                     (let [cid (or (:explicit-id c) (:id c))
                           out (or (get res-map cid) "(no output)")
                           open? (contains? expanded-cells cid)]
                       [:div {:class "wb-card wb-col"}
                        [:div {:class "wb-row"}
                         [:div {:class "wb-inline"}
                          (pill :acc (str "Step " cid))
                          [:span {:class "wb-mut"} "Verified result"]]
                         [:button {:class "wb-btn" :on-click [:wb/toggle-formula cid]}
                          (if open? "Hide formula ▴" "Show formula ▾")]]
                        [:pre {:class "wb-result-pre"} out]
                        (when open? [:pre {:class "wb-pre wb-pre-wrap"} (:code c)])]))
                   (reverse cells))))]))

(defn- render-view [wb ui-state cache-atom]
  (let [snap (snapshot-workbench wb ui-state cache-atom)
        tab (or (:tab ui-state) :overview)
        q (or (:filter ui-state) "")
        notice (:notice ui-state)
        engine? (boolean (:show-engine ui-state))
        sys-id (or (:design-system ui-state) :loom)
        cmode (or (:color-mode ui-state) :dark)
        pending-n (count (:pending-ids snap))]
    [:div {:class "wb"}
     [:style wb-css]
     [:div {:class "wb-in"}
      [:div {:class "wb-hd"}
       [:div {:class "wb-brand"}
        [:div {:class "wb-mark"} "✦"]
        [:div {}
         [:div {:class "wb-title-row"}
          [:h1 {:class "wb-title"} (str (:repo-name snap) " Workbench")]
          [:span {:class "wb-sub"} "Enchant"]]
         [:div {:class "wb-meta"}
          [:span {:class (if (:time-travel? snap) "wb-dot wb-dot-warn" "wb-dot wb-dot-ok")}]
          [:span {}
           (str "Saved · Step " (:view-t snap)
                (when (:time-travel? snap) (str " (Time-Travel · latest Step " (:latest-t snap) ")"))
                (when (:valid-at snap) (str " · Effective " (format-date-ms (:valid-at snap)))))]]]]
       [:div {:class "wb-controls"}
        [:div {:class "wb-seg"}
         [:button {:class "wb-seg-btn" :on-click [:wb/time-step -1]} "◀"]
         [:button {:class (if (:time-travel? snap) "wb-seg-btn past" "wb-seg-btn live")
                   :on-click [:wb/time-live]}
          (if (:time-travel? snap) (str "Now · Step " (:latest-t snap)) "● Live")]
         [:button {:class "wb-seg-btn" :on-click [:wb/time-step 1]} "▶"]]
        [:div {:class "wb-seg"}
         (into [:div {:class "wb-inline" :style "gap:2px"}]
               (mapv (fn [[id lbl]]
                       [:button {:class (if (= sys-id id) "wb-seg-btn on" "wb-seg-btn")
                                 :on-click [:wb/set-theme id]}
                        lbl])
                     [[:loom "UI"] [:ledger "Ledger"] [:reactor "Reactor"] [:pebble "Pebble"]]))
         [:button {:class "wb-seg-btn" :on-click [:wb/toggle-mode]}
          (if (= cmode :light) "☾ Dark" "☀ Light")]]
        [:button {:class (if engine? "wb-btn wb-btn-acc" "wb-btn") :on-click [:wb/toggle-engine]}
         (if engine? "✕ Engine" "⚙ Engine")]]]
      (when engine?
        [:div {:class "wb-engine"}
         (str "root=" (:root snap) " · store=ECR2:" (:layout snap)
              " · basis_t=" (:view-t snap) "/" (:latest-t snap)
              " · theme=" (name sys-id) "/" (name cmode)
              " · warm_lsp=" (:lsp-count snap)
              " · notebook=" (or (:transcript-path snap) "(in-memory)"))])
      (when (seq notice)
        [:div {:class "wb-notice"} notice])
      [:div {:class "wb-toolbar"}
       [:div {:class "wb-tabs"}
        [:button {:class (if (= tab :overview) "wb-tab on" "wb-tab") :on-click [:wb/tab :overview]}
         [:span {} "Overview"]]
        [:button {:class (if (= tab :code) "wb-tab on" "wb-tab") :on-click [:wb/tab :code]}
         [:span {} "Codebase"] [:span {:class "wb-count"} (str (:sym-count snap))]]
        [:button {:class (if (= tab :txs) "wb-tab on" "wb-tab") :on-click [:wb/tab :txs]}
         [:span {} "Changes"]
         [:span {:class "wb-count"} (str (:tx-count snap))]
         (when (pos? pending-n) [:span {:class "wb-dot wb-dot-warn"}])]
        [:button {:class (if (= tab :memory) "wb-tab on" "wb-tab") :on-click [:wb/tab :memory]}
         [:span {} "Knowledge"] [:span {:class "wb-count"} (str (:fact-count snap))]]
        [:button {:class (if (= tab :transcript) "wb-tab on" "wb-tab") :on-click [:wb/tab :transcript]}
         [:span {} "Audit Log"] [:span {:class "wb-count"} (str (count (:cells snap)))]]]
       [:input {:type "text" :class "wb-input" :value q
                :placeholder "Filter files, symbols, changes, facts..." :on-input [:wb/filter]}]]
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
          init-theme (or (:theme opts) :loom)
          init-mode  (or (:color-mode opts) :dark)
          state-atom (atom {:tab :overview :filter "" :as-of nil :valid-at nil
                            :selected-sym nil :expanded-cells #{} :expanded-files nil
                            :pin-draft "" :show-engine false :notice nil :tick 0
                            :design-system init-theme :color-mode init-mode})
          cache-atom (atom {})
          sess-ref (atom nil)
          on-event
          (fn [st ev]
            (case (first ev)
              :wb/tab            (assoc st :tab (second ev) :notice nil)
              :wb/filter         (assoc st :filter (str (or (second ev) "")))
              :wb/select-sym     (assoc st :selected-sym (second ev) :pin-draft "")
              :wb/pin-draft      (assoc st :pin-draft (str (or (second ev) "")))
              :wb/pin-submit     (let [ent (second ev) note (str/trim (or (:pin-draft st) ""))]
                                   (if (and pin (seq note))
                                     (let [r (pin ent note)]
                                       (assoc st :pin-draft "" :notice (if (:ok r) (str "Pinned guardrail on " ent ".") (str "Pin failed: " (:error r)))))
                                     st))
              :wb/toggle-file    (let [f (second ev)]
                                   (update st :expanded-files #(let [c (or % #{})] (if (contains? c f) (disj c f) (conj c f)))))
              :wb/valid-at       (assoc st :valid-at (second ev) :notice nil)
              :wb/toggle-engine  (update st :show-engine not)
              :wb/set-theme      (let [sys-kw (second ev)]
                                   (when-let [s @sess-ref] (reset! (:theme s) sys-kw))
                                   (assoc st :design-system sys-kw))
              :wb/toggle-mode    (assoc st :color-mode (if (= :light (:color-mode st)) :dark :light))
              :wb/toggle-formula (let [cid (second ev)]
                                   (update st :expanded-cells #(if (contains? (or % #{}) cid) (disj % cid) (conj (or % #{}) cid))))
              :wb/refresh        (update st :tick inc)
              :wb/time-live      (assoc st :as-of nil :valid-at nil :notice nil)
              :wb/time-step      (let [latest (datom/basis-t (datom/db (:conn (:memory wb))))
                                       nxt (max 1 (min latest (+ (or (:as-of st) latest) (second ev))))]
                                   (assoc st :as-of (if (= nxt latest) nil nxt) :notice nil))
              :wb/approve-tx     (let [tid (second ev) r (when approve (approve tid))]
                                   (assoc st :notice (if (:ok r) (str "Approved & applied " tid ".") (str "Approval failed: " (or (:verify_out r) (:error r))))))
              :wb/reject-tx      (let [tid (second ev) r (when reject (reject tid))]
                                   (assoc st :notice (if (:ok r) (str "Rejected " tid " (tree untouched).") (str "Reject failed: " (:error r)))))
              :wb/undo-tx        (let [tid (second ev) r (when undo (undo tid))]
                                   (assoc st :notice (if (:ok r) (str "Reverted " tid " bit-for-bit.") (str "Undo refused: " (:error r)))))
              st))
          session (live/create-session
                   {:id (keyword (str "wb-view-" (ec.sys/unique-id)))
                    :title (or (:title opts) (str (repo-display-name (:root wb)) " Workbench"))
                    :state-atom state-atom :target :web :theme init-theme :color-mode init-mode
                    :view (fn [st] (render-view wb st cache-atom))
                    :on-event on-event})
          _ (reset! sess-ref session)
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

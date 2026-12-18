(ns ^:native design.telemetry
  "Live Datom-backed Telemetry & Craft Observatory Service for Enchant Design.

   Runs as a standalone Tailnet-accessible native Enchant service (default port 4143):
   - Ingests real-time loop stages, critique lens findings, Noweb prompt hashes,
     bounded claim verdicts, monitor guards (oscillation / blast-radius / locked-spans),
     designer taste rules, and human approvals.
   - Stores every event & benchmark in a live Datom database.
   - Runs the Golden-Fixture Template Eval Harness on demand (`POST /api/telemetry/eval`).
   - Serves a live auto-refreshing Telemetry & Craft Observatory dashboard at `/`
     plus `/demo.mp4` when a recorded demo video is present."
  (:require [clojure.string :as str]
            [datom :as d]
            [design :as engine]
            [design.loops :as loops]))

;; ── Golden Fixture Corpus for Template Eval Harness ─────────────────────────

(def GOLDEN-FIXTURES
  [{:id "flawed-jargon-form"
    :label "Broken copy & unlabeled input"
    :contracts [{:id "c-submit" :name "Core action stays responsive"
                 :steps [{:kind "click" :term "app:submit"}]
                 :asserts [{:text "Saved" :msg "Shows Saved after click"}]}]
    :source "{:title \"Wasm Datom Workspace\"
  :tagline \"Inspect bitemporal oklch telemetry\"
  :system :atelier :mode :dark :accent-hue 28
  :state {:count 0 :status \"Ready\" :note \"\"}
  :view (fn [s]
          [:div {:class \"app-shell\"}
           [:header {:class \"app-hdr\"}
            [:h1 {:class \"app-h1\"} \"Wasm Datom Workspace\"]
            [:p {:class \"app-sub\"} \"Inspect bitemporal oklch telemetry\"]]
           [:section {:class \"app-card\"}
            [:input {:class \"app-input\" :value (:note s) :on-input :set-note :placeholder \"Type...\"}]
            [:button {:class \"app-pill\" :on-click :submit} \"Save item\"]
            [:div {:class \"app-muted\"} (str (:status s) \" (\" (:count s) \")\")]]])
  :on-event (fn [s ev]
              (case (first ev)
                :set-note (assoc s :note (second ev))
                :submit   (-> s (update :count inc) (assoc :status \"Saved\"))
                s))}"}
   {:id "clean-habit-studio"
    :label "Clean habit tracker (no-regression check)"
    :contracts []
    :source (engine/synthesize-for-prompt "Build a minimalist daily habit tracker with streaks and check-in buttons")}
   {:id "dense-ops-board"
    :label "Dense ops dashboard (hierarchy & contrast)"
    :contracts []
    :source (engine/synthesize-for-prompt "Build an incident response status board with severity filters and resolve actions")}])

(defn run-template-eval-suite!
  "Benchmark every loaded `.ec.org` v2 template against `GOLDEN-FIXTURES`,
   measuring fix rate, average score delta, contract preservation, bounded proof
   pass rate, locked-span safety, blast radius, and wall latency."
  [& [{:keys [playbook on-telemetry]}]]
  (let [t0 (ec.core.time/system-time :millisecond)
        pb (or playbook (loops/load-playbook))
        rows
        (mapv
          (fn [tpl]
            (let [tid (name (:id tpl))
                  runs
                  (mapv
                    (fn [fx]
                      (let [r (loops/execute-template! tpl
                                {:source (:source fx)
                                 :contracts (:contracts fx)
                                 :note (when (:needs-note? tpl) "Switch to crisp light mode")
                                 :dials (when (= :editorial-clarity (:id tpl)) {:emphasis 0.8 :density 0.35})
                                 :allow-browser? false})]
                        {:fixture (:id fx)
                         :ok (boolean (:ok r))
                         :before (get-in r [:before :overall] 0)
                         :after (get-in r [:after :overall] 0)
                         :delta (or (:delta r) 0)
                         :contracts_ok (boolean (get-in r [:after :contracts :all-kept?] true))
                         :bounded_proven (count (filter #(= :proven (:verdict %)) (:bounded-claims r)))
                         :bounded_total (count (or (:bounded-claims r) []))
                         :spans_touched (int (or (:spans-touched r) 0))
                         :locked_violations (int (or (:locked-violations r) 0))
                         :elapsed_ms (int (or (:elapsed-ms r) 0))}))
                    GOLDEN-FIXTURES)
                  n (max 1 (count runs))
                  avg-before (int (Math/round (/ (double (reduce + 0 (map :before runs))) n)))
                  avg-after  (int (Math/round (/ (double (reduce + 0 (map :after runs))) n)))
                  avg-delta  (int (Math/round (/ (double (reduce + 0 (map :delta runs))) n)))
                  avg-spans  (int (Math/round (/ (double (reduce + 0 (map :spans_touched runs))) n)))
                  avg-ms     (int (Math/round (/ (double (reduce + 0 (map :elapsed_ms runs))) n)))
                  contracts-ok (count (filter :contracts_ok runs))
                  b-proven (reduce + 0 (map :bounded_proven runs))
                  b-total  (reduce + 0 (map :bounded_total runs))
                  pass? (and (every? :ok runs)
                             (= contracts-ok (count runs))
                             (every? #(= 0 (:locked_violations %)) runs)
                             (>= avg-after avg-before))]
              {:template_id tid
               :label (:label tpl)
               :fixtures (count runs)
               :avg_before avg-before
               :avg_after avg-after
               :avg_delta avg-delta
               :contracts_pct (int (Math/round (* 100.0 (/ (double contracts-ok) n))))
               :bounded_proven b-proven
               :bounded_total b-total
               :avg_spans avg-spans
               :avg_ms avg-ms
               :pass pass?
               :runs runs}))
          (:templates pb))
        elapsed (- (ec.core.time/system-time :millisecond) t0)
        passed-n (count (filter :pass rows))
        report {:ok (= passed-n (count rows))
                :ts_ms (ec.core.time/system-time :millisecond)
                :templates_total (count rows)
                :templates_passed passed-n
                :fixtures_per_template (count GOLDEN-FIXTURES)
                :elapsed_ms elapsed
                :results rows}]
    (when on-telemetry
      (try (on-telemetry {:kind "eval.complete"
                          :templates_passed passed-n
                          :templates_total (count rows)
                          :elapsed_ms elapsed})
           (catch _ nil)))
    report))

;; ── Datom Telemetry Store ───────────────────────────────────────────────────

(def TELEMETRY-SCHEMA
  [{:db/ident :tel.ev/seq         :db/valueType :db.type/long   :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :tel.ev/kind        :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :tel.ev/run-id      :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :tel.ev/template-id :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :tel.ev/stage       :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :tel.ev/score       :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :tel.ev/elapsed-ms  :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :tel.ev/ts-ms       :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :tel.ev/payload     :db/valueType :db.type/string :db/cardinality :db.cardinality/one}])

(defn create-store! []
  {:conn   (d/connect TELEMETRY-SCHEMA)
   :seq    (atom 0)
   :events (atom [])
   :taste  (atom [])
   :locks  (atom [])
   :waivers (atom [])
   :eval   (atom nil)})

(defn- normalize-map-keys [m]
  (if (map? m)
    (reduce-kv (fn [acc k v]
                 (assoc acc (if (keyword? k) (name k) (str k)) v))
               {} m)
    {}))

(defn record-event!
  "Commit a telemetry event into Datom and the live ring buffer."
  [store raw-ev]
  (let [ev   (normalize-map-keys raw-ev)
        seqn (swap! (:seq store) inc)
        ts   (or (get ev "ts_ms") (ec.core.time/system-time :millisecond))
        kind (str (or (get ev "kind") "event"))
        rid  (str (or (get ev "run_id") ""))
        tid  (str (or (get ev "template_id") ""))
        stg  (str (or (get ev "stage") (get ev "op") kind))
        sc   (let [s (or (get ev "after_score") (get ev "score") (get ev "before_score") 0)]
               (if (number? s) (int s) 0))
        ms   (let [e (or (get ev "elapsed_ms") 0)]
               (if (number? e) (int e) 0))
        rec  (assoc ev "seq" seqn "ts_ms" ts "kind" kind)]
    (d/transact! (:conn store)
      [{:db/id -1
        :tel.ev/seq seqn
        :tel.ev/kind kind
        :tel.ev/run-id rid
        :tel.ev/template-id tid
        :tel.ev/stage stg
        :tel.ev/score sc
        :tel.ev/elapsed-ms ms
        :tel.ev/ts-ms (int ts)
        :tel.ev/payload (ec.data.json/encode rec)}])
    (swap! (:events store) (fn [v]
                             (let [v2 (conj v rec)]
                               (if (> (count v2) 250) (subvec v2 (- (count v2) 250)) v2))))
    ;; Mirror taste / lock / waiver events into dedicated craft ledgers
    (cond
      (= kind "taste.saved")
      (swap! (:taste store) (fn [v]
                              (conj (vec (take-last 39 v))
                                    {:id (or (get ev "id") (str "taste-" seqn))
                                     :kind (or (get ev "taste_kind") "prefer")
                                     :rule (or (get ev "rule") "")
                                     :tag  (or (get ev "tag") "element")
                                     :ts_ms ts})))
      (= kind "span.locked")
      (swap! (:locks store) (fn [v]
                              (conj (vec (take-last 39 v))
                                    {:id (or (get ev "id") (str "lock-" seqn))
                                     :tag (or (get ev "tag") "element")
                                     :line (or (get ev "line") 1)
                                     :snippet (or (get ev "snippet") "")
                                     :ts_ms ts})))
      (= kind "waiver.added")
      (swap! (:waivers store) (fn [v]
                                (conj (vec (take-last 39 v))
                                      {:check_id (or (get ev "check_id") "")
                                       :label (or (get ev "label") "")
                                       :ts_ms ts}))))
    rec))

(defn summary-of [store]
  (let [evs @(:events store)
        db  (d/db (:conn store))
        completes (filterv #(= "loop.complete" (get % "kind")) evs)
        approves  (filterv #(= "loop.approve"  (get % "kind")) evs)
        alerts    (filterv #(= "monitor.alert" (get % "kind")) evs)
        critiques (filterv #(= "lens.critique" (get % "kind")) evs)
        n-runs    (count completes)
        avg-delta (if (pos? n-runs)
                    (int (Math/round (/ (double (reduce + 0 (map #(or (get % "delta") 0) completes))) n-runs)))
                    0)
        avg-after (if (pos? n-runs)
                    (int (Math/round (/ (double (reduce + 0 (map #(or (get % "after_score") 0) completes))) n-runs)))
                    0)
        c-kept    (reduce + 0 (map #(or (get % "contracts_kept") 0) completes))
        c-tot     (reduce + 0 (map #(or (get % "contracts_total") 0) completes))
        b-prov    (reduce + 0 (map #(or (get % "bounded_proven") 0) completes))
        b-tot     (reduce + 0 (map #(or (get % "bounded_total") 0) completes))]
    {:ok true
     :basis_t (d/basis-t db)
     :seq @(:seq store)
     :kpis {:total_events (count evs)
            :loops_completed n-runs
            :loops_approved (count approves)
            :avg_after_score avg-after
            :avg_delta avg-delta
            :contracts_kept c-kept
            :contracts_total c-tot
            :bounded_proven b-prov
            :bounded_total b-tot
            :monitor_alerts (count alerts)
            :critique_passes (count critiques)
            :taste_rules (count @(:taste store))
            :locked_spans (count @(:locks store))}
     :recent_events (vec (reverse (take-last 40 evs)))
     :recent_runs (vec (reverse (take-last 12 completes)))
     :taste_rules (vec (reverse @(:taste store)))
     :locked_spans (vec (reverse @(:locks store)))
     :waivers (vec (reverse @(:waivers store)))
     :eval @(:eval store)}))

;; ── Self-Contained Live Telemetry & Craft Observatory Dashboard HTML ────────

(def ^:private DASHBOARD-HTML
  "<!doctype html>
<html lang=\"en\">
<head>
<meta charset=\"utf-8\">
<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">
<title>Enchant Design — Live Telemetry &amp; Craft Observatory</title>
<style>
:root{--bg:#0d0e11;--surf:#15171c;--surf2:#1c1f26;--bdr:#282c36;--txt:#f2f0eb;--mut:#9aa0ad;--acc:#e5a95c;--ok:#5ec287;--warn:#e5a95c;--err:#e56b6f;--blue:#7aa8f8}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--txt);font:14px/1.5 -apple-system,BlinkMacSystemFont,'Inter',sans-serif}
.wrap{max-width:1280px;margin:0 auto;padding:20px 22px 48px}
header{display:flex;align-items:center;justify-content:space-between;gap:16px;padding-bottom:16px;border-bottom:1px solid var(--bdr);flex-wrap:wrap}
.brand{display:flex;align-items:center;gap:10px;font-weight:700;font-size:17px;letter-spacing:-.01em}
.dot{width:10px;height:10px;border-radius:99px;background:var(--ok);box-shadow:0 0 12px var(--ok)}
.sub{color:var(--mut);font-size:12px}
.actions{display:flex;gap:10px;align-items:center;flex-wrap:wrap}
.btn{background:var(--surf2);color:var(--txt);border:1px solid var(--bdr);border-radius:8px;padding:8px 13px;font:600 13px/1 inherit;cursor:pointer;text-decoration:none;display:inline-flex;align-items:center;gap:6px}
.btn:hover{border-color:#3e4556}
.btn-pri{background:var(--acc);color:#12100d;border-color:var(--acc)}
.btn-pri:hover{filter:brightness(1.06)}
.pill{font-size:11px;font-weight:600;padding:3px 8px;border-radius:99px;background:var(--surf2);border:1px solid var(--bdr);color:var(--mut)}
.pill-ok{color:var(--ok);border-color:rgba(94,194,135,.35);background:rgba(94,194,135,.1)}
.pill-warn{color:var(--warn);border-color:rgba(229,169,92,.35);background:rgba(229,169,92,.1)}
.pill-blue{color:var(--blue);border-color:rgba(122,168,248,.35);background:rgba(122,168,248,.1)}
.kpis{display:grid;grid-template-columns:repeat(6,minmax(0,1fr));gap:12px;margin:18px 0}
@media(max-width:960px){.kpis{grid-template-columns:repeat(2,minmax(0,1fr))}}
.kpi{background:var(--surf);border:1px solid var(--bdr);border-radius:12px;padding:13px 14px}
.kpi-l{font-size:11px;color:var(--mut);text-transform:uppercase;letter-spacing:.05em}
.kpi-v{font-size:24px;font-weight:700;margin-top:4px;font-variant-numeric:tabular-nums}
.kpi-s{font-size:11px;color:var(--mut);margin-top:2px}
.grid{display:grid;grid-template-columns:1.35fr 1fr;gap:16px;margin-top:16px}
@media(max-width:960px){.grid{grid-template-columns:1fr}}
.card{background:var(--surf);border:1px solid var(--bdr);border-radius:12px;padding:16px}
.card-h{display:flex;align-items:center;justify-content:space-between;margin-bottom:12px;gap:8px}
.card-h h2{margin:0;font-size:14px;font-weight:700}
.feed{display:flex;flex-direction:column;gap:8px;max-height:430px;overflow:auto}
.ev{background:var(--surf2);border:1px solid var(--bdr);border-radius:9px;padding:9px 11px;display:flex;flex-direction:column;gap:4px}
.ev-top{display:flex;align-items:center;justify-content:space-between;gap:8px;font-size:12px}
.ev-kind{font-weight:700;font-family:ui-monospace,SFMono-Regular,monospace;font-size:11px}
.ev-meta{color:var(--mut);font-size:11px;font-family:ui-monospace,SFMono-Regular,monospace}
.ev-body{font-size:12px;color:#d6d9e0}
table{width:100%;border-collapse:collapse;font-size:12.5px}
th,td{padding:8px 8px;border-bottom:1px solid var(--bdr);text-align:left}
th{color:var(--mut);font-weight:600;font-size:11px;text-transform:uppercase;letter-spacing:.04em}
.mono{font-family:ui-monospace,SFMono-Regular,monospace}
.stack{display:flex;flex-direction:column;gap:14px}
.rule-row{display:flex;align-items:center;justify-content:space-between;gap:8px;padding:7px 10px;background:var(--surf2);border-radius:8px;font-size:12px;border:1px solid var(--bdr)}
.empty{color:var(--mut);font-size:12.5px;padding:12px 4px}
</style>
</head>
<body>
<div class=\"wrap\">
  <header>
    <div>
      <div class=\"brand\"><span class=\"dot\"></span>Enchant Design Telemetry &amp; Craft Observatory</div>
      <div class=\"sub\" id=\"meta-line\">Datom basis t=0 · Live stream active</div>
    </div>
    <div class=\"actions\">
      <span class=\"pill pill-ok\" id=\"live-badge\">LIVE · 1.5s</span>
      <button class=\"btn btn-pri\" id=\"btn-eval\" onclick=\"runEval()\">Run template benchmark</button>
      <a class=\"btn\" id=\"studio-link\" href=\"http://100.124.205.18:4141/\" target=\"_blank\">Open Studio</a>
      <a class=\"btn\" href=\"/demo.mp4\" target=\"_blank\" id=\"demo-link\" style=\"display:none\">Watch Demo MP4</a>
    </div>
  </header>

  <section class=\"kpis\" id=\"kpis\">
    <div class=\"kpi\"><div class=\"kpi-l\">Loops Run</div><div class=\"kpi-v\" id=\"k-runs\">0</div><div class=\"kpi-s\" id=\"k-app\">0 approved</div></div>
    <div class=\"kpi\"><div class=\"kpi-l\">Avg Score</div><div class=\"kpi-v\" id=\"k-score\">--</div><div class=\"kpi-s\" id=\"k-delta\">delta +0</div></div>
    <div class=\"kpi\"><div class=\"kpi-l\">Bounded Proofs</div><div class=\"kpi-v\" id=\"k-proofs\">0/0</div><div class=\"kpi-s\">Zero arbitrary eval</div></div>
    <div class=\"kpi\"><div class=\"kpi-l\">Monitor Guards</div><div class=\"kpi-v\" id=\"k-alerts\">0</div><div class=\"kpi-s\">Oscillation &amp; locks</div></div>
    <div class=\"kpi\"><div class=\"kpi-l\">Style Rules</div><div class=\"kpi-v\" id=\"k-taste\">0</div><div class=\"kpi-s\" id=\"k-locks\">0 locked spans</div></div>
    <div class=\"kpi\"><div class=\"kpi-l\">Template Eval</div><div class=\"kpi-v\" id=\"k-eval\">--</div><div class=\"kpi-s\" id=\"k-eval-s\">Click benchmark</div></div>
  </section>

  <div class=\"grid\">
    <div class=\"card\">
      <div class=\"card-h\">
        <h2>Live Datom Stage Stream</h2>
        <span class=\"pill pill-blue\" id=\"ev-count\">0 events</span>
      </div>
      <div class=\"feed\" id=\"feed\"><div class=\"empty\">Waiting for Enchant Design loop activity...</div></div>
    </div>

    <div class=\"stack\">
      <div class=\"card\">
        <div class=\"card-h\"><h2>Designer Style Rules &amp; Locked Spans</h2><span class=\"pill\" id=\"craft-count\">0</span></div>
        <div id=\"craft-list\" class=\"stack\" style=\"gap:7px\"><div class=\"empty\">Lock elements or save style rules in Enchant Design to see them here.</div></div>
      </div>

      <div class=\"card\">
        <div class=\"card-h\"><h2>Recent Loop Runs</h2><span class=\"pill\" id=\"runs-count\">0</span></div>
        <div id=\"runs-list\" class=\"stack\" style=\"gap:7px\"><div class=\"empty\">No loop runs recorded yet.</div></div>
      </div>
    </div>
  </div>

  <div class=\"card\" style=\"margin-top:16px\">
    <div class=\"card-h\">
      <h2>Template Eval Harness — Golden Fixture Benchmark</h2>
      <span class=\"pill\" id=\"eval-pill\">Not run yet</span>
    </div>
    <div id=\"eval-table\"><div class=\"empty\">Run the benchmark to verify fix rate, contract preservation, bounded claims, and blast radius across all v2 templates.</div></div>
  </div>
</div>
<script>
function esc(s){return String(s==null?'':s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');}
function fmtEventBody(e){
  const k = e.kind || '';
  if(k==='loop.complete') return `${e.template_label||e.template_id}: ${e.before_score} -> ${e.after_score} (${e.delta>=0?'+':''}${e.delta}) · ${e.spans_touched||0} line(s) · proofs ${e.bounded_proven||0}/${e.bounded_total||0}`;
  if(k==='stage.done') return `${e.stage||e.op}: score ${e.score}/100 (${e.verdict}) in ${e.elapsed_ms||0}ms · ${e.spans_touched||0} lines touched`;
  if(k==='lens.critique') return `Lenses: ${(e.lenses||[]).join(', ')} · ${e.findings_count||0} finding(s) · ${e.tradeoffs_count||0} trade-off(s)` + (e.prompt_hashes && e.prompt_hashes.length ? ` · hash ${e.prompt_hashes[0].hash}` : '');
  if(k==='monitor.alert') return (e.alerts||[]).map(a=>`${a.monitor}: ${a.message}`).join(' · ');
  if(k==='loop.approve') return `Promoted ${e.run_id||''} (K10 monotonic ratchet verified)`;
  if(k==='taste.saved') return `[${(e.taste_kind||'prefer').toUpperCase()}] ${e.rule||''} (${e.tag||'element'})`;
  if(k==='span.locked') return `Locked <${e.tag||'element'}> line ${e.line||1}`;
  if(k==='eval.complete') return `Benchmark passed ${e.templates_passed}/${e.templates_total} templates in ${e.elapsed_ms||0}ms`;
  return `${e.template_label||e.template_id||''} ${e.title||''}`.trim() || JSON.stringify(e).slice(0,110);
}
function kindColor(k){
  if(k==='loop.complete'||k==='loop.approve'||k==='eval.complete') return 'var(--ok)';
  if(k==='monitor.alert') return 'var(--warn)';
  if(k==='lens.critique'||k==='taste.saved'||k==='span.locked') return 'var(--blue)';
  return 'var(--mut)';
}
async function refresh(){
  try{
    const r = await fetch('/api/telemetry/summary');
    const d = await r.json();
    const k = d.kpis || {};
    document.getElementById('meta-line').textContent = `Datom basis t=${d.basis_t} · Sequence #${d.seq} · Live stream active`;
    document.getElementById('k-runs').textContent = k.loops_completed || 0;
    document.getElementById('k-app').textContent = `${k.loops_approved||0} approved`;
    document.getElementById('k-score').textContent = k.loops_completed ? `${k.avg_after_score}/100` : '--';
    document.getElementById('k-delta').textContent = `avg delta ${(k.avg_delta>=0?'+':'')}${k.avg_delta||0}`;
    document.getElementById('k-proofs').textContent = `${k.bounded_proven||0}/${k.bounded_total||0}`;
    document.getElementById('k-alerts').textContent = k.monitor_alerts || 0;
    document.getElementById('k-taste').textContent = k.taste_rules || 0;
    document.getElementById('k-locks').textContent = `${k.locked_spans||0} locked spans`;
    document.getElementById('ev-count').textContent = `${k.total_events||0} events`;

    const feed = document.getElementById('feed');
    const evs = d.recent_events || [];
    if(evs.length){
      feed.innerHTML = evs.map(e => `<div class=\"ev\"><div class=\"ev-top\"><span class=\"ev-kind\" style=\"color:${kindColor(e.kind)}\">#${e.seq} ${esc(e.kind)}</span><span class=\"ev-meta\">${esc(e.template_id||e.run_id||'')}</span></div><div class=\"ev-body\">${esc(fmtEventBody(e))}</div></div>`).join('');
    }

    const craft = [...(d.taste_rules||[]).map(t=>({t:'STYLE',k:t.kind,txt:t.rule,meta:t.tag})), ...(d.locked_spans||[]).map(l=>({t:'LOCK',k:'lock',txt:l.snippet,meta:`line ${l.line}`}))];
    document.getElementById('craft-count').textContent = craft.length;
    if(craft.length){
      document.getElementById('craft-list').innerHTML = craft.slice(0,8).map(c=>`<div class=\"rule-row\"><span><strong style=\"color:${c.t==='LOCK'?'var(--warn)':'var(--blue)'}\">${esc(c.t)}</strong> ${esc(String(c.txt).slice(0,68))}</span><span class=\"pill\">${esc(c.meta)}</span></div>`).join('');
    }

    const runs = d.recent_runs || [];
    document.getElementById('runs-count').textContent = runs.length;
    if(runs.length){
      document.getElementById('runs-list').innerHTML = runs.slice(0,6).map(x=>`<div class=\"rule-row\"><span><strong>${esc(x.template_label||x.template_id)}</strong> · ${esc(x.title||'Screen')}</span><span class=\"pill pill-ok\">${x.before_score}→${x.after_score} (${x.elapsed_ms||0}ms)</span></div>`).join('');
    }

    if(d.eval){
      const ev = d.eval;
      document.getElementById('k-eval').textContent = `${ev.templates_passed}/${ev.templates_total}`;
      document.getElementById('k-eval-s').textContent = `${ev.elapsed_ms}ms · ${ev.fixtures_per_template} fixtures`;
      document.getElementById('eval-pill').textContent = ev.ok ? 'ALL PASSED' : 'NEEDS ATTENTION';
      document.getElementById('eval-pill').className = 'pill ' + (ev.ok ? 'pill-ok' : 'pill-warn');
      document.getElementById('eval-table').innerHTML = `<table><thead><tr><th>Template</th><th>Avg Before</th><th>Avg After</th><th>Delta</th><th>Contracts</th><th>Bounded Proofs</th><th>Blast Radius</th><th>Latency</th><th>Status</th></tr></thead><tbody>` +
        (ev.results||[]).map(r=>`<tr><td><strong>${esc(r.label)}</strong> <span class=\"sub mono\">${esc(r.template_id)}</span></td><td class=\"mono\">${r.avg_before}</td><td class=\"mono\">${r.avg_after}</td><td class=\"mono\" style=\"color:${r.avg_delta>=0?'var(--ok)':'var(--err)'}\">${r.avg_delta>=0?'+':''}${r.avg_delta}</td><td class=\"mono\">${r.contracts_pct}%</td><td class=\"mono\">${r.bounded_proven}/${r.bounded_total}</td><td class=\"mono\">${r.avg_spans} lines</td><td class=\"mono\">${r.avg_ms}ms</td><td><span class=\"pill ${r.pass?'pill-ok':'pill-warn'}\">${r.pass?'PASS':'CHECK'}</span></td></tr>`).join('') + `</tbody></table>`;
    }
  }catch(_){}
}
async function runEval(){
  const b = document.getElementById('btn-eval');
  b.disabled = true; b.textContent = 'Running benchmark...';
  try{ await fetch('/api/telemetry/eval', {method:'POST'}); await refresh(); }
  finally{ b.disabled = false; b.textContent = 'Run template benchmark'; }
}
fetch('/demo.mp4',{method:'HEAD'}).then(r=>{if(r.ok) document.getElementById('demo-link').style.display='inline-flex';}).catch(()=>{});
if(location.hostname==='127.0.0.1'||location.hostname==='localhost'){
  document.getElementById('studio-link').href='http://127.0.0.1:4141/';
}
refresh();
setInterval(refresh, 1500);
</script>
</body>
</html>")

;; ── HTTP Server Handler ─────────────────────────────────────────────────────

(defn- json-resp [status m]
  {:status status
   :headers {"content-type" "application/json; charset=utf-8"
             "access-control-allow-origin" "*"}
   :resp-body (ec.data.json/encode m)})

(defn handler [store]
  (fn [conn]
    (let [path   (or (:path conn) "/")
          method (str/upper-case (or (:method conn) "GET"))]
      (cond
        (= method "OPTIONS")
        {:status 204
         :headers {"access-control-allow-origin" "*"
                   "access-control-allow-methods" "GET,POST,OPTIONS"
                   "access-control-allow-headers" "content-type"}
         :resp-body ""}

        (and (= method "GET") (= path "/"))
        {:status 200
         :headers {"content-type" "text/html; charset=utf-8"}
         :resp-body DASHBOARD-HTML}

        (and (= method "GET") (= path "/health"))
        (json-resp 200 {:ok true :service "enchant-design-telemetry" :seq @(:seq store)})

        (and (= method "GET") (= path "/api/telemetry/summary"))
        (json-resp 200 (summary-of store))

        (and (= method "GET") (= path "/api/telemetry/events"))
        (let [since (try (int (read-string (str (or (get-in conn [:query "since"]) "0")))) (catch _ 0))
              evs   (filterv #(> (or (get % "seq") 0) since) @(:events store))]
          (json-resp 200 {:ok true :seq @(:seq store) :events evs}))

        (and (= method "POST") (= path "/api/telemetry/event"))
        (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
              rec  (record-event! store body)]
          (json-resp 200 {:ok true :seq (get rec "seq")}))

        (and (= method "GET") (= path "/api/telemetry/taste"))
        (json-resp 200 {:ok true :taste_rules @(:taste store) :locked_spans @(:locks store)})

        (and (= method "POST") (= path "/api/telemetry/taste"))
        (let [body (try (ec.data.json/decode (str (:body conn))) (catch _ {}))
              rec  (record-event! store (assoc body "kind" "taste.saved"))]
          (json-resp 200 {:ok true :seq (get rec "seq") :taste_rules @(:taste store)}))

        (and (= method "POST") (= path "/api/telemetry/eval"))
        (let [rep (run-template-eval-suite! {:on-telemetry #(record-event! store %)})]
          (reset! (:eval store) rep)
          (json-resp 200 rep))

        (and (or (= method "GET") (= method "HEAD")) (= path "/demo.mp4"))
        (let [mp4 "apps/design/dist/demo.mp4"]
          (if (ec.io.files/file? mp4)
            {:status 200
             :headers {"content-type" "video/mp4"}
             :resp-body (if (= method "HEAD") "" (ec.io.files/read mp4))}
            {:status 404 :headers {"content-type" "text/plain"} :resp-body "Demo video not generated yet"}))

        :else
        {:status 404 :headers {"content-type" "text/plain"} :resp-body "Not found"}))))

(defn start!
  ([]
   (let [host (or (ec.sys/env "TELEMETRY_HOST") "127.0.0.1")
         tailnet-host (ec.sys/env "TAILNET_HOST")
         port (let [p (ec.sys/env "TELEMETRY_PORT")] (if (and p (not= "" p)) (int (read-string p)) 4143))]
     (start! host port tailnet-host)))
  ([host port tailnet-host]
   (let [store (create-store!)
         ;; Seed initial template benchmark so the dashboard is immediately informative
         _     (try
                 (let [rep (run-template-eval-suite! {:on-telemetry #(record-event! store %)})]
                   (reset! (:eval store) rep))
                 (catch _ nil))
         h     (handler store)
         srv   (ec.http/serve! host port h)
         extra (when (and (string? tailnet-host) (not (str/blank? tailnet-host)) (not= tailnet-host host))
                 (ec.http/serve! tailnet-host port h))]
     (println (str "[design-telemetry] Listening at http://" host ":" (:port srv)))
     (when extra
       (println (str "[design-telemetry] Also listening on tailnet http://" tailnet-host ":" (:port extra))))
     {:store store :server srv :tailnet-server extra})))

(when (= (ec.sys/env "DESIGN_TELEMETRY_NO_AUTORUN") nil)
  (start!)
  (loop [] (ec.system.process/sleep 60000) (recur)))

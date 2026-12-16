(ns test.ec.compiler.lean-inventory
  (:require [logic.kernel.bundle :as bundle] [logic.lean :as lean] [logic.lean.inventory :as inventory] [logic.kernel :as kernel]
            [logic.lean.receipts :as receipts] [logic.lean.content :as content] [logic.lean.modules :as modules]))

(defn check [label expected actual]
  (when-not (= expected actual)
    (throw (ex-info label {:expected expected :actual actual}))))

(let [source "tests/fixtures/lean/functions.ndjson"
      entries (inventory/manifest source)
      file (str (ec.sys/tmp-dir) "/lean-inventory-" (ec.sys/pid) "-" (ec.sys/unique-id) ".jsonl")
      make-report (fn [policy]
                    (let [rows (atom [])
                          summary (kernel/audit-file source policy 30000 #(swap! rows conj %))]
                      (conj @rows {:summary summary})))
      inspect (fn [rows]
                (ec.io.files/write file (lean/encode {:records rows}))
                (try (inventory/reconcile entries file)
                     (catch Exception e (:reason (ex-data e)))))
      accepted (make-report kernel/classical) denied (make-report {})
      last-i (dec (count accepted))
      summary [last-i :summary]
      dep (first (keep-indexed #(when (= :dependent (:status %2)) %1) denied))]
  (try
    (check "manifest cardinality" 60 (count entries))
    (let [progress (fn [rows limit]
                     (ec.io.files/write file (lean/encode {:records rows}))
                     (try (inventory/progress entries file limit)
                          (catch Exception e (:reason (ex-data e)))))
          part (progress (take 2 accepted) 30000)
          all (progress (butlast accepted) 30000)
          failed (progress denied 30000)]
      (check "next expected entry" [2 58 (nth entries 2)]
             [(:observed part) (:pending part) (:next part)])
      (check "no receipt without summary" [:diagnostic nil nil false 0 false]
             [(:scope all) (:inventory all) (:reported-status all) (:terminal all)
              (:pending all) (:compiler-proof-authority all)])
      (check "terminal failures" [true (get-in failed [:counts "failed"])]
             [(:terminal failed) (get-in failed [:failures "axiom"])])
      (check "prefix order" :entry (progress [(second accepted)] 30000))
      (check "prefix allowance" :limit (progress [(assoc (first accepted) :group-steps 30000)] 30000))
      (check "terminal allowance" :limit (progress accepted 30001))
      (check "terminal totals" :summary (progress (assoc-in accepted [last-i :summary :total] 0) 30000)))
    (check "complete inventory" "checked" (:reported-status (inspect accepted)))
    (let [r (inspect denied)]
      (check "consistent failed inventory" "unverified" (:reported-status r))
      (check "forbidden axioms are declared" #{["propext"] ["Quot" "sound"]} (set (:declared-axioms r)))
      (check "forbidden axioms not admitted" [] (:admitted-axioms r)))
    (check "duplicated entry" :entry (inspect (assoc accepted 1 (first accepted))))
    (check "changed kind" :entry (inspect (assoc-in accepted [0 :kind] :other)))
    (check "truncated" :missing-summary (inspect (butlast accepted)))
    (check "early summary" :early-summary (inspect [(last accepted)]))
    (check "appended event" :after-summary (inspect (conj accepted (first accepted))))
    (check "null summary before terminal summary" :early-summary
           (inspect (concat (butlast accepted) [{:summary nil} (last accepted)])))
    (check "false count" :summary (inspect (assoc-in accepted (conj summary :checked) 59)))
    (check "forged success" :summary (inspect (assoc-in denied (conj summary :status) :checked)))
    (check "wrong axioms" :axioms (inspect (assoc-in accepted (conj summary :axioms) [])))
    (check "budget overflow" :limit (inspect (assoc-in accepted [0 :group-steps] 30001)))
    (check "exhaustion cannot produce success" :limit
           (inspect (assoc-in accepted [0 :group-steps] 30000)))
    (let [ok (first (keep-indexed #(when (= :checked (:status %2)) %1) denied))
          bad (first (keep-indexed #(when (= :failed (:status %2)) %1) denied))
          exhausted (assoc-in denied [bad :reason] :reduction-budget)]
      (doseq [i [ok dep bad]]
        (check "only a budget failure may exhaust a mixed audit" :limit
               (inspect (assoc-in denied [i :group-steps] 30000))))
      (check "premature exhaustion" :limit (inspect exhausted))
      (check "actual exhaustion remains unverified" "unverified"
             (:reported-status (inspect (assoc-in exhausted [bad :group-steps] 30000)))))
    (check "unknown dependency" :dependency (inspect (assoc-in denied [dep :dependency] ["missing"])))
    (finally (ec.io.files/rm-rf file))))

(let [entries (inventory/manifest "tests/fixtures/lean/functions.ndjson")
      ok "Checked 60 declarations with no errors\n"
      axioms "axiom Quot.sound.{u} ...\naxiom propext ...\n"
      compare-log (fn [text]
                    (try (:reference-count (inventory/compare-reference entries text))
                         (catch Exception e (:reason (ex-data e)))))]
  (check "independent totals" 60 (compare-log (str axioms ok)))
  (check "wrong external count" :reference-count
         (compare-log (str axioms "Checked 59 declarations with no errors\n")))
  (check "external trailing error" :reference-count (compare-log (str axioms ok "failed\n")))
  (check "external missing axiom" :reference-axioms (compare-log ok))
  (check "external duplicate axiom" :reference-axioms (compare-log (str axioms axioms ok)))
  (check "external changed axiom" :reference-axioms
         (compare-log (str "axiom sorryAx ...\naxiom propext ...\n" ok))))

;; The file reader pages its wire tables while in-memory editing keeps
;; vectors. Cross page boundaries and retain the first graph snapshot.
(let [source "tests/fixtures/lean/reverse.ndjson"
      plain (lean/decode (File/read! source))
      [paged early] (lean/fold-file source (fn [old g _] (or old g)) nil)
      rows (:records plain)
      boundary (first (keep-indexed #(when (= 64 (get %2 "ie")) %1) rows))
      file (str (ec.sys/tmp-dir) "/lean-pages-" (ec.sys/pid) "-" (ec.sys/unique-id) ".ndjson")
      bad (fn [id]
            (ec.io.files/write file (lean/encode {:records (assoc-in rows [boundary "ie"] id)}))
            (try (lean/fold-file file (fn [x _ _] x) nil) :accepted
                 (catch Exception e (:index (ex-data e)))))]
  (try
    (check "ordered declarations" (:declarations plain) (:declarations paged))
    (check "wire names" (:names plain)
           (mapv #(lean/name-at paged %) (range (count (:names plain)))))
    (doseq [i [0 63 64 65 127 128 129 834]]
      (check "paged expression" (lean/term plain i) (lean/term paged i)))
    (check "retained graph unchanged" 1
           (count (filter #(= :types (:kind %)) (vals (:declarations early)))))
    (check "reject duplicate at page boundary" 63 (bad 63))
    (check "reject skipped page index" 65 (bad 65))
    (finally (ec.io.files/rm-rf file))))

;; Two independently numbered exports share 17 declarations. Iff.intro
;; also has different local labels, which are irrelevant to the kernel.
(let [source "tests/fixtures/lean/reverse.ndjson"
      plain (content/catalog source)
      other (content/catalog "tests/fixtures/lean/functions.ndjson")
      graph (lean/decode (File/read! source))
      rows (:records graph)
      file (str (ec.sys/tmp-dir) "/lean-catalog-" (ec.sys/pid) "-" (ec.sys/unique-id) ".ndjson")
      compare-rows (fn [records]
                     (ec.io.files/write file (lean/encode {:records records}))
                     (content/catalog file))
      i (dec (count rows))
      block (first (keep-indexed #(when (get %2 "inductive") %1) rows))
      final (lean/name-at graph (get-in rows [i "thm" "name"]))]
  (try
    (check "coalesce repeated content" 84 (count (content/combine plain other)))
    (check "catalog order independence" (content/combine other plain) (content/combine plain other))
    (check "repeated export" plain (content/combine plain plain))
    (let [alias (assoc (nth rows (dec i)) "ie" 835)
          copied (conj (vec (butlast rows)) alias (assoc-in (last rows) ["thm" "value"] 835))]
      (check "wire sharing independent" plain (compare-rows copied)))
    (let [bad (compare-rows (assoc-in rows [i "thm" "value"] 792))]
      (check "changed proof" false (= (get plain final) (get bad final)))
      (check "conflict identifies declaration" [:conflict final]
             (try (content/combine plain bad) nil
                  (catch Exception e [(:reason (ex-data e)) (:name (ex-data e))]))))
    (let [bad (compare-rows (assoc-in rows [block "inductive" "recs" 0 "rules" 0 "rhs"] 55))]
      (check "whole group changes" false (= (get plain ["List"]) (get bad ["List"])))
      (check "dependent fingerprint changes" false (= (get plain final) (get bad final)))
      (check "independent group remains stable" (get plain ["Eq"]) (get bad ["Eq"])))
    (check "missing dependency" :dependency
           (try
                (compare-rows (vec (remove #(contains? % "axiom") rows))) nil
                (catch Exception e (:reason (ex-data e)))))
    (finally (ec.io.files/rm-rf file))))

;; Editor indexes provide an import schedule. A shared module is emitted
;; once, before both of its consumers. External imports remain visible.
(let [entry (fn [name deps]
              {"module" name "version" 5 "decls" {"z" [] "a" []}
               "directImports" (mapv #(vector % false false false) deps)})
      index {"M" (entry "M" ["M.X" "M.Y"])
             "M.X" (entry "M.X" ["M.Z" "N"])
             "M.Y" (entry "M.Y" ["M.Z"])
             "M.Z" (entry "M.Z" [])}
      seen (atom [])
      summary (modules/schedule "M" #(get index %) #(swap! seen conj %))
      rejected (fn [records]
                 (try (modules/schedule "M" #(get records %) identity) nil
                      (catch Exception e (:reason (ex-data e)))))]
  (check "dependency first" ["M.Z" "M.X" "M.Y" "M"] (mapv :module @seen))
  (check "sorted roots" ["a" "z"] (:roots (first @seen)))
  (check "repeated names remain visible" [2 ["M.Z" "M.X" "M.Y" "M"]]
         [(:distinct-source-names summary) (get (:overlaps summary) "a")])
  (check "schedule scope" [:scheduled 4 8 ["N"] false]
         (mapv #(get summary %) [:status :modules :source-declarations :external-imports :compiler-proof-authority]))
  (check "cycle" :cycle (rejected (assoc index "M.Z" (entry "M.Z" ["M"]))))
  (check "missing module" :index (rejected (dissoc index "M.Y")))
  (check "misnamed index" :index (rejected (assoc-in index ["M" "module"] "M.X")))
  (check "unknown version" :index (rejected (assoc-in index ["M" "version"] 6)))
  (check "malformed import" :import (rejected (assoc-in index ["M" "directImports" 0 1] 1)))
  (check "reject unsafe name" :module-name (rejected (assoc index "M" (entry "M" ["M../other"])))))

;; A second proof of the same statement is an independent obligation.
;; Applying the identity function to a known proof supplies a valid variant.
(let [source "tests/fixtures/lean/reverse.ndjson"
      rows (:records (lean/decode (File/read! source)))
      file (str (ec.sys/tmp-dir) "/lean-bundle-" (ec.sys/pid) "-" (ec.sys/unique-id) ".ndjson")
      prefix (vec (butlast rows))
      variant (conj prefix
                    {"ie" 835 "lam" {"binderInfo" "default" "name" 3 "type" 792 "body" 3}}
                    {"ie" 836 "app" {"fn" 835 "arg" 834}}
                    (assoc-in (last rows) ["thm" "value"] 836))
      run (fn [records]
            (ec.io.files/write file (lean/encode {:records records}))
            (kernel/replay-bundle [source file] kernel/propext 30000))
      alter (fn [k n] (conj prefix (assoc-in (last rows) ["thm" k] n)))
      trace (atom [])
      again (kernel/replay-bundle [source source] kernel/propext 30000 #(swap! trace conj %))]
  (try
    (check "fresh bundle" [:checked 82 72 10 41 0]
           (mapv #(get again %) [:status :total :checked :reused :distinct-names :proof-variants]))
    (check "audit occurrences" 82 (count @trace))
    (check "all reuse follows local admission" 10
           (count (filter #(= :reused (:status %)) (drop 41 @trace))))
    (check "first file entirely cold" true (every? #(= :checked (:status %)) (take 41 @trace)))
    (check "check alternate proof" {:status :checked :reused 9 :proof-variants 1}
           (select-keys (run variant) [:status :reused :proof-variants]))
    (check "reject false alternate proof" :conclusion (:reason (run (alter "value" 792))))
    (check "reject changed statement" :conflict (:reason (run (alter "type" 643))))
    (check "no declaration leakage across files" :dependency
           (:reason (run (vec (remove #(get % "axiom") rows)))))
    (check "strict policy on next call" :axiom
           (:reason (kernel/replay-bundle [source] {} 30000)))
    (check "reduction limit on next call" :reduction-budget
           (:reason (kernel/replay-bundle [source] kernel/propext 1)))
    (check "empty bundle" :empty-bundle (:reason (kernel/replay-bundle [] {} 30000)))
    (finally (ec.io.files/rm-rf file))))

(let [paths ["tests/fixtures/lean/reverse.ndjson" "tests/fixtures/lean/reverse.ndjson"]
      file (str (ec.sys/tmp-dir) "/lean-receipt-" (ec.sys/pid) "-" (ec.sys/unique-id) ".jsonl")
      events (atom [])
      summary (kernel/replay-bundle paths kernel/propext 30000 #(swap! events conj %) 4)
      rows (conj @events summary)
      inspect (fn [xs]
                (ec.io.files/write file (lean/encode {:records xs}))
                (try (:inventory (receipts/reconcile paths file 30000 [["propext"]]))
                     (catch Exception e (:reason (ex-data e)))))]
  (try
    (check "bundle receipt" :matched (inspect rows))
    (check "each occurrence has its own peak even with a repeated path"
           (mapv (fn [part] (apply max (map :group-steps part))) [(take 41 rows) (take 41 (drop 41 rows))])
           (mapv :peak (:exports (receipts/reconcile paths file 30000 [["propext"]]))))
    (check "forged first admission" :event (inspect (assoc-in rows [0 :status] :reused)))
    (check "cannot finish at a file boundary" :truncated (inspect (take 41 rows)))
    (check "premature summary at file boundary" :event (inspect (conj (subvec rows 0 41) summary)))
    (check "missing last event of first export" :event
           (inspect (concat (take 40 rows) (drop 41 rows))))
    (check "wrong occurrence" :event (inspect (assoc-in rows [41 :name] ["Fake"])))
    (check "unexpected rejection" :event (inspect (assoc-in rows [0 :reason] :axiom)))
    (check "reuse cannot consume fuel" :steps (inspect (assoc-in rows [81 :group-steps] 1)))
    (check "missing terminal report" :truncated (inspect (butlast rows)))
    (check "wrong reuse count" :summary (inspect (assoc-in rows [82 :reused] 9)))
    (check "wrong allowed axioms" :summary (inspect (assoc-in rows [82 :axioms] [])))
    (check "extra receipt" :extra (inspect (conj rows summary)))
    (finally (ec.io.files/rm-rf file))))

;; The exported literal has no explicit edges to its constructors.
;; Vary one upstream group at a time without changing a single wire ID.
;; These are normalization tests only. No declaration is admitted here.
(let [row {"thm" {"name" 1 "levelParams" [] "type" 0 "value" 1}}
      key (fn [prior literal]
            (content/normalize prior {:names [[] ["literal"]] :terms [[:sort :zero] literal]}
                               row identity))
      changes? (fn [name term] (not= (key {name 11} term) (key {name 12} term)))
      n [:nat "7"] s [:string "7"]]
  (doseq [name [["Nat"] ["Nat" "zero"] ["Nat" "succ"]]]
    (check "numeral constructor dependency" true (changes? name n))
    (check "string includes code point arithmetic" true (changes? name s)))
  (doseq [name [["String"] ["String" "ofList"] ["List" "nil"] ["List" "cons"]
                ["Char"] ["Char" "ofNat"]]]
    (check "string constructor dependency" true (changes? name s))
    (check "numeral ignores string constructors" false (changes? name n)))
  (check "unrelated group" false (changes? ["Other"] s))
  (check "different literal values" false (= (key {} n) (key {} [:nat "8"]))))

;; A warm generation lives only inside a fixed-policy checker. Within
;; a bundle distinguish reuse in this call from an earlier generation.
(let [source "tests/fixtures/lean/reverse.ndjson"
      rows (:records (lean/decode (File/read! source)))
      file (str (ec.sys/tmp-dir) "/lean-warm-" (ec.sys/pid) "-" (ec.sys/unique-id) ".ndjson")
      prefix (vec (butlast rows))
      variant (conj prefix
                    {"ie" 835 "lam" {"binderInfo" "default" "name" 3 "type" 792 "body" 3}}
                    {"ie" 836 "app" {"fn" 835 "arg" 834}}
                    (assoc-in (last rows) ["thm" "value"] 836))
      run (kernel/incremental kernel/propext 30000)
      write! (fn [data] (ec.io.files/write file (lean/encode {:records data})))
      counts (fn [result] (mapv #(get result %) [:status :checked :restored :reused :total]))]
  (try
    (check "cold" [:checked 41 0 0 41] (counts (run [source])))
    (let [events (atom []) result (run [source source] #(swap! events conj %))]
      (check "previous and current proofs" [:checked 62 10 10 82] (counts result))
      (check "warm event accounting" {:checked 62 :restored 10 :reused 10}
             (frequencies (map :status @events)))
      (check "restored judgments spend no fuel" true
             (every? #(zero? (:group-steps %)) (filter #(= :restored (:status %)) @events))))
    (write! variant)
    (check "new valid proof replaces one old proof" [:checked 32 9 0 41] (counts (run [file])))
    (write! (conj prefix (assoc-in (last rows) ["thm" "value"] 792)))
    (check "reject bad edit" :conclusion (:reason (run [file])))
    (write! variant)
    (check "failed edit preserves prior generation" [:checked 31 10 0 41] (counts (run [file])))
    (check "failed sink aborts snapshot" :unverified
           (:status (run [source] (fn [_] (throw "sink failed")))))
    (check "old proof was evicted" [:checked 32 9 0 41] (counts (run [source])))
    (write! prefix)
    (check "removed theorem" [:checked 31 9 0 40] (counts (run [file])))
    (check "reintroduced theorem checked again" [:checked 32 9 0 41] (counts (run [source])))
    (write! (vec (remove #(get % "axiom") rows)))
    (check "missing dependency cannot be restored" :dependency (:reason (run [file])))
    (check "policy is isolated" :axiom (:reason ((kernel/incremental {} 30000) [source])))
    (check "budget is isolated" :reduction-budget
           (:reason ((kernel/incremental kernel/propext 1) [source])))
    (finally (ec.io.files/rm-rf file))))

;; Both proofs finish at the same local node number, refer to the same
;; theorem and use only variables already present in the type. Reuse
;; requires equality of the whole local table, including both child IDs.
(let [good [:lambda [:sort :zero] [:lambda [:var 0] [:var 0]]]
      bad (assoc-in good [2 2] [:var 1])
      claim [:pi [:sort :zero] [:pi [:var 0] [:var 1]]]
      path (str (ec.sys/tmp-dir) "/proof-id-" (ec.sys/pid) "-" (ec.sys/unique-id))
      emit (fn [body]
             (lean/encode (lean/propose (lean/empty-graph) ["same"] [] claim body)))
      run (kernel/incremental {} 30000)
      check! (fn [body]
               (ec.io.files/write path (emit body))
               (run [path]))]
  (try
    (check "same wire root" (get-in (last (:records (lean/decode (emit good)))) ["thm" "value"])
           (get-in (last (:records (lean/decode (emit bad)))) ["thm" "value"]))
    (check "fresh local table" 1 (:checked (check! good)))
    (check "changed child" :conclusion (:reason (check! bad)))
    (check "changed node kind" :expected-type (:reason (check! (assoc good 0 :pi))))
    (check "failed tables did not replace prior admission" 1 (:restored (check! good)))
    (finally (ec.io.files/rm-rf path))))

(let [source "tests/fixtures/lean/reverse.ndjson"
      session (assoc (bundle/session) :retained (atom 8388608))]
  (check "bounded retained rows" [:bundle-budget :retained]
         (try (lean/fold-file source (fn [prior g row] (bundle/identify session prior g row)) {})
              (catch Exception e (mapv #(get (ex-data e) %) [:reason :phase])))))

;; The editable reader builds short pages and then returns vectors.
;; Compare with direct vector extension across exact and partial pages.
(doseq [n [0 1 63 64 65 127 128 129]]
  (let [indices (range n)
        rows (vec (concat (map #(hash-map "in" (inc %) "str" {"pre" 0 "str" "repeat"}) indices)
                          (map #(hash-map "il" (inc %) "succ" 0) indices)
                          (map #(hash-map "ie" % "natVal" (str %)) indices)))
        editable (lean/extend-graph (lean/empty-graph) rows)
        decoded (lean/decode (lean/encode editable))]
    (check "paged import preserves all editable tables" editable decoded)
    (when (pos? n)
      (let [proposal (lean/propose decoded ["fresh"] [] [:sort [:succ :zero]]
                                   [:const ["repeat"] [[:succ :zero]]])
            reference (first (keep #(get % "const") (:records proposal)))]
        (check "preserve first name and level indices" {"name" 1 "us" [1]} reference)))))

(let [g (lean/propose (lean/empty-graph) ["test"] [] [:sort [:max :zero :zero]]
                      [:const ["repeat"] [:zero]])]
  (check "contracting a level does not replace the original index" [0]
         (first (keep #(get-in % ["const" "us"]) (:records g)))))

(let [a "tests/fixtures/lean/fieldless.ndjson"
      b "tests/fixtures/lean/reverse.ndjson"
      dir (str (ec.sys/tmp-dir) "/lean-series-" (ec.sys/pid) "-" (ec.sys/unique-id))
      p (str dir ".first") q (str dir ".second")
      log! (fn [path files policy]
             (let [events (atom [])
                   result (kernel/replay-bundle files policy 30000 #(swap! events conj %))]
               (ec.io.files/write path (lean/encode {:records (conj @events result)}))))
      allowed [["propext"]]
      batches [[1 p []] [2 q allowed]]
      inspect (fn [files units policy]
                (try (receipts/reconcile-series files units 30000 policy)
                     (catch Exception e (:reason (ex-data e)))))]
  (try
    (log! p [a] {})
    (log! q [b b] kernel/propext)
    (let [r (inspect [a b b] batches allowed)]
      (check "separate policies" [:matched 94 10 0 2 false]
             (mapv #(get r %) [:inventory :total :reused :rechecked :batches :compiler-proof-authority])))
    (check "lost file" :truncated (inspect [a b b] [[1 p []]] []))
    (check "batch too large" :batch (inspect [a] [[2 p []]] []))
    (check "wrong order" :event (inspect [b a b] batches allowed))
    (check "missing expected axiom" :axioms (inspect [a] [[1 p []]] allowed))
    (check "unexpected axiom" :batch (inspect [b b] [[2 q allowed]] []))
    (log! q [a a] {})
    (let [r (inspect [a a a] [[1 p []] [2 q []]] [])]
      (check "rechecked in another session versus reused within it" [36 12 2 2 0]
             (mapv #(get r %) [:total :distinct-names :rechecked :reused :proof-variants])))
    (check "no double counting the same log" :batch (inspect [a a] [[1 p []] [1 p []]] []))
    (let [left (str dir ".left") right (str dir ".right")
          prop [:sort :zero]
          claim [:pi prop [:pi [:var 0] [:var 1]]]
          proof [:lambda prop [:lambda [:var 0] [:var 0]]]
          emit (fn [path log ty body]
                 (ec.io.files/write path (lean/encode (lean/propose (lean/empty-graph) ["claim"] [] ty body)))
                 (log! log [path] {}))
          combine #(inspect [left right] [[1 p []] [1 q []]] [])]
      (try
        (emit left p claim proof)
        (emit right q claim [:app [:lambda claim [:var 0]] proof])
        (let [merged (combine)]
          (check "retain alternative proof across batches" [2 1 1 0 0]
                 (mapv #(get merged %) [:total :distinct-names :proof-variants :rechecked :reused])))
        (emit right q [:pi prop claim] [:lambda prop proof])
        (check "incompatible checked declarations across batches" :conflict (combine))
        (finally (ec.io.files/rm-rf left) (ec.io.files/rm-rf right))))
    (finally (ec.io.files/rm-rf p) (ec.io.files/rm-rf q))))

;; These are inventory inputs only. No proof judgment is requested.
;; A shared node can change meaning across a declaration boundary if
;; it referred to its own group or lacked a literal dependency.
(let [path (str (ec.sys/tmp-dir) "/receipt-keys-" (ec.sys/pid) "-" (ec.sys/unique-id))
      digest #(ec.io.crypto/hex-encode (ec.io.crypto/sha256 (ec.data.json/encode %)))
      fresh (fn [{:keys [prior proofs]} g row]
              (let [[names block] (content/normalize prior g row digest)
                    [tag item] (first block)
                    proof? (= tag "thm")
                    key (digest (if proof? [[tag (dissoc item "value")]] block))]
                {:prior (reduce #(assoc %1 %2 key) prior names)
                 :proofs (if proof? (assoc proofs (first names) (get item "value")) proofs)}))
      compare! (fn [p]
                 (let [cold (second (lean/fold-file p fresh {:prior {} :proofs {}}))
                       new (content/fingerprints p)]
                   (check "receipt digests match fresh traversals" cold new)
                   (:proofs new)))
      input (fn [name term]
              (let [g (lean/propose (lean/empty-graph) name [] [:sort :zero] term)]
                (ec.io.files/write path (lean/encode (lean/propose g ["later"] [] [:sort :zero] term)))
                (let [proofs (compare! path)]
                  (check "dependency change affects the shared parent" false
                         (= (get proofs name) (get proofs ["later"]))))))]
  (try
    (input ["local"] [:app [:const ["local"] []] [:sort :zero]])
    (input ["Nat"] [:app [:sort :zero] [:nat "0"]])
    (input ["Char"] [:app [:sort :zero] [:string "x"]])
    (compare! "tests/fixtures/lean/reverse.ndjson")
    (finally (ec.io.files/rm-rf path))))

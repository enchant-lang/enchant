(ns test.ec.compiler.lean-coverage
  (:require [logic.lean.census :as census] [logic.lean.coverage :as coverage] [logic.lean :as lean] [logic.lean.modules :as modules] [logic.kernel :as kernel]))

(defn check [label expected actual]
  (when-not (= expected actual)
    (throw (ex-info label {:expected expected :actual actual}))))

(let [base (str (ec.sys/tmp-dir) "/lean-coverage-" (ec.sys/pid) "-" (ec.sys/unique-id))
      plan (str base ".plan") log (str base ".log") copy (str base ".copy") listing (str base ".json")
      source "tests/fixtures/lean/reverse.ndjson"
      pin (fn [path] {"path" path "sha256" (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (File/read! path)))})
      root "List.reverse_reverse"
      indices [{"module" "M.A" "imports" [] "roots" [root "Other"]}
               {"module" "M" "imports" [["M.A" false false true]] "roots" [root]}
               {"summary" {"modules" 2 "source-declarations" 3 "status" "scheduled"
                           "compiler-proof-authority" false}}]
      write! (fn [path rows] (ec.io.files/write path (lean/encode {:records rows})))
      inspect (fn [p files]
                (try (coverage/report p files log 30000 [["propext"]])
                     (catch Exception e (:reason (ex-data e)))))]
  (try
    (ec.io.files/write copy (File/read! source))
    (write! plan indices)
    (let [events (atom [])
          summary (kernel/replay-bundle [source copy] kernel/propext 30000 #(swap! events conj %))
          p (pin plan)
          a (assoc (pin source) "module" "M.A" "roots" [root])
          b (assoc (pin copy) "module" "M" "roots" [root])
          files [a b]]
      (write! log (conj @events summary))
      (let [prepare (fn [pairs]
                      (try (coverage/submission plan pairs 30000 [["propext"]])
                           (catch Exception e (:reason (ex-data e)))))
            submission (prepare [["M" copy]])]
        (check "pin all roots of a selected module" [p [b] 30000 [["propext"]] false]
               (mapv #(get submission %) ["plan" "exports" "limit" "axioms" "compiler-proof-authority"]))
        (check "do not silently drop unexported roots" :missing-root (prepare [["M.A" source]]))
        (check "module absent from schedule" :submission-order (prepare [["M.B" source]]))
        (check "reuse of one file for two modules" :submissions (prepare [["M" copy] ["M" copy]]))
        (check "duplicate module" :submission-order (prepare [["M" source] ["M" copy]]))
        (check "empty selection" :submissions (prepare []))
        (check "limit must be bounded" :limit
               (try (coverage/submission plan [["M" copy]] 1000001 [])
                    (catch Exception e (:reason (ex-data e))))))
      (let [entries [[["List" "reverse_reverse"] "thm" false false]
                     [["Other"] "def" true false]]
            data {"module" "M.A" "entries" entries "extra" []}
            _ (write! listing [data])
            prepare (fn []
                      (try (first (get (coverage/submission plan [["M.A" source listing]]
                                                           30000 [["propext"]] :eligible) "exports"))
                           (catch Exception e (:reason (ex-data e)))))
            chosen (prepare)
            result (inspect p [chosen b])]
        (check "retain unsafe root as unsubmitted" [[root] 2 1 [:unsafe] 1]
               [(get chosen "roots") (:matched result) (:unsubmitted result)
                (mapv :reason (get-in result [:exports 0 :source-gaps]))
                (get-in result [:exports 0 :compiled :matched])])
        (check "eligible selection is recomputed" :selection (inspect p [(assoc chosen "roots" []) b]))
        (check "must pin compiled table" :selection (inspect p [(dissoc chosen "compiled") b]))
        (write! listing [(update data "entries" conj [["generated"] "thm" false false])])
        (check "eligible selection requires every generated entry" :joint-selection (prepare)))
      (let [result (inspect p files)]
        (check "module occurrences" [3 2 1 false false]
               (mapv #(get result %) [:total :matched :unsubmitted :full-library :compiler-proof-authority]))
        (check "module evidence follows the submission order"
               [["M.A" 1 source 41 41 0 0] ["M" 0 copy 41 31 10 0]]
               (mapv (fn [{:keys [module unsubmitted closure]}]
                       [module unsubmitted (:path closure) (:total closure)
                        (:checked closure) (:reused closure) (:proof-variants closure)])
                     (:exports result)))
        (check "closure occurrences" 82 (get-in result [:receipt :total])))
      (let [data {"module" "M" "entries" [[["List" "reverse_reverse"] "thm" false false]
                                           [["List"] "def" false false]
                                           [["generated" 0 "42"] "thm" false false]
                                           [["loop"] "def" false true]
                                           [["native"] "def" true false]]
                  "extra" [["generated" 0]]}
            _ (ec.io.files/write listing (ec.data.json/encode data))
            pinned (get (coverage/submission plan [["M" copy listing]] 30000 [["propext"]]) "exports")
            check-files [a (first pinned)]
            compiled (get-in (inspect p check-files) [:exports 1 :compiled])]
        ;; A module with no editor roots may still own declarations.
        ;; Require a separately pinned table and at least one match.
        (let [empty-plan (-> indices (assoc-in [1 "roots"] [])
                                   (assoc-in [2 "summary" "source-declarations"] 2))
              select (fn [pairs] (try (get (coverage/submission plan pairs 30000 [["propext"]]) "exports")
                                      (catch Exception e (:reason (ex-data e)))))
              pairs [["M" copy listing]]]
          (write! plan empty-plan)
          (check "no evidence" :selection (select [["M" copy]]))
          (let [chosen (first (select pairs))
                report (inspect (pin plan) [a chosen])]
            (check "generated owner has no source credit" [[] 1 0 1]
                   [(get chosen "roots") (:matched report) (get-in report [:exports 1 :submitted])
                    (get-in report [:exports 1 :compiled :matched])])
            (check "can't drop scheduled roots" :selection (inspect (pin plan) [(assoc a "roots" []) chosen]))
            (ec.io.files/write listing (ec.data.json/encode (update data "entries" #(vec (rest %)))))
            (check "compiled table changed" :digest (inspect (pin plan) [a chosen]))
            (check "no matching safe declarations" :compiled-selection (select pairs)))
          (ec.io.files/write listing (ec.data.json/encode data))
          (write! plan indices))
        (let [other {"module" "M.A" "entries" [[["List" "reverse_reverse"] "thm" false false]
                                                    [["unused"] "def" true true]] "extra" []}
              full (str base ".all")
              read-report (fn [files listing-pin]
                            (try (coverage/compiled-report p files log 30000 [["propext"]] listing-pin)
                                 (catch Exception e (:reason (ex-data e)))))]
          (try
            (write! full [other data])
            (let [pinned (coverage/with-census {"plan" p "exports" check-files} full)
                  full-pin (get pinned "census")
                  r (read-report check-files full-pin)]
              (check "pin complete inventory" (pin full) full-pin)
              (check "all compiled rows counted once" [2 7 3 2 0 1 1 false false]
                     (mapv #(get (:compiled r) %) [:modules :entries :excluded :matched :unsubmitted
                                                   :missing :mismatched :full-library :compiler-proof-authority]))
              (check "compare owners without individual table files" 1
                     (get-in r [:exports 0 :compiled :matched]))
              (check "keep individual digest" (get (pin listing) "sha256")
                     (get-in r [:exports 1 :compiled :sha256]))
              (write! full [other (assoc data "extra" [])])
              (check "stale entire inventory" :digest (read-report check-files full-pin))
              (check "conflicting tables" :compiled-conflict (read-report check-files (pin full)))
              (write! full [other data])
              (let [subset-log (str base ".part") subset-events (atom [])
                    verdict (kernel/replay-bundle [copy] kernel/propext 30000 #(swap! subset-events conj %))]
                (try
                  (write! subset-log (conj @subset-events verdict))
                  (let [s (:compiled (coverage/compiled-report p [b] subset-log 30000 [["propext"]] full-pin))]
                    (check "overlap in another file does not count as owner submission" [1 1 3]
                           (mapv #(get s %) [:matched :unsubmitted :excluded])))
                  (finally (ec.io.files/rm-rf subset-log)))))
            (finally (ec.io.files/rm-rf full))))

        (check "all safe generated roots retain segmented names"
               ["«List».«reverse_reverse»" "«List»" "«generated».0.«42»"] (census/arguments "M" data))
        (check "compiled coverage is separate from source coverage"
               [5 1 1 [["generated" 0 "42"]] (get (pin listing) "sha256") false]
               (mapv #(get compiled %) [:total :matched :codegen-names :missing :sha256 :compiler-proof-authority]))
        (check "wrong declaration kind" [{:name ["List"] :expected "def" :actual "types"}]
               (:mismatched compiled))
        (check "partial and unsafe exclusions" [["loop"] ["native"]] (mapv :name (:excluded compiled)))
        (doseq [[reason invalid] [[:compiled-module (assoc data "module" "other")]
                                  [:compiled-duplicate (assoc-in data ["entries" 0 0] ["List"])]
                                  [:compiled-row (assoc-in data ["entries" 0 2] nil)]]]
          (check "malformed compiled input" reason
                 (try (census/arguments "M" invalid) (catch Exception e (:reason (ex-data e))))))
        (let [empty-table {"module" "M.A" "entries" [] "extra" []}
              run (fn [tables]
                    (write! listing tables)
                    (try (coverage/compiled-census plan listing)
                         (catch Exception e (:reason (ex-data e)))))
              totals (run [empty-table data])]
          (check "count module occurrences without claiming replay"
                 [2 1 3 5 3 2 1 1 1 {"thm" 2 "def" 3} false false]
                 (mapv #(get totals %) [:modules :empty :source-declarations :entries :candidates
                                         :excluded :partial :unsafe :codegen-names :kinds
                                         :compiler-proof-authority :full-library]))
          (write! listing [data data])
          (check "one claimant per module" :compiled-duplicate-module
                 (try (census/overlaps listing) (catch Exception e (:reason (ex-data e)))))
          (write! listing [(assoc empty-table "entries" [[["List"] "types" false false]]) data])
          (let [owners (census/overlaps listing)]
            (check "retain conflicts and count repeated names once"
                   [6 5 1 [{:name ["List"] :claims [["M.A" "types" false false] ["M" "def" false false]]}]]
                   (mapv #(get owners %) [:entries :distinct-names :shared-names :claims])))
          (check "truncated tables" :truncated (run [empty-table]))
          (check "wrong module order" :compiled-module (run [data empty-table]))
          (check "duplicate table" :compiled-module (run [empty-table empty-table]))
          (check "trailing table" :extra-module (run [empty-table data data])))
        (ec.io.files/write listing "{}")
        (check "changed compiled evidence" :digest (inspect p check-files)))
      (write! plan (assoc-in indices [0 "roots"] [root "List"]))
      (let [input (coverage/submission plan [["M.A" source] ["M" copy]] 30000 [["propext"]])
            output (inspect (get input "plan") (get input "exports"))]
        (check "generated manifest reconciles the bundle" [3 3 0 false]
               (mapv #(get output %) [:total :matched :unsubmitted :full-library])))
      (write! plan indices)
      (check "plan digest" :digest (inspect (assoc p "sha256" "bad") files))
      (check "export digest" :digest (inspect p (assoc-in files [1 "sha256"] "bad")))
      (check "duplicate path" :submissions (inspect p [a a]))
      (check "module order" :submission-order (inspect p [b a]))
      (check "absent from closure" :missing-root (inspect p (assoc-in files [0 "roots"] ["Other"])))
      (check "unscheduled dependency" :selection (inspect p (assoc-in files [0 "roots"] ["List"])))
      (check "repeat root" :selection (inspect p (assoc-in files [0 "roots"] [root root])))
      (let [alias "«List».reverse_reverse" names [root alias]]
        (write! plan (assoc-in indices [0 "roots"] names))
        (check "two spellings of one kernel name" :name-collision
               (inspect (pin plan) (assoc-in files [0 "roots"] names))))
      (write! plan [(second indices) (first indices) (last indices)])
      (check "forward import" :dependency-order (inspect (pin plan) [b a]))
      (write! plan indices)
      (write! log @events)
      (check "receipt missing summary" :truncated (inspect p files))
      (write! plan (butlast indices))
      (check "schedule missing summary" :truncated (inspect (pin plan) files)))
    (finally (doseq [path [copy log plan listing]] (ec.io.files/rm-rf path)))))

;; Never identify a numeric index with a quoted string or a literal
;; dot with a namespace separator.
(let [name "_private.Mathlib.0.initFn._@.«a..bλ».«35».3550616581"
      encoded (modules/export-argument name)
      parts ["_private" "Mathlib" 0 "initFn" "_@" "a..bλ" "35" 3550616581]]
  (check "numeric and quoted" parts (modules/kernel-name name))
  (check "export spelling" "«_private».«Mathlib».0.«initFn».«_@».«a..bλ».«35».3550616581" encoded)
  (check "round trip" parts (modules/kernel-name encoded))
  (doseq [bad ["" ".A" "A." "A..B" "«open" "a«b»" "a\nb" "A.007"]]
    (check "invalid name" true
           (try (modules/kernel-name bad) false (catch Exception e true)))))

(check "quotient policy has no choice" (dissoc kernel/classical ["Classical" "choice"])
       (kernel/policy "quot"))
(check "receipt names are stable" [["propext"] ["Quot" "sound"]] (kernel/policy-names "quot"))
(check "unknown policy" :axiom-policy
       (try (kernel/policy "auto") (catch Exception e (:reason (ex-data e)))))

;; Two disjoint owner tables can share one complete closure. The
;; receipt still describes exactly one replay of that file.
(let [input "tests/fixtures/lean/reverse.ndjson"
      base (str (ec.sys/tmp-dir) "/lean-joint-" (ec.sys/pid) "-" (ec.sys/unique-id))
      [plan log left right listing :as paths] (mapv #(str base %) [".plan" ".log" ".left" ".right" ".all"])
      write! (fn [path rows] (ec.io.files/write path (lean/encode {:records rows})))
      a {"module" "M.A" "entries" [[["List"] "types" false false]] "extra" []}
      b {"module" "M" "entries" [[["List" "reverse_reverse"] "thm" false false]] "extra" []}
      submit (fn []
               (try
                 (coverage/submission plan [["M.A" input left] ["M" input right]] 30000 [["propext"]])
                 (catch Exception e (:reason (ex-data e)))))
      events (atom [])]
  (try
    (write! plan [{"module" "M.A" "roots" ["List"] "imports" []}
                  {"module" "M" "roots" ["List.reverse_reverse"] "imports" [["M.A" false false true]]}
                  {"summary" {"status" "scheduled" "modules" 2 "source-declarations" 2
                              "compiler-proof-authority" false}}])
    (write! left [a])
    (write! right [b])
    (write! listing [a b])
    (let [plan! (fn [width roots] (coverage/export-plan plan listing width roots))
          normal (plan! 2 2)]
      (check "plan counts occurrences" [2 2 0 2 [] [] false false]
             (mapv #(get normal %) [:modules :entries :excluded :candidates :no-candidates
                                    :source-gaps :full-library :compiler-proof-authority]))
      (check "combine disjoint owners" [{:owners ["M.A" "M"] :roots 2 :end :last}] (:exports normal))
      (let [jobs (atom [])]
        (check "streaming preserves summary" normal
               (coverage/export-plan plan listing 2 2 #(swap! jobs conj %)))
        (check "complete ordered argument list"
               [(assoc (first (:exports normal)) :index 0 :tables [a b]
                       :args ["«List»" "«List».«reverse_reverse»"])] @jobs))
      (check "owner limit" [:owners :last] (mapv :end (:exports (plan! 1 2))))
      (check "root target" [:roots :last] (mapv :end (:exports (plan! 2 1))))
      (check "invalid export width" :export-limits
             (try (plan! 0 2) (catch Exception e (:reason (ex-data e)))))
      (write! listing [a (update b "entries" conj (first (get a "entries")))])
      (check "one repeated claim splits the owners" [:overlap :last] (mapv :end (:exports (plan! 2 4))))
      (check "large single module is never truncated"
             [{:owners ["M.A"] :roots 1 :end :roots} {:owners ["M"] :roots 2 :end :oversized}]
             (:exports (plan! 2 1)))
      (let [jobs (atom [])]
        (coverage/export-plan plan listing 2 1 #(swap! jobs conj %))
        (check "flush resets owner tables"
               [[0 ["M.A"] 1] [1 ["M"] 2]]
               (mapv (fn [job] [(:index job) (mapv #(get % "module") (:tables job))
                                (count (:args job))]) @jobs)))
      (write! listing [(assoc-in a ["entries" 0 2] true) (assoc b "entries" [])])
      (let [gaps (plan! 2 2)]
        (check "no eligible entries" [["M.A" "M"] 1 0 []]
               (mapv #(get gaps %) [:no-candidates :excluded :candidates :exports]))
        (check "source gaps stay visible" [:unsafe :missing] (mapv :reason (:source-gaps gaps))))
      (write! listing [a b]))
    (let [verdict (kernel/replay-bundle [input] kernel/propext 30000 #(swap! events conj %))]
      (write! log (conj @events verdict)))
    (let [single (coverage/job-submission plan listing 1 2 [[1 input]] 30000 [["propext"]])]
      (check "skip an earlier job" ["M"] (mapv #(get % "module") (get single "exports"))))
    (let [jobs (fn [pairs] (coverage/job-submission plan listing 2 2 pairs 30000 [["propext"]]))
          attempt (fn [pairs] (try (jobs pairs) (catch Exception e (:reason (ex-data e)))))
          manifest (ec.data.json/decode (ec.data.json/encode (jobs [[0 input]])))
          report (fn [files]
                   (try (coverage/compiled-report (get manifest "plan") files log 30000
                                                  [["propext"]] (get manifest "census"))
                        (catch Exception e (:reason (ex-data e)))))
          files (get manifest "exports")
          result (report files)]
      (check "planned owner tables survive transport" [a b]
             (mapv #(ec.data.json/decode (get-in % ["compiled" "json"])) files))
      (check "job pins a joint replay" [2 2 41]
             [(:matched result) (get-in result [:compiled :matched]) (get-in result [:receipt :total])])
      (check "modified inline table" :digest (report (assoc-in files [0 "compiled" "json"] "{}")))
      (check "ambiguous table" :digest (report (assoc-in files [0 "compiled" "path"] left)))
      (check "job outside plan" :export-index (attempt [[1 input]]))
      (doseq [pairs [[] [[-1 input]] [[1 input] [0 left]] [[0 input] [0 left]] [[0 input] [1 input]]]]
        (check "invalid job selection" :export-selection (attempt pairs))))
    (let [pinned (coverage/with-census (submit) listing)
          result (coverage/compiled-report (get pinned "plan") (get pinned "exports")
                                           log 30000 [["propext"]] (get pinned "census"))
          [first-owner other] (:exports result)]
      (check "one replay, two owners" [2 2 41 41 "M.A" nil]
             [(:matched result) (get-in result [:compiled :matched]) (get-in result [:receipt :total])
              (get-in first-owner [:closure :total]) (:shared-with other) (:closure other)]))
    (write! right [(update b "entries" conj (first (get a "entries")))])
    (check "shared claim requires independent exports" :joint-overlap (submit))
    (write! right [(update b "entries" conj [["absent"] "def" false false])])
    (check "omitted compiled declaration" :joint-selection (submit))
    (write! right [(assoc b "entries" [[["List" "nil"] "ctors" false false]])])
    (check "source root belongs to a different declaration" :joint-selection (submit))
    (finally (doseq [p paths] (ec.io.files/rm-rf p)))))

;; A joint export spans a module checked separately. Log order follows
;; each invocation, while the report must follow the source schedule.
(let [source "tests/fixtures/lean/reverse.ndjson"
      base (str (ec.sys/tmp-dir) "/lean-series-" (ec.sys/pid) "-" (ec.sys/unique-id))
      [plan listing copy x y third z ma mb mc :as paths]
      (mapv #(str base %) [".plan" ".all" ".copy" ".x" ".y" ".third" ".z" ".ma" ".mb" ".mc"])
      write! (fn [path rows] (ec.io.files/write path (lean/encode {:records rows})))
      table (fn [m name kind] {"module" m "entries" [[name kind false false]] "extra" []})
      a (table "M.A" ["List"] "types") b (table "M.B" ["List" "reverse"] "def")
      c (table "M.C" ["List" "reverse_reverse"] "thm")
      prepare (fn [pairs] (coverage/with-census (coverage/submission plan pairs 30000 [["propext"]]) listing))
      inspect (fn [pairs] (try (coverage/series-report pairs) (catch Exception e (:reason (ex-data e)))))]
  (try
    (ec.io.files/write copy (File/read! source))
    (ec.io.files/write third (File/read! source))
    (write! plan [{"module" "M.A" "roots" ["List"] "imports" []}
                  {"module" "M.B" "roots" ["List.reverse"] "imports" []}
                  {"module" "M.C" "roots" ["List.reverse_reverse"] "imports" [["M.B" false false true]]}
                  {"summary" {"modules" 3 "source-declarations" 3 "status" "scheduled"
                              "compiler-proof-authority" false}}])
    (write! listing [a b c])
    (doseq [[file log] [[source x] [copy y] [third z]]]
      (let [events (atom []) result (kernel/replay-bundle [file] kernel/propext 30000 #(swap! events conj %))]
        (write! log (conj @events result))))
    (let [joint (prepare [["M.A" source a] ["M.C" source c]])
          single (prepare [["M.B" copy b]])
          report (inspect [[single y] [joint x]])]
      ;; Seven arguments used to fail dispatch before reading any files.
      (let [run (fn [args] (ec.sys/cmd "./bin/ec" (into ["run" "examples/proof/coverage.ec" "--" "--batches"] args) {}))
            args [mb y mc z ma x]]
        (doseq [[file owner export table] [[ma "M.A" source a] [mb "M.B" copy b] [mc "M.C" third c]]]
          (ec.io.files/write file (ec.data.json/encode (prepare [[owner export table]]))))
        (let [[out code] (run args)]
          (check "batch CLI exit" 0 code)
          (let [summary (ec.data.json/decode out)]
            (check "three CLI batches" [3 123 ["M.A" "M.B" "M.C"]]
                   [(get-in summary ["receipt" "batches"]) (get-in summary ["receipt" "total"])
                    (mapv #(get % "module") (get summary "exports"))])))
        (check "incomplete pair" false (zero? (second (run (pop args))))))
      (check "series order" ["M.A" "M.B" "M.C"] (mapv :module (:exports report)))
      (check "two independent logs" [82 2 41 3 3 "M.A"]
             [(get-in report [:receipt :total]) (get-in report [:receipt :batches])
              (get-in report [:receipt :distinct-names]) (:matched report)
              (get-in report [:compiled :matched]) (get-in report [:exports 2 :shared-with])])
      (check "same proof charged again" (get-in report [:receipt :rechecked])
             (get-in (inspect [[joint x] [single y]]) [:receipt :rechecked]))
      (check "changed limits" :batch-profile (inspect [[joint x] [(assoc single "limit" 1) y]]))
      (check "duplicate export" :duplicate-export (inspect [[joint x] [joint y]]))
      (check "duplicate owner" :duplicate-owner
             (inspect [[joint x] [(prepare [["M.A" copy a]]) y]]))
      (check "reversed owner order" :submission-order
             (inspect [[(update joint "exports" #(vec (reverse %))) x] [single y]]))
      (check "swapped log" :event (inspect [[joint y] [single x]])))
    (finally (doseq [p paths] (ec.io.files/rm-rf p)))))

# bl.check — the gate that says a change did not regress the proofs

`bl check` is the one command a developer runs before committing, and the one
a git hook runs for them. It reads every source, measures it with the
compiler's own analyses, compares the measurement against a committed
baseline, and answers one question: **is anything worse than the baseline?**

The measurement per file:

- **diagnostics** — the warnings the compiler and its engines produce
  (`lsp/diagnostics`).
- **smells** — the default deodorant set, safe + idiomatic (`bl lint`'s count).
- **functions** — every top-level definition, with the facts the compiler
  PROVED about it: is it pure? does it terminate? what does it return? is it
  native-eligible? A function is native-eligible when it is pure AND
  terminating — the two theorems that make a native offload sound — so the
  count is derived from the same summary the other two badges read.

The baseline lives in `.bl-check.edn`, keyed by path relative to the command's
cwd. It is meant to be committed: it is the record of the accepted state, and
a reviewer sees a regression when this file and the code disagree. The file
holds the aggregate metrics, each source's sha256 (so `--changed` can tell
which sources moved), and the NAMES of the pure, terminating and
native-eligible functions (so a lost proof names the function that lost it).

The regression rule, applied per file:

- more diagnostics than the baseline → fail;
- more smells than the baseline → fail;
- a file the baseline parses and the run does not → fail;
- a file the baseline analyzed that now requires a namespace no source path of
  the check provides → fail, as `unavailable`. That is its own state, not
  `:unreadable`: a namespace a build generates (into a directory it passes to
  `bl js build -p`) is not on the project's paths, so the file is reported as
  `unavailable=NS`, and `bl check -p DIR` analyzes it as the build compiles it;
- a function the baseline records as pure, terminating or native-eligible that the run does not →
  fail, named;
- any undefined var → fail, named, whatever the baseline says. A reference to
  a var that does not exist is never an accepted state.

Undefined vars come from `system.undefined`: the source is compiled form by
form in an isolated env fork, never run (only its header
forms and macros are evaluated, into the fork). Every global reference the
compiler emits is collected and, after the last form, resolved through the
runtime's candidates in the runtime's order — the source's own definitions,
refer, core, sugar; a qualified member through `Env/fetch_exact`. They are
also counted among the diagnostics. A test file — `bl.test/test-file?`, the
predicate `bl test` picks its corpus with — compiles with the test library in
core, as `bl test` runs it; in any other file `deftest`, `is` and the rest of
that library are undefined. The same walk reports a call through a LOCAL that
holds a known non-function value and has the name of a var it shadows
(`(let [first (plan …)] (first xs))` calls the map); that is a diagnostic,
counted like any other, but not an absolute failure. A source that does not compile reports
`:undefined-coverage {:complete false}` and no findings rather than a guess.

Improvements never fail. `--update` records the current state as the new
baseline. With no baseline at all, `bl check` prints the metrics and tells you
to create one; that first run is a measurement, not a verdict.

Human-mode checks report progress on stderr every five seconds during long
runs. `--json` is quiet by default. Set `BL_CHECK_PROGRESS=0` to turn progress
off or `BL_CHECK_PROGRESS=1` to enable it for JSON and add per-file timings.

```beam-lisp
(ns bl.check
  (:require [bl.util :as u] [bl.lint :as lint] [bl.fix :as fix] [deodorant] [lsp] [typed] [data.single-flight :as flight] [data.bounded-cache :as cache] [runtime.activity :as activity] [data.provenance :as provenance] [system.undefined :as undefined] [reload.ward :as ward] [reader-node :as rn]))
```

## Which sources a check reads

A directory argument expands to every loader source beneath it. A build
output, a dependency checkout, vendored research and test fixtures are not
the project's own source, so the walk skips them: a gate measures the code
you own.

```beam-lisp
(def baseline-name
  "The committed baseline, at the command's cwd."
  ".bl-check.edn")

(defn- skipped-path?
  "A path a check never reads: build output, dependencies, vendored research,
   the git directory, and test fixtures."
  [p]
  (or (some (fn [seg] (includes? p (str "/" seg "/")))
            ["_build" "deps" "research" ".git"])
      (includes? p "/test/fixtures/")))

(defn collect-paths
  "Expand targets, pruning excluded directories before reading their children."
  [args]
  (into []
    (filter (fn [p] (not (skipped-path? p)))
      (mapcat (fn [p]
                (u/expand-targets p
                  (fn [dir] (not (skipped-path? (str dir "/"))))))
              (map u/resolve args)))))
```

## One source, every proven fact

`analyze-source` produces one file's metrics. The namespace comes from the
leading `(ns …)` form — the reader's own convention, shared with `bl lsp`.
A source the compiler cannot parse is not an error here: it is a metric,
`:unreadable true`, which the regression rule treats as a failure the moment
it appears where the baseline records a readable file. An engine exception
also keeps that failure marker, but carries `:analysis-error` with its stage
and actual message; a compiler failure must not masquerade as an empty check.
Reports retain `:diagnostic-info`, `:smell-info` and per-function footprints
beside the counts so a baseline review can inspect the named evidence. Those
details do not silently alter the accepted baseline or its regression rules.

The eligible count is the conjunction of the two badges rather than a second
call into `lsp/native-eligible`: that function answers exactly `pure ∧
terminates` for a function, and reading it off the two facts already in hand
keeps the cost one analysis per file instead of one per function.

```beam-lisp
(defn sha256
  "The lowercase hex sha256 of `s` (core `sha256-hex`) — a source's content identity, recorded in
   the baseline so `--changed` can select what moved."
  [s]
  (sha256-hex s))

(defn- fn-facts
  "One top-level definition's proven facts: name, purity, termination, its
   return tagset, and native-eligibility (pure ∧ terminates)."
  [s]
  (let [pure (:pure s)
        terminates (:terminates s)]
    {:name (:name s)
     :pure pure
     :terminates terminates
     :returns (:returns s)
     :footprint (:footprint s)
     :eligible (and pure terminates)}))

(defn- unreadable-metrics
  "The metrics of a source the compiler cannot read or parse: zero counts and
   `:unreadable true`, which the regression rule treats as a failure."
  [path digest]
  {:path path :sha digest :unreadable true
   :diagnostics 0 :smells 0 :fns 0 :pure 0 :terminates 0 :eligible 0
   :pure-fns [] :terminates-fns [] :eligible-fns [] :fn-info []})

(defn unavailable-requires
  "The namespaces `src`'s `(ns …)` header requires that no source path of this
   check provides — never loading anything (`Loader/resolvable?`). A
   namespace a build GENERATES (Backdesk's browser modules write
   `desk.call.contract` into `.local/browser/call/generated` and pass that
   directory to `bl js build -p`) exists only on the build's path."
  [src]
  (try
    (let [forms (to-list (BeamLisp.Reader/read_string src))
          header (first (filter (fn [form]
                                  (let [f (rn/node-form form)]
                                    (and (= :list (rn/node-tag f))
                                         (let [h (rn/node-form (first (rn/node-items f)))]
                                           (and (= :symbol (rn/node-tag h)) (= "ns" (rn/node-name h)))))))
                                forms))]
      (if (nil? header) []
        (vec (sort (filter (fn [ns] (not (BeamLisp.Loader/resolvable? ns)))
                           (distinct (mapcat (fn [[_ h]] (map str (to-list (or (:requires h) []))))
                                             (BeamLisp.AOT/namespace_header header))))))))
    (catch _ [])))

(defn- unavailable-metrics
  "The metrics of a source that cannot be analyzed because a namespace it
   requires is not available to this check: a state of its own, not
   `:unreadable` — the source may be perfectly sound, the check just cannot
   see its dependency. Passing the dependency's directory with `-p` (as the
   build does) makes it analyzable."
  [path digest missing error]
  (assoc (unreadable-metrics path digest)
         :unreadable false :unavailable missing
         :analysis-error {:stage :dependency :message (pr-str error)}))

(def ^:private core-builds (atom 0))
(defn work-stats [] {:core-builds @core-builds})

(def ^:private checker-engines
  ["bl.lint" "deodorant" "rewrite" "span-rewrite"
   "system.undefined" "system.shadowed" "data.cache-budget"])

(defn- ready-checker! []
  ;; These are the checker's own lazy SDK dependencies. Initialize them before
  ;; taking the revision used by every layer of this request.
  (when-not (every? (fn [namespace] (BeamLisp.Env/loaded_ns? namespace)) checker-engines)
    (BeamLisp.Loader/with_loading_session
      (fn []
        (doseq [namespace checker-engines] (BeamLisp.Loader/ensure_loaded namespace)))))
  (lsp/ready-document!)
  (cache/ready! :bl.check.metrics))

(defn- analyze-source*
  "The metrics for one source text: diagnostics, smells, and the per-function
   facts. `:unreadable true` when the compiler cannot parse the text; the
   counts are then zero and the file is a failure on its own."
  [path src digest]
  (ready-checker!)
  (let [missing (unavailable-requires src)]
    (if (seq missing)
      (unavailable-metrics path digest missing (str "not on this check's path: " (join ", " missing)))
      (try
        (let [rules (vec (deodorant/all-rules))
              ns (u/ns-of src)
              ;; Test files have the embedded test library in core. Prepare it
              ;; before taking the definition revision so its first publication
              ;; cannot invalidate this request's cached analysis.
              test? (u/test-file? path)
              _ (when test? (ward/prepare-test-library!))
              test-names (if (= :error (BeamLisp.Env/fetch "core" "deftest")) #{} (ward/test-library-names))
              forms (atom nil)
              revision (provenance/definition-revision)
              _ (activity/evidence! revision ["lsp" "bl.lint" "deodorant" "system.arity.anf"])
              core (flight/value :bl.check.metrics digest revision
                (fn []
                  (swap! core-builds inc)
                  (let [document (undefined/without-running
                                   (fn [] (lsp/check-document src ns {:ambient? false})))
                        bundle (:analysis document)
                        _ (reset! forms (:forms bundle))
                        fns (mapv fn-facts (lsp/function-summaries* bundle))
                        names-with (fn [key] (mapv :name (filterv #(get % key) fns)))
                        pure (names-with :pure)
                        terminates (names-with :terminates)
                        eligible (names-with :eligible)]
                    {:unreadable false :diagnostics (count (:diagnostics document))
                     :diagnostic-info (vec (:diagnostics document)) :fns (count fns)
                     :pure (count pure) :terminates (count terminates)
                     :eligible (count eligible)
                     :pure-fns pure :terminates-fns terminates
                     :eligible-fns eligible :fn-info fns})))
              ;; House rules may hold mutable guards. They ALWAYS execute; only
              ;; the compiler's compact facts are retained, never rule verdicts.
              smells (:smells (lint/lint-forms rules path src
                                (or @forms (lsp/retained-forms digest) (BeamLisp.Reader/read_string src))))]
          ;; Undefined vars are measured outside the retained compiler facts:
          ;; a dependency that drops a name changes this answer without
          ;; changing this source.
          (let [unbound (undefined/check-source src path {:test? test? :test-names test-names})
                diagnostics (-> (:diagnostic-info core)
                                (into (:findings unbound))
                                (into (:shadowed-calls unbound))
                                (into (typed/ambient-warnings)))]
            (assoc core :path path :sha digest :smells (count smells) :smell-info (vec smells)
                   :undefined-vars (:findings unbound)
                   :shadowed-calls (vec (:shadowed-calls unbound))
                   :undefined-coverage (select-keys unbound [:complete :references :reason])
                   :diagnostic-info diagnostics :diagnostics (count diagnostics))))
        (catch error
          (assoc (unreadable-metrics path digest)
                 :analysis-error {:stage :analysis :message (pr-str error)}))))))

(defn- analyze-input [path src digest]
  (activity/with-operation :check {:subject path :path path :source digest}
    (fn []
      (BeamLisp.Loader/with_declaration_snapshot
        (fn []
          (let [result (analyze-source* path src digest)]
            (when (:unreadable result) (activity/mark! :failed))
            result))))))

(defn analyze-source
  "Diagnostics, always-current house rules and function facts for one source."
  [path src]
  (analyze-input path src (sha256 src)))

(defn- read-input [p]
  (try
    (let [source (BeamLisp.Loader/read_source p)]
      {:source source :digest (sha256 source)})
    (catch error {:read-error (pr-str error)})))

(defn- source-metrics
  "Read one path and measure it. A file that cannot be read at all is a metric,
   never a crash: the gate must survive the one bad file among a thousand."
  [p captured]
  (let [progress? (= "1" (System/get_env "BL_CHECK_PROGRESS"))
        started (System/monotonic_time :millisecond)
        path (u/rel-path p)]
    (when progress? (u/io-err (str "bl check: analyzing " path)))
    (let [result (try
                   (let [{:keys [source digest read-error]} (or captured (read-input p))]
                     (if read-error
                       (assoc (unreadable-metrics path nil) :analysis-error {:stage :read :message read-error})
                       (analyze-input path source digest)))
                   (catch error
                     (assoc (unreadable-metrics path nil)
                            :analysis-error {:stage :read :message (pr-str error)})))]
      (when progress?
        (u/io-err (str "bl check: analyzed " path " in "
                       (- (System/monotonic_time :millisecond) started) " ms")))
      result)))

(defn- sum-by [k files]
  (reduce + 0 (map (fn [f] (get f k)) files)))

(defn- analyze-path-inputs [entries progress]
  (let [files (mapv (fn [[p captured]]
                      (when progress (swap! progress assoc :path (u/rel-path p)))
                      (let [facts (source-metrics p captured)]
                        (when progress (swap! progress update :done inc))
                        facts))
                    entries)]
    {:files files
     :metrics {:files (count files)
               :fns (sum-by :fns files)
               :pure (sum-by :pure files)
               :terminates (sum-by :terminates files)
               :eligible (sum-by :eligible files)
               :diagnostics (sum-by :diagnostics files)
               :smells (sum-by :smells files)
               :unreadable (count (filter (fn [f] (:unreadable f)) files))
               :unavailable (count (filter (fn [f] (seq (:unavailable f))) files))}}))

(defn analyze-paths
  "Analyze every path. The report contains file results and aggregate metrics."
  [paths]
  (analyze-path-inputs (map (fn [p] [p nil]) paths) nil))
```

## The baseline on disk

The baseline is the accepted metrics plus the per-file facts a regression is
named from. It is written with `pr-str` and read back with the compiler's own
data reader — the same shapes on both sides — and each path key is relative to
the command's cwd, so the file survives a move to another checkout.

```beam-lisp
(defn baseline-of
  "The value written to `.bl-check.edn`: the aggregate metrics and, per source,
   its sha, diagnostics, smell count, unreadable flag, and the NAMES of its
   pure, terminating and eligible functions."
  [report]
  {:version 1
   :metrics (:metrics report)
   :files (reduce (fn [m f]
                    (assoc m (:path f)
                           (select-keys f [:sha :diagnostics :smells :unreadable :unavailable
                                           :pure-fns :terminates-fns :eligible-fns])))
                  {} (:files report))})

(defn read-baseline
  "The baseline map at `path`, or nil when the file is absent or unreadable."
  [path]
  (when (File/exists? path)
    (try (first (BeamLisp.Compiler/read_all_data (File/read! path))) (catch _ nil))))

(defn baseline-text
  "The committed baseline as TEXT: one source per line.

   The file is reviewed, so it is written for a diff rather than for a parser.
   `pr-str` of the whole value would be a single line of tens of kilobytes —
   every `bl check --update` would show as one rewritten line and no reviewer
   could see WHICH file's facts moved. Each entry is printed as a complete form
   on its own line, so whitespace between them is the only difference the reader
   sees: it parses back to exactly the same value."
  [report]
  (let [b (baseline-of report)
        files (:files b)
        keys (sort (into [] (map first (into [] files))))
        ; A KEY is a bare string on its line, and this runtime's `pr-str`
        ; prints a top-level string WITHOUT its quotes — the reader would take
        ; the path as a symbol and every lookup would miss. Every quoted string
        ; here comes from the encoder that never forgets the quotes.
        line (fn [k] (str "         " (bl.json/encode k) " " (pr-str (get files k))))]
    (str "{:version " (:version b) "\n"
         " :metrics " (pr-str (:metrics b)) "\n"
         " :files {" (join "\n" (map line keys)) "}}\n")))

(defn write-baseline!
  "Write `report` as the committed baseline at `path`."
  [path report]
  (File/write! path (baseline-text report)))
```

## The regression rule

Per file. Comparing a subset against the whole would invent regressions the
moment `--changed` analyzes fewer files, so a file absent from the report is
never compared — this run does not measure it. A file the baseline
does not know is measured against zero: a brand-new file that arrives with
diagnostics or smells fails the gate, and it has no proofs to lose yet.

```beam-lisp
(defn- lost
  "The names in `before` that are absent from `after`."
  [before after]
  (let [s (set after)]
    (into [] (filter (fn [n] (not (contains? s n))) before))))

(defn file-regressions
  "The named regressions in one file: a diagnostics count up, a smell count up,
   an unreadable file the baseline reads, any undefined var (whatever the
   baseline says), and any function that lost a proof.
   A nil `base` is a file the baseline does not know — measured against zero."
  [base now]
  (let [path (:path now)
        base (or base {:diagnostics 0 :smells 0 :unreadable false
                       :pure-fns [] :terminates-fns [] :eligible-fns []})
        named (fn [kind names] (str "✗ " kind " lost: " (join ", " names) " (" path ")"))
        pure (lost (:pure-fns base) (:pure-fns now))
        terminates (lost (:terminates-fns base) (:terminates-fns now))
        eligible (lost (:eligible-fns base) (:eligible-fns now))]
    (into []
          (concat
           (if (> (:diagnostics now) (:diagnostics base))
             [(str "✗ diagnostics " (:diagnostics base) " → " (:diagnostics now) " (" path ")")] [])
           (if (> (:smells now) (:smells base))
             [(str "✗ smells " (:smells base) " → " (:smells now) " (" path ")")] [])
           (if (and (:unreadable now) (not (:unreadable base)))
             [(str "✗ unreadable (" path ")")] [])
           ;; A file that becomes unanalyzable because a dependency vanished
           ;; from the check's paths lost its coverage: that fails too. One
           ;; the baseline could not read either (unreadable or unavailable)
           ;; is only described more honestly now.
           (if (and (seq (:unavailable now)) (not (:unavailable base)) (not (:unreadable base)))
             [(str "✗ unavailable: " (join ", " (:unavailable now)) " not available to check (" path ")")] [])
           (map (fn [f] (str "✗ undefined var " (:ns f) "/" (:var f) " (" path ":" (:line f) ")"))
                (:undefined-vars now))
           (if (empty? pure) [] [(named "pure" pure)])
           (if (empty? terminates) [] [(named "terminates" terminates)])
           (if (empty? eligible) [] [(named "eligible" eligible)])))))

(defn regressions
  "Every named regression of `report` against `base`, in file order."
  [base report]
  (let [known (:files base)]
    (into [] (mapcat (fn [f] (file-regressions (get known (:path f)) f))
                     (:files report)))))
```

## `--changed` selects by content

`system.incr` re-proves only the functions whose body changed, but it holds no
source-path index a command can ask. The baseline already records each
source's sha256, so the honest and cheap selector is the content of the file:
a source is changed when its sha differs from the recorded one, or when the
baseline has never seen it. Selecting by content is also more accurate than a
`git diff` — an edit made and undone reads as unchanged, which is the truth a
gate wants.

```beam-lisp
(defn- changed-inputs [base paths progress]
  (let [known (:files base)]
    (reduce (fn [selected p]
              (let [path (u/rel-path p)
                    _ (when progress (swap! progress assoc :path path))
                    input (read-input p)
                    digest (:digest input)]
                (when progress (swap! progress update :done inc))
                (if (or (nil? digest) (not= (:sha (get known path)) digest))
                  (conj selected [p input])
                  selected)))
            [] paths)))

(defn changed-paths
  "The paths whose content differs from the baseline's recorded sha, or that the
   baseline does not know. The selector `bl check --changed` uses."
  [base paths]
  (mapv first (changed-inputs base paths nil)))
```

## The hook

`--install-hook` writes the one-line git hook that runs the gate over what
changed. It is idempotent: running it again writes the same file.

```beam-lisp
(defn install-hook
  "Write `.git/hooks/pre-commit` to run `bl check --changed`, executable. Idempotent
   — running it again writes the same line. A pre-commit hook that is not this
   one is left alone and reported, so installing never destroys a hook someone
   else put there. Returns the exit code."
  [st]
  (let [dir (u/resolve ".git/hooks")
        path (str dir "/pre-commit")]
    (cond
      (not (File/dir? dir))
      (u/usage-error "bl check: no .git/hooks directory here — run this inside a git checkout")

      (and (File/exists? path) (not (includes? (File/read! path) "bl check")))
      (do (u/io-err (str "bl check: " path " exists and is not a bl check hook — merge it by hand"))
          1)

      :else
      (do (File/write! path "#!/bin/sh\nexec bl check --changed\n")
          (File/chmod path 493)
          (u/emit st {:path path :installed true} (fn [r] (str "installed " (:path r))))
          0))))
```

## The report

One metrics line per file, then the no-baseline note when there is none, then
each named regression, then the verdict.

```beam-lisp
(defn- file-line
  "One file's metrics, as `path  diags=N smells=N fns=N pure=N eligible=N`."
  [f]
  (str (:path f) "  diags=" (:diagnostics f) " smells=" (:smells f)
       " fns=" (:fns f) " pure=" (:pure f) " eligible=" (:eligible f)
       (when (seq (:undefined-vars f)) (str " undefined=" (count (:undefined-vars f))))
       (when (seq (:unavailable f))
         (str " unavailable=" (join "," (:unavailable f))
              " (not on this check's source paths; a namespace generated at build time needs its directory: -p DIR)"))
       (when-let [error (when-not (seq (:unavailable f)) (:analysis-error f))] (str " error=" (:message error)))))

(defn render
  "The human report: a metrics line per file, the note when there is no
   baseline, every regression, then the verdict."
  [report]
  (let [note (if (:note report) [(:note report)] [])
        regs (:regressions report)
        verdict (if (:ok report) "ok" (str "✗ " (u/plural (count regs) "regression")))]
    (join "\n" (concat (map file-line (:files report)) note regs [verdict]))))
```

## The command

`run` resolves the targets, optionally repairs the safe smells first, selects
the sources to analyze, and compares. `--update` analyzes everything and writes
the baseline; with no baseline the run is a measurement; otherwise the exit
code carries the verdict.

```beam-lisp
(defn- json-report
  "Footprint identities can be structured globals or phase bindings. Keep
   their readable source and mode as entries, so JSON never flattens names or
   treats a compound identity as an object key. Native analysis stays intact."
  [report]
  (update report :files
    (fn [files]
      (mapv (fn [file]
              (update file :fn-info
                (fn [facts]
                  (mapv (fn [fact]
                          (update fact :footprint
                            (fn [footprint]
                              (mapv (fn [[resource mode]]
                                      {:resource-source (pr-str resource) :mode mode})
                                    (sort-by (fn [[resource _]] (pr-str resource)) footprint))))) facts)))) files))))

(defn- emit-report [st report human]
  (u/emit st (if (:json st) (json-report report) report) human))

(defn- render-progress [{:keys [label total done path started]}]
  (let [seconds (quot (- (System/monotonic_time :millisecond) started) 1000)]
    (str "bl check: " label
         (when (and total (pos? total))
           (let [filled (quot (* done 20) total)]
             (str " [" (apply str (repeat filled "#"))
                  (apply str (repeat (- 20 filled) "-")) "] " done "/" total)))
         " · " seconds "s elapsed"
         (when path (str " · " path)))))

(defn- progress-loop [owner state]
  (let [ref (Process/monitor owner)]
    (loop []
      (receive
        [:stop] nil
        [:DOWN seen :process _pid _reason] :when (= seen ref) nil
        (after 5000
          (do (u/io-err (render-progress @state))
              (recur)))))))

(defn- with-progress [st f]
  (let [setting (System/get_env "BL_CHECK_PROGRESS")]
    (if (or (= setting "0") (and (:json st) (not= setting "1")))
      (f nil)
      (let [state (atom {:label "Finding sources" :started (System/monotonic_time :millisecond)})
            owner (erlang/self)
            worker (erlang/spawn_monitor (fn [] (progress-loop owner state)))
            pid (elem worker 0)
            ref (elem worker 1)]
        (try
          (u/io-err "bl check: finding sources. The first deep check can take a while as the compiler analyzes the selected files.")
          (f state)
          (finally
            (erlang/send pid (tuple :stop))
            (receive [:DOWN seen :process _pid _reason] :when (= seen ref) nil)))))))

(defn- set-phase! [progress label total]
  (when progress
    (swap! progress assoc :label label :total total :done 0 :path nil)))

(defn- measure [paths base st progress]
  (let [changed? (and (:changed st) (not (:update st)) (some? base))
        entries (if changed?
                  (do (set-phase! progress "Comparing sources with the baseline" (count paths))
                      (changed-inputs base paths progress))
                  (mapv (fn [p] [p nil]) paths))
        total (count entries)]
    (set-phase! progress "Analyzing sources" total)
    (when (and progress (pos? total))
      (u/io-err (str "bl check: analyzing " (u/plural total "source file")
                     (when changed? " changed since the baseline") ".")))
    (let [report (activity/with-cli (fn [] (analyze-path-inputs entries progress)))]
      (when (and progress (pos? total)
                 (>= (- (System/monotonic_time :millisecond) (:started @progress)) 5000))
        (u/io-err (render-progress (assoc @progress :label "Analysis complete" :path nil))))
      (set-phase! progress "Preparing the report" nil)
      report)))

(defn- run-check [args st progress]
  (u/register-paths st)
  ;; Publishing the output encoder after analysis would invalidate the first
  ;; document's definition context and waste its freshly computed result.
  (when (:json st)
    (doseq [namespace ["bl.json" "bl.json-native"]]
      (BeamLisp.Loader/ensure_loaded namespace)))
  (if (:install-hook st)
    (install-hook st)
    (let [targets (if (empty? args) ["."] args)
          paths (collect-paths targets)]
      (if (empty? paths)
        (u/usage-error "bl check: no source files found")
        (do
          ;; --fix first, safe tier only: repair the mechanical smells, then
          ;; measure what remains. A file the fixer cannot read is reported and
          ;; the check continues.
          (when (:fix st)
            (set-phase! progress "Fixing safe lint findings" nil)
            (let [fixed (fix/fix-paths (lint/tier-rules "safe") paths)]
              (u/each (fn [f] (u/io-err (str "bl check --fix: " (:path f) ": " (:error f))))
                      (:failed fixed))))
          (let [baseline-path (u/resolve baseline-name)
                base (read-baseline baseline-path)
                report (measure paths base st progress)]
            (cond
              (:update st)
              (do (write-baseline! baseline-path report)
                  (emit-report st (assoc report :updated true :ok true :regressions [])
                          (fn [r] (str "wrote " (u/rel-path baseline-path)
                                       " (" (count (:files r)) " files)")))
                  0)

              (nil? base)
              (do (emit-report st (assoc report :ok true :regressions []
                                    :note "no baseline: run bl check --update to create .bl-check.edn")
                          render)
                  0)

              :else
              (let [regs (regressions base report)
                    ok (empty? regs)]
                (emit-report st (assoc report :ok ok :regressions regs) render)
                (if ok 0 1)))))))))

(defn run
  "`bl check [PATH…] [--changed] [--update] [--fix] [--json] [--install-hook]`.
   Exit 0 when nothing regressed, 1 when something did, 2 on a usage error."
  [args st]
  (if (:install-hook st)
    (run-check args st nil)
    (with-progress st (fn [progress] (run-check args st progress)))))

(ns logic.lean.coverage
  (:require [logic.lean.census :as census] [logic.lean :as lean] [logic.lean.inventory :as inventory]
            [logic.lean.receipts :as receipts] [logic.lean.modules :as modules]))

;; The schedule and export selection come from the caller. A receipt is
;; evidence about those bytes, never authority to extend an environment.
(defn- expect! [ok reason item]
  (when-not ok (throw (ex-info "Lean coverage mismatch" {:reason reason :item item}))))

(defn- checked-text! [text sha label]
  (expect! (and (string? text) (string? sha)
                (= sha (ec.io.crypto/hex-encode (ec.io.crypto/sha256 text))))
           :digest label)
  text)

(defn- pin! [file]
  (let [path (get file "path")]
    (expect! (string? path) :digest path)
    (checked-text! (File/read! path) (get file "sha256") path)))

(defn- fingerprint [path]
  (expect! (and (string? path) (seq path)) :path path)
  {"path" path "sha256" (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (File/read! path)))})

(defn- table-pin [source]
  (if (map? source)
    (let [json (ec.data.json/encode source)]
      {"json" json "sha256" (ec.io.crypto/hex-encode (ec.io.crypto/sha256 json))})
    (fingerprint source)))

(defn- table-text! [pin]
  (if (contains? pin "json")
    (do (expect! (not (contains? pin "path")) :digest :table)
        (checked-text! (get pin "json") (get pin "sha256") :table))
    (pin! pin)))

(defn- table! [pin] (ec.data.json/decode (table-text! pin)))

;; A joint export can represent several consecutive submissions only
;; when each has its own complete compiled table. A shared name may
;; denote distinct opaque proofs. Require separate exports in that case.
(defn- joint-owner [joint module data expected comparison]
  (let [rows (get data "entries")
        names (set (map first rows))
        safe (set (keep (fn [[n _ unsafe partial]] (when-not (or unsafe partial) n)) rows))]
    (expect! (and (pos? (:matched comparison)) (empty? (:missing comparison))
                  (empty? (:mismatched comparison)) (every? #(contains? safe %) expected))
             :joint-selection module)
    (doseq [n names]
      (expect! (not (contains? (:claimed joint) n)) :joint-overlap [module n]))
    {:first (or (:first joint) module) :claimed (into (or (:claimed joint) #{}) names)}))

(defn- source-gaps [module data roots]
  (let [rows (into {} (map #(vector (first %) %) (get data "entries")))]
    (keep (fn [root]
            (let [name (try (modules/kernel-name root) (catch Exception _ nil))
                  row (get rows name)
                  reason (cond (nil? name) :unreadable
                               (nil? row) :missing
                               (nth row 2) :unsafe
                               (nth row 3) :partial)]
              (when reason {:module module :root root :reason reason})))
          roots)))

(defn- record-export [state file roots]
  (let [name (get file "module")
        eligible? (= "eligible" (get file "selection"))
        _ (expect! (or (not (contains? file "selection"))
                       (and eligible? (contains? file "compiled"))) :selection name)
        pin (get file "compiled")
        data (when (contains? file "compiled")
               (table! pin))
        gaps (when eligible? (vec (source-gaps name data roots)))
        omitted (set (map :root gaps))
        chosen (if eligible? (vec (remove #(contains? omitted %) roots)) roots)
        file (if (:prepared state) (assoc file "roots" chosen) file)
        submitted (get file "roots") scheduled (set roots)]
    (expect! (and (vector? submitted)
                  (or (seq submitted) (and (empty? chosen) (contains? file "compiled")))
                  (or (not eligible?) (= submitted chosen))
                  (= (count submitted) (count (set submitted)))
                  (every? #(and (string? %) (contains? scheduled %)) submitted)) :selection name)
    (let [path (get file "path")
          prior (:joint state)
          more (= path (get (second (:pending state)) "path"))
          manifest (or (:manifest prior) (inventory/manifest path))
          names (or (:names prior) (set (map first manifest)))
          expected (mapv modules/kernel-name submitted)
          summary {:module name :sha256 (get file "sha256") :submitted (count submitted)
                  :unsubmitted (- (count roots) (count submitted))}
          comparison (when pin (census/compare-export name data manifest))
          joint (when (or prior more eligible?) (joint-owner prior name data expected comparison))
          selection (if eligible? (assoc summary :source-gaps gaps) summary)
          owner (if prior (assoc selection :shared-with (:first prior)) selection)
          report (if comparison
                   (assoc owner :compiled (assoc comparison :sha256 (get pin "sha256")))
                   owner)]
      (when (empty? submitted)
        (expect! (pos? (get-in report [:compiled :matched])) :compiled-selection name))
      (expect! (= (count submitted) (count (set expected))) :name-collision name)
      (doseq [[root parts] (map vector submitted expected)]
        (expect! (contains? names parts) :missing-root [name root]))
      (-> (if (:prepared state) (update state :prepared conj file) state)
          (assoc :joint (when more (assoc joint :manifest manifest :names names)))
          (update :pending rest)
          (update :selected + (count submitted))
          (update :reports conj report)))))

(defn- advance [state row]
  (let [{:keys [seen pending total]} state
        name (get row "module") roots (get row "roots")
        summary (get row "summary")]
    (expect! (nil? (:summary state)) :after-summary name)
    (if summary
      (do
        (expect! (and (= "scheduled" (get summary "status"))
                      (= false (get summary "compiler-proof-authority"))
                      (= (count seen) (get summary "modules"))
                      (= total (get summary "source-declarations"))) :schedule-summary name)
        (expect! (empty? pending) :submission-order (get (first pending) "module"))
        (assoc state :summary summary))
      (let [file (first pending) imports (get row "imports")]
        (expect! (and (string? name) (seq name) (not (contains? seen name))
                      (vector? roots) (every? #(and (string? %) (seq %)) roots)
                      (= (count roots) (count (set roots)))) :module name)
        (let [prefix (first (String/split name "."))]
          (expect! (and (vector? imports) (or (empty? seen) (= prefix (:prefix state)))) :prefix name)
          (doseq [edge imports]
            (expect! (and (vector? edge) (= 4 (count edge)) (string? (first edge))
                          (every? #(or (true? %) (false? %)) (rest edge))) :import name)
            (let [dependency (first edge)]
              (when (= prefix (first (String/split dependency ".")))
                (expect! (contains? seen dependency) :dependency-order [name dependency]))))
          (cond-> (-> state (assoc :prefix prefix) (update :seen conj name)
                      (update :total + (count roots)))
            (= name (get file "module")) (record-export file roots)))))))

(defn- confirm! [plan files]
  (pin! plan)
  (doseq [file (distinct (map #(select-keys % ["path" "sha256"]) files))]
    (pin! file))
  (doseq [file files]
    (when (contains? file "compiled") (table-text! (get file "compiled")))))

(defn- check-files! [files]
  (expect! (and (vector? files) (seq files)) :submissions nil)
  (let [groups (partition-by #(get % "path") files)]
    (expect! (= (count groups) (count (set (map #(get % "path") files)))) :submissions nil)
    (doseq [group groups]
      (when (next group)
        (expect! (every? #(contains? % "compiled") group) :submissions nil))))
  true)

(defn- schedule [plan files prepare?]
  (check-files! files)
  (when-not prepare? (confirm! plan files))
  (let [initial {:seen #{} :pending files :total 0 :selected 0 :reports []}
        state (lean/fold-records (get plan "path") advance
                                 (if prepare? (assoc initial :prepared []) initial))]
    (expect! (:summary state) :truncated nil)
    state))

(defn submission
  "Pin every scheduled root for each selected module. Pass ordered
   [module path] pairs or [module path compiled-inventory] triples. A compiled
   inventory can be a path or an inline table.
   Repeating a path in adjacent triples shares its audit across disjoint
   compiled tables. A module without editor roots needs a compiled table
   and a matching safe declaration. With :eligible, require complete
   candidate coverage and disclose every omitted editor root."
  [path pairs limit axioms & [selection]]
  (expect! (or (nil? selection) (= selection :eligible)) :selection selection)
  (expect! (and (int? limit) (<= 1 limit 1000000)) :limit limit)
  (expect! (and (vector? axioms) (every? vector? axioms)
                (= (count axioms) (count (set axioms)))) :axioms nil)
  (let [plan (fingerprint path)
        last-pin (atom nil)
        export-pin (fn [path]
                     (if (and @last-pin (= path (get @last-pin "path"))) @last-pin
                       (reset! last-pin (fingerprint path))))
        files (mapv (fn [pair]
                      (expect! (and (vector? pair) (<= 2 (count pair) 3)
                                    (string? (first pair))) :selection pair)
                      (let [file (assoc (export-pin (second pair)) "module" (first pair))]
                        (if (= 3 (count pair))
                          (assoc (if selection (assoc file "selection" "eligible") file)
                                 "compiled" (table-pin (nth pair 2)))
                          (do (expect! (nil? selection) :selection pair) file))))
                    pairs)
        state (schedule plan files true)]
    (confirm! plan files)
    {"plan" plan "exports" (:prepared state) "limit" limit "axioms" axioms
     "compiler-proof-authority" false}))

(defn- reconciled [state plan files log limit axioms]
  (expect! (and (vector? axioms) (every? vector? axioms)) :axioms nil)
  (let [paths (vec (distinct (map #(get % "path") files)))
        receipt (if (vector? log)
                  (receipts/reconcile-series paths log limit axioms)
                  (receipts/reconcile paths log limit axioms))]
    (confirm! plan files)
    {:scope :source-index :modules (count (:seen state))
     :exports (let [stats (zipmap paths (:exports receipt))]
                (mapv (fn [report file]
                        (if (:shared-with report) report
                          (assoc report :closure (get stats (get file "path")))))
                      (:reports state) files))
     :total (:total state) :matched (:selected state) :unsubmitted (- (:total state) (:selected state))
     :receipt (dissoc receipt :exports) :limit limit :axioms axioms :plan-sha256 (get plan "sha256")
     :full-library false :compiler-proof-authority false}))

(defn report
  "Reconcile a successful ordered bundle with a pinned schedule and
   pinned exports. Supply a single log path or a vector of batch triples.
   Counts source occurrences separately from kernel events."
  [plan files log limit axioms]
  (reconciled (schedule plan files false) plan files log limit axioms))

(defn- census-fold [plan listing step initial & [keep-roots?]]
  (let [schedule (lean/fold-records
                   plan
                   (fn [s row]
                     (let [next (advance s row)]
                       (if (:summary next) next
                         (update next :order conj
                                 [(get row "module") (when keep-roots? (get row "roots"))]))))
                   {:seen #{} :order [] :pending [] :total 0})
        order (:order schedule)
        _ (expect! (and (seq order) (:summary schedule)) :truncated plan)
        collect (fn [[i s] data]
                  (expect! (< i (count order)) :extra-module (get data "module"))
                  (let [[module roots] (nth order i)]
                    [(inc i) (step s module data (census/tally module data) roots)]))
        [n totals] (lean/fold-records listing collect [0 initial])]
    (expect! (= (count order) n) :truncated listing)
    (assoc totals :modules n :source-declarations (:total schedule)
           :compiler-proof-authority false :full-library false)))

(defn compiled-census
  "Match every inventory to a validated module schedule in order.
   Counts are occurrences in the input tables. None are replay verdicts."
  [plan listing]
  (census-fold plan listing
    (fn [s _ _ part _]
      (-> (merge-with + s (dissoc part :kinds))
          (update :kinds #(merge-with + % (:kinds part)))
          (update :empty + (if (zero? (:entries part)) 1 0))))
    {:kinds {} :empty 0 :scope :compiled-inventory}))

(defn- attach-census [plan files result listing]
  (let [submitted (into {} (map #(vector (get % "module") %) files))
        comparisons (into {} (map #(vector (:module %) (:compiled %)) (:exports result)))
        step (fn [s module data part _]
               (let [s (-> s (update :entries + (:entries part))
                              (update :excluded + (:excluded part)))]
                 (if-let [file (get submitted module)]
                   (let [pin (get file "compiled")
                         _ (when pin
                             (expect! (= data (table! pin))
                                      :compiled-conflict module))
                         comparison (if pin (get comparisons module)
                                      (census/compare-export module data (inventory/manifest (get file "path"))))]
                     (-> s (update :matched + (:matched comparison))
                         (update :missing + (count (:missing comparison)))
                         (update :mismatched + (count (:mismatched comparison)))
                         (assoc-in [:details module] comparison)))
                   (update s :unsubmitted + (:candidates part)))))
        totals (census-fold (get plan "path") (get listing "path") step
                            {:scope :compiled-occurrences :entries 0 :excluded 0 :matched 0
                             :unsubmitted 0 :missing 0 :mismatched 0 :details {}})]
    (confirm! plan files)
    (pin! listing)
    (expect! (= (:entries totals) (reduce + (map #(get totals %) [:excluded :matched :unsubmitted :missing :mismatched])))
             :compiled-accounting nil)
    (-> result
        (assoc :compiled (assoc (dissoc totals :details) :sha256 (get listing "sha256")))
        (update :exports (fn [reports]
                           (mapv #(update % :compiled merge (get-in totals [:details (:module %)])) reports))))))

(defn compiled-report
  "Reconcile a successful bundle against the complete pinned private
   inventory. Count occurrences only in their owning export. A match
   establishes name and kind coverage, never identity with compiled code."
  [plan files log limit axioms listing]
  (pin! listing)
  (attach-census plan files (report plan files log limit axioms) listing))

(defn- series-state [plan files groups]
  ;; Read the schedule once. Keep roots only for submitted owners. The
  ;; same module cannot earn credit from two independent log files.
  (let [wanted (set (map #(get % "module") files))
        _ (expect! (= (count wanted) (count files)) :duplicate-owner nil)
        index (fn [s row]
                (let [name (get row "module") next (advance s row)]
                  (if (and name (contains? wanted name))
                    (assoc-in next [:owners name] [(count (:seen s)) (get row "roots")])
                    next)))
        state (lean/fold-records (get plan "path") index
                                 {:seen #{} :owners {} :pending [] :total 0 :reports [] :selected 0})
        positions (:owners state)
        visit (fn [s batch]
                (reduce (fn [part file]
                          (let [name (get file "module") [i roots] (get positions name)]
                            (expect! (and (some? i) (< (:last part) i)) :submission-order name)
                            (record-export (assoc part :last i) file roots)))
                        (assoc s :pending batch :last -1) batch))]
    (expect! (:summary state) :truncated nil)
    (reduce visit state groups)))

(defn series-report
  "Reconcile [manifest log-path] pairs under the same plan, census,
   budget and axiom profile. Independent batches may interleave.
   Preserve each log's order and report owners in schedule order."
  [pairs]
  (expect! (and (vector? pairs) (seq pairs)
                (every? #(and (vector? %) (= 2 (count %)) (map? (first %))
                              (string? (second %))) pairs)) :batches nil)
  (let [profile #(select-keys % ["plan" "census" "limit" "axioms"])
        first-input (ffirst pairs)
        plan (get first-input "plan") census (get first-input "census")
        limit (get first-input "limit") axioms (get first-input "axioms")
        groups (mapv #(get (first %) "exports") pairs)
        _ (doseq [[input _] pairs]
            (expect! (= (profile first-input) (profile input)) :batch-profile nil))
        _ (doseq [group groups] (check-files! group))
        paths #(distinct (map (fn [file] (get file "path")) %))
        batches (mapv (fn [group pair] [(count (paths group)) (second pair) axioms]) groups pairs)
        files (vec (mapcat identity groups))]
    (expect! (= (count (paths files)) (reduce + (map first batches))) :duplicate-export nil)
    (pin! census)
    (confirm! plan files)
    (let [state (series-state plan files groups)
          result (reconciled state plan files batches limit axioms)
          position #(first (get (:owners state) (:module %)))]
      (attach-census plan files (update result :exports #(vec (sort-by position %))) census))))

(defn with-census
  "Pin a complete ordered inventory alongside a submission. A successful
   preflight validates the schedule and tables, without granting coverage."
  [input path]
  (let [listing (fingerprint path)
        plan (get input "plan") files (get input "exports")]
    (confirm! plan files)
    (compiled-census (get plan "path") path)
    (confirm! plan files)
    (pin! listing)
    (assoc input "census" listing)))

(defn- close-export [state reason]
  (if-let [batch (:batch state)]
    (let [job (assoc batch :end reason)]
      (when-let [emit! (:emit! state)]
        (let [tables (:tables state)
              args (vec (mapcat #(census/arguments (get % "module") %) tables))]
          (expect! (and (= (:owners job) (mapv #(get % "module") tables))
                        (= (:roots job) (count args))) :export-arguments (:owners job))
          (emit! (assoc job :index (:index state) :tables tables :args args))))
      (-> state
          (update :exports conj job)
          (update :index inc)
          (assoc :batch nil :claimed #{} :tables [])))
    state))

(defn- add-owner [state module data part roots]
  (let [n (:candidates part)
        totals (-> state
                   (update :source-gaps into (source-gaps module data roots))
                   (update :entries + (:entries part))
                   (update :excluded + (:excluded part))
                   (update :candidates + n))]
    (if (zero? n)
      (update totals :no-candidates conj module)
      (let [names (map first (get data "entries"))
            current (:batch state)
            reason (cond
                     (nil? current) nil
                     (= (count (:owners current)) (:owner-limit state)) :owners
                     (> (+ n (:roots current)) (:root-target state)) :roots
                     (some #(contains? (:claimed state) %) names) :overlap)
            prior (if reason (close-export totals reason) totals)
            s (if (:emit! prior) (update prior :tables conj data) prior)
            batch (or (:batch s) {:owners [] :roots 0})]
        (if (> n (:root-target s))
          ;; The unit of ownership is a complete module. Surface a
          ;; large singleton explicitly instead of dropping its tail.
          (close-export (assoc s :batch {:owners [module] :roots n}) :oversized)
          (assoc s :claimed (into (:claimed s) names)
                   :batch {:owners (conj (:owners batch) module)
                           :roots (+ (:roots batch) n)}))))))

(defn export-plan
  "Propose contiguous joint exports in schedule order. Count eligible
   compiled occurrences only. The target controls argument count, not
   dependency size. Oversized modules remain visible as singletons.
   Optional emit! receives provisional jobs until the plan returns."
  [plan listing owner-limit root-target & [emit!]]
  (expect! (and (int? owner-limit) (pos? owner-limit)
                (int? root-target) (pos? root-target)) :export-limits nil)
  (let [schedule (fingerprint plan) tables (fingerprint listing)
        state (census-fold plan listing add-owner
                {:emit! emit! :index 0 :tables []
                 :scope :export-plan :owner-limit owner-limit :root-target root-target
                 :entries 0 :excluded 0 :candidates 0 :batch nil :claimed #{}
                 :exports (list) :no-candidates [] :source-gaps []} true)
        result (close-export state :last)
        exports (vec (reverse (:exports result)))]
    (pin! schedule)
    (pin! tables)
    (expect! (and (= (:entries result) (+ (:excluded result) (:candidates result)))
                  (= (:candidates result) (reduce + 0 (map :roots exports)))
                  (= (:modules result) (+ (count (:no-candidates result))
                                         (reduce + 0 (map #(count (:owners %)) exports)))))
             :export-accounting nil)
    (assoc (dissoc result :claimed :batch :emit! :index :tables) :exports exports :plan schedule :listing tables)))

(defn job-submission
  "Rebuild the schedule and match increasing [job-index export-path]
   pairs. Retain the selected owner tables in the submission. The
   caller still needs local replay and compiled-report."
  [plan listing width target pairs limit axioms]
  (expect! (and (vector? pairs) (seq pairs)
                (every? #(and (vector? %) (= 2 (count %)) (int? (first %))
                              (<= 0 (first %)) (string? (second %)) (seq (second %))) pairs)
                (every? true? (map < (map first pairs) (map first (rest pairs))))
                (= (count pairs) (count (set (map second pairs)))))
           :export-selection nil)
  (let [paths (into {} pairs)
        rows (atom [])
        emit! (fn [{:keys [index tables]}]
                (when-let [path (get paths index)]
                  (swap! rows into (mapv #(vector (get % "module") path %) tables))))
        summary (export-plan plan listing width target emit!)]
    (expect! (< (first (peek pairs)) (count (:exports summary))) :export-index (first (peek pairs)))
    (let [input (submission plan @rows limit axioms :eligible)]
      (expect! (= (get input "plan") (:plan summary)) :digest plan)
      (pin! (:listing summary))
      (assoc input "census" (:listing summary)))))

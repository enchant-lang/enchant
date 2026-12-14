(ns datom.change.dbsp.publication
  "Quorum-published private count changes. Each decision holds one
   output row or input batch. Workers append after a majority accepts it.
   Use a dedicated voter stream and a fenced output cache per worker."
  (:require [datom.change.dbsp.subscription :as sub] [datom.change.dbsp.totals :as totals]
            [datom.change.dbsp.movable :as m] [datom.change.dbsp.counts :as counts]
            [datom.replica.attributes :as a] [datom.replica.ballot :as ballot]
            [datom.replica.repair :as repair] [datom.replica.routing :as route]))

(defn- cursor [directory plan state]
  (if (nil? state)
    {:position 0 :prefix (:id plan)}
    (let [page (:page state) i (:revision state)]
      (a/check (and (= :counts.v1 (:publication state))
                    (= (:ballot/group directory) (:group state))
                    (= (:id plan) (:subscription page))
                    (= i (inc (:after page))) (= 1 (count (:rows page))))
               :wrong-subscription)
      {:position i :prefix (get-in page [:rows 0 3])})))

(defn- at! [directory plan i]
  (let [state (ballot/chosen! directory (:stream plan) i)]
    (a/check state :unconfirmed)
    (cursor directory plan state)
    state))

(defn- snapshot [state]
  (let [page (:page state)]
    {:subscription (:subscription page) :position (:revision state)
     :parent (:parent page) :row (first (:rows page))}))

(defn state-reader
  "A private state consumer for one group and subscription. Poll with
   a current directory. Each poll requires matching accepted heads.
   Throws on ambiguity, loss of quorum or regression. Retains only the
   cursor, never serves cached counts. May skip intermediate decisions.
   Disclosure, authorization and freshness checks remain separate."
  [directory plan]
  (let [group (:ballot/group directory)
        lock (ec.system.process/lock)
        prior (atom nil)]
    (fn [current]
      (ec.system.process/with-lock lock
        (fn []
          (a/check (= group (:ballot/group current)) :wrong-subscription)
          (let [state (ballot/observed! current (:stream plan))
                _ (a/check state :unconfirmed)
                tip (cursor current plan state)
                result (sub/replacement plan tip (snapshot state))
                before @prior]
            (when before
              (a/check (or (= before tip) (< (:position before) (:position tip)))
                       :directory-regressed))
            (reset! prior tip)
            result))))))

(defn- read! [directory plan out token after limit]
  (let [tip (sub/mirror-cursor! out token plan) n (:position tip)
        state (when (pos? n) (at! directory plan n))]
    (a/check (= tip (cursor directory plan state)) :diverged)
    [state (sub/confirmed-changes! out plan after tip limit)]))

(defn seed!
  "Seed a fresh state cache from the latest majority decision. Replace
   consumer totals and cursor together. Never skip required events."
  [directory plan out token limit]
  (let [state (ballot/latest! directory (:stream plan) nil)
        _ (a/check state :unconfirmed)
        tip (cursor directory plan state)
        row (snapshot state)]
    (sub/seed! out token plan tip row limit)
    (sub/replacement plan tip row)))

(defn changes!
  "Read a bounded private prefix through the locally applied decision.
   Check disclosure separately. This can lag newer decisions."
  [directory plan out token after limit]
  (second (read! directory plan out token after limit)))

(defn- edits [rows]
  (into [] (mapcat (fn [{:keys [cursor changes]}]
                     (map (fn [[k n]] [(:position cursor) k n]) changes))) rows))

(defn materialize!
  "Apply up to limit private changes on a trusted CPU or GPU. Pass nil
   at zero, or a prior result or seed! replacement. Verify the complete
   result against the chosen end row. Caller still controls disclosure."
  [directory plan out token prior limit target]
  (a/check (contains? #{:cpu :gpu :auto} target) :invalid-target)
  (let [start (:cursor prior)
        groups (:groups plan)
        base (totals/start groups)
        initial (if (nil? prior)
                  base
                  (let [snapshot (sub/snapshot! out plan (:position start))
                        trusted (sub/replacement plan start snapshot)]
                    (a/check (= (:counts trusted) (:counts prior)) :diverged)
                    (assoc base :totals (mapv (:counts trusted) groups))))
        [head rows] (read! directory plan out token start limit)]
    (if (empty? rows)
      (when prior (select-keys prior [:cursor :counts]))
      (let [end (:cursor (peek rows))
            state (if (= (:revision head) (:position end)) head (at! directory plan (:position end)))
            expected (sub/replacement plan end (snapshot state))
            changes (edits rows)
            result (if (or (some #(> % 2147483647) (:totals initial))
                           (some #(not (<= -2147483647 (nth % 2) 2147483647)) changes))
                     (totals/ordered-counts initial changes target)
                     (totals/execute
                       (totals/split initial
                         {:query (:id plan) :view [(:ballot/group directory) (:stream plan)]
                          :basis (:position end) :added changes :removed []} 1)
                       target))]
        (a/check (= (:counts expected) (totals/values result)) :incorrect-result)
        (assoc expected :target (:target result))))))

(defn follow!
  "Replay at most limit chosen rows through a sampled head. Each
   group of up to eight outputs commits atomically. Retry from the local cursor."
  [directory plan out token limit]
  (let [tip (sub/mirror-cursor! out token plan)
        {:keys [head entries]} (ballot/history! directory (:stream plan) (:position tip) limit)
        target (cursor directory plan head)
        end (reduce (fn [prior batch]
                      (let [pages (mapv (fn [state offset]
                                          (let [next (cursor directory plan state)]
                                            (a/check (= (:position next) (+ (:position prior) 1 offset))
                                                     :directory-regressed)
                                            (:page state))) batch (range (count batch)))]
                        (sub/accept-chosen! out token plan (:position prior) pages)))
                    tip (partition-all 8 entries))]
    (when (= (:position end) (:position target)) (a/check (= end target) :diverged))
    {:cursor end :pending (- (:position target) (:position end))}))

(defn- publish-when! [directory plan out token source view floor via verify]
  (let [build (fn [prior]
                (let [tip (cursor directory plan prior)]
                  (when-let [page (sub/proposal! out token plan tip source view floor via)]
                    (let [state {:publication :counts.v1 :group (:ballot/group directory)
                                 :revision (inc (:position tip)) :page page}]
                      (a/check (<= (ec.data.bytes/size (ec.data.bytes/term-encode state)) 8192)
                               :output-too-large)
                      (when verify
                        (a/check (verify (first (:rows page))) :unconfirmed))
                      state))))
        [prior decision] (ballot/advance! directory (:stream plan) build)]
    (if decision
      (sub/accept-page! out token plan (:page decision))
      (cursor directory plan prior))))

(defn publish!
  "Propose the next private count output. On :not-caught-up or
   :route-changed follow the chosen history and recompute. After any
   unknown outcome use follow! before publishing again."
  [directory plan out token source view floor via]
  (publish-when! directory plan out token source view floor via nil))

(defn publish-covered!
  "Require a trusted replica to confirm the exact proposed input cut
   before voting. Origin and receiver are [name epoch] pairs. Use a
   dedicated authenticated repair/serve-coverage channel for fetch.
   As with publish!, via identifies the previous publisher for repair.
   All writers must use this path to guarantee a second copy."
  [directory plan out token source view floor via origin receiver fetch]
  (publish-when! directory plan out token source view floor via
    (fn [[high hash]]
      (repair/confirmed? (get-in plan [:query :policy]) origin receiver
                         {:high high :prefix hash} fetch))))

(defn publish-placed!
  "Like publish-covered!, with backup selection by a trusted routing
   client requiring two or more independent domains. Origin identifies
   this source. The placement check covers exactly the sampled view.
   On :insufficient-copies keep the prior decision and allow repair
   before retrying. All writers must enforce the same copy policy."
  [directory plan out token source view floor via origin client]
  (let [p (get-in plan [:query :policy])]
    (a/check (and (= p (:plan client)) (vector? origin) (= 2 (count origin))) :wrong-source)
    (publish-when! directory plan out token source view floor via
      (fn [[high hash]]
        (route/confirm-cut! client (first origin) (second origin) (a/snapshot! source p)
                            {:high high :prefix hash})))))

;; Unlike subscription pages, these decisions contain private join inputs.
;; The ballot revision is the batch position, including across cache changes.
(defn- batch-pin [directory plan state]
  (let [{:keys [stream id]} plan]
    (if (nil? state)
      {:stream stream :plan id :position 0 :receipt (:receipt (m/start stream 1))}
      (let [{:keys [batch revision]} state]
        (a/check (and (= :movable.v1 (:publication state))
                      (= (:ballot/group directory) (:group state))
                      (= id (:plan state)) (= stream (first batch))
                      (= revision (second batch))) :wrong-subscription)
        {:stream stream :plan id :position revision :receipt (a/digest batch)}))))

(defn worker-router
  "Build a route for one trusted pool snapshot. Rank sites per stream by
   rendezvous hashing. resolve! takes site, directory and plan and returns
   a count-worker or nil for an unavailable site. Keep caches distinct
   per site and stream. The route follows up to pages per candidate.
   Only absence or lag permits fallback. Errors propagate. A route is a
   preference, never a lease. Publish once using the returned worker and
   pin. Use the route directly as read! in read-partitions!."
  [sites resolve! pages]
  (a/check (and (vector? sites) (<= 1 (count sites) 256)
                (every? a/label? sites) (= (count sites) (count (set sites)))
                (int? pages) (<= 1 pages 1024)) :invalid-route)
  (fn [dir plan]
    (let [score (fn [site] [(a/digest ["count-placement.v1" (:stream plan) site]) site])
          ranked (map second (reverse (sort (mapv score sites))))
          attempt (fn [site]
                    (when-let [worker (resolve! site dir plan)]
                      (a/check (and (= (:ballot/group dir) (:group worker))
                                    (= (:id plan) (:plan worker))) :wrong-subscription)
                      (loop [remaining pages]
                        (let [view ((:follow! worker))]
                          (cond
                            (zero? (:pending view)) (assoc view :worker worker :site site)
                            (> remaining 1) (recur (dec remaining))
                            :else nil)))))]
      (or (some attempt ranked) (a/check false :no-ready-worker)))))

(defn read-partitions!
  "Return one private cut over requested keys. directory-for takes a
   partition plan. read! takes that directory and plan and must return
   a trusted count-worker follow! result. It may release the cache
   before returning. Retry on :route-changed or catch up on :not-caught-up.
   Check disclosure separately before releasing any counts."
  [ranges requested directory-for read!]
  (a/check (and (vector? requested) (<= 1 (count requested) 65536)
                (= (count requested) (count (set requested)))) :invalid-groups)
  (let [parts (group-by #(counts/range-start ranges %) requested)
        collect (fn [{:keys [pins totals checks]} [start ks]]
                  (let [plan (counts/partition-plan ranges start)
                        dir (directory-for plan)
                        view (read! dir plan)
                        pin (:pin view) values (:totals view)]
                    (a/check (zero? (:pending view)) :not-caught-up)
                    (a/check (and (= (:id plan) (:plan pin)) (= (:stream plan) (:stream pin))
                                  (= (:groups plan) (:groups view))
                                  (vector? values) (= (count values) (count (:groups plan)))) :wrong-subscription)
                    ;; Keep only requested cells and small verification data.
                    {:pins (assoc pins start pin)
                     :totals (into totals (map (fn [k] [k (nth values (- k start))])) ks)
                     :checks (conj checks [dir (select-keys plan [:stream :id]) pin])}))
        result (reduce collect {:pins {} :totals {} :checks []} parts)]
    ;; All observations precede all checks. A stream cannot return to
    ;; an earlier receipt, so successful intervals overlap at this boundary.
    (doseq [[dir plan pin] (:checks result)]
      (let [latest (ballot/latest! dir (:stream plan) nil)]
        (a/check (= pin (batch-pin dir plan latest)) :route-changed)))
    (select-keys result [:totals :pins])))

(defn replace-partitions!
  "Reconcile complete trusted bags per requested range. Every touched
   range needs an explicit {:left [...] :right [...]} even when empty.
   Returns read-partitions! results only if every replacement still
   matches a common cut. Writes commit separately. Refresh the source
   before retrying any failure. Never pass partial provider responses."
  [ranges requested directory-for route parts]
  (a/check (and (vector? requested) (<= 1 (count requested) 65536)
                (map? parts) (= (set (keys parts)) (into #{} (map #(counts/range-start ranges %)) requested)))
           :incomplete-snapshot)
  (doseq [[start bags] parts side [:left :right]]
    (let [rows (get bags side)]
      (a/check (and (vector? rows) (<= (count rows) 4096)) :incomplete-snapshot)
      (doseq [row rows]
        (a/check (and (m/valid-row? row) (pos? (nth row 2))
                      (= start (counts/range-start ranges (first row)))) :bad-row))))
  (read-partitions! ranges requested directory-for
    (fn [dir plan]
      (let [{:keys [left right]} (get parts (first (:groups plan)))
            {:keys [worker pin]} (route dir plan)]
        ((:replace! worker) pin left right)))))

(defn cut-plan
  "Name a private, bounded result independently of site and key order.
   Use one immutable scope per input authority and range layout."
  [ranges requested]
  (a/check (and (vector? requested) (<= 1 (count requested) 512)
                (= (count requested) (count (set requested)))) :invalid-groups)
  (doseq [k requested] (counts/range-start ranges k))
  (let [ordered (vec (sort requested))]
    {:ranges ranges :groups ordered
     :stream (a/digest ["partition-cut.v1" (:scope ranges) (:width ranges) ordered])}))

(defn- cut-result [directory plan state]
  (when state
    (a/check (and (= :cut.v1 (:publication state))
                  (= (:ballot/group directory) (:group state))
                  (= (:stream plan) (:stream state))
                  (= (count (:groups plan)) (count (:values state)))) :wrong-subscription)
    (assoc (select-keys state [:group :stream :revision :basis])
           :totals (zipmap (:groups plan) (:values state)))))

(defn published-cut!
  "Read the latest complete private result from a cut-group, or nil
   before first publication. Independent of range caches and source
   availability. Reauthorize separately before any disclosure."
  [directory plan]
  (a/check (and (:ballot/cut directory)
                (= plan (cut-plan (:ranges plan) (:groups plan)))) :invalid-plan)
  (cut-result directory plan (ballot/latest! directory (:stream plan) nil)))

(defn publish-cut!
  "Stage complete range inputs and publish all selected counts in one
   decision. Pass the published-cut! observed before sampling the source.
   On contention or an unknown result reread it and refresh the source.
   Only published-cut! readers get atomic visibility. Range writes can
   survive a failed publication and must remain private."
  [directory plan expected directory-for route parts]
  (a/check (= expected (published-cut! directory plan)) :route-changed)
  (let [{:keys [stream groups ranges]} plan
        {:keys [pins totals]} (replace-partitions! ranges groups directory-for route parts)
        basis (a/digest (mapv (fn [start]
                                (let [pin (get pins start)]
                                  [start (:plan pin) (:position pin) (:receipt pin)]))
                              (sort (keys pins))))
        build (fn [prior]
                (a/check (= expected (cut-result directory plan prior)) :route-changed)
                (when (not= basis (:basis prior))
                  (let [proposal {:publication :cut.v1 :stream stream :group (:ballot/group directory)
                                  :revision (inc (get prior :revision 0)) :basis basis
                                  :values (mapv #(get totals %) groups)}]
                    (a/check (<= (ec.data.bytes/size (ec.data.bytes/term-encode proposal)) 8192)
                             :output-too-large)
                    proposal)))
        [prior chosen] (ballot/advance! directory stream build)
        result (cut-result directory plan (or chosen prior))]
    (a/check (= totals (:totals result)) :diverged)
    result))

(defn- checked-base [directory plan state]
  (let [width (:ballot/window directory)
        required (* width (quot (dec (:revision state)) width))
        image (:checkpoint state) head (:head image)]
    (a/check (if (zero? required) (nil? image)
               (and (= (:stream plan) (:stream head)) (= (:id plan) (:plan head))
                    (= required (:position head)))) :bad-checkpoint)
    image))

(defn- proposal! [directory plan out prior before state]
  (if-not (:ballot/movable directory)
    state
    (let [n (:position before) width (:ballot/window directory)
          expected (when prior
                     (if (zero? (mod n width))
                       (ballot/stage-count! directory (counts/checkpoint! out (:groups plan) before))
                       (checked-base directory plan prior)))
          proposal (cond-> state expected (assoc :checkpoint expected))]
      (checked-base directory plan proposal)
      (a/check (<= (ec.data.bytes/size (ec.data.bytes/term-encode proposal)) 8192) :output-too-large)
      proposal)))

(defn seed-counts!
  "Provision a fresh counts/schema cache from the checkpoint named by
   a count-group majority. Then follow! the remaining chosen batches.
   A new head may require a newer base during a long transfer."
  [directory plan out token limit]
  (a/check (and (:ballot/movable directory) (= (:stream token) (:stream plan))
                (= plan (counts/plan (:stream plan) (:groups plan)))
                (int? limit) (>= limit (:ballot/window directory))) :invalid-plan)
  (let [state (ballot/latest! directory (:stream plan) nil)
        _ (batch-pin directory plan state)
        expected (when state (checked-base directory plan state))
        payload (when expected (ballot/fetch-count! directory expected))]
    (counts/seed! out token (:groups plan) expected payload limit)))

(defn count-worker
  "Attach one fenced local count cache to a dedicated private ballot/group or ballot/count-group
   stream. All voters must be trusted with the inputs. Use follow! until
   pending is zero before proposing a batch and after an unknown outcome.
   replace! takes a current pin and two complete positive input bags.
   Only results returned by these operations are confirmed. Check disclosure
   separately. Never use a direct local writer on this cache."
  [directory plan out token workers target]
  (a/check (and (:ballot/group directory) (or (nil? (:ballot/window directory)) (:ballot/movable directory))
                (= (:stream plan) (:stream token))
                (= plan (counts/plan (:stream plan) (:groups plan)))) :invalid-plan)
  (a/check (contains? #{:cpu :gpu :auto} target) :invalid-target)
  (let [stream (:stream plan)
        resume #(counts/resume! out token (:groups plan) workers nil)
        live (atom (resume))
        lock (ec.system.process/lock)
        answer (fn [pin pending]
                 {:pin pin :pending pending :groups (:groups plan)
                  :totals (get-in ((:view @live)) [:totals :totals])})
        follow (fn []
                 (let [tip (counts/current-pin! out token plan)
                       ;; A local sync can succeed without returning to the worker.
                       _ (when-not (= tip ((:pin @live)))
                           (reset! live (resume))
                           (a/check (= tip ((:pin @live))) :diverged))
                       {:keys [head entries]} (ballot/history! directory stream (:position tip) 8)
                       high (batch-pin directory plan head)
                       through (if (seq entries) (batch-pin directory plan (peek entries)) high)
                       pending (- (:position high) (:position through))]
                   (if (empty? entries)
                     (a/check (= tip high) :diverged)
                     (let [batches (mapv (fn [s] (batch-pin directory plan s) (:batch s)) entries)]
                       (a/check (= (:receipt tip) (nth (first batches) 2)) :diverged)
                       ((:commit-page! @live) {:after tip :through through :batches batches} target)))
                   (answer through pending)))
        publish (fn [batch]
                  (let [state {:publication :movable.v1 :group (:ballot/group directory)
                               :plan (:id plan) :revision (second batch) :batch batch}
                        _ (a/check (<= (ec.data.bytes/size (ec.data.bytes/term-encode state)) 8192)
                                   :output-too-large)
                        confirm (fn [before after]
                                  (let [build (fn [prior]
                                                (a/check (= before (batch-pin directory plan prior)) :not-caught-up)
                                                (when (not= before after)
                                                  (proposal! directory plan out prior before state)))
                                        [prior chosen] (ballot/advance! directory stream build)]
                                    (= after (batch-pin directory plan (or chosen prior)))))]
                    (answer ((:commit-after! @live) batch target confirm) 0)))]
    {:group (:ballot/group directory) :plan (:id plan)
     :follow! (fn [] (ec.system.process/with-lock lock follow))
     :replace! (fn [expected left right]
                 (ec.system.process/with-lock lock
                   (fn []
                     (a/check (= expected ((:pin @live))) :not-caught-up)
                     (if-let [batch (m/replacement-batch (:join ((:view @live))) left right)]
                       (publish batch)
                       (let [current (follow)]
                         (a/check (and (= expected (:pin current)) (zero? (:pending current))) :not-caught-up)
                         current)))))
     :publish! (fn [batch] (ec.system.process/with-lock lock #(publish batch)))}))

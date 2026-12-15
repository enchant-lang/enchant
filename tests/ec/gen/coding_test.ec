(ns ec.gen.coding-test
  (:require [clojure.string :as str] [datom :as d] [dev.notebook :as book]
            [dev.workspace.document :as doc] [dev.source.ops :as ops]
            [dev.realm.revision :as rev] [dev.mcp.notebook :as mcp]
            [gen.harness.coding :as coding] [gen.harness.workflow :as work]))

(def source
  (str "* Price\n#+begin_src enchant :id fare\n(defn fare [x] (inc (* x 2)))\n#+end_src\n"
       "* Example\n#+begin_src enchant :id check\n(= 7 (fare 3))\n#+end_src\n"))

(def outline (mcp/query source {"action" "outline"}))
(def address (get-in outline [:cells 0 :address]))
(def request {:edits [{:address address :op :thread :after "ignored"}]})

(let [preview (coding/trial source request)
      receipt (first (:receipts preview))
      moved (coding/trial (str "Preface\n" source) request)]
  (assert (= address (doc/address (book/cell (book/document source) "fare"))))
  (assert (= :proven (get-in preview [:witnesses 0 :verdict])))
  (assert (= (:before receipt) (ops/apply-change (:after receipt) (:inverse receipt))))
  (assert (= "(defn fare [x] (-> x (* 2) inc))" (:after receipt)))
  (assert (= (:result preview) (:result (mcp/query source {"action" "trial" "cell" "fare" "operation" "thread"}))))
  (assert (= :thread (:op (doc/learn (book/document source) address (:after receipt)))))
  (assert (not= (:basis moved) (:basis preview)))
  (assert (= (:source moved) (str "Preface\n" (:source preview))))
  (assert (= :ambiguous (:error (coding/trial (str source source) request))))
  (assert (= :stale (:error (coding/trial (str/replace source "x 2" "x 3") request))))
  (assert (= :duplicate (:error (coding/trial source {:edits (into (:edits request) (:edits request))})))))

(defn- approval [c review]
  (assert (= :awaiting-approval (:status review)))
  (assert (= :publish (:status (work/answer! c review :approve {:approver "local-reviewer"})))))

(defn- options [path id]
  (merge (coding/adapters path (fn [_ _] request))
         {:loop-id id :goal "Make the fare a pipeline"
          :verifier-fn (fn [ctx] {:approved (true? (get-in ctx [:gate-report :ok]))})}))

(let [path (str (ec.sys/tmp-dir) "/edit-" (ec.sys/pid) "-" (ec.sys/unique-id) ".ec.org")
      c (d/connect)]
  (try
    (ec.io.files/write path source)
    (let [config (options path "review") r (work/run! c config)
          moved (str "Late change to prose\n" source)]
      (assert (= source (ec.io.files/read path)))
      (approval c r)
      (ec.io.files/write path moved)
      (assert (= :reconciling (:status (work/run! c config))))
      (assert (= moved (ec.io.files/read path))))
    (let [opts (options path "new-review") r (work/run! c opts)
          before (ec.io.files/read path) trial (coding/trial before request)
          send (:publish-fn opts)]
      (approval c r)
      ;; Lose a successful reply. The next call reads the approved result hash.
      (assert (= :reconciling (:status (work/run! c (assoc opts :publish-fn
                                                       (fn [req] (send req) (throw "lost reply")))))))
      (assert (= (:source trial) (ec.io.files/read path)))
      (assert (= :published (:status (work/run! c opts)))))
    (doseq [bad [(str/replace source "(= 7" "(= 8")
                 (subs source 0 (str/index-of source "* Example"))]]
      (ec.io.files/write path bad)
      (let [opts (assoc (options path (str "bad-" (count bad))) :max-rounds 1)]
        (assert (= :rejected (:status (work/run! c opts))))
        (assert (= bad (ec.io.files/read path)))))
    (finally (d/close! c) (ec.io.files/rm path))))

(let [src "(defn twice [x] (inc (* x 2)))"
      path (str (ec.sys/tmp-dir) "/edit-" (ec.sys/pid) "-" (ec.sys/unique-id) ".ec")
      script (mapv (fn [op] {:command op})
                   [:nav/in :nav/next :nav/next :nav/next :nav/in :nav/next :struct/raise])
      examples [[:twice [3] 6] [:twice [0] 0]]
      request {:script script :examples examples}
      c (d/connect)]
  (try
    (assert (= :invalid-edit (:error (coding/trial src (assoc request :script [{:command :save}])))))
    (assert (= :trial-failed (:error (coding/trial src (assoc request :examples [[:twice [3] 7]])))))
    (ec.io.files/write path src)
    (let [opts (merge (coding/adapters path (fn [_ _] request) examples)
                      {:loop-id "raise" :goal "Remove the boarding fee"
                       :verifier-fn (fn [ctx]
                                      (let [r (get-in ctx [:patch-artifact :artifact/content :revision])]
                                        {:approved (= 18 (rev/invoke (rev/verify r) :twice [9]))}))})
          r (work/run! c opts)]
      (approval c r)
      (assert (= :published (:status (work/run! c opts))))
      (assert (= "(defn twice [x] (* x 2))" (ec.io.files/read path))))
    (finally (d/close! c) (ec.io.files/rm path))))

;; The wire selection points at editor data. Recompute the operation locally.
(let [path (str (ec.sys/tmp-dir) "/select-" (ec.sys/pid) "-" (ec.sys/unique-id) ".ec.org")
      command {"basis" (:basis outline) "cell" "fare" "operation" "thread" "after" "(altered)"}
      a (coding/adapters path (fn [_ ctx]
                                (let [inspect (:editor-fn ctx)]
                                  (assert (= :thread (get-in (inspect {"action" "commands" "cell" "fare"})
                                                              [:options 0 :op])))
                                  command)))]
  (try
    (ec.io.files/write path source)
    (let [r ((:builder-fn a) {})]
      (assert (= (:patch r) (dissoc (coding/trial source request) :source)))
      (assert (= [{:path path :added 1 :deleted 1}] (:diff-entries r)))
      (assert (= [{:op :thread :address address}] (get-in r [:patch :edits])))
      (assert (= source (ec.io.files/read path))))
    (ec.io.files/write path (str "Moved\n" source))
    (assert (= :stale (:error ((:builder-fn a) {}))))
    (finally (ec.io.files/rm path))))

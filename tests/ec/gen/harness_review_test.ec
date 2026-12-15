(ns ec.gen.harness-review-test
  (:require [clojure.string :as str] [datom :as d] [datom.queue :as q] [dev.notebook :as book]
            [dev.workspace.document :as doc] [dev.source.ops :as ops]
            [dev.realm.revision :as rev] [dev.mcp.notebook :as notebook]
            [ec.system.realm.image :as image] [ec.core.time.clock :as clock]
            [gen.harness :as h] [gen.harness.review :as agent] [dev.review :as review]))

(def source
  (str "* Price\n#+begin_src enchant :id fare\n(defn fare [x] (inc (* x 2)))\n#+end_src\n"
       "* Example\n#+begin_src enchant :id check\n(= 7 (fare 3))\n#+end_src\n"))

(defn- menu [src] (notebook/query src {"action" "commands" "cell" "fare"}))

(defn- propose [src op]
  (agent/propose! (fn [prompt]
                    (assert (str/includes? prompt "(defn fare"))
                    (assert (not (str/includes? prompt "(= 7 (fare 3))")))
                    {:ok {"operation" op "after" "injected" "target" "elsewhere" "approved" true}})
                  "Show the calculation as a pipeline" (menu src)))

(def proposal (propose source "thread"))

(let [address (doc/address (book/cell (book/document source) "fare"))
      trial (doc/trial source (:edits proposal))
      receipt (first (:receipts trial))]
  (assert (= {:basis (:basis trial) :edits [{:address address :op :thread}]} proposal))
  (assert (= :proven (get-in trial [:witnesses 0 :verdict])))
  (assert (= (:before receipt) (ops/apply-change (:after receipt) (:inverse receipt))))
  (assert (= "(defn fare [x] (-> x (* 2) inc))" (:after receipt)))
  (assert (= :thread (:op (doc/learn (book/document source) address (:after receipt)))))
  (assert (= proposal (agent/propose! (fn [_] {:ok (h/parse-json-from-text "{\"operation\":\"thread\"}")})
                                       "Thread the fare" (menu source))))
  (assert (= :invalid-choice (:error (propose source "publish"))))
  (assert (= :invalid-choice (:error (agent/propose! (fn [_] {:ok {"after" "raw"}}) "goal" (menu source)))))
  (assert (= :offline (:error (agent/propose! (fn [_] {:error :offline}) "goal" (menu source)))))
  (assert (= :no-commands (:error (agent/propose! (fn [_] (throw "must not call"))
                                    "goal" (menu (str source source)))))))

(defn- approve [c q]
  (assert (= :awaiting-approval (:status q)))
  (assert (= :publish (:status (review/answer! c q {:choice :approve :by "local-reviewer"})))))

(defn- publish [c id host]
  (let [result (review/run! c {:id id} host)]
    (when-not (= :published (:status result))
      (throw (ex-info "Unexpected file publication result"
                      (select-keys result [:id :status :error :halt :missing :busy]))))))

(let [dir (str (ec.sys/tmp-dir) "/edit-" (ec.sys/pid) "-" (ec.sys/unique-id))
      path (str dir "/fare.ec.org")
      c (d/connect) req {:id "review" :root dir :file "fare.ec.org" :goal "Show the fare steps" :proposal proposal}
      late (str "Late change to prose\n" source)
      host {:clock (clock/virtual 100) :publish (fn [_] (throw "file worker replaced"))
            :verify (fn [_] {:ok false})}]
  (try
    (ec.io.files/mkdir-p dir)
    (ec.io.files/write path source)
    (let [r (review/run! c req host)
          revise {:choice :revise :proposal (propose source "thread-last")}
          possible (review/preview c r revise)]
      (assert (= :prepare (:status possible)))
      (assert (= r (review/view (d/db c) "review")))
      (assert (= :missing-proposal (:error (review/answer! c r {:choice :revise :proposal {:file "other"}}))))
      (assert (= possible (review/answer! c r revise)))
      (let [q (review/run! c {:id "review"} host)]
        (assert (not= (:digest r) (:digest q)))
        (assert (= :thread-last (get-in q [:candidate :receipts 0 :op])))
        (assert (= :stale-decision (:error (review/answer! c r {:choice :approve :by "me"}))))
        (assert (= path (:target q)))
        (approve c q)
        (assert (= source (ec.io.files/read path)))
        (publish c "review" host)
        (assert (ec.io.files/exists? (str dir "/.enchant-cache/workbench")))
        (assert (= (:source (doc/trial source (:edits (:proposal revise)))) (ec.io.files/read path)))))
    (ec.io.files/write path source)
    ;; Crash after the editor commits and before the queue receives the receipt.
    (let [v (clock/virtual 0) host {:clock v}
          question (review/run! c (assoc req :id "lost") host)
          job #(d/entity (d/db c) (:entity question))]
      (approve c question)
      (d/transact! c (q/claim-tx (job) 0 10))
      (assert (= :submit (:status (q/begin-effect! c (:now v) (job) (:digest question)))))
      (let [receipt (doc/promote! path (:basis proposal) (:edits proposal) dir)]
        (clock/advance! v 10)
        (assert (= :reconciling (:status (review/run! c {:id "lost"} host))))
        (let [r (review/run! c {:id "lost"} host)]
          (assert (= :published (:status r)))
          (assert (= (:result receipt) (get-in r [:publish-result :receipt]))))))
    (ec.io.files/write path source)
    (approve c (review/run! c (assoc req :id "before")))
    (ec.io.files/write path late)
    (assert (= :stale (:error (review/run! c {:id "before"}))))
    (assert (= :stale (get-in (review/run! c (assoc req :id "after")) [:objection :evidence :error])))
    (assert (= late (ec.io.files/read path)))
    (doseq [bad [(str/replace source "(= 7" "(= 8")
                 (subs source 0 (str/index-of source "* Example"))]]
      (ec.io.files/write path bad)
      (let [q (review/run! c (assoc req :id (str "bad-" (count bad)) :proposal (propose bad "thread")))]
        (assert (= :objection (:status q)))
        (assert (= [:revise :abandon] (:choices q)))
        (assert (= bad (ec.io.files/read path)))))
    (finally (d/close! c) (ec.io.files/rm-rf dir))))

(let [src "(defn twice [x] (inc (* x 2)))"
      dir (str (ec.sys/tmp-dir) "/edit-" (ec.sys/pid) "-" (ec.sys/unique-id))
      path (str dir "/twice.ec")
      script (mapv (fn [op] {:command op})
                   [:nav/in :nav/next :nav/next :nav/next :nav/in :nav/next :struct/raise])
      request {:id "raise" :root dir :file path :examples [[:twice [3] 6] [:twice [0] 0]]
               :proposal {:basis (image/hash-source src) :script script}}
      c (d/connect)]
  (try
    (ec.io.files/mkdir-p dir)
    (ec.io.files/write path src)
    (let [save (assoc-in (assoc request :id "save") [:proposal :script] [{:command :save}])]
      (assert (= :invalid-edit (get-in (review/run! c save) [:objection :evidence :error]))))
    (let [bad (assoc request :id "bad" :examples [[:twice [3] 7]])]
      (assert (= :objection (:status (review/run! c bad))))
      (assert (= src (ec.io.files/read path))))
    (let [host {:clock (clock/virtual 100)} q (review/run! c request host)]
      (assert (= 18 (rev/invoke (rev/verify (get-in q [:candidate :revision])) :twice [9])))
      (approve c q)
      (publish c "raise" host)
      (assert (= "(defn twice [x] (* x 2))" (ec.io.files/read path))))
    (finally (d/close! c) (ec.io.files/rm-rf dir))))

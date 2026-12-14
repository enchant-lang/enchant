(ns datom.publication-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [dev.verify.model :as model] [datom.change.dbsp.totals :as totals] [datom.change.dbsp.publication :as pub] [datom.replica.ballot :as ballot]))

(def root (store/fresh-path ".hosts"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))


(defn attempt [f] (try (f) (catch e (:kind (ex-data e)))))
(defn drop-reply [peer]
  (assoc peer :call (fn [req]
                      (let [response ((:call peer) req)]
                        (when-not (= :accept (:op req)) response)))))

(defn check! [mode]
  (let [names ["a" "b" "c"] group (ballot/group "test" names)
        path #(str (name mode) %)
        voters (mapv #(open (path %) ballot/schema) names)
        peers (mapv ballot/local voters names)
        ab [(first peers) (second peers)]
        old (ballot/directory group ab)
        new (ballot/directory group [(last peers) (second peers)])
        one (ballot/directory group [(first peers)])
        src (open (path "src") a/schema) view (open (path "view") g/schema)
        left (open (path "left") sub/schema) right (open (path "right") sub/schema)]
    (try
      (doseq [i (range 3)] (ballot/enroll! (nth voters i) group (nth names i)))
      (let [blue (log/handoff! left "counts" 0 nil "blue")
            green (log/handoff! right "counts" 0 nil "green")
            edit! (fn [id ops]
                    (a/accept! src policy (a/prepare (d/db src) policy id ops))
                    (g/advance! src view query 8 16384 nil))
            publish! #(pub/publish! % feed left blue src view [] nil)
            replace! #(pub/publish! new feed right green src view [] nil)
            change! #(edit! "two" [["Ada" :status :put "busy"]])]
        (edit! "one" [["v" :owner :put "Ada"] ["Ada" :status :put "free"]])
        (assert (= :no-quorum (attempt #(publish! one))))
        (case mode
          :vote
          (let [lost (ballot/directory group (mapv drop-reply ab))]
            (assert (= :no-quorum (attempt #(publish! lost)))))
          :cache
          (with-redefs [sub/accept-page! (fn [& _] (throw (ex-info "lost" {:kind :interrupted})))]
            (assert (= :interrupted (attempt #(publish! old)))))
          :race
          (let [propose sub/proposal!]
            ;; The second worker wins a different first proposal while
            ;; the first worker still holds its unpublished sample.
            (with-redefs [sub/proposal!
                          (fn [out token plan tip source view floor via]
                            (let [page (propose out token plan tip source view floor via)]
                              (when (= token blue) (change!) (replace!))
                              page))]
              (assert (= :route-changed (attempt #(publish! old)))))))
        (assert (= 0 (:position (sub/mirror-cursor! left blue feed))))
        (assert (= [] (pub/changes! old feed left blue nil 1)))
        (assert (= :not-caught-up (attempt #(publish! old))))
        (let [cursor (:cursor (pub/follow! new feed right green 1))]
          (assert (= 1 (:position cursor)))
          (assert (= cursor (replace!)))
          (assert (= :no-quorum (attempt #(pub/changes! one feed right green nil 1))))
          (if (= mode :race)
            (edit! "three" [["Ada" :status :put "free"]])
            (change!))
          (let [end (replace!)
                rows (pub/changes! new feed right green nil 2)]
            (assert (= 2 (:position end)))
            (assert (= (if (= mode :race)
                         [{"busy" 1} {"busy" -1 "free" 1}]
                         [{"free" 1} {"free" -1 "busy" 1}]) (mapv :changes rows)))
            (assert (= {:cursor cursor :pending 1} (pub/follow! old feed left blue 1)))
            (assert (= {:cursor end :pending 0} (pub/follow! old feed left blue 1)))
            (assert (= rows (pub/changes! old feed left blue nil 2)))
            (let [step #(pub/materialize! old feed left blue % 1 :auto)
                  first-page (step nil)
                  answer (step first-page)]
              (assert (= cursor (:cursor first-page)))
              (assert (= end (:cursor answer)))
              (assert (= (:counts answer) (:counts (g/read! view query (:groups feed) 0))))
              (assert (= (dissoc answer :target) (step answer)))
              (assert (= :diverged (attempt #(step (assoc first-page :counts {})))))
              (with-redefs [totals/execute (fn [& _] {:groups (:groups feed) :totals [0 0] :target :cpu})]
                (assert (= :incorrect-result (attempt #(step first-page))))))
            (assert (= end (publish! old)))
            (assert (= :wrong-subscription
                       (attempt #(pub/follow! old (sub/plan query "counts" ["free"]) left blue 1))))
            ;; An unauthorized local append cannot be disclosed as chosen.
            (edit! "extra" [["Ada" :status :put "away"]])
            (sub/advance! left blue feed src view [] nil)
            (assert (= :unconfirmed (attempt #(pub/changes! old feed left blue nil 3))))
            (assert (= :directory-regressed (attempt #(pub/follow! old feed left blue 1)))))))
      true
      (finally
        (doseq [c (into voters [src view left right])] (d/close! c))
        (doseq [n (into names ["src" "view" "left" "right"]) ext ["" ".blobs"]]
          (ec.io.files/rm-rf (str root (path n) ext)))))))

(let [proof (model/forall (model/gen-elements [:vote :cache :race]) check! {})]
  (assert (= :proven-bounded (:modality proof)))
  (assert (= 3 (:tried proof))))

;; Synthetic transport boundary. Build the two legal count pages directly
;; to check wide deltas without ingesting a hundred million source edits.
(let [names ["a" "b" "c"] group (ballot/window-group "wide" names 2)
      voters (mapv #(open % ballot/schema) names)
      dir (ballot/directory group (mapv ballot/local voters names))
      out (open "wide" sub/schema)
      token (log/handoff! out "counts" 0 nil "copy")
      page (fn [i parent high total]
             (let [hash (a/digest [i high]) values [total 0]
                   prefix (a/digest [parent high hash values])]
               {:group (:id group) :publication :counts.v1 :revision i
                :page {:subscription (:id feed) :parent parent :after (dec i)
                       :rows [[high hash values prefix]]}}))]
  (try
    (doseq [i (range 3)] (ballot/enroll! (nth voters i) group (nth names i)))
    (let [a (page 1 (:id feed) 99999999 6399999936)
          b (page 2 (get-in a [:page :rows 0 3]) 100000000 0)]
      (ballot/decide! dir "counts" nil a)
      (ballot/decide! dir "counts" a b)
      (pub/follow! dir feed out token 2)
      (let [first-page (pub/materialize! dir feed out token nil 1 :auto)
            second-page (pub/materialize! dir feed out token first-page 1 :cpu)
            both (pub/materialize! dir feed out token nil 2 :auto)]
        (assert (= :cpu (:target first-page)))
        (assert (= 6399999936 (get-in first-page [:counts "busy"])))
        (assert (= both second-page))
        (assert (= {"busy" 0 "free" 0} (:counts both)))
        (assert (= :invalid-totals
                   (try (pub/materialize! dir feed out token nil 2 :gpu)
                        (catch e (:reason (ex-data e))))))))
    (finally
      (doseq [c (conj voters out)] (d/close! c))
      (doseq [n (conj names "wide") ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root n ext))))))

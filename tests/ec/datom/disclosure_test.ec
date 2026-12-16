(ns datom.disclosure-test
  (:require [dev.verify.model :as model] [integrations.sync.disclosure :as public]
            [integrations.sync.planner :as rel] [datom :as d] [integrations.sync.connected :as cc]))
(def query {:roots ["visible"] :stages []})
(defn run [permission private-value]
  (let [scope (atom "user1")
        tick {:proof {:private private-value} :rows {"visible" [private-value :free]}
              :reads 1 :graph query :basis 2 :at 10 :valid-until 20}]
    (with-redefs [rel/graph (fn [& _] query)
                  rel/run-graph! (fn [& _] tick)
                  d/db identity d/basis-t (fn [_] 2) cc/now (fn [] 12)]
      (let [next (public/subscribe {} {} query (fn [] @scope)
                   (fn [row] (reset! scope permission) (= :free (last row))) 5)]
        (next 1 {})))))
(assert (= #{"visible"} (:rows (run "user1" "secret"))))
(doseq [permission [nil "user2" "user1.v2"]]
  (assert (= {:rows #{} :added #{} :removed #{} :position 1 :until 0} (run permission "secret"))))
(let [check (fn [f] (model/check-non-interference
                       {:public-gen (model/gen-elements ["user1" "user2"])
                        :secret-gen (model/gen-elements ["A" "B"])
                        :system-fn f :observe-fn identity} {}))]
  (assert (= :proven-bounded (:modality (check run))))
  (assert (= :refuted (:modality (check (fn [p s] (assoc (run p s) :debug s)))))))

;; The public clock and slot names are independent of the private feed.
(defn count-frames [failure secret]
  (let [scope (atom "user1")
        stage (atom :ok)
        data {:proof {:private secret} :rows {"visible" [secret "free"]}
              :reads 1 :graph query :basis 2 :at 10 :valid-until 20}]
    (with-redefs [rel/graph (fn [& _] query)
                  rel/run-graph! (fn [& _] (if (= @stage :deferred) {:deferred "calendar"} data))
                  d/db identity d/basis-t (fn [_] 2) cc/now (fn [] 12)]
      (let [project (fn [_]
                      (when (= @stage :revoke) (reset! scope nil))
                      {:cursor {:private secret} :counts {"free" (if (= @stage :stale) 0 1)}})
            next (public/count-channel {} {} query (fn [] @scope) last project {"free" 42} 5)
            initial (next 1 {} nil)
            delta (next 1 {} 1)]
        (reset! stage failure)
        [initial delta (next 1 {} 2)]))))

(let [proof (model/check-non-interference
              {:public-gen (model/gen-elements [:revoke :stale :deferred])
               :secret-gen (model/gen-elements ["A" "B"])
               :system-fn count-frames :observe-fn identity} {})]
  (assert (= :proven-bounded (:modality proof))))
(doseq [failure [:revoke :stale :deferred]]
  (assert (= [{:op "counts" :kind "snapshot" :position 1 :until 17 :edits [[42 1]]}
              {:op "counts" :kind "delta" :position 2 :until 17 :edits [[42 0]]}
              {:op "counts" :kind "clear" :position 3 :until 0 :edits []}]
             (count-frames failure "private"))))

;; A stale authority response cannot revive a subscription after it has
;; observed a different grant. Test each check on the release path.
(defn check-revision [[channel phase revision]]
  (let [sample (atom nil) graphs (atom 0)
        resolve (fn [] (if (and @sample (= phase (swap! sample inc))) revision "one"))
        tick {:proof {} :rows {"visible" ["free"]} :reads 1
              :graph query :basis 2 :at 10 :valid-until 20}]
    (with-redefs [rel/graph (fn [& _] query)
                  rel/run-graph! (fn [& _] (swap! graphs inc) tick)
                  d/db identity d/basis-t (fn [_] 2) cc/now (fn [] 12)]
      (let [send (if (= channel :roots)
                   (let [f (public/subscribe {} {} query resolve (fn [_] true) 5)]
                     (fn [] (seq (:rows (f 1 {})))))
                   (let [f (public/count-channel {} {} query resolve last
                             (fn [_] {:counts {"free" 1}}) {"free" 1} 5)]
                     (fn [] (seq (:edits (f 1 {} nil))))))
            initial (send)
            _ (reset! sample 0)
            withdrawn (send)
            count-before @graphs
            _ (reset! sample nil)
            retry (send)]
        (and (some? initial) (nil? withdrawn)
             (if revision (and (nil? retry) (= count-before @graphs))
               (some? retry)))))))

(let [cases (vec (for [channel [:roots :counts] phase [1 2 3 4 5] revision [nil "two"]]
                   [channel phase revision]))
      proof (model/forall (model/gen-elements cases) check-revision {})]
  (assert (= :proven-bounded (:modality proof)))
  (assert (= 20 (:tried proof))))

;; Delayed serialization must withhold the rows even from the transport.
(with-redefs [cc/now (fn [] 20)]
  (let [frame (fn [until] (public/browser-frame {:position 3 :until until :rows #{"task"}} {"task" 7}))]
    (assert (= [[7 "ready"]] (:edits (frame 21))))
    (assert (= {:op "selection" :kind "snapshot" :position 3 :until 0 :edits [[7 nil]]}
               (frame 20) (frame 19)))))

;; The transport receives only the latest, freshly authorized result.
;; A late callback cannot spend provider budget or advance the sequence.
(defn delayed [[kind fault] secret]
  (let [scope (atom "grant") clock (atom 12) basis (atom 2) drift (atom false)
        runs (atom []) computations (atom 0)
        tick {:proof {:private secret} :rows {"visible" [secret "free"]}
              :reads 1 :graph query :basis 2 :at 10 :valid-until 30}
        host {:catalog {"calendar" {:provider "calendar"}}}]
    (with-redefs [rel/graph (fn [& _] query)
                  rel/run-graph! (fn [_ _ _ _ _ limits]
                                   (swap! runs conj limits)
                                   (if @drift (assoc tick :proof {:private "new"}) tick))
                  d/db identity d/basis-t (fn [_] @basis) cc/now (fn [] @clock)]
      (let [grant (fn [] (if (= :error @scope) (throw (ex-info secret {})) @scope))
            counts? (= :counts kind)
            queue (if counts?
                    (public/queued-counts {} host query grant last
                      (fn [_] (swap! computations inc) {:counts {"free" 1}}) {"free" 7} 5)
                    (public/queued-selection {} host query grant
                      (fn [_] (swap! computations inc) true) 5))
            stage (fn [] ((:stage! queue) 1 {}))
            deliver (fn [t n] (if counts? ((:deliver! queue) t n) ((:deliver! queue) t)))
            initial (deliver (stage) nil)
            obsolete (stage) pending (stage)
            _ (assert (nil? (deliver obsolete 1)))
            _ (assert (= [{} {"calendar" 0} {} {}] @runs))
            _ (reset! clock 15)
            _ (case fault
                :grant (reset! scope "another")
                :missing (reset! scope nil)
                :error (reset! scope :error)
                :expiry (reset! clock 17)
                :rollback (reset! clock 11)
                :basis (reset! basis 3)
                :proof (reset! drift true)
                :ok nil)
            result (deliver pending 1)]
        (assert (= 3 @computations))
        (assert (= 2 (:position result)))
        (assert (nil? (deliver pending 2)))
        (when (> (count @runs) 4) (assert (= {"calendar" 0} (last @runs))))
        (if (= :ok fault)
          (do (assert (= 17 (:until result)))
              (assert (if counts? (= [[7 0]] (:edits result)) (= #{"visible"} (:rows result)))))
          (do (assert (zero? (:until result)))
              (assert (if counts? (= ["clear" []] [(:kind result) (:edits result)])
                          (= [#{} #{"visible"}] [(:rows result) (:removed result)])))))
        [initial result]))))

(let [cases (vec (for [kind [:counts :selection]
                       fault [:ok :grant :missing :error :expiry :rollback :basis :proof]]
                   [kind fault]))
      proof (model/check-non-interference
              {:public-gen (model/gen-elements cases) :secret-gen (model/gen-elements ["A" "B"])
               :system-fn delayed :observe-fn identity} {})]
  (assert (= :proven-bounded (:modality proof))))

;; Equal totals cannot certify that the local assignments are still current.
(defn workload [fault secret]
  (let [initial {:cut 1 :links {"one" "visible" secret "visible"}}
        local (atom initial)
        tick {:proof {} :rows {"visible" [secret "free"]} :graph query
              :reads 1 :basis 2 :at 10 :valid-until 30}
        calls (atom 0)]
    (with-redefs [rel/graph (fn [& _] query) rel/run-graph! (fn [& _] tick)
                  d/db identity d/basis-t (fn [_] 2) cc/now (fn [] 12)]
      (let [queue (public/queued-workload {} {:catalog {}} query (fn [] "ok") last
                    (fn [_ snapshot]
                      (swap! calls inc)
                      {:counts {"free" (if (= fault :wrong) 1 (count (:links snapshot)))}})
                    {"free" 7} 5
                    (fn [] (if (= @local :error) (throw (ex-info secret {})) @local)))
            _ (case fault
                :missing (reset! local {:links {}})
                :unknown (reset! local {:cut 1 :links {"one" secret}})
                :wide (reset! local {:cut 1 :links (zipmap (range 65) (repeat 65 "visible"))})
                nil)
            ticket ((:stage! queue) 1 {})]
        (case fault
          :cut (swap! local assoc :cut 2)
          :links (swap! local assoc :links {"one" "visible" "other" "visible"})
          :offline (reset! local :error)
          nil)
        (let [result ((:deliver! queue) ticket nil)]
          (assert (= (if (contains? #{:missing :unknown :wide} fault) 0 1) @calls))
          (assert (= (if (= fault :ok) ["snapshot" [[7 2]]] ["clear" []])
                     [(:kind result) (:edits result)]))
          result)))))

(let [proof (model/check-non-interference
              {:public-gen (model/gen-elements [:ok :wrong :cut :links :offline :missing :unknown :wide])
               :secret-gen (model/gen-elements ["A" "B"]) :system-fn workload :observe-fn identity} {})]
  (assert (= :proven-bounded (:modality proof))))

;; Both upstream positions start at one. A live rejection must never
;; be bypassed by polling a different endpoint.
(let [base {:op "counts" :kind "snapshot" :position 1 :until 20 :edits [[1 2] [2 0]]}
      first-reply (atom base) calls (atom 0)
      west (assoc base :edits [[2 1] [1 2]] :private "hidden")
      poll (public/count-reader #{1 2} [#(deref first-reply) (fn [] (swap! calls inc) west)])]
  (with-redefs [cc/now (fn [] 12)]
    (assert (= base (poll)))
    (reset! first-reply :offline)
    (assert (= (assoc (dissoc west :private) :position 2) (poll)))
    (reset! first-reply base)
    (assert (= (assoc (dissoc west :private) :position 3) (poll)))
    (assert (= 2 @calls))
    (doseq [bad [nil :error (assoc base :kind "clear") (assoc base :kind "delta")
                 (assoc base :until 12) (assoc base :edits [[1 3] [1 4]])
                 (assoc base :edits [[1 -1] [2 1]]) (assoc base :edits [[1 64] [2 1]])
                 (assoc base :edits [[1 1] [3 2]]) (assoc base :edits [[1 1]])]]
      (let [read! (public/count-reader #{1 2} [(fn [] bad) (fn [] (swap! calls inc) west)])]
        (assert (= {:op "counts" :position 1 :until 0 :kind "clear" :edits []} (read!)))))
    (assert (= 2 @calls))
    (let [recover (public/count-reader #{1 2} [#(deref first-reply) (fn [] :offline)])]
      (reset! first-reply :offline)
      (assert (= "clear" (:kind (recover))))
      (reset! first-reply base)
      (assert (= (assoc base :position 2) (recover))))))

;; Exhaust the two-endpoint decision table. Even when the second
;; endpoint has a valid answer only an offline first permits a retry.
(defn reader-law [[east west paired?]]
  (let [calls (atom [])
        endpoint (fn [name mode]
                   (fn []
                     (swap! calls conj name)
                     (case mode
                       :offline :offline
                       :error (throw (ex-info "Unavailable" {}))
                       :missing nil
                       {:op "counts" :position 4 :until (if (= mode :expired) 12 20)
                        :kind (if (= mode :clear) "clear" "snapshot") :edits [[1 name]]})))
        poll (if paired?
               (public/successor-reader #{1} (endpoint 1 east) (endpoint 2 west) 5000 10000)
               (public/count-reader #{1} [(endpoint 1 east) (endpoint 2 west)]))
        result (with-redefs [cc/now (fn [] 12)] (poll))
        source (cond (= east :ok) 1 (and (= east :offline) (= west :ok)) 2)]
    (and (= @calls (if (= east :offline) [1 2] [1]))
         (= result (if source
                     {:op "counts" :kind "snapshot" :position 1 :until 20 :edits [[1 source]]}
                     {:op "counts" :kind "clear" :position 1 :until 0 :edits []})))))

(doseq [paired? [false true]]
  (let [modes [:ok :offline :error :missing :expired :clear]
        cases (vec (for [east modes west modes] [east west paired?]))
        proof (model/forall (model/gen-elements cases) reader-law {})]
    (assert (= :proven-bounded (:modality proof)))
    (assert (= 36 (:tried proof)))))

;; Force overlap without depending on the relative speeds of the two
;; endpoints. The old answer must never enter a subsequent poll.
(let [parent (ec.system.process/self) pending (atom nil) calls (atom [])
      frame {:op "counts" :kind "snapshot" :position 8 :until (+ (cc/now) 60000)
             :edits [[1 2]] :private "omit"}
      east (fn []
             (swap! calls conj :east)
             (reset! pending (ec.system.process/self))
             (receive :finish true (after 3000 nil))
             (ec.system.process/send parent :returned)
             (assoc frame :edits [[1 1]]))
      west (fn [] (swap! calls conj :west) frame)
      poll (public/successor-reader #{1} east west 30 2000)]
  (assert (= (assoc (dissoc frame :private) :position 1) (poll)))
  (ec.system.process/send @pending :finish)
  (assert (receive :returned true (after 2000 false)))
  (assert (= (assoc (dissoc frame :private) :position 2) (poll)))
  (assert (= [:east :west :west] @calls)))

;; The old reader is still blocked when its successor becomes available
;; between polls. No stale frame may leak into the new poll.
(let [pending (atom nil) launches (atom 0) attempts (atom 0)
      east (fn []
             (swap! launches inc)
             (reset! pending (ec.system.process/self))
             (receive :finish :offline (after 5000 :offline)))
      west (fn []
             (if (= 1 (swap! attempts inc)) :offline
               {:op "counts" :position 9 :until (+ (cc/now) 60000)
                :kind "snapshot" :edits [[1 2]]}))
      poll (public/successor-reader #{1} east west 20 300)]
  (try
    (assert (= "clear" (:kind (poll))))
    (let [frame (poll)]
      (assert (= ["snapshot" 2 [[1 2]] 1 2]
                 [(:kind frame) (:position frame) (:edits frame) @launches @attempts])))
    (finally (when @pending (ec.system.process/send @pending :finish)))))

;; Exhaustion clears the view. Even repeated polling cannot build up
;; extra blocked connections to either peer.
(let [waiting (atom [])
      hang (fn [] (swap! waiting conj (ec.system.process/self))
             (receive :finish :offline (after 3000 :offline)))
      poll (public/successor-reader #{1} hang hang 10 150)]
  (try
    (assert (= ["clear" "clear" "clear"] (mapv (fn [_] (:kind (poll))) [1 2 3])))
    (assert (= 2 (count @waiting)))
    (finally (doseq [pid @waiting] (ec.system.process/send pid :finish)))))

;; A batch shares a private computation. Revalidate the delivery of each
;; ticket independently in every ordering around a grant or data change.
(defn batch-run [[order after fault] secret]
  (let [authority (atom "current") clock (atom 12) sample (atom {:cut 1 :links {secret "visible"}})
        tick {:proof {} :rows {"visible" [secret "free"]} :graph query
              :reads 1 :basis 2 :at 10 :valid-until 30}
        computes (atom 0)]
    (with-redefs [rel/graph (fn [& _] query) rel/run-graph! (fn [& _] tick)
                  d/db identity d/basis-t (fn [_] 2) cc/now (fn [] @clock)]
      (let [box (public/queued-workload {} {:catalog {}} query #(deref authority) last
                  (fn [_ _] (swap! computes inc) {:counts {"free" 1}})
                  {"free" 7} 5 #(deref sample))
            tickets ((:stage-readers! box) 1 {} 3)
            deliver (:deliver! box)]
        (assert (= 3 (count (set tickets))))
        (assert (= 1 @computes))
        (mapv (fn [i]
                (when (= i after)
                  (case fault
                    :grant (reset! authority "new")
                    :expiry (reset! clock 17)
                    :source (swap! sample assoc :cut 2)
                    :supersede ((:stage! box) 1 {})))
                (let [ticket (nth tickets (nth order i))
                      frame (deliver ticket i)]
                  (assert (nil? (deliver ticket nil)))
                  (assert (= (cond
                               (< i after) {:op "counts" :position (inc i) :kind "snapshot"
                                            :until 17 :edits [[7 1]]}
                               (= :supersede fault) nil
                               :else {:op "counts" :position (inc i) :kind "clear" :until 0 :edits []})
                             frame))
                  frame)) (range 3))))))

;; gen-elements enumerates domains up to 64. Check each fault separately.
(doseq [fault [:grant :expiry :source :supersede]]
  (let [orders [[0 1 2] [0 2 1] [1 0 2] [1 2 0] [2 0 1] [2 1 0]]
        cases (vec (for [order orders after (range 4)] [order after fault]))
        ;; An exception on both runs must also refute the property.
        proof (model/forall (model/gen-elements cases)
                #(= (batch-run % "A") (batch-run % "B")) {})]
    (assert (= 24 (:tried proof)))
    (assert (= :proven-bounded (:modality proof)))))

(let [tick {:proof {} :rows {"visible" ["free"]} :graph query
            :reads 1 :basis 2 :at 10 :valid-until 30}]
  (with-redefs [rel/graph (fn [& _] query) rel/run-graph! (fn [& _] tick)
                d/db identity d/basis-t (fn [_] 2) cc/now (fn [] 12)]
    (let [box (public/queued-counts {} {:catalog {}} query (fn [] "grant") last
                (fn [_] {:counts {"free" 1}}) {"free" 7} 5)
          stage (:stage-readers! box)
          deliver (:deliver! box)]
      (doseq [n [0 -1 nil 65 "2"]]
        (assert (= :error (try (stage 1 {} n) (catch e :error)))))
      (let [tickets (stage 1 {} 64)
            jobs (mapv (fn [_] (Task/async #(deliver (first tickets) nil))) (range 4))
            results (keep identity (mapv #(Task/await % 5000) jobs))]
        (assert (= 1 (count results)))
        (assert (= "snapshot" (:kind (first results))))
        (assert (nil? (deliver (ec.system.process/make-ref) nil)))
        (assert (= "snapshot" (:kind (deliver (last tickets) 1))))))))

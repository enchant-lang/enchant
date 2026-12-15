(ns ec.rig.native-live-test
  (:require [clojure.test :refer [deftest is run-ns-report]]
            [clojure.string :as str]
            [rig.native :as rig]
            [rig.native.store :as store]))

(def events (atom []))
(defn- note! [x] (swap! events conj x))
(defn- sleeping [n] ;; how many `sleep n` processes exist
  (let [out (first (ec.sys/cmd "/bin/sh" ["-c" (str "ps -eo args | grep -c '^sleep " n "$'; true")] {}))]
    (let [p (Integer/parse (str/trim out) 10)] (if (int? p) p (elem p 0)))))

(defn start-cache [cfg needs] (note! [:cache-start (:size cfg) (some? (:pid (get needs :db)))]) {:size (:size cfg)})
(defn stop-cache [inst] (note! [:cache-stop (:size inst)]))
(defn cache-handle [inst msg] (if (= msg :boom) (throw (ex-info "cache broke" {})) [:cache (:size inst) msg]))
(defn start-api [cfg needs]
  ;; the api holds the cache's address, not the cache
  (let [seen (rig/ask (get needs :cache) :hello)]
    (note! [:api-start seen])
    {:cache (get needs :cache)}))
(defn api-handle [inst msg] [:api (rig/ask (:cache inst) msg)])
(defn start-never [cfg needs] (receive [:rig.native/never] nil))

(def bp {:db    {:kind :proc :argv ["/bin/sh" "-c" "sleep 6173 & sleep 6173 & wait"] :ports [5432] :memory 536870912}
         :cache {:kind :value :start 'ec.rig.native-live-test/start-cache :stop 'ec.rig.native-live-test/stop-cache
                 :handle 'ec.rig.native-live-test/cache-handle :needs [:db] :size 64 :memory 67108864}
         :api   {:kind :value :start 'ec.rig.native-live-test/start-api :handle 'ec.rig.native-live-test/api-handle
                 :needs [:cache] :ports [8080] :memory 104857600}
         :clock {:kind :proc :argv ["/bin/sh" "-c" "exec sleep 6174"]}})

(def UP {:db :up :cache :up :api :up :clock :up})

(deftest live-system
  (let [h (rig/open {:limits {:memory 1073741824}})]
    (try
      (is (= [:clock :db :cache :api] (mapv :key (:actions (rig/plan h bp)))))
      (let [t1 (rig/apply! h bp)]
        (is (rig/await h 5000))
        (is (= UP (rig/status h)))
        (is (= [[:cache-start 64 true] [:api-start [:cache 64 :hello]]] @events))
        (is (= 2 (sleeping 6173)))
        (is (contains? #{:cgroup :process-group} (:tree (rig/info h :db))))
        (println (str "__EC_TEST_DETAIL__\tprocess tree via " (:tree (rig/info h :db))
                      ", memory limit " (:memory (rig/info h :db))))
        ;; talk to a component through its address; the api relays to the cache
        (is (= [:api [:cache 64 :ping]] (rig/ask (rig/address h :api) :ping)))
        (is (= #{:cache :api} (store/downstream (rig/db h) :db)))

        ;; rules are enforced by the database: nothing is committed, nothing moves
        (is (= :cycle (:problem (first (:refused (rig/plan h (assoc-in bp [:db :needs] [:api])))))))
        (is (= :port-clash (:problem (first (:refused (rig/plan h (assoc-in bp [:clock :ports] [8080])))))))
        (is (= :memory-over (:problem (first (:refused (rig/plan h (assoc-in bp [:db :memory] 4294967296)))))))
        (is (= :cycle (try (rig/apply! h (assoc-in bp [:db :needs] [:api])) :accepted
                           (catch e (:problem (first (:problems (ex-data e))))))))

        ;; kill the database's leader from outside: its whole tree goes, dependents follow, all return
        (let [db-pid (:pid (rig/info h :db)) clock-pid (:pid (rig/info h :clock))]
          (reset! events [])
          (ec.os/kill db-pid 9)
          (ec.system.process/sleep 120)
          (is (= [:db] (mapv :key (rig/why h :api))))
          (is (= 0 (sleeping 6173)))
          (is (rig/await h 5000))
          (is (= UP (rig/status h)))
          (is (not= db-pid (:pid (rig/info h :db))))
          (is (= clock-pid (:pid (rig/info h :clock))))
          (is (= 2 (sleeping 6173)))
          (is (= [[:cache-stop 64] [:cache-start 64 true] [:api-start [:cache 64 :hello]]] @events)))

        ;; a component fiber that breaks is noticed and replaced, with what stands on it
        (reset! events [])
        (let [old (rig/address h :cache) db-pid (:pid (rig/info h :db))]
          (is (= :gone (try (rig/ask old :boom) (catch _ :gone))))
          (ec.system.process/sleep 50)
          (is (rig/await h 5000))
          (is (= UP (rig/status h)))
          (is (not= (:rig.native/gen old) (:rig.native/gen (rig/address h :cache))))
          (is (= db-pid (:pid (rig/info h :db))))
          (is (= [[:cache-start 64 true] [:api-start [:cache 64 :hello]]] @events)))

        ;; a config change restarts only what stands on it
        (reset! events [])
        (let [bp2 (assoc-in bp [:cache :size] 128) db-pid (:pid (rig/info h :db))]
          (is (= [[:stop :api] [:stop :cache] [:start :cache] [:start :api]]
                 (mapv (fn [a] [(:do a) (:key a)]) (:actions (rig/plan h bp2)))))
          (let [t2 (rig/apply! h bp2)]
            (is (rig/await h 5000))
            (is (= [[:cache-stop 64] [:cache-start 128 true] [:api-start [:cache 128 :hello]]] @events))
            (is (= db-pid (:pid (rig/info h :db))))
            ;; the database remembers
            (is (= {} (rig/status h (dec t1))))
            (is (= :up (last (mapv :status (store/timeline (rig/db h) :db)))))
            (is (< 4 (count (store/timeline (rig/db h) :db))))

            ;; a start that never answers is stopped at its deadline, not trusted
            (rig/apply! h (assoc bp2 :slow {:kind :value :start 'ec.rig.native-live-test/start-never :start-ms 200}))
            (is (not (rig/await h 600)))
            (is (= [:slow] (mapv :key (rig/why h :slow))))
            (is (= :up (:api (rig/status h))))
            (rig/apply! h bp2)
            (is (rig/await h 5000))
            (is (= UP (rig/status h))))))
      (finally
        (rig/close! h)))
    (is (= 0 (sleeping 6173)))
    (is (= 0 (sleeping 6174)))))

(let [r (run-ns-report "ec.rig.native-live-test")]
  (println (str "__EC_TEST_DETAIL__\t" (count (:passed r)) " deftests, " (:assertions r) " asserts"))
  (when (seq (:failed r)) (println (pr-str (dissoc r :passed))))
  (assert (= 0 (count (:failed r))))
  (assert (= 1 (count (:passed r)))))

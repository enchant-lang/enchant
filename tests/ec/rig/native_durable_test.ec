(ns ec.rig.native-durable-test
  (:require [clojure.test :refer [deftest is run-ns-report]]
            [rig.native.ecinit :as ecinit]
            [rig.native :as rig]
            [rig.native.store :as store]))

(defn- ms [] (ec.core.time/monotonic-time :millisecond))

;; an ecinit system description, as its Nix files spell it
(def system
  {"services" {"net" {"argv" ["/bin/sh" "-c" "exec sleep 6175"]}
               "db"  {"argv" ["/bin/sh" "-c" "exec sleep 6175"] "after" ["net"] "memoryMax" "512M" "listenPorts" [5432]}
               "api" {"argv" ["/bin/sh" "-c" "exec sleep 6175"] "after" ["db" "net"] "memoryMax" "128M" "listenPorts" [8080]}}})

(def UP {:net :up :db :up :api :up})

(deftest ecinit-system-survives-a-supervisor-restart
  (let [dir (str (or (ec.sys/env "TMPDIR") "/tmp") "/rig-native-durable-" (ec.sys/pid) "-" (ms))
        bp (ecinit/blueprint system)
        opts {:dir dir :limits {:memory (* 1024 1048576)}}
        h1 (rig/open opts)
        t0 (ms)]
    (rig/apply! h1 bp)
    (is (rig/await h1 5000))
    (println (str "__EC_TEST_DETAIL__\tdurable boot of 3 services " (- (ms) t0) " ms"))
    (is (= UP (rig/status h1)))
    (is (= 536870912 (get-in bp [:db :memory])))
    (let [pids1 (mapv (fn [k] (:pid (rig/info h1 k))) [:net :db :api])]
      ;; the supervisor dies: its children die with it and the store is released
      (rig/abandon! h1)
      (let [h2 (rig/open opts)]
        (try
          ;; the database still says what was wanted and what was believed
          (is (= UP (rig/status h2)))
          (is (= #{:db :api} (store/downstream (rig/db h2) :net)))
          (rig/resume! h2)
          (is (rig/await h2 5000))
          (is (= UP (rig/status h2)))
          (is (every? some? (mapv (fn [k] (:pid (rig/info h2 k))) [:net :db :api])))
          (is (not= pids1 (mapv (fn [k] (:pid (rig/info h2 k))) [:net :db :api])))
          ;; history spans both lives of the supervisor
          (is (= [:starting :up :down :starting :up]
                 (mapv :status (store/timeline (rig/db h2) :net))))
          (finally
            ;; a polite stop is enough for processes that honour it: no waiting for the kill timer
            (let [t1 (ms)]
              (rig/close! h2)
              (is (< (- (ms) t1) 1500)))))))))

(let [r (run-ns-report "ec.rig.native-durable-test")]
  (println (str "__EC_TEST_DETAIL__\t" (count (:passed r)) " deftests, " (:assertions r) " asserts"))
  (when (seq (:failed r)) (println (pr-str (dissoc r :passed))))
  (assert (= 0 (count (:failed r))))
  (assert (= 1 (count (:passed r)))))

;; Tests for pure-Enchant `ec.dev.build.tasks` manifest parser, DAG planner, aliases, JSON, and Loom TUI views.
(ns tasks-ec-test
  (:require [clojure.string :as str]
            [ec.dev.build.tasks :as tasks]))

(defn assert-eq [label expected actual]
  (when (not= expected actual)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(defn assert-true [label cond]
  (when-not cond
    (throw (str "FAIL " label ": expected truthy"))))

(def sample-edn
  "{:paths [\"src\"]
    :aliases {:dev {:extra-paths [\"dev\"] :env {\"APP_ENV\" \"dev\"}}
              :test {:extra-paths [\"test\"]}}
    :tasks {:clean {:doc \"Clean build\" :shell \"rm -rf dist\"}
            :-helper {:doc \"Private helper\" :task (println :hi)}
            :build {:doc \"Build app\" :depends [:clean :-helper] :shell \"echo build\"}
            :ci {:doc \"Full CI\" :depends [:build :clean]}}}")

(let [m (tasks/parse-manifest sample-edn)
      tmap (tasks/normalize-tasks m)]
  ;; 1. Topological deduplicated DAG
  (assert-eq "dag order" ["clean" "-helper" "build" "ci"] (tasks/resolve-dag tmap "ci"))

  ;; 2. Cycle detection
  (let [cyclic {"a" {:depends ["b"]} "b" {:depends ["a"]}}
        err (try (tasks/resolve-dag cyclic "a") nil (catch e (str e)))]
    (assert-true "cycle detected" (and err (str/includes? err "cyclic"))))

  ;; 3. Alias composition + unknown alias detection
  (let [res (tasks/resolve-aliases m [:dev :bogus])]
    (assert-eq "alias paths" ["src" "dev"] (:paths res))
    (assert-eq "alias env" {"APP_ENV" "dev"} (:env res))
    (assert-eq "unknown alias" ["bogus"] (:unknown-aliases res)))

  ;; 4. Loom TUI rendering (hides private by default, shows with :all? true)
  (let [pub (tasks/render-tasks-list "env.ec" m {:color? false})
        all (tasks/render-tasks-list "env.ec" m {:color? false :all? true})]
    (assert-true "public shows build" (str/includes? pub "build"))
    (assert-true "public hides -helper row" (not (str/includes? pub "\n  -helper ")))
    (assert-true "all shows -helper row" (str/includes? all "\n  -helper "))
    (assert-true "shows aliases" (str/includes? pub "-A:dev")))

  ;; 5. Plan view
  (let [plan (tasks/render-plan "ci"
                                [{:name "clean" :up-to-date? true}
                                 {:name "build" :up-to-date? false :reason "missing output dist/app"}]
                                {:color? false})]
    (assert-true "plan has clean" (str/includes? plan "clean"))
    (assert-true "plan has up-to-date" (str/includes? plan "up-to-date"))
    (assert-true "plan has reason" (str/includes? plan "missing output dist/app")))

  ;; 6. JSON output round-trip
  (let [j (ec.data.codec.json/decode (tasks/tasks->json "env.ec" m false))]
    (assert-eq "json ok" true (get j "ok"))
    (assert-eq "json public count" 3 (count (get j "tasks")))
    (assert-eq "json aliases" ["dev" "test"] (get j "aliases"))))

;; 7. Parallel ec.io.fs/ls-stat tree scan
(let [files (tasks/scan-tree-stat "src/ec/dev")]
  (assert-true "scan-tree-stat finds cli.ec" (some #(= "cli.ec" (:name %)) files))
  (assert-true "scan-tree-stat includes mtime" (number? (:mtime (first files)))))

(println "tasks_ec_test: all assertions passed")

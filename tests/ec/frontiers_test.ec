;; End-to-end tests for all 5 Frontier extensions:
;;   1. Zero-copy iolist Loom TUI (`render-tui-iolist`)
;;   2. Shared Loom live dashboard (`workbench.dashboard.terminal`)
;;   3. Lock-free linear ByteBuf (`ec.buf/*`)
;;   4. Babashka drop-in shims (`babashka.fs`, `babashka.process`)
;;   5. Pure-Enchant `:git/url` dep cache path (`dev.build.tasks/git-dep-cache-dir`)
(ns frontiers-test
  (:require [clojure.string :as str]
            [ui.render.engine.surface.targets :as tui]
            [workbench.dashboard.terminal :as dash]
            [dev.build.tasks :as tasks]
            [babashka.fs :as fs]
            [babashka.process :as proc]))

(defn assert-eq [label expected actual]
  (when (not= expected actual)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(defn assert-true [label cond]
  (when-not cond
    (throw (str "FAIL " label ": expected truthy"))))

(defn flatten-iolist [x]
  (cond
    (nil? x) ""
    (string? x) x
    (sequential? x) (ec.str/join (map flatten-iolist x))
    :else (str x)))

;; 1. Zero-copy iolist Loom TUI matches render-tui output
(let [tree [:div {:look [:stack]}
            [:row {:look [:row :gap :tight]}
             [:span {:look {:type :heading :tone :accent}} "ec"]
             [:span {:look {:ink :muted}} "native"]]
            [:row {:look [:row :gap :tight]}
             [:span {:look {:type :mono :tone :info} :width 10} "test"]
             [:span "Run suites"]]]
      s-out (tui/render-tui tree {:color? true :palette :workstation :truecolor? true})
      io-out (tui/render-tui-iolist tree {:color? true :palette :workstation :truecolor? true})]
  (assert-true "iolist is nested vector" (vector? io-out))
  (assert-eq "iolist flattens identically to render-tui" s-out (flatten-iolist io-out)))

;; 2. Reusable Loom live dashboard widget
(let [out (dash/render-dashboard
            {:title "ec test"
             :subtitle "(2 files)"
             :tick 2
             :done 1
             :total 2
             :rows [{:status :pass :group "compat/cljs" :name "ClojureScript" :detail "403 asserts" :ms 210}
                    {:status :running :group "compat/sci" :name "SCI" :detail "running..."}]
             :summary {:pass 1 :fail 0 :elapsed-ms 210 :peak-mb 15.2}}
            {:color? false})]
  (assert-true "dashboard has progress bar" (str/includes? out "1/2"))
  (assert-true "dashboard has PASS" (str/includes? out "PASS"))
  (assert-true "dashboard has spinner RUN" (str/includes? out "⠹ RUN"))
  (assert-true "dashboard has summary" (str/includes? out "1/2 passed")))

;; 3. Lock-free linear ByteBuf
(let [b (ec.buf/new 32)]
  (ec.buf/push! b "hello")
  (ec.buf/push-u8! b 32)
  (ec.buf/push! b "enchant")
  (assert-eq "buf len" 13 (ec.buf/len b))
  (assert-eq "buf freeze" "hello enchant" (ec.buf/freeze b))
  (let [err (try (ec.buf/freeze b) nil (catch e (str e)))]
    (assert-true "linear double-freeze rejected" (some? err))))

;; 4. Babashka drop-in shims
(assert-true "fs/exists? packages/dev/src/dev/cli.ec" (fs/exists? "packages/dev/src/dev/cli.ec"))
(assert-true "fs/directory? packages/dev/src" (fs/directory? "packages/dev/src"))
(assert-eq "fs/file-name" "cli.ec" (fs/file-name "packages/dev/src/dev/cli.ec"))
(assert-eq "fs/extension" "ec" (fs/extension "packages/dev/src/dev/cli.ec"))
(assert-eq "fs/strip-ext" "packages/dev/src/dev/cli" (fs/strip-ext "packages/dev/src/dev/cli.ec"))
(assert-true "fs/size > 0" (> (fs/size "packages/dev/src/dev/cli.ec") 1000))
(assert-true "fs/list-dir finds cli.ec" (some #(= "packages/dev/src/dev/cli.ec" %) (fs/list-dir "packages/dev/src/dev")))

(let [res (proc/check (proc/sh "echo" "hello-bb"))]
  (assert-eq "proc/sh exit 0" 0 (:exit res))
  (assert-eq "proc/sh out" "hello-bb" (str/trim (:out res))))

;; 5. Pure-Enchant :git/url dep cache path
(assert-eq "git dep cache dir"
           "/proj/.enchant-cache/deps/io.github.foo_bar-abcdef012345"
           (tasks/git-dep-cache-dir "/proj" "io.github.foo/bar" "abcdef0123456789"))

(println "frontiers_test: all assertions passed")

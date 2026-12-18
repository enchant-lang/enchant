(ns code.discoverability-test
  "Fast regression test for Enchant discoverability across pure-Enchant `dev.ask.*`,
   `ec ask` CLI, `ec ask modules`, and `ec mcp` (`enchant_ask`, resources,
   `enchant_repl_discover` auto-fallback, and persistent telemetry)."
  (:require [clojure.test :refer [deftest is]]
            [ec.data.json :as json]
            [clojure.string :as str]
            [dev.ask :as ask]
            [dev.ask.concepts :as concepts]
            [dev.ask.rank :as rank]))

(def ec-bin (or (ec.sys/env "EC_BIN") "./bin/ec"))

(deftest pure-enchant-concepts-and-rrf-rank
  (let [{:keys [orig weighted]} (concepts/expand-query "show a popup confirmation to the user")]
    (is (some #(= % "popup") orig))
    (is (not (some #(= % "the") orig)))
    (is (not (some #(= % "user") orig)))
    (is (some (fn [[t w]] (and (= t "dialog") (< w 0.5))) weighted)))
  (let [cands [{:qname "a/x" :ns "a" :name "x" :visibility "public" :is_module false :bm25 20.0 :sem 0.7}
               {:qname "a/y" :ns "a" :name "y" :visibility "public" :is_module false :bm25 18.0 :sem 0.65}
               {:qname "a/z" :ns "a" :name "z" :visibility "public" :is_module false :bm25 16.0 :sem 0.6}
               {:qname "b/w" :ns "b" :name "w" :visibility "public" :is_module false :bm25 12.0 :sem 0.55}]
        ranked (rank/rrf-rank cands ["x"] {:k 4 :per-ns-cap 2})]
    (is (= 3 (count ranked)))
    (is (= "a/x" (:qname (first ranked))))
    (is (some #(= "b/w" (:qname %)) ranked))))

(deftest pure-enchant-dev-ask-in-memory
  (let [res (ask/search "frosted glass blur optical material" {:k 5})]
    (is (true? (:ok res)))
    (is (pos? (:count res)))
    (is (str/starts-with? (str (:qname (first (:hits res)))) "ui.style.material")))
  (let [mods (ask/modules "ui" {:tree true})]
    (is (true? (:ok mods)))
    (is (pos? (:count mods))))
  (let [d (ask/doc "ui.style.material")]
    (is (true? (:ok d)))
    (is (seq (:doc d))))
  (let [ex (ask/examples "glassmorphism modal")]
    (is (true? (:ok ex)))
    (is (pos? (:count ex))))
  (let [fb (ask/discover-fallback "doc" "ui.style.material")]
    (is (= "index_fallback" (:source fb)))
    (is (str/includes? (:require_hint fb) "ui.style.material"))))

(deftest ask-modules-surfaces-ui-live-scene-gaming
  (let [[out code] (ec.sys/cmd ec-bin ["ask" "modules" "--json"])]
    (is (= 0 code))
    (let [resp  (json/decode out)
          names (set (map #(get % "name") (get resp "results")))]
      (is (true? (get resp "ok")))
      (is (contains? names "ui"))
      (is (contains? names "live"))
      (is (contains? names "scene"))
      (is (contains? names "gaming")))))

(deftest ask-nl-returns-rich-hits-without-path-args
  (let [[out code] (ec.sys/cmd ec-bin ["ask" "--json" "-k" "5" "frosted glass blur optical material"])]
    (is (= 0 code))
    (let [resp (json/decode out)
          hits (get resp "hits")
          top  (first hits)]
      (is (true? (get resp "ok")))
      (is (pos? (count hits)))
      (is (str/starts-with? (str (get top "qname")) "ui.style.material"))
      (is (string? (get top "doc")))
      (is (seq (get top "doc")))
      (is (string? (get top "visibility"))))))

(deftest mcp-enchant-ask-resources-and-telemetry
  (let [reqs (str/join
               "\n"
               [(json/encode {"jsonrpc" "2.0" "id" 1 "method" "initialize"
                              "params" {"protocolVersion" "2025-03-26"
                                        "clientInfo" {"name" "test" "version" "1.0"}}})
                (json/encode {"jsonrpc" "2.0" "id" 2 "method" "resources/list" "params" {}})
                (json/encode {"jsonrpc" "2.0" "id" 3 "method" "tools/call"
                              "params" {"name" "enchant_ask"
                                        "arguments" {"query" "graphics" "mode" "guide"}}})
                (json/encode {"jsonrpc" "2.0" "id" 4 "method" "tools/call"
                              "params" {"name" "enchant_ask"
                                        "arguments" {"query" "3d shader bloom" "mode" "examples"}}})
                (json/encode {"jsonrpc" "2.0" "id" 5 "method" "tools/call"
                              "params" {"name" "enchant_repl_status" "arguments" {}}})])
        [out code] (ec.sys/cmd "sh" ["-c" (str "printf '%s\\n' '" reqs "' | " ec-bin " mcp --root .")])]
    (is (= 0 code))
    (let [lines (filter seq (str/split-lines out))
          by-id (into {} (map (fn [l] (let [m (json/decode l)] [(get m "id") m])) lines))
          r1    (get-in by-id [1 "result"])
          r2    (get-in by-id [2 "result"])
          r3    (json/decode (get-in by-id [3 "result" "content" 0 "text"]))
          r4    (json/decode (get-in by-id [4 "result" "content" 0 "text"]))
          r5    (json/decode (get-in by-id [5 "result" "content" 0 "text"]))]
      (is (str/includes? (str (get r1 "instructions")) "enchant_ask"))
      (is (some? (get-in r1 ["capabilities" "resources"])))
      (is (>= (count (get r2 "resources")) 4))
      (is (true? (get r3 "ok")))
      (is (= "graphics" (get r3 "topic")))
      (is (true? (get r4 "ok")))
      (is (pos? (get r4 "count")))
      (is (>= (get-in r5 ["ask_telemetry" "queries"]) 2)))))

(ns code.discoverability-test
  "Fast regression test for Enchant discoverability across `ec ask` CLI,
   `ec ask modules`, and `ec mcp` (`enchant_ask`, resources, and telemetry)."
  (:require [clojure.test :refer [deftest is testing]]
            [ec.data.json :as json]
            [clojure.string :as str]))

(def ec-bin (or (ec.sys/env "EC_BIN") "./bin/ec"))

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
                              "params" {"name" "enchant_repl_status" "arguments" {}}})])
        [out code] (ec.sys/cmd "sh" ["-c" (str "printf '%s\\n' '" reqs "' | " ec-bin " mcp --root .")])]
    (is (= 0 code))
    (let [lines (filter seq (str/split-lines out))
          by-id (into {} (map (fn [l] (let [m (json/decode l)] [(get m "id") m])) lines))
          r1    (get-in by-id [1 "result"])
          r2    (get-in by-id [2 "result"])
          r3    (json/decode (get-in by-id [3 "result" "content" 0 "text"]))
          r4    (json/decode (get-in by-id [4 "result" "content" 0 "text"]))]
      (is (str/includes? (str (get r1 "instructions")) "enchant_ask"))
      (is (some? (get-in r1 ["capabilities" "resources"])))
      (is (>= (count (get r2 "resources")) 4))
      (is (true? (get r3 "ok")))
      (is (= "graphics" (get r3 "topic")))
      (is (= 1 (get-in r4 ["ask_telemetry" "queries"]))))))

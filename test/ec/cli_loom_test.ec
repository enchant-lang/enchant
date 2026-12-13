;; Tests for Loom TUI renderer (`ui.render.engine.surface.targets/render-tui`) and `ec.dev.tools.cli`.
(ns cli-loom-test
  (:require [clojure.string :as str]
            [ui.render.engine.surface.targets :as tui]
            [ec.dev.tools.cli :as cli]))

(defn assert-eq [label expected actual]
  (when (not= expected actual)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(defn assert-true [label cond]
  (when-not cond
    (throw (str "FAIL " label ": expected truthy"))))

;; 1. Loom TUI renderer basics
(let [plain (tui/render-tui [:row {:look [:row :gap :tight]}
                             [:span {:look {:type :mono :tone :info} :width 8} "eval"]
                             [:span "Run expr"]]
                            {:color? false})
      colored (tui/render-tui [:row {:look [:row :gap :tight]}
                               [:span {:look {:type :mono :tone :info} :width 8} "eval"]
                               [:span "Run expr"]]
                              {:color? true})]
  (assert-eq "plain row alignment" "eval     Run expr" plain)
  (assert-eq "colored strips to plain" plain (tui/strip-ansi colored))
  (assert-true "colored emits ANSI escape" (> (count colored) (count plain)))
  (assert-eq "visible-len matches plain" (count plain) (tui/visible-len colored)))

;; 2. Multi-line boxed surface + repeated indent calls (Tier-0 bytecode safety)
(dotimes [_ 8]
  (let [indented (tui/render-tui [:div {:look [:stack :pad [:none :tight]]} "a" "b" "c"] {:color? false})
        boxed    (tui/render-tui [:div {:look [:card :accent]} "line1" "line2"] {:color? false})]
    (assert-eq "indent every line" "  a\n  b\n  c" indented)
    (assert-true "boxed has rounded top" (str/starts-with? boxed "╭"))
    (assert-true "boxed has line1" (str/includes? boxed "line1"))
    (assert-true "boxed has line2" (str/includes? boxed "line2"))))

;; 3. All commands discoverable, unique, and aliases resolve to parent
(let [names (map :name cli/commands)]
  (assert-eq "unique command names" (count names) (count (set names)))
  (doseq [c cli/commands]
    (assert-eq (str "find " (:name c)) (:name c) (:name (cli/find-command (:name c))))
    (doseq [al (:aliases c)]
      (assert-eq (str "alias " al) (:name c) (:name (cli/find-command al))))))

;; 4. Levenshtein typo suggestions
(assert-eq "typo chekc" "check" (cli/suggest-command "chekc"))
(assert-eq "typo evl"   "eval"  (cli/suggest-command "evl"))
(assert-eq "typo verfy" "verify" (cli/suggest-command "verfy"))
(assert-eq "typo none"  nil     (cli/suggest-command "zzzzzzzz"))

;; 5. Root help & per-command help via Loom
(let [root (cli/render-root-help "ec" {:color? false})
      api  (cli/render-command-help "ec" "api" {:color? false})
      ask  (cli/render-command-help "ec" "ask" {:color? false})
      bad  (cli/render-command-help "ec" "chekc" {:color? false})]
  (assert-true "root has QUICK START" (str/includes? root "QUICK START"))
  (assert-true "root has REPL-FIRST WORKFLOW" (str/includes? root "REPL-FIRST WORKFLOW"))
  (assert-true "root indents lint" (str/includes? root "\n  lint "))
  (assert-true "api listed" (str/includes? root "\n  api "))
  (assert-true "api help lists grants" (and (:ok api) (str/includes? (:text api) "grant")))
  (assert-true "ask help ok" (:ok ask))
  (assert-true "ask help has SUBCOMMANDS" (str/includes? (:text ask) "SUBCOMMANDS:"))
  (assert-true "bad cmd fails" (not (:ok bad)))
  (assert-true "bad cmd suggests check" (str/includes? (:error bad) "did you mean: ec check")))

;; 6. JSON schema round-trip via native ec.data.codec.json/decode
(let [root-j (cli/render-help-json "ec" "0.1.0" nil)
      ask-j  (cli/render-help-json "ec" "0.1.0" "ask")
      root-m (ec.data.codec.json/decode (:text root-j))
      ask-m  (ec.data.codec.json/decode (:text ask-j))]
  (assert-true "root json ok" (:ok root-j))
  (assert-eq "schema version" 1 (get root-m "schema_version"))
  (assert-eq "command count in json" (count cli/commands) (count (get root-m "commands")))
  (assert-true "root json includes repl_first_workflow" (> (count (get root-m "repl_first_workflow")) 0))
  (assert-true "ask json ok" (:ok ask-j))
  (assert-eq "ask name" "ask" (get-in ask-m ["command" "name"]))
  (assert-eq "ask supports_json" true (get-in ask-m ["command" "supports_json"])))

;; 7. Roff man page completeness
(let [m (cli/render-man-page "ec" "0.1.0")]
  (assert-true "man starts with .TH" (str/starts-with? m ".TH \"EC\" \"1\""))
  (assert-true "man has QUICK START" (str/includes? m ".SH QUICK START"))
  (assert-true "man has REPL-FIRST DEVELOPMENT" (str/includes? m ".SH REPL-FIRST DEVELOPMENT"))
  (assert-true "man has AGENT section" (str/includes? m ".SH AGENT AND AUTOMATION INTERFACE"))
  (assert-true "man has EXIT STATUS" (str/includes? m ".SH EXIT STATUS"))
  (doseq [c cli/commands]
    (assert-true (str "man includes " (:name c)) (str/includes? m (str/replace (:name c) "-" "\\-")))))

;; 8. ora-hub Loom palettes (24-bit truecolor) and :data-tui-key hints
(let [tc (tui/render-tui [:span {:look {:tone :accent} :data-tui-key "r"} "reload"]
                         {:color? true :palette :workstation :truecolor? true})]
  (assert-true "truecolor emits 38;2;" (str/includes? tc "38;2;77;208;208"))
  (assert-eq "data-tui-key prefix" "[r] reload" (tui/strip-ansi tc)))

(println "cli_loom_test: all assertions passed")

(ns test.ec.repl.completions-test
  "Tab-completion candidates for `ec repl` (dev.repl.core/completions)."
  (:require [dev.repl.core :as rcore]
            [clojure.string :as str]))

(def ^:private failures (atom []))

(defn- check [label ok? detail]
  (when-not ok?
    (swap! failures conj (str label ": " (pr-str detail)))))

(defn- has? [xs x] (boolean (some #(= % x) xs)))

(def zzq-local-var 1)

(let [c (rcore/completions "ma")]
  (check "builtins: \"ma\" offers map and mapv" (and (has? c "map") (has? c "mapv")) c)
  (check "every candidate starts with the prefix" (every? #(str/starts-with? % "ma") c) c)
  (check "candidates are sorted and distinct" (= c (vec (sort (distinct c)))) c))

(let [c (rcore/completions "def")]
  (check "special forms: \"def\" offers defn" (has? c "defn") c))

(let [prev (ec.system.process/pdict-get :repl/ns) ; dev.realm.host sets this per session
      _    (ec.system.process/pdict-put :repl/ns "test.ec.repl.completions-test")
      c    (try (rcore/completions "zzq-") (finally (ec.system.process/pdict-put :repl/ns prev)))]
  (check "current namespace vars" (= c ["zzq-local-var"]) c))

(let [c (rcore/completions "st")]
  (check "aliases are offered with a slash" (has? c "str/") c))

(let [c (rcore/completions "str/jo")]
  (check "alias/part completes that namespace's vars" (has? c "str/join") c)
  (check "alias candidates keep the alias spelling" (every? #(str/starts-with? % "str/jo") c) c))

(let [c (rcore/completions "clojure.stri")]
  (check "dotted prefix offers namespace names" (has? c "clojure.string/") c))

(check "unknown prefix gives nothing" (= [] (rcore/completions "zzzz-no-such")) :none)

(when (seq @failures)
  (throw (str "completions: " (count @failures) " check(s) failed:\n  "
              (str/join "\n  " @failures))))

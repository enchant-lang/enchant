(ns datom.evidence-test
  (:require [ec.dev.check.verify.evidence :as e]))
(def spec {:root "desk/reserve" :schema "1" :plan "1" :policy "1" :target "integer-model"
           :assumptions "n >= 0" :verifier "guard.v1" :term {:guard 2 :delta -2 :bindings []}})
(def files {"a" "(ns desk) (defn reserve [n] (if (>= n 2) (+ n -2) n))"
            "b" "(ns b) (defn f [n] n)" "c" "(ns c) (defn f [n] n)"})
(def specs {:law spec})
(defn time-ms [] (ec.lang.time/monotonic-time :millisecond))
(def begin (time-ms))
(def base (e/start files specs))
(def indexed (time-ms))
(def same (e/advance base files {}))
(println "Evidence full and no-op milliseconds" (- indexed begin) (- (time-ms) indexed))
(assert (empty? (:delta same)))
(assert (e/audit same files specs))
(assert (not (e/audit (assoc-in same [:checks :law :result :certificate] {}) files specs)))
(assert (try (e/start {} {}) false (catch _ true)))
(doseq [field e/required]
  (let [change {:law (dissoc spec field)} next (e/advance base {} change)]
    (assert (= #{:law} (:outstanding next)))
    (assert (= [-1 1] (mapv first (:delta next))))
    (assert (= (:checks next) (:checks (e/start files change))))))
(loop [l base f files edits [{"a" "(ns desk (:require [b :as alias])) (defn reserve [n] (alias/f n))"}
                             {"a" "(ns desk (:require [c :as alias])) (defn reserve [n] (alias/f n))"}
                             {"c" "(ns c) (defn f [n] (desk/reserve n))"} {"c" nil} {"a" nil}]]
  (when (seq edits)
    (let [edit (first edits) next (e/advance l edit {})
          sources (into {} (filter second (merge f edit)))
          fresh (e/start sources specs)]
      (assert (= #{:law} (:outstanding next)))
      (assert (= (:checks fresh) (:checks next)))
      (assert (= (:index fresh) (:index next)))
      (recur next sources (rest edits)))))

;; A literal vector compares equal to a list in Enchant. Only the latter calls +.
(doseq [bad [{"a" "(ns desk) (defn reserve [n] (if (>= n 2) [+ n -2] n))"}
             {"a" "(ns desk) (defn reserve [n] (if [>= n 2] (+ n -2) n))"}
             {"duplicate" (get files "a")}]]
  (let [changed (e/advance base bad {})]
    (assert (= #{:law} (:outstanding changed)))
    (assert (not (e/audit changed (merge files bad) specs)))))

;; Recognition of the original source form cannot establish an unmodeled target.
(doseq [extra [{:target "vulkan-i32"} {:assumptions "any n"} {:verifier "unknown"}
               {:additional-claim :linearizable}]]
  (let [manifest {:law (merge spec extra)} next (e/advance base {} manifest)]
    (assert (= #{:law} (:outstanding next)))
    (assert (not (e/audit next files manifest)))))

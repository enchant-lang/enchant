;; run.ec — the whole lab against one runtime.
;;
;;   RUNTIME --cold -p research/2612-checked-semantics run \
;;      research/2612-checked-semantics/run.ec RUNTIME enchant-native/src/ec_vm.rs
;;
;; RUNTIME is the binary under test, and it runs the lab: table laws are
;; checked in this process, tier rules in fresh RUNTIME processes. The lab
;; uses only core functions, so it runs on old builds as well as main.

(ns lab.run
  (:require [lab.check :as c]
            [lab.order :as order]
            [lab.key :as key]
            [lab.lower :as lower]
            [lab.rules]
            [lab.survey :as survey]))

(defn- line [& xs] (println (apply str xs)))

(defn- laws [title results]
  (line "## " title)
  (doseq [r results]
    (line "- " (name (:law r)) ": " (name (:verdict r)) " (" (:cases r) " cases)"
          (if (seq (:witnesses r))
            (str " — " (apply str (interpose "; " (map #(apply str (interpose " vs " (map c/show %)))
                                                      (take 5 (:witnesses r))))))
            ""))))

(let [[ec ec-vm] *command-line-args*]
  (line "# Checked semantics — " ec)
  (laws "Table keys and order, native" (order/check))
  (laws "Table keys, canonical (lab.key)" (take 1 (order/check {:store! key/put :found? key/found?})))
  (line "## Tier rules (lab.rules), checked in " ec)
  (doseq [e (lower/check-all ec)]
    (line "- " (:rule e) ": " (name (:verdict e)) " (" (:cases e) " cases)" (or (some->> (:detail e) (str " — ")) ""))
    (doseq [w (:witnesses e)]
      (line "    - " (pr-str (:shape w)) " " (pr-str (:args w)) ": " (pr-str (:first w)) " then " (pr-str (:later w)))))
  (when ec-vm
    (let [ops (survey/operators ec-vm)
          r (survey/shadowing ec ec-vm)]
      (line "## Shadowing survey over " (count (survey/arms ec-vm)) " lowering arms")
      (if (:error r)
        (line "- error: " (:error r))
        (line "- " (count (:rewrites-a-local r)) " of " (:operators r)
              " shadowable operators rewrite a local: "
              (apply str (interpose " " (map first (:rewrites-a-local r)))))))))

(ns ui-public-api-test (:require [ui]))
(ui/defcomponent counter "A counter" [n]
  (ui/column (ui/heading "Count") (ui/text n) (ui/button {:on-click [:inc]} "Add")))
(let [tree (counter 3)]
  (assert (= "stack" (:data-part (second tree))))
  (assert (= "3" (last (nth tree 3))))
  (assert (= [:inc] (:on-click (second (last tree))))))
(assert (some #(= "counter" (:name %)) (ui.catalog/entries)))
;; A ui-only import must load the runner before resolving run! (also a core name).
(assert (= :rejected (try (ui/run! {:target :invalid}) :accepted (catch _ :rejected))))
(require '[ui.components.controls :as controls])
(assert (= ["AL" "A" ""] (mapv controls/initials-of ["  ada  lovelace byron " "ada" ""])))

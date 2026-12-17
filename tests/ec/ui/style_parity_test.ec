(ns style-parity-test
  "Verify built-in Loom themes (:loom, :ledger, :reactor, :pebble) achieve
   structured Web/Native parity with zero visual :css / [:sub ...] escape hatches,
   full WCAG contrast proofs, and zero regex CSS parsing in ui.style.theme."
  (:require [clojure.string :as str]
            [ui.style :as look]
            [ui.style.color :as paint]
            [ui.style.systems :as systems]
            [ui.style.theme :as theme]
            [ui.render.engine.layout :as layout]
            [ui.render.engine.scene :as scene]
            [ui.components :as parts]))

;; 1. Zero visual :css or [:sub ...] escape hatches across all 4 built-in themes
(doseq [sys systems/all]
  (let [escapes (look/visual-css-escape-hatches (:skin sys))]
    (assert (empty? escapes)
            (str "Theme " (:id sys) " still has visual CSS escape hatches: " (pr-str escapes)))))

;; 2. Every built-in theme passes WCAG 4.5:1 contrast proofs in both :light and :dark modes
(doseq [sys systems/all]
  (let [fails (paint/failures sys)]
    (assert (empty? fails)
            (str "Theme " (:id sys) " contrast failures: " (pr-str fails)))))

;; 3. Structured :depth and :ring resolve cleanly on native (zero regex parsing)
(doseq [id [:loom :ledger :reactor :pebble]
        mode [:light :dark]]
  (let [th (theme/get-theme id mode)]
    (assert (map? (:ring th)) (str id " ring is a map"))
    (assert (pos? (:width (:ring th))) (str id " ring width > 0"))
    (assert (vector? (:shadows th)) (str id " shadows is a vector"))
    (assert (= 4 (count (:shadows th))) (str id " has 4 elevation tiers"))))

(let [reactor-th (theme/get-theme :reactor :dark)]
  (assert (:dashed? (:ring reactor-th)) ":reactor focus ring is dashed"))

;; 4. Web CSS compiles structured ornaments (::before/::after), chamfers, transforms, and paint-layers
(let [reactor-css (look/system-css systems/reactor)
      ledger-css  (look/system-css systems/ledger)
      pebble-css  (look/system-css systems/pebble)]
  (assert (str/includes? reactor-css "clip-path:polygon(7px 0") ":reactor emits chamfer clip-path")
  (assert (str/includes? reactor-css "::before{content:'['") ":reactor emits [ ornament")
  (assert (str/includes? reactor-css "::after{content:']'") ":reactor emits ] ornament")
  (assert (str/includes? reactor-css "repeating-linear-gradient(") ":reactor emits scanline/stripe paint-layers")
  (assert (str/includes? ledger-css "[data-paint$=\"soft\"]") ":ledger compiles structured :weight :soft condition")
  (assert (str/includes? ledger-css "content:'→'") ":ledger emits soft button arrow ornament")
  (assert (str/includes? ledger-css "text-decoration:underline") ":ledger emits structured text-decoration")
  (assert (str/includes? pebble-css "transform:translate(0px,-1.5px)") ":pebble emits hover translate")
  (assert (str/includes? pebble-css "transform:scale(0.96)") ":pebble emits pressed scale")
  (assert (str/includes? pebble-css "radial-gradient(") ":pebble emits ambient radial paint-layers"))

;; 5. Native layout + scene projection resolves :weight, :before/:after, :clip-path, :paint-layers, and :transform
(let [tree [:box {:data-part "app"}
            [:button {:key :btn-reactor :data-part "button" :data-paint "accent-soft"} "Launch"]
            [:span {:key :wm :data-part "wordmark"} "enchant"]]
      r-nodes (layout/layout-in tree [0 0 640 360] (layout/gui-metrics-for :modern 1 :reactor) {})
      by-k (into {} (keep (fn [nd] (when (:key nd) [(:key nd) nd])) r-nodes))
      btn (:btn-reactor by-k)
      wm (:wm by-k)]
  (assert (= [:chamfer 7] (get-in btn [:ir :clip-path])) ":reactor button keeps chamfer clip-path on native")
  (assert (= "[LAUNCH]" (:text btn)) ":reactor button projects :before/:after brackets + :label uppercase natively")
  (assert (= "▚ ENCHANT" (:text wm)) ":reactor wordmark projects :before + :uppercase text-transform natively")
  (let [gl-res (scene/gl-frame tree 640 360 :reactor {})
        ops (:ops gl-res)]
    (assert (some #(= :mesh (:op %)) ops) ":reactor chamfered button lowers to :mesh op")
    (assert (some #(= :shader (:op %)) ops) ":reactor app background lowers to compiled :shader op")))

;; 6. Ledger serif/italic typography resolves beyond the old 4-variant FontKind limit
(let [ledger-fonts (theme/font-specs :ledger)]
  (assert (= "serif" (first (:body ledger-fonts))) ":ledger body uses serif face")
  (assert (= "serif-italic" (first (:small ledger-fonts))) ":ledger small uses serif-italic face")
  (assert (= "mono" (first (:data ledger-fonts))) ":ledger data uses mono face"))

;; 7. Custom OKLCH/hex color pairs remain contrast-auditable via ui.style.color/audit-color-pair
(let [ok-audit (paint/audit-color-pair [245 245 250] [20 22 30])
      bad-audit (paint/audit-color-pair [120 120 120] [135 135 135])]
  (assert (:ok ok-audit) "high-contrast pair passes audit")
  (assert (> (:ratio ok-audit) 10.0) "high-contrast ratio > 10")
  (assert (not (:ok bad-audit)) "low-contrast pair fails audit"))

(println "style_parity_test: ALL PASSED")

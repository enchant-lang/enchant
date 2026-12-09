(ns live.dual-view
  "Perspective 3: Unified Dual-Mode View (Compiled SSR + O(Delta) Live Patching).

   Portable across targets:
     - On `enchant-native`: compiles static HTML templates (`ec.html/compile-template`
       + `ec.html/render-template-list`) for ~1 GB/s initial HTTP GET first paint.
     - On BEAM / JS / WASM: automatically falls back to `live.hiccup/hiccup->html`
       with identical semantics and identical `O(Delta)` `live.reactive-view` patching."
  (:require [live.reactive-view :as rv]
            [live.hiccup :as hiccup]))

(defn compile-list-view
  "Compile a dual-mode list view from a single spec map."
  [spec]
  (let [shell-tmpl (try (ec.html/compile-template (:shell spec)) (catch _ nil))
        row-tmpl (try (ec.html/compile-template (:row-template spec)) (catch _ nil))]
    (assoc spec
           :shell-tmpl shell-tmpl
           :row-tmpl row-tmpl)))

(defn render-ssr
  "Initial SSR / HTTP GET render using pre-compiled static HTML slices (~70 us / 65 KB),
   falling back seamlessly to `live.hiccup/hiccup->html` on non-native targets."
  [view items]
  (if (and (:shell-tmpl view) (:row-tmpl view))
    (let [hole-fn (:row-holes view)
          holes (mapv hole-fn items)
          body (ec.html/render-template-list (:row-tmpl view) holes)]
      (ec.html/render-template (:shell-tmpl view) [body]))
    (let [row-fn (:row-hiccup view)
          wrap-tag (or (:wrap-tag view) :div)
          wrap-attrs (or (:wrap-attrs view) {})]
      (hiccup/hiccup->html (into [wrap-tag wrap-attrs] (mapv row-fn items))))))

(defn update-live
  "Incremental O(Delta) WebSocket live update returning `{:cache :tree :ops :rendered :reused}`."
  [view prev-state items]
  (rv/diff-update prev-state
                  items
                  (:key-fn view)
                  (:version-fn view)
                  (:row-hiccup view)
                  (:wrap-tag view)
                  (:wrap-attrs view)))

(defn dual-view-result?
  "True iff `x` is a dual-view screen return value `{:live/dual-view view :items [...]}`."
  [x]
  (and (map? x) (some? (:live/dual-view x))))

(ns ec.ui.dom)

;; ============================================================================
;; ec.ui.dom — Zero-JS Pure-Enchant Browser DOM Patch Driver
;;
;; Runs inside `enchant-browser.wasm` and translates `ec.ui.diff` patch ops
;; directly into raw WASM host syscalls (`ec.dom/op!`, `ec.dom/mount!`,
;; `ec.dom/set-style!`), rendering subtrees via `ec.html/render`.
;; ============================================================================

(defn- path->str [path]
  (reduce (fn [acc seg]
            (let [s (str seg)]
              (if (= acc "") s (str acc "." s))))
          ""
          path))

(defn render-html
  "Render a Hiccup tree to HTML, translating `:key` into `data-key` so keyed
   DOM ops (`insert`/`move`/`remove`) locate elements cleanly."
  [node]
  (if (string? node)
    node
    (ec.html/render node)))

(defn mount!
  "Paint full initial Hiccup tree (or pre-rendered HTML string) into `#ec-live-root`."
  [tree]
  (ec.dom/mount! (render-html tree)))

(defn mount-html!
  "Paint pre-rendered HTML string directly into `#ec-live-root`."
  [html]
  (ec.dom/mount! (str html)))

(defn set-style!
  "Update `<style id=\"ec-live-style\">` via WASM host syscall."
  [css]
  (ec.dom/set-style! (str css)))

(defn push-url!
  "Update browser URL via History API (`pushState`, op 10)."
  [url]
  (ec.dom/op! 10 0 "" (str url) ""))

(defn focus!
  "Focus the DOM node at `path` (op 11)."
  [path]
  (ec.dom/op! 11 0 (path->str path) "" ""))

(defn dispatch-event!
  "Dispatch a DOM CustomEvent on `document` (op 12, e.g. `live:state`, `live:denied`)."
  [ev-name detail]
  (ec.dom/op! 12 0 "" (str ev-name) (str (or detail ""))))

(defn apply-op!
  "Execute one `ec.ui.diff` patch op directly against the real browser DOM
   through `ec.dom/op!` (op codes: 1=text 2=set-attr 3=rem-attr 4=replace
   5=insert 6=remove 7=move)."
  [op]
  (let [kind (first op)
        path (path->str (second op))]
    (cond
      (= kind :text)
      (ec.dom/op! 1 0 path (str (nth op 2)) "")

      (= kind :set-attr)
      (ec.dom/op! 2 0 path (str (nth op 2)) (str (nth op 3)))

      (= kind :remove-attr)
      (ec.dom/op! 3 0 path (str (nth op 2)) "")

      (= kind :replace)
      (ec.dom/op! 4 0 path (render-html (nth op 2)) "")

      (= kind :insert)
      (ec.dom/op! 5 (nth op 2) path (str (nth op 3)) (render-html (nth op 4)))

      (= kind :remove)
      (ec.dom/op! 6 0 path (str (nth op 2)) "")

      (= kind :move)
      (ec.dom/op! 7 (nth op 3) path (str (nth op 2)) "")

      :else :noop)))

(defn apply-patches!
  "Apply a vector of `ec.ui.diff` patch ops directly to the browser DOM."
  [ops]
  (reduce (fn [n op]
            (apply-op! op)
            (+ n 1))
          0
          ops))

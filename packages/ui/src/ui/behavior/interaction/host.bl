;; ui/behavior/interaction/host.bl — UI's ^:js BLJS page host.
;;
;; Replaces hand-written JS mirrors of `ui.behavior.interaction` and `ui.patterns.drag.match`
;; by executing the exact same Beam Lisp namespaces directly in the browser via
;; BL->JS interop. Apps that already ship a ^:js BLJS `:client` bundle can
;; require `ui.behavior.interaction.host` and call `(boot!)` to share one BLJS runtime with
;; zero duplicate `/ui/fold.js` payload.

(ns ^:js ui.behavior.interaction.host
  (:require [ui.behavior.interaction :as fold]
            [ui.patterns.drag.match :as carry]))

;; ── DOM & spec helpers ───────────────────────────────────────────────

(defn- matches? [el sel]
  (boolean (and el (.-matches el) (.matches el sel))))

(defn- editable? [el]
  (and el
       (or (matches? el "input:not([type=range]):not([type=checkbox]):not([type=hidden]),textarea,select,[contenteditable]")
           (= true (.-isContentEditable el)))))

(defn- shown? [el]
  (and el
       (not (.closest el "[hidden]"))
       (not (.closest el "[inert]"))
       (not= "true" (.getAttribute el "aria-disabled"))
       (not= true (.-disabled el))))

(defn- root-of [el]
  (when (and el (.-closest el))
    (.closest el "[data-fold]")))

(defn- parse-json [raw fallback]
  (if (or (nil? raw) (= "" raw))
    fallback
    (try (js->bl (js/JSON.parse raw))
         (catch _ fallback))))

(defn- spec-of [root]
  (parse-json (.getAttribute root "data-fold") []))

(defn- has-fold [spec head]
  (some (fn [entry] (when (and (vector? entry) (= head (first entry))) entry)) spec))

(defn- items-of [root]
  (let [nodes (.querySelectorAll root "[data-item]")
        out (atom [])]
    (dotimes [i (.-length nodes)]
      (let [el (aget nodes i)]
        (when (and (= root (root-of el)) (shown? el))
          (swap! out conj el))))
    @out))

(defn- cursor-index [els]
  (loop [i 0]
    (cond
      (>= i (count els)) -1
      (.hasAttribute (nth els i) "data-cursor") i
      :else (recur (inc i)))))

(defn- set-cursor! [els idx]
  (dotimes [i (count els)]
    (let [el (nth els i)]
      (if (= i idx)
        (do (.setAttribute el "data-cursor" "")
            (try (when (.-scrollIntoView el)
                   (.scrollIntoView el #js {:block "nearest" :inline "nearest"}))
                 (catch _ nil)))
        (.removeAttribute el "data-cursor")))))

(defn- set-open! [root open?]
  (if open?
    (.setAttribute root "data-open" "")
    (.removeAttribute root "data-open")))

(defn- open? [root]
  (.hasAttribute root "data-open"))

(defn- close-other-layers! [doc keep]
  (let [nodes (.querySelectorAll doc "[data-fold][data-open]")]
    (dotimes [i (.-length nodes)]
      (let [r (aget nodes i)]
        (when (not= r keep) (set-open! r false))))))

;; ── Universal Carry resolver (powered by ui.patterns.drag.match) ─────

(defn resolve-carry
  "Resolve JS carrier array + receptor object + modifiers using the canonical
   pure `ui.patterns.drag.match/resolve-batch` algebra."
  [carriers-js receptor-js mods-js]
  (let [cs (js->bl carriers-js :keywordize-keys true)
        r (js->bl receptor-js :keywordize-keys true)
        mods (or (js->bl mods-js :keywordize-keys true) {})
        res (carry/resolve-batch [] (if (vector? cs) cs [cs]) r mods)]
    #js {:ok (boolean (:ok? res))
         :noop (boolean (:noop? res))
         :reason (:reason res)
         :verb (or (:verb res) "")
         :tone (carry/kw-name (or (:tone res) :accent))
         :count (or (:count res) 0)
         :accepted (bl->js (mapv (fn [c] (if (set? (:traits c)) (update c :traits vec) c)) (or (:accepted res) [])))
         :modifiers (bl->js mods)}))

(defn install-carry-resolver!
  "Publish `ui.patterns.drag.match` onto `globalThis.__loomCarryResolve`."
  []
  (set! (.-__loomCarryResolve js/globalThis)
        (fn [carriers receptor mods]
          (resolve-carry carriers receptor mods))))

;; ── Dialogs & Filter (⌘K Palette, Drawers, Sheets) ───────────────────

(defn- apply-filter! [scope query]
  (let [q (.toLowerCase (.trim (str (or query ""))))
        items (.querySelectorAll scope "[data-item]")
        visible (atom [])]
    (dotimes [i (.-length items)]
      (let [el (aget items i)
            txt (.toLowerCase (str (or (.-textContent el) "") " " (or (.getAttribute el "data-keywords") "")))
            hit? (or (= "" q) (includes? txt q))]
        (if hit?
          (do (.removeAttribute el "hidden") (swap! visible conj el))
          (.setAttribute el "hidden" ""))))
    (when (seq @visible)
      (set-cursor! @visible 0))))

(defn- open-dialog! [dlg]
  (when dlg
    (try
      (if (and (.-showModal dlg) (not= true (.-open dlg)))
        (.showModal dlg)
        (.setAttribute dlg "open" ""))
      (catch _ (.setAttribute dlg "open" "")))
    (when-let [f (.querySelector dlg "input[data-filter]")]
      (set! (.-value f) "")
      (apply-filter! (or (root-of f) dlg) "")
      (try (.focus f) (catch _ nil)))))

(defn- close-dialog! [dlg]
  (when (and dlg (.-open dlg))
    (try (.close dlg) (catch _ (.removeAttribute dlg "open")))))

;; ── Fold cursor / marks / layer / keys ───────────────────────────────

(defn- dir-for-key [axis k]
  (if (= axis "horizontal")
    (cond (= k "ArrowRight") :next (= k "ArrowLeft") :prev (= k "Home") :first (= k "End") :last :else nil)
    (cond (= k "ArrowDown") :next (= k "ArrowUp") :prev (= k "Home") :first (= k "End") :last :else nil)))

(defn- handle-fold-keydown! [doc e]
  (when-not (or (= true (.-defaultPrevented e)) (= true (.-ctrlKey e)) (= true (.-metaKey e)) (= true (.-altKey e)) (= true (.-isComposing e)))
    (let [target (.-target e)
          k (.-key e)]
      ;; 1. Mod+key dialog shortcuts handled separately; here handle fold cursor
      (when-let [root (root-of target)]
        (let [spec (spec-of root)
              cursor (has-fold spec "cursor")]
          (when cursor
            (let [layer (has-fold spec "layer")
                  in-field? (matches? target "input:not([type=range]):not([type=hidden]),textarea")]
              (cond
                (and in-field? (or (= k " ") (= k "Home") (= k "End"))) nil

                (and in-field? (= k "Backspace") (= "" (str (.-value target))))
                (let [chips (.querySelectorAll root "[data-remove]")]
                  (if (> (.-length chips) 0)
                    (do (.preventDefault e) (.click (aget chips (dec (.-length chips)))))
                    (when-let [back (.querySelector root "[data-back]")]
                      (.preventDefault e) (.click back))))

                (and layer (not (open? root)))
                (when (or (= k "ArrowDown") (= k "ArrowUp"))
                  (.preventDefault e)
                  (close-other-layers! doc root)
                  (set-open! root true))

                (and layer (or (= k "Escape") (= k "Tab")))
                (do (when (= k "Escape") (.preventDefault e))
                    (set-open! root false))

                :else
                (let [els (items-of root)
                      idx-list (vec (range (count els)))
                      at (cursor-index els)
                      dir (dir-for-key (second cursor) k)]
                  (cond
                    (and (some? dir) (seq els))
                    (let [next-i (fold/cursor-move idx-list (when (>= at 0) at) dir)]
                      (when (some? next-i)
                        (.preventDefault e)
                        (set-cursor! els next-i)))

                    (and (= k "Enter") (>= at 0))
                    (do (.preventDefault e)
                        (.click (nth els at)))

                    (and (= k " ") (not in-field?) (>= at 0))
                    (do (.preventDefault e)
                        (.click (nth els at)))))))))))))

(defn- handle-shortcut-and-keys! [doc e]
  (when-not (or (= true (.-defaultPrevented e)) (= true (.-isComposing e)))
    (let [k (.-key e)
          mod? (or (= true (.-metaKey e)) (= true (.-ctrlKey e)))]
      (cond
        ;; Mod+key dialog toggle (e.g. ⌘K / Ctrl+K command palette)
        (and mod? (not= true (.-altKey e)) (= 1 (count (str k))))
        (let [sel (str "dialog[data-shortcut=\"mod+" (.toLowerCase (str k)) "\"]")]
          (when-let [dlg (.querySelector doc sel)]
            (.preventDefault e)
            (if (.-open dlg) (close-dialog! dlg) (open-dialog! dlg))))

        ;; Unmodified declared keys ([data-keys]), scoped to innermost open dialog
        (and (not mod?) (not= true (.-altKey e))
             (or (= k "Escape") (not (editable? (.-target e)))))
        (let [open-dlgs (.querySelectorAll doc "dialog[open]")
              top-dlg (when (> (.-length open-dlgs) 0) (aget open-dlgs (dec (.-length open-dlgs))))
              scope (or top-dlg doc)
              cands (.querySelectorAll scope "[data-keys]")]
          (loop [i 0]
            (when (< i (.-length cands))
              (let [el (aget cands i)
                    keys-str (or (.getAttribute el "data-keys") "")
                    hit? (and (shown? el)
                              (or (some? top-dlg) (not (.closest el "dialog")))
                              (some (fn [tok] (= tok k)) (String/split keys-str " ")))]
                (if hit?
                  (do (.preventDefault e) (.click el))
                  (recur (inc i)))))))))))

(defn- handle-click! [doc e]
  (let [t (.-target e)]
    (when (and t (.-closest t))
      ;; Open dialog trigger
      (when-let [opener (.closest t "[data-opens]")]
        (let [id (.getAttribute opener "data-opens")]
          (when-let [dlg (.getElementById doc id)]
            (.preventDefault e)
            (open-dialog! dlg))))
      ;; Layer trigger toggle
      (when-let [trig (.closest t "[data-trigger]")]
        (when-let [root (root-of trig)]
          (let [will-open? (not (open? root))]
            (when will-open? (close-other-layers! doc root))
            (set-open! root will-open?))))
      ;; Close layers on outside click
      (when-not (root-of t)
        (close-other-layers! doc nil))
      ;; Dialog backdrop / item / close button
      (when-let [dlg (.closest t "dialog[open]")]
        (cond
          (= t dlg) (close-dialog! dlg)
          (.closest t "[data-step],[data-back]") nil
          (.closest t "[data-item],[data-closes]")
          (js/setTimeout (fn [] (close-dialog! dlg)) 0))))))

(defn- handle-input! [e]
  (let [t (.-target e)]
    (when t
      ;; Range slider mirror into data-value witness
      (when (matches? t "input[type=range]")
        (when-let [root (root-of t)]
          (.setAttribute root "data-value" (str (.-value t)))))
      ;; Filter input inside command palette / dialog / fold
      (when (matches? t "input[data-filter]")
        (when-let [scope (or (root-of t) (.closest t "dialog"))]
          (apply-filter! scope (.-value t)))))))

(defn- tick-deadlines! [doc]
  (let [els (.querySelectorAll doc "[data-deadline][data-due]")
        now (js/Date.now)]
    (dotimes [i (.-length els)]
      (let [el (aget els i)
            due (js/Number (.getAttribute el "data-due"))]
        (when (and (not (js/Number.isNaN due)) (> due 0))
          (let [diff-m (js/Math.round (/ (- due now) 60000))
                txt (cond
                      (< diff-m -1440) (str (js/Math.abs (js/Math.round (/ diff-m 1440))) "d overdue")
                      (< diff-m -60)   (str (js/Math.abs (js/Math.round (/ diff-m 60))) "h overdue")
                      (< diff-m 0)     (str (js/Math.abs diff-m) "m overdue")
                      (< diff-m 60)    (str "in " diff-m "m")
                      (< diff-m 1440)  (str "in " (js/Math.round (/ diff-m 60)) "h")
                      :else            (str "in " (js/Math.round (/ diff-m 1440)) "d"))]
            (set! (.-textContent el) txt)))))))


;; ── Range selection (shift-click across [data-range]) ───────────────

(defn- commit-value! [scope value]
  (when-let [input (.querySelector scope "input[data-commit]")]
    (set! (.-value input) value)
    (try (.dispatchEvent input (js/Event. "change" #js {:bubbles true})) (catch _ nil))
    true))

(def ^:private range-anchor (atom nil))

(defn- handle-range-click! [e]
  (let [t (.-target e)
        box (when (and t (.-closest t)) (.closest t "[data-range]"))]
    (when box
      (when-let [root (or (.closest box "[data-fold]") (.closest box "[data-ranges]"))]
        (let [nodes (.querySelectorAll root "[data-range]")
              boxes (let [v (atom [])]
                      (dotimes [i (.-length nodes)] (swap! v conj (aget nodes i)))
                      @v)
              ak @range-anchor
              anchor-idx (when ak
                           (loop [i 0]
                             (cond
                               (>= i (count boxes)) -1
                               (= ak (.getAttribute (nth boxes i) "data-range")) i
                               :else (recur (inc i)))))
              cur-idx (loop [i 0]
                        (cond
                          (>= i (count boxes)) -1
                          (= box (nth boxes i)) i
                          :else (recur (inc i))))]
          (when (and (= true (.-shiftKey e)) (some? anchor-idx) (>= anchor-idx 0) (>= cur-idx 0))
            (.preventDefault e)
            (.stopPropagation e)
            (let [lo (min anchor-idx cur-idx)
                  hi (max anchor-idx cur-idx)
                  on? (not= "true" (.getAttribute box "aria-checked"))
                  span (set (map (fn [i] (.getAttribute (nth boxes i) "data-range")) (range lo (+ hi 1))))
                  now (filterv (fn [el] (= "true" (.getAttribute el "aria-checked"))) boxes)
                  now-keys (mapv (fn [el] (.getAttribute el "data-range")) now)
                  next-keys (if on?
                              (vec (distinct (concat now-keys (map (fn [i] (.getAttribute (nth boxes i) "data-range")) (range lo (+ hi 1))))))
                              (filterv (fn [k] (not (contains? span k))) now-keys))]
              (commit-value! root (join "," next-keys))))
          (reset! range-anchor (.getAttribute box "data-range")))))))

;; ── Toast auto-dismiss (hover/focus pause) & live:fault banner ───────

(defn- time-toast! [el]
  (when (and el (not= true (.-__timed el)))
    (set! (.-__timed el) true)
    (let [ttl-attr (.getAttribute el "data-ttl")
          ttl (if (and ttl-attr (not= "" ttl-attr)) (js/Number ttl-attr) 6000)
          left (atom (if (or (js/Number.isNaN ttl) (<= ttl 0)) 6000 ttl))
          since (atom (js/Date.now))
          timer (atom nil)
          run! (fn []
                 (reset! since (js/Date.now))
                 (.removeAttribute el "data-paused")
                 (reset! timer (js/setTimeout (fn [] (.setAttribute el "data-gone" "")) @left)))
          hold! (fn []
                  (when @timer (js/clearTimeout @timer))
                  (reset! left (max 0 (- @left (- (js/Date.now) @since))))
                  (.setAttribute el "data-paused" ""))]
      (.addEventListener el "pointerenter" hold!)
      (.addEventListener el "pointerleave" run!)
      (.addEventListener el "focusin" hold!)
      (.addEventListener el "focusout" run!)
      (run!))))

(defn- scan-toasts! [doc]
  (when (and doc (.-querySelectorAll doc))
    (let [els (.querySelectorAll doc "[data-toast]:not([data-gone])")]
      (dotimes [i (.-length els)]
        (time-toast! (aget els i))))))

(defn- handle-live-fault! [doc e]
  (let [detail (.-detail e)
        phase (when detail (.-phase detail))
        existing (.getElementById doc "loom-fault")]
    (if (not phase)
      (when existing (.remove existing))
      (when-not existing
        (let [stack (.createElement doc "section")
              toast (.createElement doc "div")
              msg (.createElement doc "span")]
          (set! (.-id stack) "loom-fault")
          (.setAttribute stack "data-part" "toast-stack")
          (.setAttribute stack "aria-label" "Messages")
          (.setAttribute toast "data-part" "toast")
          (.setAttribute toast "role" "alert")
          (.setAttribute toast "data-tone" "danger")
          (.setAttribute msg "data-part" "hint")
          (set! (.-color (.-style msg)) "inherit")
          (set! (.-textContent msg)
                (if (= phase "mount")
                  "This page could not be drawn. Change what you just did, or reload."
                  "That change could not be shown. The page keeps what it last showed; change what you just did to continue."))
          (.appendChild toast msg)
          (.appendChild stack toast)
          (when (.-body doc) (.appendChild (.-body doc) stack)))))))

;; ── [data-enter] inline suggestion navigation (IME-safe) ─────────────

(defn- handle-enter-keydown! [e]
  (let [t (.-target e)]
    (when (and t (.-closest t) (.closest t "[data-enter]"))
      (let [composing? (or (= true (.-isComposing e)) (= 229 (.-keyCode e)))
            k (.-key e)
            root (.closest t "[data-enter]")]
        (when-not composing?
          (let [sugs (.querySelectorAll root "[data-suggestion]")
                n (.-length sugs)]
            (when (> n 0)
              (let [els (let [v (atom [])] (dotimes [i n] (swap! v conj (aget sugs i))) @v)
                    cur (cursor-index els)]
                (cond
                  (= k "ArrowDown")
                    (do (.preventDefault e)
                        (set-cursor! els (if (< cur 0) 0 (mod (+ cur 1) n))))
                  (= k "ArrowUp")
                    (do (.preventDefault e)
                        (set-cursor! els (if (<= cur 0) (- n 1) (- cur 1))))
                  (= k "Tab")
                    (when (>= cur 0)
                      (.preventDefault e)
                      (let [picked (nth els cur)
                            v (or (.getAttribute picked "data-value") (.-textContent picked) "")]
                        (set! (.-value t) v)
                        (try (.dispatchEvent t (js/Event. "input" #js {:bubbles true})) (catch _ nil)))))))))))))

;; ── Entry point ──────────────────────────────────────────────────────

(defn boot!
  "Idempotently bind UI's ^:js page host to `document` (or a supplied doc)."
  ([] (boot! js/document))
  ([doc]
   (install-carry-resolver!)
   (when (and doc (not= true (.-__loomFoldHost doc)))
     (set! (.-__loomFoldHost doc) true)
     (.addEventListener doc "keydown" (fn [e] (handle-fold-keydown! doc e)))
     (.addEventListener doc "keydown" (fn [e] (handle-shortcut-and-keys! doc e)))
     (.addEventListener doc "keydown" (fn [e] (handle-enter-keydown! e)))
     (.addEventListener doc "click" (fn [e] (handle-range-click! e)) true)
     (.addEventListener doc "click" (fn [e] (handle-click! doc e)))
     (.addEventListener doc "input" (fn [e] (handle-input! e)))
     (.addEventListener doc "live:fault" (fn [e] (handle-live-fault! doc e)))
     (.addEventListener doc "live:mount" (fn [] (tick-deadlines! doc) (scan-toasts! doc)))
     (.addEventListener doc "live:patch" (fn [] (tick-deadlines! doc) (scan-toasts! doc)))
     (tick-deadlines! doc)
     (scan-toasts! doc)
     (try (js/setInterval (fn [] (tick-deadlines! doc)) 30000) (catch _ nil)))
   :loom-fold-host-booted))

(defn cursor-move
  "Expose `ui.behavior.interaction/cursor-move` directly for JS interop verification."
  [items at dir]
  (fold/cursor-move (js->bl items) at (carry/kw dir)))

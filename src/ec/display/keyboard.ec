;; Portable key contexts and command bindings.
;;
;; The running keymap is shared by input dispatch and command hints.
;;   - Components declare a layered context stack (most-specific first), e.g.:
;;       [:palette :input :global]
;;       [:org-editor :editor :global]
;;       [:input :global]
;;       [:global]
;;   - Key events canonicalize to chords (`"ctrl-k"`, `"ctrl-shift-k"`, `"alt-up"`,
;;     `"shift-left"`, `"ctrl-backspace"`, `"enter"`).
;;   - Bindings are live & REPL-modifiable (`bind!`, `unbind!`) with zero restart,
;;     and `hint-for` automatically feeds Command Palette `kbd` shortcut badges!
(ns ec.display.keyboard
  (:require [clojure.string :as str]))

(defn event->chord
  "Convert a portable key event into a canonical chord string like `\"ctrl-k\"`,
   `\"ctrl-shift-k\"`, `\"alt-up\"`, `\"shift-left\"`, or `\"enter\"`."
  [ev]
  (when (= (:type ev) :key)
    (let [k    (:key ev)
          ch   (:ch ev)
          ctl? (boolean (:ctrl? ev))
          alt? (boolean (:alt? ev))
          shf? (boolean (:shift? ev))]
      (cond
        (= k :shift-tab)
        (str (when ctl? "ctrl-") (when alt? "alt-") "shift-tab")

        (= k :char)
        (when (and (string? ch) (not (empty? ch)))
          (let [lc (str/lower-case ch)]
            (if (or ctl? alt?)
              (str (when ctl? "ctrl-")
                   (when alt? "alt-")
                   (when shf? "shift-")
                   (if (= lc " ") "space" lc))
              (if (= ch " ") "space" ch))))

        (keyword? k)
        (str (when ctl? "ctrl-")
             (when alt? "alt-")
             (when shf? "shift-")
             (name k))

        :else nil))))

(defn format-chord
  "Format a canonical chord like `\"ctrl-shift-k\"` into display text `\"Ctrl-Shift-K\"`."
  [chord]
  (when (and (string? chord) (not (empty? chord)))
    (let [parts (str/split chord "-")]
      (str/join "-"
                (mapv (fn [p]
                        (if (empty? p)
                          p
                          (str (str/upper-case (subs p 0 1)) (subs p 1))))
                      parts)))))

;; ── Default Key Bindings ────────────────────────────────────

(def default-bindings
  {:global
   {"ctrl-q" :app/quit
    "ctrl-k" :palette/toggle
    "ctrl-s" :file/save
    "ctrl-t" :theme/cycle
    "ctrl-p" :mode/cycle
    "ctrl-z" :history/undo
    "ctrl-y" :history/redo
    "ctrl-shift-z" :history/redo
    "esc"    :palette/close
    "ctrl-n" :focus/next
    "shift-tab" :focus/prev}

   :palette
   {"up"    [:palette/move -1]
    "down"  [:palette/move 1]
    "enter" :palette/run-selected
    "esc"   :palette/close}

   :editor
   {"ctrl-z"       :editor/undo
    "ctrl-y"       :editor/redo
    "ctrl-shift-z" :editor/redo
    "ctrl-l"       :editor/select-line
    "ctrl-shift-k" :editor/delete-line
    "ctrl-d"       :editor/duplicate
    "ctrl-/"       :editor/toggle-comment
    "ctrl-a"       :editor/select-all
    "ctrl-c"       :editor/copy
    "ctrl-shift-c" :editor/copy
    "ctrl-x"       :editor/cut
    "ctrl-shift-x" :editor/cut
    "ctrl-v"       :editor/paste
    "ctrl-shift-v" :editor/paste
    "ctrl-w"       :editor/delete-word-backward
    "alt-up"       :editor/move-line-up
    "alt-down"     :editor/move-line-down
    "shift-tab"    :editor/outdent}

   :input
   {"ctrl-a"       :editor/select-all
    "ctrl-c"       :editor/copy
    "ctrl-shift-c" :editor/copy
    "ctrl-x"       :editor/cut
    "ctrl-shift-x" :editor/cut
    "ctrl-v"       :editor/paste
    "ctrl-shift-v" :editor/paste
    "ctrl-w"       :editor/delete-word-backward}})

(defonce KEYMAP (atom default-bindings))

(defn bind!
  "Live-bind `chord` (e.g. `\"ctrl-l\"`) in `ctx` (`:global`, `:editor`, `:input`, `:palette`)
   to `action` (keyword or event vector)."
  [ctx chord action]
  (swap! KEYMAP assoc-in [ctx (str/lower-case (str chord))] action)
  {:ok true :context ctx :chord (str/lower-case (str chord)) :action action})

(defn unbind!
  "Remove binding for `chord` in `ctx`."
  [ctx chord]
  (swap! KEYMAP update ctx dissoc (str/lower-case (str chord)))
  {:ok true :context ctx :chord (str/lower-case (str chord))})

(defn reset-keymap! []
  (reset! KEYMAP default-bindings)
  @KEYMAP)

(defn list-bindings []
  @KEYMAP)

(defn resolve-action
  "Resolve `ev` against layered `contexts` (most-specific first), returning the matched
   action or `nil` if unbound."
  [contexts ev]
  (when-let [chord (event->chord ev)]
    (let [km @KEYMAP]
      (some (fn [ctx]
              (get-in km [ctx chord]))
            contexts))))

(defn hint-for
  "Return the shortest active chord for a command in the supplied contexts."
  ([action]
   (or (some #(hint-for [%] action) (keys @KEYMAP))
       (when (and (vector? action) (= 1 (count action))) (hint-for (first action)))))
  ([contexts action]
   (let [maps (mapv #(get @KEYMAP %) contexts)
         chords (distinct (mapcat keys maps))
         bound (filter (fn [ch] (= action (some #(get % ch) maps))) chords)]
     (when-let [ch (first (sort-by count (sort bound)))] (format-chord ch)))))

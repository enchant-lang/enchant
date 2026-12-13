; ui/forms/edit.bl — editing anything where it is read.
;
; ── What a value is, while it is edited ───────────────────────────────
;
; A value is RUNS: words, and ATOMS between them. An atom is a thing the
; words point at (a person, a task, a day), drawn as itself (a face and a
; name, a task and its state) and never typed into: the caret steps over
; it, Backspace takes it whole, choosing it again replaces it.
;
;   [{:text "Paged "} {:atom "@" :key "grace" :label "Grace Hopper"}
;    {:text " about "} {:atom "#" :key "t3" :label "Carry the fold as data"}]
;
; Stored, runs are text, with each atom as its sign and its key in brackets:
;
;   "Paged @[grace] about #[t3]"
;
; so a store keeps a REFERENCE, not a name: a person renamed reads with
; their new name everywhere they were mentioned, and `refs` finds every
; mention of anyone. Text written before atoms existed ("@grace") still
; reads as the person whose handle it is.
;
; ── Why runs, and not a field ─────────────────────────────────────────
;
; A field is a second drawing of the value: a box with its own typography,
; swapped in when pressed. Here the value read IS the value edited: the same
; element, the same type, the same atoms, made editable in place (the page
; host's editable driver, ui/fold.js). Nothing moves when editing starts,
; so editing a title, a summary or a whole record is one gesture, and Tab
; walks from one editable to the next as through a form.
;
; The page needs no model of its own: it reads the runs back off the page
; (words are text nodes, atoms are elements that carry their sign and key),
; because this namespace drew them and nothing else may. That is the
; difference from editing a projection of source text (Omega's live-doc):
; there is nothing to align, so there is no edit that cannot be mapped.
;
; ── The part ──────────────────────────────────────────────────────────
;
;   (editable {:id "summary-i1" :label "Summary" :value "Paged @[grace]"
;              :as :line | :prose           ; Enter keeps | Enter is a new line
;              :atoms [{:sigil "@" :label "Person" :lead :person :options [[k label] …]}
;                      {:sigil "#" :label "Task" :options …}
;                      {:sigil "^" :label "Day" :lead :day :options …}]
;              :max 280                     ; a length rule, said as you type
;              :on-save [:intent :set-summary {:id "i1"}]   ; gets {:value text}
;              :error "…" :placeholder "…"})
;
; Typing a sign opens what it can point at, at the caret, narrowed by the
; words after it; Enter or Tab takes one. Enter (a line) or leaving keeps the
; value; Escape puts back what was there. A refusal keeps the words typed,
; with the reason under them; a change made by someone else while you type
; is said, not applied over your words.

(ns ui.patterns.forms.edit
  (:require [ui.style :as look]
            [ui.catalog :as part]
            [ui.components.controls :as controls]))

;; ════════════════════════════════════════════════════════════════════
;; 1. RUNS
;; ════════════════════════════════════════════════════════════════════

(def ^:private stored (Regex/compile! "([@#^])\\[([^\\]\\[]+)\\]"))
(def ^:private handle-re (Regex/compile! "(^|[^A-Za-z0-9_])@([A-Za-z][A-Za-z0-9-]*)"))

(defn- lower [s] (String/downcase (str s)))

(defn handle
  "The word a person is mentioned by when typed bare: the first name, lower."
  [o]
  (lower (first (String/split (str (nth o 1)) " "))))

(defn- spec-of [atoms sigil] (first (filter (fn [a] (= sigil (:sigil a))) atoms)))

(defn label-for
  "How the atom `sigil` `key` reads: its option's label, else what the
   spec's :name fn says, else nil (a reference to something gone)."
  [atoms sigil key]
  (let [a (spec-of atoms sigil)
        o (if (nil? a) nil (first (filter (fn [o] (= (str key) (str (nth o 0)))) (get a :options []))))]
    (cond (some? o) (str (nth o 1))
          (and (some? a) (some? (:name a))) ((:name a) key)
          :else nil)))

(defn- atom-run [atoms sigil key]
  (let [l (label-for atoms sigil key)]
    (if (nil? l)
      {:atom sigil :key key :label key :missing true}
      {:atom sigil :key key :label l})))

(defn- bare-mentions
  "Text written before atoms: each @handle that names one of the people is
   that person; any other word stays text."
  [text atoms]
  (let [people (get (spec-of atoms "@") :options [])
        pieces (Regex/split handle-re text)
        found (Regex/scan handle-re text)]
    (if (or (empty? people) (empty? found))
      [{:text text}]
      (loop [i 0 acc []]
        (if (>= i (count found))
          (conj acc {:text (nth pieces i)})
          (let [m (nth found i)
                who (first (filter (fn [o] (= (lower (nth m 2)) (handle o))) people))
                acc (conj acc {:text (str (nth pieces i) (nth m 1))})]
            (recur (inc i)
                   (if (nil? who)
                     (conj acc {:text (str "@" (nth m 2))})
                     (conj acc {:atom "@" :key (str (nth who 0)) :label (str (nth who 1))})))))))))

(defn- tidy
  "Runs with no empty words and no two words side by side."
  [runs]
  (reduce (fn [acc r]
            (cond (and (contains? r :text) (= "" (:text r))) acc
                  (and (contains? r :text) (seq acc) (contains? (last acc) :text))
                  (conj (vec (butlast acc)) {:text (str (:text (last acc)) (:text r))})
                  :else (conj acc r)))
          [] runs))

(defn parse
  "Stored text as runs, each atom read through `atoms` (the specs of the
   signs this value may hold)."
  [text atoms]
  (let [text (if (nil? text) "" (str text))
        pieces (Regex/split stored text)
        found (Regex/scan stored text)]
    (tidy
      (loop [i 0 acc []]
        (let [acc (into acc (bare-mentions (nth pieces i) atoms))]
          (if (>= i (count found))
            acc
            (let [m (nth found i)]
              (recur (inc i) (conj acc (atom-run atoms (nth m 1) (nth m 2)))))))))))

(defn serialize
  "Runs as the text a store keeps."
  [runs]
  (apply str (map (fn [r] (if (contains? r :atom) (str (:atom r) "[" (:key r) "]") (:text r))) runs)))

(defn plain
  "Stored text as a person reads it: each atom by its name (for a list, a
   search, a notification)."
  [text atoms]
  (apply str (map (fn [r] (if (contains? r :atom) (:label r) (:text r))) (parse text atoms))))

(defn refs
  "Every atom in stored text, as [sign key], in order."
  [text]
  (into [] (map (fn [m] [(nth m 1) (nth m 2)]) (Regex/scan stored (str (or text ""))))))

(defn mentions?
  "Whether stored text points at `key` with `sigil`."
  [text sigil key]
  (some (fn [r] (and (= sigil (nth r 0)) (= (str key) (nth r 1)))) (refs text)))

;; ════════════════════════════════════════════════════════════════════
;; 2. KINDS AND LOOKS
;; ════════════════════════════════════════════════════════════════════

;; a namespace loads when one of its vars is first used: the kit's kinds
;; (:popup, :option) must be declared before these derive from them
(def ^:private control-kinds controls/sheet)

(look/deflook :editable "A value, read and edited in the same place." :region true
  {:css "position:relative;display:block;min-width:0;max-width:100%"})

;; The text itself: no box at rest, a wash under a pointer, a ground and a
; ring while the caret is in it. Its padding is taken back by its margin, so
; the words sit exactly where the same words would sit unedited.
(look/deflook :edit-runs "The words being read, and edited where they are."
  {:radius :control :ink :text :white-space :pre-wrap :overflow-wrap :anywhere :cursor :text
   :css (str "display:block;outline:none;"
             "padding:calc(var(--u)*.5) calc(var(--u)*1.5);margin:calc(var(--u)*-.5) calc(var(--u)*-1.5);"
             "transition:background var(--m-fast) var(--m-ease),box-shadow var(--m-fast) var(--m-ease);"
             "caret-color:var(--i-accent);min-height:1.5em")
   [:on :hover] {:surface :hover}
   [:on :focus] {:surface :field :ring true}
   [:sub "[data-empty]::before"] {:ink :text-3 :css "content:attr(data-placeholder);pointer-events:none"}
   [:sub "[data-invalid]:focus"] {:css "box-shadow:inset 0 0 0 1px var(--p-danger-plain-fg)"}
   [:sub "[aria-readonly=true]"] {:css "cursor:default"}
   [:sub "[aria-readonly=true]:hover"] {:css "background:none"}})

;; An atom: a thing in the words. Inline, on the words' baseline, a step
; quieter than the words, and whole: it takes no caret.
(look/deflook :atom "A thing the words point at: a person, a task, a day." :tag :span
  {:radius :pill :surface :raised :line :subtle :ink :text
   :css (str "display:inline-flex;align-items:center;gap:calc(var(--u)*1);vertical-align:baseline;"
             "padding:0 calc(var(--u)*1.75) 0 calc(var(--u)*.5);margin:0 1px;line-height:1.45;"
             "font-size:.94em;white-space:nowrap;max-width:100%;user-select:all;cursor:pointer")
   [:sub ":hover"] {:surface :hover}
   [:sub "[data-chosen]"] {:css "box-shadow:0 0 0 2px var(--i-accent)"}
   [:sub "[data-missing]"] {:ink :text-3 :css "text-decoration:line-through;font-style:italic"}
   [:sub "[data-atom='#']"] {:css "padding-left:calc(var(--u)*1.75)"}})
(look/deflook :atom-lead "What kind of thing, before its name." :tag :span
  {:ink :text-3 :type :small
   :css "display:inline-grid;place-items:center;flex:none;min-width:1.7em;height:1.7em;padding:0 .2em;box-sizing:border-box;border-radius:999px;font-size:.66em;line-height:1;letter-spacing:.02em;white-space:nowrap;background:var(--s-sunken)"
   [:in :option] {:css "font-size:.72em;min-width:2.4em;height:2.4em"}
   [:sub "[data-lead=day]"] {:css "background:none;font-size:1em"}
   [:sub "[data-lead=thing]"] {:css "background:none;width:auto;font-size:.9em;color:var(--i-accent)"}})
(look/deflook :atom-label :tag :span {:css "overflow:hidden;text-overflow:ellipsis;min-width:0"})

;; What can be pointed at, opened at the caret.
(look/deflook :edit-menu "What a sign can point at, narrowed by the words after it." :is :popup :role "listbox"
  {:css "top:auto;left:0;min-width:calc(var(--u)*60)"})
(look/deflook :edit-menu-head :tag :p {:type :small :ink :text-3 :pad [1 2.5 0.5]})

;; What to know while editing: the keys, the length left, saving, a refusal.
; It sits under the words, over what follows, so nothing moves when it shows.
(look/deflook :edit-status "What to know while editing." :tag :p :role "status"
  {:flow :row :gap :related :align :center :type :small :ink :text-3
   :css (str "position:absolute;left:0;top:calc(100% + var(--u)*1.5);z-index:20;margin:0;white-space:nowrap;"
             "pointer-events:none;opacity:0;transform:translateY(-2px);transition:opacity var(--m-fast),transform var(--m-fast)")
   [:sub "[data-shown]"] {:css "opacity:1;transform:none"}
   [:sub " [data-over]"] {:css "color:var(--p-danger-plain-fg)"}})
(look/deflook :edit-error "Why a value was not kept, under the words that stay." :tag :p :role "alert"
  {:type :small :css "color:var(--p-danger-plain-fg);margin:calc(var(--u)*1.5) 0 0"})

;; ════════════════════════════════════════════════════════════════════
;; 3. DRAWING
;; ════════════════════════════════════════════════════════════════════

(def ^:private day-mark
  [:svg {:viewBox "0 0 12 12" :width "11" :height "11" :aria-hidden "true"}
   [:rect {:x "1.5" :y "2.5" :width "9" :height "8" :rx "1.6" :fill "none" :stroke "currentColor" :stroke-width "1.2"}]
   [:path {:d "M1.5 5h9M4 1.2v2.4M8 1.2v2.4" :stroke "currentColor" :stroke-width "1.2" :stroke-linecap "round"}]])

(defn- initials [s]
  (let [ws (filter (fn [w] (not (= "" w))) (String/split (str s) " "))]
    (String/upcase (apply str (map (fn [w] (subs w 0 1)) (take 2 ws))))))

(defn- lead-of
  "The mark before an atom's name: a face for a person, a calendar for a
   day, the sign itself for anything else."
  [spec label]
  (case (get spec :lead :thing)
    :person (part/part :atom-lead {:data-lead "person" :data-atom-face ""} (initials label))
    :day (part/part :atom-lead {:data-lead "day"} day-mark)
    (part/part :atom-lead {:data-lead "thing"} (:sigil spec))))

(defn atom-part
  "One atom, as the page draws it and reads it back: its sign and key are
   attributes, its name the text of its label."
  [atoms r]
  (let [spec (or (spec-of atoms (:atom r)) {:sigil (:atom r)})]
    (part/part :atom (merge {:contenteditable "false" :data-atom (:atom r) :data-key (str (:key r))
                             :aria-label (str (get spec :label "") " " (:label r))}
                            (if (:missing r) {:data-missing ""} {}))
      (lead-of spec (:label r))
      (part/part :atom-label {:data-atom-label ""} (:label r)))))

(defn draw
  "Runs as hiccup: words as text, atoms as themselves."
  [runs atoms]
  (map (fn [r] (if (contains? r :atom) (atom-part atoms r) (:text r))) runs))

(defn read-only
  "Stored text drawn for reading where it cannot be edited (a list, a card)."
  [text atoms]
  (draw (parse text atoms) atoms))

(defn- menu
  "Every option of every sign, hidden; the page shows those the words after
   the sign fit, at the caret. Each carries what the page needs to draw its
   atom: sign, key, name."
  [id atoms]
  (part/part :edit-menu {:id (str id "-menu") :data-edit-menu "" :hidden true :aria-label "Point at"}
    (part/part :edit-menu-head {:data-edit-menu-head ""} "")
    (map (fn [a]
           (map (fn [o]
                  (part/part :option {:key (str (:sigil a) (nth o 0)) :data-sigil (:sigil a) :data-ref (str (nth o 0))
                                      :data-label (str (nth o 1)) :data-match (lower (nth o 1)) :hidden true :tabindex "-1"}
                    (lead-of a (str (nth o 1)))
                    [:span (str (nth o 1))]))
                (get a :options [])))
         atoms)))

(defn- templates
  "One empty atom per sign, for the page to fill when one is chosen: so an
   atom drawn in the page is the atom drawn here."
  [atoms]
  (map (fn [a]
         [:template {:key (str "tpl" (:sigil a)) :data-atom-template (:sigil a)}
          (atom-part atoms {:atom (:sigil a) :key "" :label ""})])
       atoms))

(defn- keys-said [as]
  (if (= as :prose) "⌘ Enter keeps · Esc puts back" "Enter keeps · Esc puts back"))

(part/defpart editable
  "A value read and edited in the same place: words and the things they point at. Type a sign (@ # ^) to point at something; Enter or leaving keeps it, Escape puts it back."
  {:kind :editable :family "Entry" :title "Edit in place"
   :sample [{:id "ed-sample" :label "Summary" :as :prose
             :value "Card authorisations from EU issuers time out since the 14:05 deploy. @[grace] is on it; see #[t2]."
             :atoms [{:sigil "@" :label "Person" :lead :person :options [["grace" "Grace Hopper"] ["ada" "Ada Lovelace"]]}
                     {:sigil "#" :label "Task" :options [["t2" "Prove every paint at 4.5:1"]]}]}]
   :try (fn [locals]
          (let [people [["ada" "Ada Lovelace"] ["grace" "Grace Hopper"] ["katherine" "Katherine Johnson"] ["margaret" "Margaret Hamilton"]]
                tasks [["t1" "Derive hover from the ground"] ["t2" "Prove every paint at 4.5:1"]
                       ["t3" "Carry the fold as data"] ["t4" "Say distance as a relationship"]]
                days [["2026-11-28" "Today"] ["2026-11-29" "Tomorrow"] ["2026-12-01" "Monday"] ["2026-12-05" "Friday"]]
                atoms [{:sigil "@" :label "Person" :lead :person :options people}
                       {:sigil "#" :label "Task" :options tasks}
                       {:sigil "^" :label "Day" :lead :day :options days}]]
            (controls/facts {:cols 1}
              [["Title" (editable {:id "ed-try-title" :label "Title" :as :line :max 60
                                   :value (get locals :try/ed-title "Prove every paint at 4.5:1")
                                   :on-save [:assign :try/ed-title [:from :value]]})]
               ["Summary" (editable {:id "ed-try-summary" :label "Summary" :as :prose :max 280 :atoms atoms
                                     :placeholder "What happened, who is on it… type @ for a person, # for a task, ^ for a day"
                                     :value (get locals :try/ed-summary "Contrast fails on Pebble's soft danger. @[grace] is on it with #[t3], due ^[2026-12-05].")
                                     :on-save [:assign :try/ed-summary [:from :value]]})]
               ["Stored as" (part/part :code {:data-kept ""} (get locals :try/ed-summary "Contrast fails on Pebble's soft danger. @[grace] is on it with #[t3], due ^[2026-12-05]."))]])))}
  [opts]
  (let [id (get opts :id "edit")
        atoms (get opts :atoms [])
        as (get opts :as :line)
        v (str (or (get opts :value "") ""))
        runs (parse v atoms)
        lbl (get opts :label "Value")
        save (:on-save opts)
        ph (get opts :placeholder (str "Add " (lower lbl)))]
    (part/part :editable {:id id
                          :live/region {:kind "ui/editable" :id id
                                        :model {:value v :as (name as) :max (:max opts) :send save
                                                :error (:error opts) :runs runs
                                                :signs (into [] (map (fn [a] {:sigil (:sigil a) :label (get a :label "")}) atoms))
                                                :keys (keys-said as)}}}
      (part/part :edit-runs (merge {:data-edit-runs "" :role "textbox" :aria-label lbl
                                    :aria-multiline (if (= as :prose) "true" "false")
                                    :data-placeholder ph :spellcheck "true"}
                                   (if (some? save) {:contenteditable "true"} {:aria-readonly "true" :tabindex "0"})
                                   (if (= "" v) {:data-empty ""} {}))
        (draw runs atoms))
      (part/part :edit-status {:data-edit-status "" :aria-live "polite"} "")
      (menu id atoms)
      (templates atoms)
      (part/part :edit-error (if (nil? (:error opts)) {:data-edit-error "" :hidden true} {:data-edit-error ""}) (or (:error opts) "")))))

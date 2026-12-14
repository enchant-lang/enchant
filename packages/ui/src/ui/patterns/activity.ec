; ui/patterns/activity.bl — motifs for what changed, and when.
;
; This family holds the scrubber; the timeline, before and after, the
; deadline ring, the inbox and presence join it.
;
; ── The scrubber: the screen as it was, one change at a time ───────────
;
; Drag back and the whole screen is as it stood after that change: the
; lists, the counts, who led. Every step is one transaction, named by its
; intent, what it touched, whom it was for and when. [ and ] step; Now (or
; Escape) returns. The past is shown, never edited: the screen inside it is
; inert, and says so.
;
; Only possible because every change is kept, with its intent and its
; author (datom.query.domain/moments), and the store answers as of any of them
; (datom/as-of). The motif is given the moments as words:
;
;   (scrubber {:id "rewind" :moments [{:label "Finish · Prove every paint"
;                                      :by "Ada" :when "2 min ago"} …]
;              :at k :on-input [:assign :at [:from :value]]
;              :to (fn [k] term) :close term})
;
; Positions run 0 … n: 0 is before any change, n is now, k is just after
; the k-th change.

(ns ui.patterns.activity
  (:require [ui.style :as look]
            [ui.catalog :as part]
            [ui.components.controls :as controls]
            [ui.patterns :as motif]))

(def ^:private motif-kinds motif/keyed)

;; ── a message that leaves, a history ────────────────────────────────

;; ── a message that leaves on its own ────────────────────────────────

(look/deflook :toast-stack "Where messages appear." :tag :section
  {:css "position:fixed;left:50%;bottom:calc(var(--u)*6);transform:translateX(-50%);z-index:70;display:grid;gap:var(--g-tight);width:min(calc(var(--u)*120),calc(100vw - var(--u)*8));pointer-events:none"})
(look/deflook :toast "A message, and one thing to do about it." :role "status"
  {:flow :row :gap :related :align :center :pad [2.5 3 2.5 4] :radius :surface :surface :overlay :line :normal :depth 3 :type :body :ink :text
   :css "pointer-events:auto;position:relative;overflow:hidden;animation:loom-rise .22s var(--m-ease);transition:opacity .2s,transform .2s"
   [:sub " > [data-part=hint]"] {:css "flex:1;min-width:0"}
   [:sub "[data-gone]"] {:css "opacity:0;transform:translateY(8px);pointer-events:none;visibility:hidden;transition:opacity .2s,transform .2s,visibility 0s .2s"}
   [:sub "::after"] {:css "content:'';position:absolute;left:0;bottom:0;height:2px;width:100%;background:var(--i-accent);transform-origin:left;animation:loom-ttl var(--ttl,6s) linear forwards"}
   [:sub "[data-paused]::after"] {:css "animation-play-state:paused"}
   ;; a fault the page host shows (live:fault) stays until the page recovers
   [:sub "[data-tone=danger]"] {:css "border-color:var(--p-danger-plain-fg)"}
   [:sub "[data-tone=danger]::after"] {:css "animation:none;background:var(--p-danger-plain-fg)"}})

;; ── what happened, in order ─────────────────────────────────────────

(look/deflook :timeline "What happened to a thing, newest first." :tag :ol
  {:flow :stack :gap 0 :css "list-style:none;padding:0;margin:0"})
(look/deflook :event :tag :li
  {:flow :stack :gap 0.5 :pad [0 0 :related 6]
   :css "position:relative"
   [:sub "::before"] {:css "content:'';position:absolute;left:calc(var(--u)*1.25);top:calc(var(--u)*2);bottom:0;width:var(--bw);background:var(--l-subtle)"}
   [:sub "::after"] {:css "content:'';position:absolute;left:0;top:calc(var(--u)*1);width:calc(var(--u)*2.5);height:calc(var(--u)*2.5);border-radius:50%;background:var(--s-raised);border:var(--bw) solid var(--l-strong)"}
   [:sub ":first-child::after"] {:css "background:var(--i-accent);border-color:var(--i-accent)"}
   [:sub ":last-child::before"] {:css "display:none"}})
(look/deflook :change :tag :p {:type :body :ink :text :css "margin:0;overflow-wrap:anywhere"
                               [:sub " del"] {:ink :text-3 :css "text-decoration:line-through"}})


(look/deflook :scrubber "The store's changes, to be walked back through." :tag :section :region true
  {:flow :stack :gap :related :pad [3 4] :surface :raised :line :subtle :radius :surface :depth 1
   :css "min-width:0;max-width:100%;animation:loom-rise var(--m-fast) var(--m-ease)"
   [:sub "[data-past]"] {:css "border-color:color-mix(in oklab,var(--p-warning-plain-fg) 55%,transparent)"}})
(look/deflook :scrubber-head "Where in time, and the ways on."
  {:flow :row :gap :related :align :center :justify :between :css "flex-wrap:wrap;min-width:0"})
(look/deflook :scrubber-when "The change the screen stands after." :tag :p
  {:flow :stack :gap 0.5 :css "min-width:0;flex:1 1 calc(var(--u)*40);margin:0"
   ;; one line that ends in an ellipsis, and adds nothing to the page's least width
   [:sub " [data-what]"] {:css "font:var(--t-heading);color:var(--i-text);overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0;contain:inline-size"}
   [:sub " [data-who]"] {:css "font:var(--t-small);color:var(--i-text-2)"}})
(look/deflook :scrubber-track "The range, and a mark for every change."
  {:css "position:relative;padding-block:calc(var(--u)*2.5) calc(var(--u)*1)"
   [:sub " input[type=range]"] {:css "display:block;width:100%;margin:0;accent-color:var(--i-accent);cursor:grab;position:relative;z-index:1"}})
(look/deflook :scrubber-marks :tag :span :role "presentation"
  {:css "position:absolute;inset:0 calc(var(--u)*2) auto;height:calc(var(--u)*2);pointer-events:none"})
(look/deflook :scrubber-mark :tag :span
  {:css "position:absolute;top:0;width:2px;height:calc(var(--u)*2);border-radius:1px;background:var(--l-strong);transform:translateX(-1px)"
   [:sub "[data-here]"] {:css "background:var(--i-accent);height:calc(var(--u)*2.5)"}})
(look/deflook :past "The screen as it was: shown, not editable."
  {:css "display:block;min-width:0;filter:saturate(.55);transition:filter var(--m-slow) var(--m-ease)"})

(defn position-label
  "What position `k` of `moments` stands for, in words."
  [moments k]
  (let [n (count moments)]
    (cond (>= k n) {:label "Now" :by nil}
          (= k 0) {:label "Before any change" :by nil}
          :else (nth moments (dec k)))))

(part/defpart scrubber
  "The screen as it was after any change. Drag, or [ and ], to walk back one change at a time; Now (Escape) returns. The past is shown, not edited."
  {:kind :scrubber :family "Time"
   :sample [{:id "scrub-sample" :at 1
             :moments [{:label "Prioritise · Prove every paint" :by "Grace Hopper" :when "5 min ago"}
                       {:label "Assign · Carry the fold" :by "Ada Lovelace" :when "2 min ago"}]}]
   :try (fn [locals]
          (let [ms [{:label "Prioritise · Prove every paint" :by "Grace Hopper" :when "12 min ago"}
                    {:label "Lead · Password reset emails" :by "Grace Hopper" :when "9 min ago"}
                    {:label "Start triage · Password reset emails" :by "Margaret Hamilton" :when "6 min ago"}
                    {:label "Pick up · Sourdough" :by "Ada Lovelace" :when "3 min ago"}
                    {:label "Assign · Say distance as a relationship" :by "Margaret Hamilton" :when "1 min ago"}]
                k (let [v (get locals :try/at nil)] (if (nil? v) (count ms) (ec.data.codec/parse-integer (str v))))]
            (scrubber {:id "scrub-try" :moments ms :at k
                       :on-input [:assign :try/at [:from :value]]
                       :to (fn [x] [:assign :try/at (str x)])
                       :close [:assign :try/at nil]})))}
  [opts]
  (let [ms (get opts :moments [])
        n (count ms)
        k (max 0 (min n (get opts :at n)))
        here (position-label ms k)
        past (< k n)
        to (:to opts)]
    (part/part :scrubber (merge {:id (get opts :id "scrubber") :aria-label "Going back in time"}
                                (if past {:data-past ""} {}))
      (part/part :scrubber-head
        (part/part :scrubber-when {:aria-live "polite"}
          [:span {:data-what ""} (:label here)]
          [:span {:data-who ""}
           (cond (not past) (str n " change" (if (= 1 n) "" "s") " so far · drag back to see the screen as it was")
                 (= k 0) "as it was seeded · read only"
                 :else (str (:by here) " · " (:when here) " · read only"))])
        (part/part :inline {:style "gap:var(--g-tight)"}
          (controls/styled-button (motif/keyed (merge {:weight :plain :size :sm :aria-label "One change back"}
                                          (if (and (some? to) (> k 0)) {:on-click (to (dec k))} {:facts {:disabled true} :aria-disabled "true"}))
                                   "[")
            "‹")
          (controls/styled-button (motif/keyed (merge {:weight :plain :size :sm :aria-label "One change on"}
                                          (if (and (some? to) past) {:on-click (to (inc k))} {:facts {:disabled true} :aria-disabled "true"}))
                                   "]")
            "›")
          (controls/styled-button (motif/keyed {:weight (if past :solid :soft) :tone (if past :accent :neutral) :size :sm
                                    :on-click (:close opts)}
                                   "Escape")
            (if past "Back to now" "Close"))))
      (part/part :scrubber-track
        (part/part :scrubber-marks
          (map (fn [i] (part/part :scrubber-mark (merge {:key (str i) :data-moment (str i)
                                                         :aria-label (let [h (position-label ms i)] (str (:label h) (if (some? (:by h)) (str ", " (:by h) ", " (:when h)) "")))
                                                         :style (str "left:" (if (= 0 n) 100 (/ (* 100.0 i) n)) "%")}
                                                        (if (= i k) {:data-here ""} {}))))
               (range (inc n))))
        [:input {:type "range" :min "0" :max (str n) :step "1" :value (str k) :data-scrub ""
                 :aria-label "Change" :aria-valuetext (:label here)
                 :on-input (:on-input opts)}])
      (when (get opts :show-hints? true)
        (motif/hints [["←" "→" "one change"] ["[" "]" "step"] ["Esc" "now"]])))))

;; ── toast ───────────────────────────────────────────────────────────

(part/defpart toast
  "What just happened, and the one thing to do about it. It leaves on its own after a few seconds, unless a pointer or focus is on it."
  {:kind :toast :family "Time"
   :fold [[:toast]]
   :sample [{:id "t1" :says "Task finished" :action ["Undo" nil]}]
   :try (fn [locals]
          (part/part :group
            (part/part :inline {:style "gap:var(--g-related);flex-wrap:wrap"}
              (controls/styled-button {:weight :soft :on-click [:assign :try/toast (str (ec.system/unique-id (to-list [:positive])))]} "Finish a task")
              (part/part :hint (str (get locals :try/undone "") )))
            (if (some? (get locals :try/toast))
              (part/part :toast-stack {:aria-label "Messages"}
                (toast {:id (get locals :try/toast) :says "“Carry the fold as data” moved to Done"
                        :action ["Undo" [[:assign :try/undone "Undone."] [:assign :try/toast nil]]]}))
              nil)))}
  [opts]
  (part/part :toast {:key (str (:id opts)) :data-toast "" :data-ttl (str (get opts :ttl 6000))
                     :style (str "--ttl:" (quot (get opts :ttl 6000) 1000) "s") :aria-live "polite"}
    (part/part :hint {:style "color:inherit"} (:says opts))
    (if (and (some? (:action opts)) (some? (nth (:action opts) 1)))
      (controls/styled-button {:size :sm :weight :plain :tone :accent :on-click (nth (:action opts) 1)} (nth (:action opts) 0))
      nil)))

;; ── history ─────────────────────────────────────────────────────────

(part/defpart timeline
  "What happened to a thing, newest first: what changed, from what to what, by whom and when."
  {:kind :timeline :family "Time"
   :sample [{:label "History" :events [{:what "Severity" :from "Critical" :to "Major" :by "you" :when "3 min ago"}
                                       {:what "Reported" :by "Grace" :when "52 min ago"}]}]}
  [opts]
  (part/part :timeline {:aria-label (get opts :label "History")}
    (map (fn [e]
           (part/part :event
             (part/part :change
               ;; every piece is an element: a patch reads a list that
               ;; starts with text as an element named by that text
               [:span (:what e)]
               (if (some? (:from e)) [:span ": " [:del (:from e)] " → "] (if (some? (:to e)) [:span ": "] nil))
               (if (some? (:to e)) [:strong {:style "font-weight:600"} (:to e)] nil))
             (part/part :hint (join " · " (filter some? [(if (some? (:by e)) (str "by " (:by e)) nil) (:when e)])))))
         (get opts :events []))))

;; ── the undo trail: what you did, and any of it taken back ──────────
;
; Your changes, newest first, each in the words it was made with and when,
; each with its own Undo. A change taken back stays in the trail, struck
; through, so the trail is what happened, not what is left. The trail is read
; from the log (datom.query.domain/trail): nothing is kept beside the store, so it
; survives a restart and reads the same in every window.
;
;   (undo-trail {:label "Your changes" :entries [{:id t :says "…" :when "2 min ago"
;                                                 :undone false :undo term} …]})

(look/deflook :undo-trail "Your changes, and a way to take any back." :tag :section
  {:flow :stack :gap :related :css "min-width:0"
   [:sub " > [data-head]"] {:type :label :ink :text-2 :css "margin:0"}})
(look/deflook :trail "What you did, newest first, any of it taken back." :tag :ol
  {:flow :stack :gap 0 :css "list-style:none;padding:0;margin:0"})
(look/deflook :trail-entry :tag :li
  {:flow :row :gap :tight :align :center :pad [1.5 0] :line-b :subtle :css "min-width:0"
   [:sub " > [data-says]"] {:css "flex:1;min-width:0;overflow-wrap:anywhere"}
   [:sub "[data-undone] > [data-says]"] {:ink :text-3 :css "text-decoration:line-through"}})

(part/defpart undo-trail
  "What you did, newest first, in the words it was made with; any of it can be taken back, and what was stays in the trail, struck through."
  {:kind :undo-trail :family "Time"
   :sample [{:label "Your changes"
             :entries [{:id 3 :says "“Prove every paint”: Owner is now Grace Hopper" :when "1 min ago" :undo [:intent :undo {:t 3}]}
                       {:id 2 :says "Priority of “Carry the fold” is now 70" :when "4 min ago" :undone true}]}]
   :try (fn [locals]
          (let [undone (set (motif/split-keys (get locals :try/undone "")))
                es [["3" "“Prove every paint”: Owner is now Grace Hopper" "1 min ago"]
                    ["2" "Priority of “Carry the fold” is now 70" "4 min ago"]
                    ["1" "“Say distance” moved to Done" "9 min ago"]]]
            (undo-trail {:label "Your changes"
                         :entries (map (fn [e] {:id (nth e 0) :says (nth e 1) :when (nth e 2)
                                                :undone (contains? undone (nth e 0))
                                                :undo [:assign :try/undone (motif/join-keys (conj (vec undone) (nth e 0)))]})
                                       es)})))}
  [opts]
  (let [es (get opts :entries [])]
    (part/part :undo-trail {:aria-label (get opts :label "Your changes")}
      [:h3 {:data-head ""} (get opts :label "Your changes")]
      (if (empty? es)
        (part/part :hint "Nothing yet. What you change appears here, and can be taken back.")
        (part/part :trail
          (map (fn [e]
                 (part/part :trail-entry (merge {:key (str (:id e))} (if (:undone e) {:data-undone ""} {}))
                   [:span {:data-says ""} (:says e)]
                   (part/part :hint {:as :span} (if (:undone e) (str (:when e) " · undone") (:when e)))
                   (if (or (:undone e) (nil? (:undo e))) nil
                     (controls/styled-button {:size :sm :weight :plain :aria-label (str "Undo: " (:says e)) :on-click (:undo e)} "Undo"))))
               es))))))

;; ── before and after ────────────────────────────────────────────────
;
; Two moments of the same things, side by side: for each thing that changed,
; each of its values as it was and as it is. Given rows as words
; (datom.query.domain/compare-dbs says them):
;
;   (before-after {:from "52 min ago" :to "now"
;             :things [{:title "Prove every paint" :came false :went false
;                       :changes [{:label "Owner" :before "Ada Lovelace" :after "Grace Hopper"}]} …]})

(look/deflook :before-after "What changed between two moments." :tag :section
  {:flow :stack :gap 0 :css "min-width:0"
   [:sub " > [data-head]"] {:type :label :ink :text-2 :css "margin:0 0 var(--g-tight)"}})
(look/deflook :compare-thing "One thing, and what changed on it." :tag :section
  {:flow :stack :gap :tight :pad [2 0] :line-b :subtle :css "min-width:0"})
(look/deflook :compare-row "One value, as it was and as it is."
  {:css "display:grid;grid-template-columns:minmax(calc(var(--u)*20),max-content) minmax(0,1fr) auto minmax(0,1fr);gap:var(--g-tight) var(--g-related);align-items:baseline;min-width:0"
   [:sub " del"] {:ink :text-3 :css "text-decoration:line-through;overflow-wrap:anywhere"}
   [:sub " ins"] {:ink :text :css "text-decoration:none;font-weight:600;overflow-wrap:anywhere"}
   [:touch] {:css "grid-template-columns:minmax(0,1fr) minmax(0,1fr)"}})

(part/defpart before-after
  "What changed between two moments, thing by thing: each value as it was, struck through, and as it is."
  {:kind :before-after :family "Time"
   :sample [{:from "52 min ago" :to "now"
             :things [{:title "Prove every paint" :changes [{:label "Owner" :before "Ada Lovelace" :after "Grace Hopper"}
                                                            {:label "Priority" :before "60" :after "75"}]}
                      {:title "Fresh one" :came true :changes [{:label "Title" :before nil :after "Fresh one"}]}]}]}
  [opts]
  (let [things (get opts :things [])]
    (part/part :before-after {:aria-label (str "What changed from " (:from opts) " to " (:to opts))}
      [:h3 {:data-head ""} (str "Since " (:from opts))]
      (if (empty? things)
        (part/part :hint "Nothing changed since then.")
        (map (fn [t]
               (part/part :compare-thing {:key (str (:title t))}
                 (part/part :title (str (:title t) (cond (:came t) " · added" (:went t) " · gone" :else "")))
                 (map (fn [c]
                        (part/part :compare-row {:key (:label c)}
                          (part/part :hint {:as :span} (:label c))
                          (if (nil? (:before c)) (part/part :hint {:as :span} "—") [:del (:before c)])
                          [:span {:aria-hidden "true"} "→"]
                          (if (nil? (:after c)) (part/part :hint {:as :span} "—") [:ins (:after c)])))
                      (:changes t))))
             things)))))


;; ── what you missed: the inbox ──────────────────────────────────────
;
; What others changed since you last looked, one row per thing, the thing
; changed last first: who changed it, what they did (the newest two, in the
; words the changes were made with), and whether they mentioned you. Done
; (E) marks it read; Later (S) puts it off until tomorrow morning; both are
; marks in the store (datom.query.domain/news, :seen), so a thing read on one
; device is read on all. The page moves the focus to the next row after
; either, so a run of news is cleared with E E E.
;
;   (inbox {:label "What you missed"
;           :items [{:id "incident/i1" :title "Payments down" :by "Grace Hopper"
;                    :says ["Severity is now high" "Grace Hopper leads"] :more 1 :when "4 min ago"
;                    :mentions true :open term :done term :later term} …]
;           :all term})

(look/deflook :inbox "What others changed since you last looked." :tag :section :region true
  {:flow :stack :gap :related :css "min-width:0"})
(look/deflook :inbox-head {:flow :row :gap :related :align :center :justify :between :css "min-width:0"
                           [:sub " > [data-head]"] {:type :label :ink :text-2 :css "margin:0"}})
(look/deflook :inbox-list :tag :ol {:flow :stack :gap 0 :css "list-style:none;padding:0;margin:0"})
(look/deflook :inbox-row "One thing that changed, and what to do about it." :tag :li
  {:pad [2 2] :radius :control :line-b :subtle
   :css (str "display:grid;grid-template-columns:auto minmax(0,1fr);column-gap:var(--g-related);row-gap:2px;"
             "align-items:start;min-width:0;outline:none;position:relative")
   [:sub ":last-child"] {:line-b :none}
   [:sub ":focus-within"] {:surface :hover}
   [:sub ":hover"] {:surface :hover}
   [:sub " > [data-unread]"] {:css "width:8px;height:8px;border-radius:50%;background:var(--i-accent);margin-top:.55em"}
   ;; Done and Later float over the row's corner when it is approached, so
   ;; the words keep the whole width; under a finger they sit under the words
   [:sub " > [data-row-actions]"] {:surface :raised :radius :control :depth 1
                                   :css "position:absolute;top:calc(var(--u)*1.5);right:calc(var(--u)*1.5);padding:2px;opacity:0;pointer-events:none;transition:opacity var(--m-fast)"}
   [:sub ":hover > [data-row-actions]"] {:css "opacity:1;pointer-events:auto"}
   [:sub ":focus-within > [data-row-actions]"] {:css "opacity:1;pointer-events:auto"}
   [:touch :sub " > [data-row-actions]"] {:css "position:static;grid-column:2;opacity:1;pointer-events:auto;background:none;box-shadow:none;padding:0;margin-top:var(--g-tight)"}})
(look/deflook :inbox-what {:flow :stack :gap :tight :css "min-width:0"})
(look/deflook :inbox-line "A thing's name, and whether you were mentioned." {:flow :wrap :gap :tight :align :center :css "min-width:0"})
(look/deflook :inbox-title :is :pressable :tag :button
  {:type :label :ink :text :radius :control
   :css "background:none;border:0;padding:0;text-align:left;font:inherit;font-weight:600;overflow-wrap:anywhere;cursor:pointer"
   [:on :hover] {:css "text-decoration:underline;text-underline-offset:3px;background:none"}})
(look/deflook :inbox-says :tag :p {:type :small :ink :text-2 :css "margin:0;overflow-wrap:anywhere"})

(defn- inbox-row [it]
  (part/part :inbox-row {:key (:id it) :data-inbox-row "" :tabindex "-1"}
    [:span {:data-unread "" :aria-hidden "true"}]
    (part/part :inbox-what
      (part/part :inbox-line
        (part/part :inbox-title (if (some? (:open it)) {:on-click (:open it)} {}) (:title it))
        (if (:mentions it) (controls/styled-badge {:tone :accent} "@ you") nil))
      (part/part :inbox-says
        (join " · " (:says it))
        (if (> (get it :more 0) 0) (str " · " (:more it) " more") ""))
      (part/part :hint {:as :span} (join " · " (filter some? [(:by it) (:when it)]))))
    (part/part :inline {:data-row-actions "" :style "gap:var(--g-tight)"}
      (controls/styled-button {:size :sm :weight :soft :data-inbox-done "" :aria-label (str "Done: " (:title it)) :on-click (:done it)
                   :title "E"} "Done")
      (if (some? (:later it))
        (controls/styled-button {:size :sm :weight :plain :data-inbox-later "" :aria-label (str "Later: " (:title it)) :on-click (:later it)
                     :title "S"} "Later")
        nil))))

(part/defpart inbox
  "What others changed since you last looked, one row per thing: who, what, and whether they mentioned you. E marks a row done, S puts it off until tomorrow."
  {:kind :inbox :family "Time"
   :sample [{:label "What you missed"
             :items [{:id "incident/i1" :title "Card payments failing in EU" :by "Grace Hopper" :when "4 min ago"
                      :says ["Severity is now high" "Grace Hopper leads"] :mentions true}
                     {:id "task/t2" :title "Prove every paint at 4.5:1" :by "Ada Lovelace" :when "1 h ago"
                      :says ["Priority is now 80"]}]}]
   :try (fn [locals]
          (let [gone (set (motif/split-keys (get locals :try/read "")))
                all [{:id "i1" :title "Card payments failing in EU" :by "Grace Hopper" :when "4 min ago"
                      :says ["Severity is now high" "Grace Hopper leads"] :more 2 :mentions true}
                     {:id "t2" :title "Prove every paint at 4.5:1" :by "Ada Lovelace" :when "1 h ago" :says ["Priority is now 80"]}
                     {:id "t4" :title "Say distance as a relationship" :by "Katherine Johnson" :when "yesterday"
                      :says ["Moved to Done"]}]
                mark (fn [id] [:assign :try/read (motif/join-keys (conj (vec gone) id))])]
            (inbox {:label "What you missed"
                    :items (into [] (map (fn [it] (assoc it :done (mark (:id it)) :later (mark (:id it))))
                                         (filter (fn [it] (not (contains? gone (:id it)))) all)))
                    :all [:assign :try/read "i1,t2,t4"]
                    :empty-action ["Bring them back" [:assign :try/read ""]]})))}
  [opts]
  (let [items (get opts :items [])
        lbl (get opts :label "What you missed")]
    (part/part :inbox {:aria-label lbl :data-inbox ""}
      (part/part :inbox-head
        [:h3 {:data-head ""} lbl (if (empty? items) "" (part/part :count {:style "margin-left:var(--g-tight)"} (str (count items))))]
        (if (and (seq items) (some? (:all opts)))
          (controls/styled-button {:size :sm :weight :plain :on-click (:all opts)} "Mark all read")
          nil))
      (if (empty? items)
        (controls/empty-state {:title "You are up to date" :body (get opts :empty "What others change appears here until you have seen it.")
                          :action (:empty-action opts)})
        (part/part :inbox-list (map inbox-row items))))))

;; ── a deadline, as a ring that drains ───────────────────────────────
;
; How much of the time given is left, as a ring: full when given, empty when
; due, then red and full again as lateness. The words say it once ("2 h 25
; min left", "late by 10 min"); the page keeps both current as time passes
; (fold.js ticks [data-deadline] from :due and :from), and says the time
; left aloud only when it crosses a level (half, a quarter, due).
;
;   (deadline {:label "Respond by" :due ms :from ms :now ms})

(look/deflook :deadline "Time left before something is due." :tag :span
  {:flow :inline :gap :tight :align :center :type :small :ink :text-2
   :css "white-space:nowrap;--ring:var(--i-accent)"
   [:sub "[data-level=half]"] {:css "--ring:var(--i-text-2)"}
   [:sub "[data-level=quarter]"] {:css "--ring:var(--p-warning-plain-fg,#d9a441)"}
   [:sub "[data-level=late]"] {:css "--ring:var(--p-danger-plain-fg);color:var(--p-danger-plain-fg)"}
   [:sub " circle[data-left]"] {:css "stroke:var(--ring);transition:stroke-dashoffset .6s var(--m-ease),stroke .3s"}
   [:sub " circle[data-track]"] {:css "stroke:var(--l-normal)"}})

(def ^:private ring-c 50.27)

(defn- level-of [left frac]
  (cond (< left 0) "late" (<= frac 0.25) "quarter" (<= frac 0.5) "half" :else "plenty"))

(defn- span-words [ms]
  (let [m (quot ms 60000) h (quot m 60) d (quot h 24)]
    (cond (< m 1) "less than a minute"
          (< m 60) (str m " min")
          (< h 24) (if (= 0 (mod m 60)) (str h " h") (str h " h " (mod m 60) " min"))
          :else (if (= 0 (mod h 24)) (str d " d") (str d " d " (mod h 24) " h")))))

(defn deadline-words
  "Time left, in words: \"2 h 25 min left\", \"late by 10 min\"."
  [due now]
  (let [left (- due now)]
    (if (< left 0) (str "late by " (span-words (- 0 left))) (str (span-words left) " left"))))

(part/defpart deadline
  "Time left before something is due, as a ring that drains and changes tone at half and a quarter; late, it is red and says by how much. The page keeps it current."
  {:kind :deadline :family "Time"
   :sample [{:label "Respond by" :from 0 :due 3600000 :now 2700000}]
   :examples [{:state "Plenty of time" :args [{:label "Respond by" :from 0 :due 3600000 :now 600000}]}
              {:state "Late" :args [{:label "Respond by" :from 0 :due 3600000 :now 4200000}]}]
   :try (fn [locals]
          (let [now (ec.core.time/system-time :millisecond)
                given (ec.data.codec/parse-integer (str (get locals :try/given "90")))]
            (part/part :group
              (controls/choice {:label "Due in" :value (str given)
                           :options [["90" "90 s"] ["30" "30 s"] ["8" "8 s"] ["-60" "a minute ago"]]
                           :on-pick (fn [v] [:assign :try/given v])})
              (deadline {:label "Respond by" :from (- now 30000) :due (+ now (* 1000 given)) :now now}))))}
  [opts]
  (let [due (:due opts) from (get opts :from (- due 86400000)) now (get opts :now (ec.core.time/system-time :millisecond))
        whole (max 1 (- due from)) left (- due now)
        frac (if (< left 0) 1.0 (/ (* 1.0 (max 0 left)) whole))
        lvl (level-of left frac)
        off (* ring-c (- 1.0 (if (= lvl "late") 1.0 frac)))]
    (part/part :deadline {:data-deadline "" :data-due (str due) :data-from (str from) :data-level lvl
                          :role "timer" :aria-label (str (get opts :label "Due") ": " (deadline-words due now))}
      [:svg {:viewBox "0 0 20 20" :width "16" :height "16" :aria-hidden "true" :style "flex:none;transform:rotate(-90deg)"}
       [:circle {:data-track "" :cx "10" :cy "10" :r "8" :fill "none" :stroke-width "2.5"}]
       [:circle {:data-left "" :cx "10" :cy "10" :r "8" :fill "none" :stroke-width "2.5" :stroke-linecap "round"
                 :stroke-dasharray (str ring-c) :stroke-dashoffset (str off)}]]
      [:span {:data-deadline-words ""} (deadline-words due now)])))

;; ── presence: who else is here ──────────────────────────────────────
;
; The faces of the others looking at the same page, newest last, at most
; five and a count; a row someone else is looking at carries their face.
; Read from ui.patterns.collaboration, which forgets a viewer when their page closes.
;
;   (presence {:people [{:key "grace" :name "Grace Hopper" :where "Payments down"} …]})
;   (presence-mark {:people […]})   ; on a row: who else is on it

(look/deflook :presence "Who else is here." :role "group"
  {:flow :row :align :center :css "min-width:0"
   [:sub " > [data-part=initials]"] {:css "margin-left:-6px;box-shadow:0 0 0 2px var(--s-base);transition:transform var(--m-fast)"}
   [:sub " > [data-part=initials]:first-of-type"] {:css "margin-left:0"}
   [:sub " > [data-part=initials]:hover"] {:css "transform:translateY(-2px);z-index:1"}
   [:sub " > [data-more]"] {:css "margin-left:var(--g-tight)"}})
(look/deflook :presence-mark "Someone else is on this." :tag :span
  {:flow :inline :align :center :css "gap:2px;margin-left:var(--g-tight);vertical-align:middle"
   [:sub " > [data-part=initials]"] {:w 5 :h 5 :css "font-size:9px;box-shadow:0 0 0 2px var(--i-accent)"}})

(defn- face [p]
  (part/part :initials {:key (:key p) :title (str (:name p) (if (some? (:where p)) (str " · " (:where p)) ""))
                        :aria-label (:name p)}
    (let [ws (filter (fn [w] (not (= "" w))) (String/split (str (:name p)) " "))]
      (String/upcase (apply str (map (fn [w] (subs w 0 1)) (take 2 ws)))))))

(part/defpart presence
  "Who else is looking at this page, as faces: at most five, then how many more. A row someone is on carries their face (presence-mark)."
  {:kind :presence :family "Time"
   :sample [{:people [{:key "grace" :name "Grace Hopper" :where "Payments down"} {:key "ada" :name "Ada Lovelace"}
                      {:key "katherine" :name "Katherine Johnson"}]}]}
  [opts]
  (let [ps (get opts :people [])]
    (if (empty? ps) nil
      (part/part :presence {:aria-label (str (join ", " (map :name ps)) (if (= 1 (count ps)) " is" " are") " here too")}
        (map face (take 5 ps))
        (if (> (count ps) 5) (part/part :count {:data-more ""} (str "+" (- (count ps) 5))) nil)))))

(defn presence-mark
  "On a row: the faces of those looking at it, or nil."
  [opts]
  (let [ps (get opts :people [])]
    (if (empty? ps) nil
      (part/part :presence-mark {:aria-label (str (join ", " (map :name ps)) " looking")}
        (map face (take 2 ps))))))

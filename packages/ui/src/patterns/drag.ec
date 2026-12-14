; ui/patterns/drag.bl — motifs for carrying anything to anywhere that makes sense.
;
; The 5th UI motif family alongside entry, command, browse, and time.
;
; A CARRIER declares what it is (kind, id, traits, metadata); a RECEPTOR
; declares what it accepts and what dropping onto it means (effect, target,
; verb, tone, optional spring-load URL). The pure algebra in
; `ui.patterns.drag.match` resolves any (carrier × receptor) pair identically
; on BEAM and in the browser (via bl.js), while `ui/fold.js` drives:
;
;   - Page-wide receptor affordance lighting (respecting <dialog> scope)
;   - Pointer drag (5px threshold), touch long-press (250ms), keyboard (Space/m)
;   - Multi-select "handful" card stacks (composing [:marks :many] + [:carry])
;   - Live floating verb pills reacting to modifiers (e.g. Alt = copy/link)
;   - Spring-loaded hover navigation (hold over Place/Tab to open mid-drag)
;   - The Carry Tray (cross-route magnetic shelf)
;   - OS external file/URL/text drop onto compatible receptors

(ns ui.patterns.drag
  (:require [ui.style :as look]
            [ui.catalog :as part]
            [ui.components.controls :as controls]
            [ui.patterns :as motif]
            [ui.patterns.drag.match :as match]))

;; Ensure base motif & kit looks are loaded first
(def ^:private _motif-init motif/keyed)

;; ── Re-export pure algebra for single-namespace convenience ──────────

(def accepts? match/accepts?)
(def resolve-drop match/resolve-drop)
(def resolve-batch match/resolve-batch)
(def valid-receptors match/valid-receptors)
(def normalize-carrier match/normalize-carrier)
(def normalize-receptor match/normalize-receptor)

;; ── UI looks for universal carry & drop ────────────────────────────

(look/deflook :carry-item "Anything that can be lifted and dropped onto a compatible receptor."
  {:css "cursor:grab;touch-action:pan-y;transition:transform var(--m-fast) var(--m-ease),opacity var(--m-fast) var(--m-ease),box-shadow var(--m-fast) var(--m-ease)"
   [:on :lifted] {:css "opacity:.42;transform:scale(.98);cursor:grabbing"}})

(look/deflook :carry-receptor "A surface that illuminates when a compatible carrier is lifted."
  {:css "position:relative;transition:outline-color var(--m-fast) var(--m-ease),background var(--m-fast) var(--m-ease),box-shadow var(--m-fast) var(--m-ease),opacity var(--m-fast) var(--m-ease)"
   [:on :can-drop] {:css "outline:2px dashed var(--i-accent);outline-offset:-2px;background:color-mix(in oklch,var(--p-accent-soft-bg) 42%,transparent)"}
   [:on :drop-over] {:css "outline:2px solid var(--i-accent);outline-offset:-2px;background:var(--p-accent-soft-bg);box-shadow:0 0 0 4px color-mix(in oklch,var(--i-accent) 18%,transparent)"}
   [:on :cannot-drop] {:css "opacity:.55"}})

(look/deflook :carry-pill "The quiet floating verb pill showing the exact effect before release."
  {:flow :inline :gap 1.5 :align :center :pad [1 2.5] :radius :pill :type :small :depth 2
   :surface :overlay :line :strong :ink :text
   :css "position:fixed;z-index:95;pointer-events:none;font-weight:600;white-space:nowrap;box-shadow:var(--d-2);transform:translate(-50%,-100%);animation:loom-pop var(--m-fast) var(--m-ease)"})

(look/deflook :carry-tray "The cross-route magnetic shelf holding pocketed items."
  {:flow :row :gap :related :align :center :pad [2 3] :radius :surface :depth 3
   :surface :overlay :line :strong :ink :text
   :css "position:fixed;left:50%;bottom:calc(var(--u)*4);transform:translateX(-50%);z-index:85;max-width:min(calc(100vw - var(--u)*8),calc(var(--u)*195));box-shadow:var(--d-3);transition:transform var(--m-slow) var(--m-ease),opacity var(--m-fast) var(--m-ease)"})

(look/deflook :carry-tray-head {:flow :inline :gap 1.5 :align :center :type :label :ink :text-2 :css "flex:none;white-space:nowrap"})
(look/deflook :carry-tray-items {:flow :row :gap 1.5 :align :center :css "overflow-x:auto;min-width:0;max-width:56vw;scrollbar-width:thin;padding:2px 0"})

(look/deflook :carry-chip "One pocketed carrier sitting in the Carry Tray, ready to drag back out."
  {:flow :inline :gap 1.5 :align :center :pad [1 2] :radius :pill :type :small
   :surface :raised :line :normal :ink :text
   :css "flex:none;cursor:grab;white-space:nowrap;max-width:220px;overflow:hidden;text-overflow:ellipsis"})

(look/deflook :carry-handle "An explicit drag grip for rows or dense items."
  {:ink :text-3 :pad [0.5 1] :radius :control
   :css "display:inline-grid;place-items:center;cursor:grab;flex:none;user-select:none"
   [:on :hover] {:ink :text :surface :hover}})

(look/deflook :carry-teleporter "Keyboard drop-target palette (press m on any focused carrier)." :is :dialog
  {:css "max-width:min(calc(var(--u)*135),calc(100vw - var(--u)*8))"})

;; ── Attribute builders: make ANY existing hiccup element a Carrier or Receptor ──

(defn- join-tokens [xs]
  (join " " (sort (map match/kw-name (match/normalize-tokens xs)))))

(defn carrier-attrs
  "Declarative attributes that turn ANY element into a typed UI Carrier.
   Options:
     :kind     keyword   (required, e.g. :task, :service, :document, :person)
     :id       string    (required, unique entity id)
     :label    string    (human label for ghost, ARIA & Carry Tray)
     :traits   set/vec   (optional capability traits, e.g. #{:schedulable :placeable})
     :meta     map       (optional domain metadata used by guards/verbs)
     :disabled boolean   (when true, returns {} so read-only items stay quiet)"
  [opts]
  (if (:disabled opts)
    {}
    (let [k (match/kw-name (:kind opts))
          id (str (or (:id opts) ""))
          lbl (str (or (:label opts) id "Item"))
          traits (join-tokens (:traits opts))
          meta (match/to-json (or (:meta opts) {}))]
      (cond-> {:data-carry-item ""
               :data-carry-kind k
               :data-carry-id id
               :data-carry-label lbl
               :data-carry-meta meta
               :aria-roledescription "draggable"}
        (not (= "" traits)) (assoc :data-carry-traits traits)))))

(defn receptor-attrs
  "Declarative attributes that turn ANY surface into a typed UI Receptor.
   Options:
     :id       string    (required, unique receptor id)
     :effect   keyword   (required, e.g. :schedule, :kanban-stage, :move-place)
     :accepts  set/vec   (required, carrier kinds/traits or #{:*})
     :label    string    (human label for ARIA & keyboard teleporter)
     :verb     string    (optional default micro-verb, e.g. \"Schedule · Dec 5\")
     :tone     keyword   (optional UI tone: :accent :success :warning :danger :info)
     :target   map       (optional target payload map, e.g. {:due \"2026-12-05\"})
     :spring   string    (optional URL for Finder-style 650ms spring-load navigation)"
  [opts]
  (let [id (str (or (:id opts) ""))
        eff (match/kw-name (:effect opts))
        acc (join-tokens (:accepts opts))
        lbl (str (or (:label opts) id))
        tgt (match/to-json (or (:target opts) {}))
        tone (match/kw-name (or (:tone opts) :accent))]
    (cond-> {:data-receptor ""
             :data-receptor-id id
             :data-receptor-effect eff
             :data-receptor-accepts acc
             :data-receptor-label lbl
             :data-receptor-target tgt
             :data-receptor-tone tone}
      (some? (:verb opts)) (assoc :data-receptor-verb (str (:verb opts)))
      (some? (:spring opts)) (assoc :data-receptor-spring (str (:spring opts))))))

;; ── First-class UI parts & gallery specimen ───────────────────────

(part/defpart carrier
  "A draggable surface carrying typed domain identity across the entire page."
  {:kind :carry-item :family "Carry" :title "Draggable carrier"
   :fold [[:carry]]
   :sample [{:kind :task :id "t1" :label "Schedule onboarding" :traits #{:schedulable :placeable}}]}
  [opts & body]
  (apply part/part :carry-item
         (merge {:tabindex "0"} (carrier-attrs opts) (dissoc opts :kind :id :label :traits :meta :disabled))
         body))

(part/defpart receptor
  "A drop surface that illuminates with an OKLCH ring and micro-verb when a compatible carrier is lifted."
  {:kind :carry-receptor :family "Carry" :title "Drop receptor"
   :fold [[:receptor]]
   :sample [{:id "cal-fri" :effect :schedule :accepts #{:task} :label "Friday" :verb "Schedule Friday"}]}
  [opts & body]
  (apply part/part :carry-receptor
         (merge (receptor-attrs opts) (dissoc opts :id :effect :accepts :label :verb :tone :target :spring))
         body))

(part/defpart tray
  "The Carry Tray: a quiet bottom shelf that lets you pocket items, navigate to another route, and drop them there."
  {:kind :carry-tray :family "Carry" :title "Carry Tray"
   :fold [[:receptor]]
   :sample [{:id "loom-carry-tray" :items []}]
   :try (fn [_locals]
          (part/part :stack {:style "gap:var(--g-related)"}
            (part/part :inline {:style "gap:var(--g-related);flex-wrap:wrap"}
              (carrier {:kind :task :id "demo-1" :label "Write carry motif" :traits #{:schedulable :stageable}
                        :style "padding:8px 12px;border:1px solid var(--l-normal);border-radius:var(--r-control);background:var(--s-surface)"}
                "Write carry motif")
              (carrier {:kind :service :id "svc-24119" :label "machine-next :24119" :traits #{:placeable}
                        :style "padding:8px 12px;border:1px solid var(--l-normal);border-radius:var(--r-control);background:var(--s-surface)"}
                "$machine-next :24119"))
            (part/part :inline {:style "gap:var(--g-related);flex-wrap:wrap"}
              (receptor {:id "demo-cal" :effect :schedule :accepts #{:task} :label "Friday Dec 5" :verb "Schedule · Dec 5"
                         :style "padding:12px 16px;border:1px solid var(--l-normal);border-radius:var(--r-surface);min-width:140px"}
                "Calendar · Dec 5")
              (receptor {:id "demo-place" :effect :move-place :accepts #{:task :service} :label "Studio" :verb "Move → Studio"
                         :style "padding:12px 16px;border:1px solid var(--l-normal);border-radius:var(--r-surface);min-width:140px"}
                "Place · Studio"))))}
  [opts]
  (let [id (or (:id opts) "loom-carry-tray")
        items (or (:items opts) [])]
    (part/part :carry-tray
      (merge {:id id
              :data-carry-tray ""
              :aria-label "Carry tray"
              :hidden (empty? items)}
             (receptor-attrs {:id "carry-tray-pocket"
                              :effect :pocket
                              :accepts #{:*}
                              :label "Carry Tray"
                              :verb "Pocket in Carry Tray"
                              :tone :info}))
      (part/part :carry-tray-head
        (motif/glyph :grip)
        [:span {:data-tray-title ""} "Carry Tray"]
        [:span {:data-tray-count ""} (str (count items))])
      (part/part :carry-tray-items {:data-tray-items ""}
        (map (fn [it]
               (part/part :carry-chip
                 (merge {:key (:id it)} (carrier-attrs it))
                 [:span (:label it)]))
             items))
      [:div {:class "carry-tray-actions" :data-tray-actions ""}
       [:button {:type "button" :class "carry-tray-btn" :data-tray-teleport "" :title "Drop all onto a target (m)"} "Drop all…"]
       [:button {:type "button" :class "carry-tray-btn subtle" :data-tray-clear "" :title "Clear Carry Tray"} "Clear"]])))

;; examples/split/shopping.ec — a shared shopping list: one file, one
;; authority, any number of seats.
;;
;;   ec run examples/split/run.ec                            in this terminal
;;   ec run examples/split/run.ec -- --target web --port 4040   every tab is a seat
;;
;; What it shows:
;;
;;   * an edit lands at once (the intent's :predict), marked "saving" until
;;     the authority confirms it;
;;   * a refusal undoes it and says why (tick something someone already
;;     ticked from another tab);
;;   * the authority may decide differently than predicted: adding a name
;;     already on the list raises its quantity instead of adding a row;
;;   * two tabs stay in step, because both read the same authority.
;;
;; At a REPL, without a surface:
;;
;;   (split/show shopping)
;;   (split/play shopping [[:add {:name "Eggs"}] [:tick {:id 1 :got true}]])
;;   (split/why shopping :tick {:id 99 :got true})
(ns shopping
  (:require [clojure.string :as str]
            [ui]
            [ui.components :as p]
            [ui.components.controls :as c]
            [ui.split :as split]))

;; ── the state the authority owns ─────────────────────────────────────────────

(defn item [id name qty got] {:id id :name name :qty qty :got got})

(defn initial-list []
  {:items [(item 1 "Oat milk" 2 false)
           (item 2 "Sourdough loaf" 1 true)
           (item 3 "Bananas" 6 false)
           (item 4 "Coffee beans" 1 false)]
   ;; private: the board has no field for it, so it never leaves the authority
   :next-id 5})

(def max-items 40)

;; ── shared: checks and predictions, the same code in both halves ─────────────

(defn find-item [lst id] (some (fn [it] (when (= id (:id it)) it)) (:items lst)))

(defn find-named [lst name] (some (fn [it] (when (= name (:name it)) it)) (:items lst)))

(defn with-item [lst id f]
  (assoc lst :items (mapv (fn [it] (if (= id (:id it)) (f it) it)) (:items lst))))

(defn add-problem [lst args]
  (when (and (nil? (find-named lst (:name args))) (<= max-items (count (:items lst))))
    :list-full))

(defn tick-problem [lst args]
  (let [it (find-item lst (:id args))]
    (cond (nil? it) :no-such-item
          (= (:got it) (:got args)) :already-so)))

(defn change-problem [lst args]
  (let [it (find-item lst (:id args))]
    (cond (nil? it) :no-such-item
          (< (+ (:qty it) (:delta args)) 1) :at-least-one
          (< 99 (+ (:qty it) (:delta args))) :too-many)))

(defn remove-problem [lst args]
  (when (nil? (find-item lst (:id args))) :no-such-item))

(defn clear-problem [lst _]
  (when (not-any? :got (:items lst)) :nothing-in-the-basket))

(defn predict-add
  "A new row under a provisional id (0): the real id is the authority's to give."
  [lst args]
  (assoc lst :items (conj (:items lst) (item 0 (:name args) 1 false))))

(defn same-but-ids? [predicted confirmed]
  (= (mapv (fn [it] (dissoc it :id)) (:items predicted))
     (mapv (fn [it] (dissoc it :id)) (:items confirmed))))

;; ── the authority's own decisions ────────────────────────────────────────────

(defn add
  "A name already on the list is not duplicated: its quantity goes up and it
   is un-ticked. The seat predicted a new row; the confirmed list shows the
   merge."
  [lst args]
  (if-let [same (find-named lst (:name args))]
    (with-item lst (:id same) (fn [it] (assoc it :qty (min 99 (inc (:qty it))) :got false)))
    (let [id (:next-id lst)]
      (assoc lst :items (conj (:items lst) (item id (:name args) 1 false)) :next-id (inc id)))))

(defn tick [lst args] (with-item lst (:id args) (fn [it] (assoc it :got (:got args)))))

(defn change [lst args] (with-item lst (:id args) (fn [it] (update it :qty + (:delta args)))))

(defn remove-item [lst args]
  (assoc lst :items (filterv (fn [it] (not= (:id args) (:id it))) (:items lst))))

(defn clear [lst _] (assoc lst :items (filterv (fn [it] (not (:got it))) (:items lst))))

;; ── this seat ────────────────────────────────────────────────────────────────

(defn on-event
  "Typing stays here; pressing Add proposes. Every other control names its
   intent itself (`[:intent op args]`)."
  [local event]
  (case (first event)
    :draft {:local (assoc local :draft (or (second event) ""))}
    :add   (let [name (str/trim (:draft local))]
             (if (= "" name)
               {:local local}
               {:local (assoc local :draft "") :intent [:add {:name name}]}))
    {:local local}))

(def reasons
  {:already-so "someone already did that"
   :no-such-item "that item is gone from the list"
   :at-least-one "a quantity cannot go below one"
   :too-many "that is more than 99"
   :list-full "the list is full"
   :nothing-in-the-basket "nothing is in the basket yet"})

(defn row [sync it]
  (let [id (:id it)
        ;; a predicted row has no id yet; a row with a pending intent is saving
        saving (or (= 0 id) (split/pending? sync :id id))
        act (fn [op args] (when (not= 0 id) [:intent op (assoc args :id id)]))]
    (p/element :spread {:key (str "item-" id "-" (:name it))}
      (p/element :cluster
        (c/check {:label (str (if (:got it) "Put back " "Got ") (:name it))
                  :facts {:checked (:got it) :disabled (= 0 id)}
                  :on-click (act :tick {:got (not (:got it))})})
        (p/element :prose (:name it))
        (when saving (p/badge {:tone :warning :role "status"} "saving")))
      (p/element :cluster
        (p/button {:weight :plain :aria-label (str "One less " (:name it))
                   :facts {:disabled (or (= 0 id) (<= (:qty it) 1))}
                   :on-click (act :change {:delta -1})} "−")
        (p/element :meta (str (:qty it)))
        (p/button {:weight :plain :aria-label (str "One more " (:name it))
                   :facts {:disabled (= 0 id)}
                   :on-click (act :change {:delta 1})} "+")
        (p/button {:weight :plain :tone :danger :aria-label (str "Remove " (:name it))
                   :facts {:disabled (= 0 id)}
                   :on-click (act :remove {})} "Remove")))))

(defn screen [lst local sync]
  (let [items (:items lst)
        left (count (remove :got items))]
    (p/element :app
     (p/element :page
      (p/element :spread
        (p/element :group
          (p/element :title "Groceries")
          (p/element :meta (if (= 0 left)
                             "Everything is in the basket."
                             (str left " to get · " (- (count items) left) " in the basket"))))
        (p/badge {:tone (if (= :down (:link sync)) :warning :neutral) :role "status"}
                 (split/sync-text sync)))
      (when-let [note (split/note-text sync reasons)]
        (p/element :card {:aria-live "polite"} (p/element :prose note)))
      (p/element :cluster
        (c/styled-field {:name :item :label "Add an item" :quiet true :placeholder "Add an item…"
                         :value (:draft local) :on-input [:draft] :on-keydown.enter [:add]})
        (p/button {:tone :accent :weight :solid :on-click [:add]} "Add"))
      (apply p/element :panel (mapv (fn [it] (row sync it)) items))
      (p/element :spread
        (p/element :hint (str "revision " (:revision sync)))
        (p/button {:weight :plain :facts {:disabled (= left (count items))}
                   :on-click [:intent :clear {}]} "Clear basket"))))))

;; ── the declaration ──────────────────────────────────────────────────────────

(ui/defapp shopping
  {:wire    {:item   [:record {:id [:int 0 9999] :name [:text 1 32] :qty [:int 1 99] :got :bool}]
             :basket [:record {:items [:list 40 :item]}]}
   :server  {:init initial-list :snapshot :basket}
   :client  {:init (fn [] {:draft ""}) :view screen :on on-event}
   :intents {:add    {:params {:name [:text 1 32]}
                      :check add-problem :predict predict-add :agrees? same-but-ids? :apply add}
             :tick   {:params {:id [:int 1 9999] :got :bool}
                      :check tick-problem :apply tick :predict :apply}
             :change {:params {:id [:int 1 9999] :delta [:int -1 1]}
                      :check change-problem :apply change :predict :apply}
             :remove {:params {:id [:int 1 9999]}
                      :check remove-problem :apply remove-item :predict :apply}
             :clear  {:params {}
                      :check clear-problem :apply clear :predict :apply}}})

; ui/patterns/collaboration.bl — who else is looking, as facts that forget themselves.
;
; Presence is not history: nobody needs to know next week who had a page
; open. So it is a store of its own, in memory, never written to disk:
;
;   {:presence/pid "<0.812.0>" :presence/who "grace" :presence/where "incident/i1"}
;
; One entity per open page (the page's socket process). A page says where it
; is each time it renders (`here!`, which writes only when that changed), and
; a watcher forgets it when its process ends, so a closed tab leaves no ghost.
; A screen that shows presence lists `conn` in its app's :observe, and is
; drawn again whenever anyone arrives, moves or leaves: the same path every
; other change takes.
;
;   (presence/here! me "incident/i1")
;   (presence/others db me "incident/i1")  → [{:who "grace"} …]
;   (presence/around db me)                → {"incident/i1" ["grace"] …}

(ns ui.patterns.collaboration
  (:require [datom]))

(def conn
  (datom/connect
    [{:db/ident :presence/pid :db/valueType :db.type/string :db/unique :db.unique/identity}
     {:db/ident :presence/who :db/valueType :db.type/string}
     {:db/ident :presence/where :db/valueType :db.type/string}
     {:db/ident :presence/since :db/valueType :db.type/long}]))

(def ^:private watcher-name :loom_presence)

(defn- forget! [pid-s]
  (let [db (datom/db conn)
        e (first (first (datom/q '[:find ?e :in $ ?p :where [?e :presence/pid ?p]] db pid-s)))]
    (when (some? e) (datom/transact! conn [[:db/retractEntity e]]))))

(defn- watch-loop [watched]
  (receive
    [:watch pid]
    (if (contains? watched pid)
      (watch-loop watched)
      (do (ec.system.process/watch :process pid) (watch-loop (conj watched pid))))
    [:DOWN _ :process pid _]
    (do (try (forget! (str pid)) (catch _ nil))
        (watch-loop (disj watched pid)))))

(defn- watcher
  "The process that forgets a page when it closes, started once per VM."
  []
  (let [p (ec.system.process/lookup watcher-name)]
    (if (ec.system.process/process? p) p
      (let [p (spawn (fn [] (watch-loop #{})))]
        (try (ec.system.process/register watcher-name p) p
          (catch _ (let [q (ec.system.process/lookup watcher-name)] (if (ec.system.process/process? q) (do (ec.system.process/exit p :kill) q) p))))))))

(defn here!
  "Say that `who`'s page (this process) is at `where`. Writes only a change,
   so a screen may call it on every render."
  [who where]
  (let [pid (ec.system.process/self)
        pid-s (str pid)
        db (datom/db conn)
        now (first (datom/q '[:find ?w ?by :in $ ?p :where [?e :presence/pid ?p] [?e :presence/where ?w] [?e :presence/who ?by]] db pid-s))]
    (when-not (and (some? now) (= (str where) (nth now 0)) (= (str who) (nth now 1)))
      (ec.system.process/send (watcher) [:watch pid])
      (datom/transact! conn [{:db/id -1 :presence/pid pid-s :presence/who (str who) :presence/where (str where)
                              :presence/since (ec.core.time/system-time :millisecond)}]))
    nil))

(defn- rows [db]
  (datom/q '[:find ?p ?who ?w ?s :where [?e :presence/pid ?p] [?e :presence/who ?who] [?e :presence/where ?w] [?e :presence/since ?s]] db))

(defn others
  "Who else (not `me`) has a page open at `where`, longest there first:
   [{:who :since}], once each however many pages they have open."
  [db me where]
  (let [rs (filter (fn [r] (and (= (str where) (nth r 2)) (not (= (str me) (nth r 1))))) (rows db))
        by (group-by (fn [r] (nth r 1)) rs)]
    (into [] (sort-by :since (map (fn [kv] {:who (first kv) :since (apply min (map (fn [r] (nth r 3)) (second kv)))}) by)))))

(defn around
  "Where everyone else is: {where [who …]}."
  [db me]
  (reduce (fn [m r] (if (= (str me) (nth r 1)) m (update m (nth r 2) (fn [xs] (vec (distinct (conj (or xs []) (nth r 1))))))))
          {} (rows db)))

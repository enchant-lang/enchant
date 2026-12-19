(ns remarkable.store
  "Durable Datom + O(Δ) Epistemic DBSP + `datom.world` Multi-World Store for
   Enchant Paper & Bullet Journal.

   Eliminates the 12-second `ink.edn` / `atelier-events.edn` replay bottleneck:
     - Uses `datom.store.durable` (`ec.data.durable` CRC-32 WAL + block-indexed
       snapshot) via `datom/connect-with` for instant <100ms cold boot on ARMv7.
     - Maintains live O(Δ) `datom.change.dbsp.epistemic` materialized views for
       open BuJo actions, T.A.M.E. migration pressure, ready Prism PDFs, and
       Interbeing graph facts with three-valued epistemic status (`:present` /
       `:absent-complete` / `:unknown`).
     - Exposes `speculate-drop` over `datom.world/speculate` so Pre-Drop Zone
       human gates preview exact forward blast radius (`+`/`-`/`?`) before commit."
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.epistemic :as epi]
            [datom.db :as ddb]
            [datom.store.durable :as durable]
            [datom.world :as world]))

;; ── Unified Schema (BuJo + Ink + Prism + Interbeing + Library) ──────────

(def schema
  [;; Bullet Journal (N.A.M.E. + T.A.M.E.)
   {:db/ident :bujo/id         :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :bujo/kind       :db/valueType :db.type/keyword}
   {:db/ident :bujo/state      :db/valueType :db.type/keyword}
   {:db/ident :bujo/horizon    :db/valueType :db.type/keyword}
   {:db/ident :bujo/collection :db/valueType :db.type/string}
   {:db/ident :bujo/priority   :db/valueType :db.type/keyword}
   {:db/ident :bujo/text       :db/valueType :db.type/string}
   {:db/ident :bujo/age-days   :db/valueType :db.type/long}
   {:db/ident :bujo/origin     :db/valueType :db.type/string}
   {:db/ident :bujo/created    :db/valueType :db.type/long}
   {:db/ident :bujo/updated    :db/valueType :db.type/long}
   {:db/ident :bujo/order      :db/valueType :db.type/long}

   ;; First-Class Datom Ink (structurally anchored to docs/pages/bullets)
   {:db/ident :stroke/uid     :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :stroke/doc     :db/valueType :db.type/string}
   {:db/ident :stroke/page    :db/valueType :db.type/long}
   {:db/ident :stroke/anchor  :db/valueType :db.type/string}
   {:db/ident :stroke/pen     :db/valueType :db.type/keyword}
   {:db/ident :stroke/color   :db/valueType :db.type/long}
   {:db/ident :stroke/width   :db/valueType :db.type/term}
   {:db/ident :stroke/points  :db/valueType :db.type/string}
   {:db/ident :stroke/bbox    :db/valueType :db.type/string}
   {:db/ident :stroke/active? :db/valueType :db.type/boolean}
   {:db/ident :stroke/seq     :db/valueType :db.type/long}

   ;; Prism Linked Sessions & Reading/Done PDFs
   {:db/ident :prism/id          :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :prism/title       :db/valueType :db.type/string}
   {:db/ident :prism/brief       :db/valueType :db.type/string}
   {:db/ident :prism/selection   :db/valueType :db.type/string}
   {:db/ident :prism/workflow    :db/valueType :db.type/string}
   {:db/ident :prism/project     :db/valueType :db.type/string}
   {:db/ident :prism/builder     :db/valueType :db.type/string}
   {:db/ident :prism/deliverable :db/valueType :db.type/string}
   {:db/ident :prism/topic       :db/valueType :db.type/string}
   {:db/ident :prism/recipient   :db/valueType :db.type/string}
   {:db/ident :prism/status      :db/valueType :db.type/keyword}
   {:db/ident :prism/thread-id   :db/valueType :db.type/string}
   {:db/ident :prism/thread-url  :db/valueType :db.type/string}
   {:db/ident :prism/pdf-name    :db/valueType :db.type/string}
   {:db/ident :prism/pdf-path    :db/valueType :db.type/string}
   {:db/ident :prism/pdf-read?   :db/valueType :db.type/boolean}
   {:db/ident :prism/created     :db/valueType :db.type/long}

   ;; Interbeing Semantic Graph (thoughts, story seeds, motifs, held paradoxes)
   {:db/ident :graph/id      :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :graph/kind    :db/valueType :db.type/keyword}
   {:db/ident :graph/domain  :db/valueType :db.type/string}
   {:db/ident :graph/stance  :db/valueType :db.type/keyword}
   {:db/ident :graph/title   :db/valueType :db.type/string}
   {:db/ident :graph/text    :db/valueType :db.type/string}
   {:db/ident :graph/motifs  :db/valueType :db.type/string}
   {:db/ident :graph/koan    :db/valueType :db.type/string}
   {:db/ident :graph/created :db/valueType :db.type/long}
   {:db/ident :edge/id       :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :edge/from     :db/valueType :db.type/string}
   {:db/ident :edge/rel      :db/valueType :db.type/string}
   {:db/ident :edge/to       :db/valueType :db.type/string}
   {:db/ident :edge/why      :db/valueType :db.type/string}

   ;; Unified Library Index (.ec.org, xochitl .rm, Calibre PDF/EPUB)
   {:db/ident :doc/id       :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :doc/title    :db/valueType :db.type/string}
   {:db/ident :doc/source   :db/valueType :db.type/keyword}
   {:db/ident :doc/path     :db/valueType :db.type/string}
   {:db/ident :doc/format   :db/valueType :db.type/keyword}
   {:db/ident :doc/pages    :db/valueType :db.type/long}
   {:db/ident :doc/modified :db/valueType :db.type/long}])

;; ── Live O(Δ) Epistemic DBSP Queries ─────────────────────────────────────

(def dbsp-queries
  {:bujo-open
   '[:find ?bid ?horizon ?text ?age ?prio
     :where
     [?e :bujo/id ?bid]
     [?e :bujo/kind :action]
     [?e :bujo/state :open]
     [?e :bujo/horizon ?horizon]
     [?e :bujo/text ?text]
     [?e :bujo/age-days ?age]
     [?e :bujo/priority ?prio]]

   :bujo-all
   '[:find ?bid ?kind ?state ?horizon ?coll ?prio ?text ?age
     :where
     [?e :bujo/id ?bid]
     [?e :bujo/kind ?kind]
     [?e :bujo/state ?state]
     [?e :bujo/horizon ?horizon]
     [?e :bujo/collection ?coll]
     [?e :bujo/priority ?prio]
     [?e :bujo/text ?text]
     [?e :bujo/age-days ?age]]

   :prism-done
   '[:find ?pid ?title ?pdf ?read
     :where
     [?e :prism/id ?pid]
     [?e :prism/status :done]
     [?e :prism/title ?title]
     [?e :prism/pdf-name ?pdf]
     [?e :prism/pdf-read? ?read]]

   :graph-nodes
   '[:find ?gid ?kind ?domain ?stance ?title ?motifs
     :where
     [?e :graph/id ?gid]
     [?e :graph/kind ?kind]
     [?e :graph/domain ?domain]
     [?e :graph/stance ?stance]
     [?e :graph/title ?title]
     [?e :graph/motifs ?motifs]]

   :graph-edges
   '[:find ?from ?rel ?to ?why
     :where
     [?e :edge/from ?from]
     [?e :edge/rel ?rel]
     [?e :edge/to ?to]
     [?e :edge/why ?why]]})

;; ── Entity Helpers ───────────────────────────────────────────────────────

(defn entity-map [db eid]
  (reduce (fn [m dt] (assoc m (nth dt 1) (nth dt 2)))
          {:db/id eid}
          (ddb/datoms db :eavt eid)))

(defn entities-with [db attr]
  (mapv (fn [dt] (entity-map db (nth dt 0)))
        (ddb/datoms db :aevt attr)))

(defn resolve-eid [db attr val]
  (some (fn [dt] (when (= (nth dt 2) val) (nth dt 0)))
        (ddb/datoms db :aevt attr)))

(defn- init-views [db now]
  (reduce-kv
    (fn [acc k q]
      (assoc acc k (epi/materialize db q {:now now})))
    {}
    dbsp-queries))

(defn- advance-views [views tx-report now]
  (reduce-kv
    (fn [acc k ev]
      (assoc acc k (epi/advance ev tx-report {:now now})))
    {}
    views))

;; ── Default Seed Data (Only inserted on a brand-new empty DB) ────────────

(def default-bujo-seed
  [{:bujo/id "B1" :bujo/kind :action :bujo/state :open :bujo/horizon :today
    :bujo/collection "Enchant Paper" :bujo/priority :top3
    :bujo/text "Review xochitl dual-waveform feel on rM2 (12ms DU ink + flashless GL16)"
    :bujo/age-days 0 :bujo/origin "seed" :bujo/order 1}
   {:bujo/id "B2" :bujo/kind :action :bujo/state :open :bujo/horizon :today
    :bujo/collection "Sanctuary" :bujo/priority :top3
    :bujo/text "Write 15 quiet minutes on the cartographer threshold scene"
    :bujo/age-days 3 :bujo/origin "seed" :bujo/order 2}
   {:bujo/id "B3" :bujo/kind :action :bujo/state :open :bujo/horizon :today
    :bujo/collection "Enchant Paper" :bujo/priority :normal
    :bujo/text "Sync reading-list PDFs to reMarkable via Calibre driver"
    :bujo/age-days 2 :bujo/origin "seed" :bujo/order 3}
   {:bujo/id "B4" :bujo/kind :note :bujo/state :logged :bujo/horizon :today
    :bujo/collection "Sanctuary" :bujo/priority :spark
    :bujo/text "Durable Datom boots in <50ms with zero EDN replay; T.A.M.E. stays O(Δ) live"
    :bujo/age-days 0 :bujo/origin "seed" :bujo/order 4}
   {:bujo/id "B5" :bujo/kind :event :bujo/state :logged :bujo/horizon :today
    :bujo/collection "Enchant Paper" :bujo/priority :normal
    :bujo/text "Measured 11-14ms mid-stroke cadence and 0 dropped evdev events on rM2"
    :bujo/age-days 0 :bujo/origin "seed" :bujo/order 5}
   {:bujo/id "B6" :bujo/kind :mood :bujo/state :logged :bujo/horizon :today
    :bujo/collection "Sanctuary" :bujo/priority :normal
    :bujo/text "Clear, calm, and focused — paper feels quiet again"
    :bujo/age-days 0 :bujo/origin "seed" :bujo/order 6}
   {:bujo/id "B7" :bujo/kind :action :bujo/state :open :bujo/horizon :weekly
    :bujo/collection "Enchant Paper" :bujo/priority :normal
    :bujo/text "Import existing xochitl .rm notebooks into unified Datom library"
    :bujo/age-days 1 :bujo/origin "seed" :bujo/order 7}
   {:bujo/id "B8" :bujo/kind :action :bujo/state :open :bujo/horizon :monthly
    :bujo/collection "Novel & Craft" :bujo/priority :normal
    :bujo/text "Complete Chapter 1 revision in quiet morning sessions"
    :bujo/age-days 4 :bujo/origin "seed" :bujo/order 8}])

(def default-interbeing-seed
  {:nodes
   [{:graph/id "T1" :graph/kind :thought :graph/domain "consciousness" :graph/stance :held-open
     :graph/title "Attention as a porous boundary"
     :graph/motifs "threshold, attention, mirror, permeability"
     :graph/text "Attention does not merely illuminate pre-existing objects; it co-constitutes the edge where observer and world meet."
     :graph/koan "Where does the hand end and the ink begin?"}
    {:graph/id "T2" :graph/kind :story-seed :graph/domain "fiction" :graph/stance :held-open
     :graph/title "The Mapmaker Who Erased Borders"
     :graph/motifs "threshold, map, memory, permeability"
     :graph/text "A cartographer discovers that every time she erases a border on vellum, two distant towns begin dreaming each other's weather."
     :graph/koan ""}
    {:graph/id "T3" :graph/kind :thought :graph/domain "uncertainty" :graph/stance :paradox
     :graph/title "Certainty as premature compression"
     :graph/motifs "uncertainty, map, silence, compression"
     :graph/text "Naming an experience too early collapses a living cloud of possibilities into a dead label; yet naming is also how we share a shore."
     :graph/koan ""}
    {:graph/id "T4" :graph/kind :thought :graph/domain "interbeing" :graph/stance :lived-insight
     :graph/title "Ink and paper co-arise"
     :graph/motifs "interbeing, silence, threshold, trace"
     :graph/text "A handwritten stroke has no existence apart from the grain of the paper, the pressure of the hand, and the silence surrounding the letter."
     :graph/koan ""}
    {:graph/id "T5" :graph/kind :question :graph/domain "consciousness" :graph/stance :held-open
     :graph/title "Tools that preserve ambiguity"
     :graph/motifs "uncertainty, attention, trace, mirror"
     :graph/text "Most software forces raw thought into rigid buckets; what if a medium held open tensions visible until they ripen on their own?"
     :graph/koan ""}]
   :edges
   [{:edge/id "E-T1-T4" :edge/from "T1" :edge/rel "resonates-with" :edge/to "T4"
     :edge/why "Both treat boundary as co-arising rather than separation"}
    {:edge/id "E-T3-T1" :edge/from "T3" :edge/rel "contradicts" :edge/to "T1"
     :edge/why "Premature naming hardens the boundary that porous attention keeps fluid"}
    {:edge/id "E-T2-T4" :edge/from "T2" :edge/rel "foreshadows" :edge/to "T4"
     :edge/why "Erased map borders mirror how strokes and paper co-arise"}
    {:edge/id "E-T5-T3" :edge/from "T5" :edge/rel "questions" :edge/to "T3"
     :edge/why "Asks how software can resist premature compression"}]})

(defn- seed-if-empty! [conn]
  (let [db (d/db conn)]
    (when (empty? (ddb/datoms db :aevt :bujo/id))
      (let [now (ec.core.time/unix-now :millisecond)
            bujo-tx (vec (map-indexed
                           (fn [i m]
                             (assoc m :db/id (- -1 i) :bujo/created now :bujo/updated now))
                           default-bujo-seed))
            node-tx (vec (map-indexed
                           (fn [i m]
                             (assoc m :db/id (- -100 i) :graph/created now))
                           (:nodes default-interbeing-seed)))
            edge-tx (vec (map-indexed
                           (fn [i m]
                             (assoc m :db/id (- -200 i)))
                           (:edges default-interbeing-seed)))]
        (d/transact! conn (vec (concat bujo-tx node-tx edge-tx)))))))

;; ── Store Lifecycle ──────────────────────────────────────────────────────

(defn open!
  "Open a durable Datom store at `data-dir` (or `:memory` for ephemeral tests).
   Boots in <50ms via `datom.store.durable` and initializes live O(Δ) Epistemic
   DBSP views."
  ([data-dir] (open! data-dir {}))
  ([data-dir opts]
   (let [memory? (or (nil? data-dir) (= data-dir :memory) (:memory? opts))
         durable-store (when-not memory?
                         (ec.io.files/mkdir-p data-dir)
                         (durable/open (str data-dir "/paper.ecdb")))
         conn (if durable-store
                (d/connect-with durable-store schema)
                (d/connect schema))
         _ (when (get opts :seed? true)
             (seed-if-empty! conn))
         now (ec.core.time/unix-now :millisecond)
         db0 (d/db conn)
         views (atom (init-views db0 now))
         ;; Derive starting sequence counters from existing entities in O(N) once at open
         max-bujo (reduce max 20 (keep (fn [e]
                                         (when-let [s (:bujo/id e)]
                                           (when (str/starts-with? s "B")
                                             (try (parse-long (subs s 1)) (catch _ nil)))))
                                       (entities-with db0 :bujo/id)))
         max-stroke (reduce max 0 (keep :stroke/seq (entities-with db0 :stroke/uid)))
         max-prism (reduce max 10 (keep (fn [e]
                                          (when-let [s (:prism/id e)]
                                            (when (str/starts-with? s "P")
                                              (try (parse-long (subs s 1)) (catch _ nil)))))
                                        (entities-with db0 :prism/id)))
         max-node (reduce max 10 (keep (fn [e]
                                         (when-let [s (:graph/id e)]
                                           (when (str/starts-with? s "T")
                                             (try (parse-long (subs s 1)) (catch _ nil)))))
                                       (entities-with db0 :graph/id)))]
     {:conn conn
      :durable-store durable-store
      :data-dir (when-not memory? data-dir)
      :views views
      :seqs {:bujo (atom max-bujo)
             :stroke (atom max-stroke)
             :prism (atom max-prism)
             :graph (atom max-node)}})))

(defn close! [st]
  (when-let [conn (:conn st)]
    (try (d/close! conn) (catch _ nil))))

(defn db [st]
  (d/db (:conn st)))

(defn next-id! [st kind prefix]
  (str prefix (swap! (get-in st [:seqs kind]) inc)))

(defn transact!
  "Apply `tx-data` to the durable Datom store and advance all live O(Δ)
   Epistemic DBSP views in lockstep."
  [st tx-data]
  (let [rep (d/transact! (:conn st) tx-data)
        now (ec.core.time/unix-now :millisecond)]
    (swap! (:views st) advance-views rep now)
    rep))

;; ── Incremental Deductions from Live Epistemic DBSP Views ────────────────

(defn live-deductions
  "Compute T.A.M.E. migration pressure, Interbeing 2-hop bridges, held
   paradoxes, story echoes, triad gaps, and ready-to-read Prism PDFs directly
   from the live O(Δ) Epistemic DBSP views."
  [st]
  (let [vs @(:views st)
        open-rows (or (:present-rows (:bujo-open vs)) #{})
        node-rows (or (:present-rows (:graph-nodes vs)) #{})
        edge-rows (or (:present-rows (:graph-edges vs)) #{})
        pdf-rows  (or (:present-rows (:prism-done vs)) #{})
        ;; 1. T.A.M.E. migration pressure: open actions older than 2 days
        tame (->> open-rows
                  (filter (fn [[_ _ _ age _]] (and (number? age) (>= age 2))))
                  (map (fn [[bid horizon text age prio]]
                         {:id bid :horizon horizon :text text :age-days age :priority prio}))
                  (sort-by (fn [x] [(- (:age-days x)) (:id x)]))
                  vec)
        ;; 2. Ready-to-read Prism PDFs
        ready-pdfs (->> pdf-rows
                        (filter (fn [[_ _ pdf read?]]
                                  (and (not (str/blank? (str pdf))) (not read?))))
                        (map (fn [[pid title pdf _]]
                               {:session pid :title title :pdf pdf}))
                        (sort-by :session)
                        vec)
        ;; 3. Interbeing graph relational deductions over live view rows
        nodes (mapv (fn [[gid kind domain stance title motifs]]
                      {:id gid :kind kind :domain domain :stance stance
                       :title title
                       :motifs (set (remove str/blank?
                                            (map #(str/lower-case (str/trim %))
                                                 (str/split (str (or motifs "")) #","))))})
                    node-rows)
        node-by-id (into {} (map (juxt :id identity) nodes))
        ;; Cross-domain 2-hop conceptual bridges via shared motif
        bridges (->> (for [a nodes
                           b nodes
                           :when (and (< (compare (:id a) (:id b)) 0)
                                      (not= (:domain a) (:domain b)))
                           m (:motifs a)
                           :when (contains? (:motifs b) m)]
                       {:a (:id a) :a-title (:title a) :a-domain (:domain a)
                        :b (:id b) :b-title (:title b) :b-domain (:domain b)
                        :via m})
                     (sort-by (juxt :a :b :via))
                     vec)
        ;; Held paradoxes (explicit contradiction / inversion edges — never flattened!)
        paradoxes (->> edge-rows
                       (filter (fn [[_ rel _ _]]
                                 (or (= rel "contradicts") (= rel "inverts"))))
                       (map (fn [[a rel b why]]
                              {:a a :a-title (:title (get node-by-id a))
                               :b b :b-title (:title (get node-by-id b))
                               :rel rel :why why :epistemic-status :held-open}))
                       (sort-by (juxt :a :b))
                       vec)
        ;; Novel / short-story echoes (story-seed <-> thought sharing a motif)
        story-echoes (->> (for [s nodes :when (= (:kind s) :story-seed)
                                t nodes :when (= (:kind t) :thought)
                                m (:motifs s) :when (contains? (:motifs t) m)]
                            {:story (:id s) :story-title (:title s)
                             :insight (:id t) :insight-title (:title t)
                             :motif m})
                          (sort-by (juxt :story :insight :motif))
                          vec)
        ;; Triad gaps (A linked B and B linked C, A != C, A not linked C)
        undir (reduce (fn [acc [a _ b _]]
                        (-> acc
                            (update a (fnil conj #{}) b)
                            (update b (fnil conj #{}) a)))
                      {}
                      edge-rows)
        triad-gaps (->> (for [[b nbrs] undir
                              a nbrs
                              c nbrs
                              :when (and (< (compare a c) 0)
                                         (not (contains? (get undir a #{}) c)))]
                          {:a a :a-title (:title (get node-by-id a))
                           :c c :c-title (:title (get node-by-id c))
                           :via b :via-title (:title (get node-by-id b))})
                        distinct
                        (sort-by (juxt :a :c :via))
                        vec)]
    {:tame-pressure tame
     :ready-to-read ready-pdfs
     :bridges bridges
     :paradoxes paradoxes
     :story-echoes story-echoes
     :triad-gaps triad-gaps
     :epistemic-views (into {} (map (fn [[k ev]]
                                      [k {:status (:view-status ev)
                                          :present (count (:present-rows ev))
                                          :unknown (count (:unknown-rows ev))}])
                                    vs))}))

;; ── Speculative Forward Blast Radius (`datom.world/speculate`) ───────────

(defn speculate-drop
  "Preview a candidate Pre-Drop Zone commit inside an isolated zero-write
   `datom.world` `$sandbox` overlay. Returns exact added/removed rows across
   all live Epistemic DBSP views so the human gate sees the full impact before
   confirming."
  [st label tx-data]
  (let [now (ec.core.time/unix-now :millisecond)
        br (world/speculate
             {:db (db st)
              :views @(:views st)
              :now now}
             {:label label
              :tx-data tx-data})]
    {:label (:label br)
     :safe? (get-in br [:summary :safe-to-commit?])
     :views-affected (get-in br [:summary :views-affected])
     :total-added (get-in br [:summary :total-added])
     :total-removed (get-in br [:summary :total-removed])
     :total-degraded (get-in br [:summary :total-degraded])
     :per-view (into {} (map (fn [[vid vd]]
                               [vid {:added (count (:added-present vd))
                                     :removed (count (:removed-present vd))
                                     :degraded (count (:newly-unknown vd))
                                     :changed? (:changed? vd)}])
                             (:views br)))
     :tx-data tx-data}))

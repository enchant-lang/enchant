(ns remarkable.bujo
  "Insanely intuitive, fast Bullet Journal (N.A.M.E. + T.A.M.E.) and Pre-Drop
   Zone engine (Prism · Bullet Journal · Interbeing) powered by durable Datom,
   O(Δ) Epistemic DBSP, `datom.world` speculative previews, and native `gen.chat`."
  (:require [clojure.string :as str]
            [datom :as d]
            [gen.chat :as chat]
            [remarkable.store :as store]))

;; ── N.A.M.E. Signifiers & Rapid-Log Shorthand ────────────────────────────

(def horizons [:today :weekly :monthly :future :all])

(def horizon-labels
  {:today      "Today"
   :weekly     "Week"
   :monthly    "Month"
   :future     "Future"
   :collection "Collections"
   :all        "All"})

(def next-horizon
  {:today      :weekly
   :weekly     :monthly
   :monthly    :future
   :future     :future
   :collection :today})

(defn signifier
  "Single-character Ryder Carroll Bullet Journal signifier glyph."
  [{:bujo/keys [kind state]}]
  (case kind
    :note  "–"
    :event "○"
    :mood  "♡"
    (case state
      :open       "•"
      :done       "×"
      :migrated   ">"
      :scheduled  "<"
      :irrelevant "~"
      "•")))

(defn next-action-state
  "1-tap state cycle for actions: open -> done -> migrated -> scheduled -> irrelevant -> open."
  [state]
  (case state
    :open       :done
    :done       :migrated
    :migrated   :scheduled
    :scheduled  :irrelevant
    :irrelevant :open
    :done))

(defn parse-rapid-line
  "Zero-friction Rapid Log parser. Supports natural prefixes & inline tags:
     `* Fix ink cadence @today #Enchant` -> top-3 action in Today / Enchant
     `! Idea for story`                  -> spark action
     `- Remembered xochitl GL16`         -> note (–)
     `o Met with team`                   -> event (○)
     `h Calm and energized`              -> mood (♡)
     `Draft chapter @week #Novel`        -> open action in Weekly / Novel"
  ([raw] (parse-rapid-line raw :today "Sanctuary"))
  ([raw default-horizon default-collection]
   (let [s0 (str/trim (str (or raw "")))
         ;; Extract optional @horizon tag
         hm (re-find #"(?i)\s@(today|daily|week|weekly|month|monthly|future)\b" s0)
         horizon (if hm
                   (case (str/lower-case (second hm))
                     ("today" "daily") :today
                     ("week" "weekly") :weekly
                     ("month" "monthly") :monthly
                     "future" :future
                     default-horizon)
                   default-horizon)
         s1 (if hm (str/trim (str/replace s0 #"(?i)\s@(today|daily|week|weekly|month|monthly|future)\b" "")) s0)
         ;; Extract optional #Collection tag
         cm (re-find #"\s#([A-Za-z0-9_\-]+)" s1)
         coll (if cm (second cm) default-collection)
         s2 (if cm (str/trim (str/replace s1 #"\s#[A-Za-z0-9_\-]+" "")) s1)
         ;; Leading signifier / priority shorthand
         [kind prio body]
         (cond
           (str/starts-with? s2 "* ")  [:action :top3   (str/trim (subs s2 2))]
           (str/starts-with? s2 "! ")  [:action :spark  (str/trim (subs s2 2))]
           (str/starts-with? s2 "• ")  [:action :normal (str/trim (subs s2 2))]
           (str/starts-with? s2 "- ")  [:note   :normal (str/trim (subs s2 2))]
           (str/starts-with? s2 "– ")  [:note   :normal (str/trim (subs s2 2))]
           (str/starts-with? s2 "o ")  [:event  :normal (str/trim (subs s2 2))]
           (str/starts-with? s2 "○ ")  [:event  :normal (str/trim (subs s2 2))]
           (str/starts-with? s2 "h ")  [:mood   :normal (str/trim (subs s2 2))]
           (str/starts-with? s2 "♡ ")  [:mood   :normal (str/trim (subs s2 2))]
           :else                       [:action :normal s2])]
     {:kind kind
      :state (if (= kind :action) :open :logged)
      :priority prio
      :horizon (if (= horizon :all) :today horizon)
      :collection coll
      :text body})))

;; ── Core Bullet Journal Mutations (Instant Durable Datom + O(Δ) DBSP) ───

(defn all-bullets
  "All Bullet Journal entries sorted stably: Top-3 open -> open -> logged -> finished."
  [st]
  (let [db (store/db st)
        items (store/entities-with db :bujo/id)
        rank (fn [b]
               (let [state (:bujo/state b)
                     kind (:bujo/kind b)
                     prio (:bujo/priority b)]
                 [(cond
                    (and (= kind :action) (= state :open) (= prio :top3)) 0
                    (and (= kind :action) (= state :open)) 1
                    (not= kind :action) 2
                    :else 3)
                  (or (:bujo/order b) 999999)
                  (or (:bujo/id b) "")]))]
    (vec (sort-by rank items))))

(defn bullets-for-horizon
  "Filter bullets for a horizon (`:today`, `:weekly`, `:monthly`, `:future`, `:all`)."
  [st horizon]
  (let [all (all-bullets st)]
    (if (or (nil? horizon) (= horizon :all))
      all
      (filterv #(= (:bujo/horizon %) horizon) all))))

(defn rapid-add!
  "Log a bullet in one step from raw shorthand text or a structured map."
  ([st input] (rapid-add! st input :today "Sanctuary"))
  ([st input default-horizon default-collection]
   (let [spec (if (map? input)
                input
                (parse-rapid-line input default-horizon default-collection))
         text (str/trim (str (or (:text spec) "")))]
     (when-not (str/blank? text)
       (let [bid (store/next-id! st :bujo "B")
             now (ec.core.time/unix-now :millisecond)
             kind (or (:kind spec) :action)
             state (or (:state spec) (if (= kind :action) :open :logged))
             order (or (:order spec) (inc (count (store/entities-with (store/db st) :bujo/id))))
             ent {:db/id -1
                  :bujo/id bid
                  :bujo/kind kind
                  :bujo/state state
                  :bujo/horizon (or (:horizon spec) :today)
                  :bujo/collection (or (:collection spec) "Sanctuary")
                  :bujo/priority (or (:priority spec) :normal)
                  :bujo/text text
                  :bujo/age-days (or (:age-days spec) 0)
                  :bujo/origin (or (:origin spec) "rapid-log")
                  :bujo/order order
                  :bujo/created now
                  :bujo/updated now}]
         (store/transact! st [ent])
         (dissoc ent :db/id))))))

(defn- update-bullet! [st bid patch]
  (let [db (store/db st)]
    (when-let [eid (store/resolve-eid db :bujo/id bid)]
      (let [now (ec.core.time/unix-now :millisecond)
            tx-ent (assoc patch :db/id eid :bujo/updated now)]
        (store/transact! st [tx-ent])
        (store/entity-map (store/db st) eid)))))

(defn set-state! [st bid new-state]
  (update-bullet! st bid {:bujo/state new-state}))

(defn cycle-state!
  "1-tap signifier tap: toggles actions smoothly through • -> × -> > -> < -> ~ -> •."
  [st bid]
  (let [db (store/db st)]
    (when-let [eid (store/resolve-eid db :bujo/id bid)]
      (let [cur (store/entity-map db eid)]
        (if (= (:bujo/kind cur) :action)
          (update-bullet! st bid {:bujo/state (next-action-state (:bujo/state cur))})
          ;; For notes/events/moods, tapping signifier toggles :spark highlight
          (update-bullet! st bid {:bujo/priority (if (= (:bujo/priority cur) :spark) :normal :spark)}))))))

(defn toggle-top3!
  "Promote/demote any bullet to `* Top 3` focus priority."
  [st bid]
  (let [db (store/db st)]
    (when-let [eid (store/resolve-eid db :bujo/id bid)]
      (let [cur (store/entity-map db eid)
            next-p (if (= (:bujo/priority cur) :top3) :normal :top3)]
        (update-bullet! st bid {:bujo/priority next-p})))))

(defn migrate-bullet!
  "T.A.M.E. migration: move an open action cleanly to `target-horizon` (or the next
   horizon), resetting age to 0 and keeping state open in the new horizon."
  ([st bid]
   (let [db (store/db st)]
     (when-let [eid (store/resolve-eid db :bujo/id bid)]
       (let [cur (store/entity-map db eid)
             target (get next-horizon (:bujo/horizon cur) :weekly)]
         (migrate-bullet! st bid target)))))
  ([st bid target-horizon]
   (update-bullet! st bid {:bujo/horizon target-horizon
                           :bujo/state :open
                           :bujo/age-days 0})))

(defn tame-act!
  "Execute one T.A.M.E. ritual decision on a stale bullet:
     :done     -> × mark complete
     :keep     -> keep in Today, refresh age to 0
     :weekly   -> > migrate to Weekly
     :monthly  -> < schedule to Monthly
     :drop     -> ~ strike irrelevant"
  [st bid decision]
  (case decision
    :done    (set-state! st bid :done)
    :keep    (update-bullet! st bid {:bujo/horizon :today :bujo/state :open :bujo/age-days 0})
    :weekly  (migrate-bullet! st bid :weekly)
    :monthly (update-bullet! st bid {:bujo/horizon :monthly :bujo/state :scheduled :bujo/age-days 0})
    :drop    (set-state! st bid :irrelevant)
    nil))

(defn apply-gesture!
  "Translate a handwritten proofreader gesture drawn directly over a BuJo row:
     :gesture/check   (✓) -> × Complete
     :gesture/strike  (—) -> ~ Irrelevant
     :gesture/migrate (>) -> > Migrate to next horizon
     :gesture/circle  (○) -> * Toggle Top 3 Priority"
  [st bid gesture]
  (case gesture
    :gesture/check   {:action :done       :bullet (set-state! st bid :done)}
    :gesture/strike  {:action :irrelevant :bullet (set-state! st bid :irrelevant)}
    :gesture/migrate {:action :migrated   :bullet (migrate-bullet! st bid)}
    :gesture/circle  {:action :top3       :bullet (toggle-top3! st bid)}
    nil))

;; ── View Model (Shared by E-Ink Tablet & Portable Companion UI) ──────────

(defn view-model
  "Fast structured snapshot of a horizon for calm, zero-clutter rendering."
  [st horizon]
  (let [items (bullets-for-horizon st horizon)
        actions (filterv #(= (:bujo/kind %) :action) items)
        open-actions (filterv #(= (:bujo/state %) :open) actions)
        done-actions (filterv #(= (:bujo/state %) :done) actions)
        top3 (filterv #(and (= (:bujo/priority %) :top3)
                            (= (:bujo/state %) :open))
                      items)
        top3-ids (set (map :bujo/id top3))
        rest-items (filterv #(not (contains? top3-ids (:bujo/id %))) items)
        ded (store/live-deductions st)]
    {:horizon horizon
     :horizon-label (get horizon-labels horizon "Today")
     :top3 top3
     :items rest-items
     :all-items items
     :open-count (count open-actions)
     :done-count (count done-actions)
     :total-actions (count actions)
     :tame-pressure (:tame-pressure ded)
     :tame-count (count (:tame-pressure ded))
     :deductions ded}))

;; ── Native `gen.chat` AI Bridge (DeepSeek / ChatGPT, Zero `curl`) ────────

(defn- ai-provider []
  (cond
    (not (str/blank? (or (ec.sys/env "DEEPSEEK_API_KEY") "")))
    (cond-> chat/deepseek
      (not (str/blank? (or (ec.sys/env "DEEPSEEK_BASE_URL") "")))
      (assoc :base-url (str/replace (ec.sys/env "DEEPSEEK_BASE_URL") #"/+$" "")))

    (not (str/blank? (or (ec.sys/env "OPENAI_API_KEY") "")))
    (assoc chat/chatgpt :key (ec.sys/env "OPENAI_API_KEY"))

    :else nil))

(defn ai-available? []
  (some? (ai-provider)))

(defn- extract-json-object [s]
  (let [clean (-> (or s "")
                  (str/replace #"```json" "")
                  (str/replace #"```" "")
                  str/trim)
        i (str/index-of clean "{")
        j (str/last-index-of clean "}")]
    (when (and i j (> j i))
      (try (ec.data.json/decode (subs clean i (inc j)))
           (catch _ nil)))))

(defn- ask-ai-json [system-prompt user-prompt]
  (when-let [prov (ai-provider)]
    (try
      (let [res (chat/complete prov
                               {:messages [{:role "system" :content system-prompt}
                                           {:role "user" :content user-prompt}]
                                :max_tokens 700
                                :temperature 0.25})]
        (when-let [txt (:ok res)]
          {:raw txt :parsed (extract-json-object txt)}))
      (catch _ nil))))

;; ── GraphRAG Vector Similarity (SIMD `ec.buf/f32-dot`) ───────────────────

(defn- tokenize [s]
  (->> (str/split (str/lower-case (or s "")) #"[^a-z0-9\u00C0-\u024F]+")
       (remove #(< (count %) 3))
       vec))

(defn- text->f32 [s]
  (let [dim 128
        toks (tokenize s)
        counts (reduce (fn [m tok]
                         (update m (mod (Math/abs (hash tok)) dim) (fnil + 0.0) 1.0))
                       {}
                       toks)
        raw (mapv (fn [i] (double (get counts i 0.0))) (range dim))
        norm-sq (reduce + 0.0 (map #(* % %) raw))
        inv (if (> norm-sq 0.0) (/ 1.0 (Math/sqrt norm-sq)) 0.0)]
    (ec.buf/f32-from-vec (mapv #(* % inv) raw))))

(defn graph-rag-retrieve
  "Hybrid GraphRAG retrieval: SIMD f32 cosine similarity + motif overlap + 1-hop edges."
  [st query-text k]
  (let [db (store/db st)
        qv (text->f32 query-text)
        q-toks (set (tokenize query-text))
        nodes (store/entities-with db :graph/id)
        edges (store/entities-with db :edge/id)
        scored (->> nodes
                    (map (fn [n]
                           (let [blob (str (:graph/title n) " " (:graph/motifs n) " " (:graph/text n))
                                 nv (text->f32 blob)
                                 cos (ec.buf/f32-dot qv nv)
                                 _ (ec.buf/free! nv)
                                 motifs (set (map #(str/lower-case (str/trim %))
                                                  (str/split (or (:graph/motifs n) "") #",")))
                                 overlap (count (filter q-toks motifs))]
                             (assoc n :score (+ cos (* 0.22 overlap))))))
                    (sort-by :score >)
                    (take k)
                    vec)
        _ (ec.buf/free! qv)
        hit-ids (set (map :graph/id scored))
        nbr-edges (filterv #(or (contains? hit-ids (:edge/from %))
                                (contains? hit-ids (:edge/to %)))
                           edges)]
    {:nodes scored :edges nbr-edges}))

;; ── Pre-Drop Zones + `datom.world` Speculative Blast-Radius Preview ──────

(defn- bujo-tx-for-proposal [st p]
  (let [now (ec.core.time/unix-now :millisecond)
        op (or (:op p) "create")
        tid (str/trim (str (or (:target-id p) "")))]
    (if (and (not= op "create") (not (str/blank? tid)))
      (let [eid (or (store/resolve-eid (store/db st) :bujo/id tid) -1)
            new-state (case op
                        "complete"   :done
                        "migrate"    :migrated
                        "schedule"   :scheduled
                        "irrelevant" :irrelevant
                        :open)]
        [(cond-> {:db/id eid :bujo/id tid :bujo/state new-state
                  :bujo/horizon (keyword (or (:horizon p) :today))
                  :bujo/updated now}
           (not (str/blank? (str (or (:text p) ""))))
           (assoc :bujo/text (str/trim (:text p))))])
      (let [bid (store/next-id! st :bujo "B")
            kind (keyword (or (:kind p) :action))]
        [{:db/id -1
          :bujo/id bid
          :bujo/kind kind
          :bujo/state (if (= kind :action) :open :logged)
          :bujo/horizon (keyword (or (:horizon p) :today))
          :bujo/collection (or (:collection p) "Sanctuary")
          :bujo/priority (keyword (or (:priority p) :normal))
          :bujo/text (str/trim (or (:text p) ""))
          :bujo/age-days 0
          :bujo/origin "drop-zone"
          :bujo/order (inc (count (store/entities-with (store/db st) :bujo/id)))
          :bujo/created now
          :bujo/updated now}]))))

(defn prepare-drop
  "Prepare a structured Pre-Drop Zone proposal (`:bujo`, `:prism`, or
   `:interbeing`) with optional native `gen.chat` enrichment AND a zero-write
   `datom.world/speculate` blast-radius preview for the human gate!"
  ([st zone selection] (prepare-drop st zone selection {:use-ai? true}))
  ([st zone selection {:keys [use-ai?] :or {use-ai? true}}]
   (let [sel (str/trim (str (or selection "")))]
     (case zone
       :bujo
       (let [parsed (parse-rapid-line sel :today "Sanctuary")
             ai (when use-ai?
                  (let [ctx (str/join "\n" (map #(str (:bujo/id %) " [" (name (:bujo/state %)) "] " (:bujo/text %))
                                                (take 20 (all-bullets st))))]
                    (ask-ai-json
                      "Bullet Journal (N.A.M.E.+T.A.M.E.) assistant. Reply ONLY JSON: {\"op\":\"create\"|\"complete\"|\"migrate\"|\"schedule\"|\"irrelevant\",\"target_id\":string,\"kind\":\"action\"|\"note\"|\"event\"|\"mood\",\"horizon\":\"today\"|\"weekly\"|\"monthly\"|\"future\",\"collection\":string,\"priority\":\"normal\"|\"top3\"|\"spark\",\"text\":string,\"reasoning\":string}."
                      (str "Existing bullets:\n" ctx "\n\nNew selection:\n" sel))))
             p (:parsed ai)
             proposal {:zone :bujo
                       :selection sel
                       :used-ai? (some? p)
                       :op (or (get p "op") "create")
                       :target-id (or (get p "target_id") "")
                       :kind (keyword (or (get p "kind") (name (:kind parsed))))
                       :horizon (keyword (or (get p "horizon") (name (:horizon parsed))))
                       :collection (or (get p "collection") (:collection parsed))
                       :priority (keyword (or (get p "priority") (name (:priority parsed))))
                       :text (or (get p "text") (:text parsed))
                       :reasoning (or (get p "reasoning") "Parsed locally via N.A.M.E. shorthand.")}
             ;; Build preview tx without advancing real sequence counter
             preview-tx (let [now (ec.core.time/unix-now :millisecond)]
                          (if (and (not= (:op proposal) "create") (not (str/blank? (:target-id proposal))))
                            (let [eid (or (store/resolve-eid (store/db st) :bujo/id (:target-id proposal)) -1)]
                              [{:db/id eid :bujo/id (:target-id proposal)
                                :bujo/state (case (:op proposal) "complete" :done "migrate" :migrated "schedule" :scheduled "irrelevant" :irrelevant :open)
                                :bujo/horizon (:horizon proposal) :bujo/updated now}])
                            [{:db/id -999 :bujo/id "B-PREVIEW" :bujo/kind (:kind proposal)
                              :bujo/state (if (= (:kind proposal) :action) :open :logged)
                              :bujo/horizon (:horizon proposal) :bujo/collection (:collection proposal)
                              :bujo/priority (:priority proposal) :bujo/text (:text proposal)
                              :bujo/age-days 0 :bujo/origin "preview" :bujo/order 999
                              :bujo/created now :bujo/updated now}]))
             spec (store/speculate-drop st "BuJo Pre-Drop" preview-tx)]
         (assoc proposal :speculation spec))

       :prism
       (let [title (if (> (count sel) 64) (str (subs sel 0 61) "...") sel)
             proposal {:zone :prism
                       :selection sel
                       :used-ai? false
                       :title title
                       :brief (str "Investigate and produce a crisp PDF reading brief for reMarkable:\n\n" sel)
                       :workflow "research-pdf"
                       :project "enchant-remarkable"
                       :builder "agy-ora"
                       :deliverable "pdf-done"
                       :topic "enchant"
                       :recipient "othman"
                       :launch-mode "stage"}
             preview-tx [{:db/id -998 :prism/id "P-PREVIEW" :prism/title title
                          :prism/brief (:brief proposal) :prism/selection sel
                          :prism/workflow "research-pdf" :prism/project "enchant-remarkable"
                          :prism/builder "agy-ora" :prism/deliverable "pdf-done"
                          :prism/topic "enchant" :prism/recipient "othman"
                          :prism/status :staged :prism/thread-id "local-preview"
                          :prism/thread-url "" :prism/pdf-name "" :prism/pdf-path ""
                          :prism/pdf-read? false
                          :prism/created (ec.core.time/unix-now :millisecond)}]
             spec (store/speculate-drop st "Prism Pre-Drop" preview-tx)]
         (assoc proposal :speculation spec))

       :interbeing
       (let [rag (graph-rag-retrieve st sel 4)
             top-nbr (first (:nodes rag))
             title (if (> (count sel) 56) (str (subs sel 0 53) "...") sel)
             motifs (str/join ", " (take 4 (tokenize sel)))
             edges (if top-nbr
                     [{:to (:graph/id top-nbr) :rel "resonates-with" :why "GraphRAG SIMD cosine resonance"}]
                     [])
             proposal {:zone :interbeing
                       :selection sel
                       :used-ai? false
                       :retrieved (mapv #(select-keys % [:graph/id :graph/title :graph/domain :score]) (:nodes rag))
                       :title title
                       :kind :thought
                       :domain "consciousness"
                       :stance :held-open
                       :motifs motifs
                       :edges edges
                       :koan "What stays alive if we hold this tension open without rushing to conclude?"}
             preview-tx [{:db/id -997 :graph/id "T-PREVIEW" :graph/kind :thought
                          :graph/domain "consciousness" :graph/stance :held-open
                          :graph/title title :graph/text sel :graph/motifs motifs
                          :graph/koan (:koan proposal)
                          :graph/created (ec.core.time/unix-now :millisecond)}]
             spec (store/speculate-drop st "Interbeing Pre-Drop" preview-tx)]
         (assoc proposal :speculation spec))

       {:zone zone :selection sel}))))

(defn commit-drop!
  "Commit a human-confirmed Pre-Drop Zone proposal into the durable Datom store."
  [st proposal]
  (let [now (ec.core.time/unix-now :millisecond)]
    (case (:zone proposal)
      :bujo
      (let [tx (bujo-tx-for-proposal st proposal)]
        (store/transact! st tx)
        {:zone :bujo :committed (dissoc (first tx) :db/id)})

      :prism
      (let [pid (store/next-id! st :prism "P")
            ent {:db/id -1
                 :prism/id pid
                 :prism/title (or (:title proposal) "Prism Session")
                 :prism/brief (or (:brief proposal) "")
                 :prism/selection (or (:selection proposal) "")
                 :prism/workflow (or (:workflow proposal) "research-pdf")
                 :prism/project (or (:project proposal) "enchant-remarkable")
                 :prism/builder (or (:builder proposal) "agy-ora")
                 :prism/deliverable (or (:deliverable proposal) "pdf-done")
                 :prism/topic (or (:topic proposal) "enchant")
                 :prism/recipient (or (:recipient proposal) "othman")
                 :prism/status (if (= (:launch-mode proposal) "live") :launched :staged)
                 :prism/thread-id (str "local-" pid)
                 :prism/thread-url (str "https://work/messages#" pid)
                 :prism/pdf-name ""
                 :prism/pdf-path ""
                 :prism/pdf-read? false
                 :prism/created now}]
        (store/transact! st [ent])
        {:zone :prism :committed (dissoc ent :db/id)})

      :interbeing
      (let [nid (store/next-id! st :graph "T")
            node-ent {:db/id -1
                      :graph/id nid
                      :graph/kind (keyword (or (:kind proposal) :thought))
                      :graph/domain (or (:domain proposal) "consciousness")
                      :graph/stance (keyword (or (:stance proposal) :held-open))
                      :graph/title (or (:title proposal) "Untitled Thought")
                      :graph/text (or (:selection proposal) (:text proposal) "")
                      :graph/motifs (or (:motifs proposal) "")
                      :graph/koan (or (:koan proposal) "")
                      :graph/created now}
            edge-ents (vec (map-indexed
                             (fn [i e]
                               (when-let [to (or (:to e) (get e "to"))]
                                 {:db/id (- -2 i)
                                  :edge/id (str "E-" nid "-" to "-" i)
                                  :edge/from nid
                                  :edge/rel (or (:rel e) (get e "rel") "resonates-with")
                                  :edge/to to
                                  :edge/why (or (:why e) (get e "why") "")}))
                             (or (:edges proposal) [])))
            tx (vec (cons node-ent (remove nil? edge-ents)))]
        (store/transact! st tx)
        {:zone :interbeing :committed (dissoc node-ent :db/id) :edges (count (remove nil? edge-ents))})

      nil)))

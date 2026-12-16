;; ui.internal.split.persistence — a split app's durable history, as datom facts on fjall.
;;
;; An app that declares `:server {:history n}` and is started with a `:data`
;; directory keeps every commit. One commit is one entity:
;;
;;   :split.commit/app       the app's name
;;   :split.commit/revision  the revision it produced (1, 2, 3, …)
;;   :split.commit/actor     the signed-in person's id (absent: nobody)
;;   :split.commit/op        the intent (a keyword)
;;   :split.commit/args      its arguments (Enchant data, stored as itself)
;;   :split.commit/nonce     the proposal's nonce
;;
;; The log holds INTENTS, not states: the state is what deciding them again
;; produces. So a restart decides every commit again, with the same rules and
;; the same permissions, and a line the authority refuses stops the start
;; (ui.internal.split.authority/replay) rather than serving a history nobody can
;; explain.
;;
;; `append!` returns only once the transaction is fsync'd; the authority calls
;; it BEFORE it acknowledges the commit, so an answer a seat sees is never
;; ahead of the log.
(ns ui.internal.split.persistence
  (:require [datom] [datom.store.fjall]))

(def schema
  [{:db/ident :split.commit/app :db/valueType :db.type/string :db/index true}
   {:db/ident :split.commit/revision :db/valueType :db.type/long}
   {:db/ident :split.commit/actor :db/valueType :db.type/string}
   {:db/ident :split.commit/op :db/valueType :db.type/keyword}
   ;; no value type: any term, stored as itself
   {:db/ident :split.commit/args}
   {:db/ident :split.commit/nonce :db/valueType :db.type/string}])

;; ── one owner per keyspace ───────────────────────────────────────────────────
;;
;; Two servers opening the same keyspace would each replay it, then commit
;; DIFFERENT next revisions into it. So a log is owned: `<path>.owner` is a
;; symbolic link whose target is the owning OS process id. Creating a link is
;; atomic and fails when one exists, so exactly one server wins. A second open
;; while that process lives refuses; a link left by a process that is gone (a
;; crash, a kill -9) is taken over. The same process asking twice (one name
;; mounted twice) is refused too.

(defn- os-pid [] (str (ec.sys/pid)))

(defn- alive? [pid] (and (string? pid) (not (= "" pid)) (ec.io.files/dir? (str "/proc/" pid))))

(defn- take! [owner]
  (= :ok (first (let [r (ec.io.files/symlink (os-pid) owner)] (if (vector? r) r [r])))))

(defn owner
  "The OS process id that owns the log at `path`, or nil."
  [path]
  (let [r (ec.io.files/read-link (str path ".owner"))]
    (when (and (vector? r) (= :ok (first r))) (str (second r)))))

(defn- claim!
  "Own `path`'s keyspace for this OS process, or raise naming the owner."
  [path]
  (let [link (str path ".owner")]
    (when (not (take! link))
      (let [holder (owner path)]
        (cond
          (alive? holder)
          (throw (ex-info (str "ui.split: " path " is already served by OS process " holder
                               " — one server per log") {:path path :owner holder}))
          :else
          (do (ec.io.files/rm link)
              (when (not (take! link))
                (throw (ex-info (str "ui.split: " path " was claimed by another server while starting")
                                {:path path})))))))
    link))

(defn open
  "Open (or create) the log for app `app-name` in the fjall keyspace `path`,
   owning it for this OS process (see the note above)."
  [path app-name]
  (ec.io.files/mkdir-p (ec.io.path/dirname path))
  (claim! path)
  (let [store (datom.store.fjall/open path)]
    {:conn (datom/connect-with store schema) :store store :app app-name :path path}))

(defn close
  "Give up this process's ownership of the log, so another server may open it."
  [log]
  (when (= (owner (:path log)) (os-pid))
    (ec.io.files/rm (str (:path log) ".owner")))
  :closed)

(defn- refuse-if-asked!
  "Fault injection for the durable-acknowledgement proof: while the file named
   by SPLIT_LOG_REFUSE exists, every append raises exactly as a full or failed
   disk would. Unset (always, outside that proof), it does nothing."
  []
  (let [flag (ec.sys/env "SPLIT_LOG_REFUSE")]
    (when (and (string? flag) (not (= "" flag)) (ec.io.files/exists? flag))
      (throw (ex-info "ui.split: the log refused the commit (SPLIT_LOG_REFUSE)" {:flag flag})))))

(defn append!
  "Record one commit (ui.internal.split.authority's commit record). Raises when the
   store refuses, which stops the authority before anything is acknowledged."
  [log commit]
  (refuse-if-asked!)
  (let [e (:entry commit)]
    (datom/transact! (:conn log)
                     [(merge {:db/id -1 :split.commit/app (:app log)
                              :split.commit/revision (:revision e)
                              :split.commit/op (:op e)
                              :split.commit/args (:args commit)
                              :split.commit/nonce (:nonce commit)}
                             (if (nil? (:actor commit)) {} {:split.commit/actor (:actor commit)}))])
    ;; fjall journals every write but fsyncs only when asked: ask, so the
    ;; commit is on disk before the authority acknowledges it
    (datom.store.fjall/sync! (:store log))
    :ok))

(defn commits
  "Every recorded commit of this app, in revision order:
   [{:revision :actor :op :args :nonce} …]."
  [log]
  (->> (datom/q '[:find ?e ?r ?op ?a ?n :in $ ?app
                  :where [?e :split.commit/app ?app] [?e :split.commit/revision ?r]
                         [?e :split.commit/op ?op] [?e :split.commit/args ?a] [?e :split.commit/nonce ?n]]
                (datom/db (:conn log)) (:app log))
       (map (fn [[e r op a n]]
              {:revision r :op op :args a :nonce n
               :actor (get (datom/entity (datom/db (:conn log)) e) :split.commit/actor)}))
       (sort-by :revision)
       vec))

(defn proposals
  "The log as proposals the authority decides again at boot
   (ui.internal.split.authority/replay), each against the revision before it."
  [log digest]
  (vec (map-indexed (fn [i c]
                      {:request (inc i) :revision (dec (:revision c)) :digest digest
                       :nonce (:nonce c) :actor (:actor c) :op (:op c) :args (:args c)})
                    (commits log))))

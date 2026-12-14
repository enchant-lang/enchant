(ns datom.dbsp.publication
  "Quorum-published private count changes. Each decision holds one
   importable row. Workers append only after a majority accepts it.
   Use a dedicated voter stream and a fenced output cache per worker."
  (:require [datom.dbsp.subscription :as sub]
            [datom.replica.attributes :as a] [datom.replica.ballot :as ballot]))

(defn- cursor [directory plan state]
  (if (nil? state)
    {:position 0 :prefix (:id plan)}
    (let [page (:page state) i (:revision state)]
      (a/check (and (= :counts.v1 (:publication state))
                    (= (:ballot/group directory) (:group state))
                    (= (:id plan) (:subscription page))
                    (= i (inc (:after page))) (= 1 (count (:rows page))))
               :wrong-subscription)
      {:position i :prefix (get-in page [:rows 0 3])})))

(defn- at! [directory plan i]
  (let [state (ballot/chosen! directory (:stream plan) i)]
    (a/check state :unconfirmed)
    (cursor directory plan state)
    state))

(defn- confirmed! [directory plan out token]
  (let [tip (sub/mirror-cursor! out token plan) n (:position tip)]
    (when (pos? n)
      (a/check (= tip (cursor directory plan (at! directory plan n))) :diverged))
    tip))

(defn changes!
  "Read a bounded private prefix through the locally applied decision.
   Check disclosure separately. This can lag newer decisions."
  [directory plan out token after limit]
  (let [tip (confirmed! directory plan out token)]
    (sub/confirmed-changes! out plan after tip limit)))

(defn follow!
  "Replay at most limit chosen rows through a sampled head. Every
   applied row survives restart. Retry from the local cursor."
  [directory plan out token limit]
  (a/check (and (int? limit) (<= 1 limit 64)) :invalid-request)
  (let [head (ballot/latest! directory (:stream plan) nil)
        target (cursor directory plan head)
        tip (sub/mirror-cursor! out token plan)
        n (:position tip) high (:position target)
        end (min high (+ n limit))]
    (a/check (<= n high) :directory-regressed)
    (when (= n high) (a/check (= tip target) :diverged))
    (loop [c tip]
      (if (= end (:position c))
        {:cursor c :pending (- high end)}
        (let [i (inc (:position c))
              state (if (= i high) head (at! directory plan i))]
          (recur (sub/accept-page! out token plan (:page state))))))))

(defn publish!
  "Propose the next private count output. On :not-caught-up or
   :route-changed follow the chosen history and recompute. After any
   unknown outcome use follow! before publishing again."
  [directory plan out token source view floor via]
  (let [stream (:stream plan)
        prior (ballot/latest! directory stream nil)
        tip (cursor directory plan prior)
        page (sub/proposal! out token plan tip source view floor via)]
    (if (nil? page)
      tip
      (let [state {:publication :counts.v1 :group (:ballot/group directory)
                   :revision (inc (:position tip)) :page page}]
        (a/check (<= (ec.data.bytes/size (ec.data.bytes/term-encode state)) 8192) :output-too-large)
        (ballot/decide! directory stream prior state)
        (sub/accept-page! out token plan page)))))

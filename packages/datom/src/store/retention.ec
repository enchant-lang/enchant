(ns datom.store.retention
  "Bounded retention, reader pins, slow-consumer expiry, and byte-budgeted
   admission control for Datom stores and streaming subscribers.

   Enforces the three independent resource bounds from the Datom architecture:
     1. Active readers pin specific basis-t generations (with explicit TTLs).
     2. Replay subscribers pin a replay cursor bounded by `:max-lag-tx` and
        `:max-idle-ms`; stalled subscribers are explicitly expired and marked
        `:resnapshot-required` so log compaction can always make progress.
     3. Resident/staging/view byte budgets fail closed (`:budget-exceeded`)
        before memory exhaustion."
  (:require [datom :as d]))

(defn make-tracker
  "Create a pure retention & backpressure tracker state.
   Opts:
     :max-lag-tx         max basis-t lag before a subscriber expires (default 1000)
     :max-idle-ms        max idle duration before a subscriber expires (default 60000)
     :max-pin-ms         max reader pin lifetime (default 30000)
     :max-bytes          total byte budget across categories (default 67108864 = 64 MiB)
     :category-budgets   optional map `{:staging bytes :views bytes :readers bytes}`"
  ([] (make-tracker {}))
  ([opts]
   {:head-tx (or (:head-tx opts) 0)
    :max-lag-tx (or (:max-lag-tx opts) 1000)
    :max-idle-ms (or (:max-idle-ms opts) 60000)
    :max-pin-ms (or (:max-pin-ms opts) 30000)
    :max-bytes (or (:max-bytes opts) 67108864)
    :category-budgets (or (:category-budgets opts) {})
    :readers {}       ;; {reader-id {:tx t :pinned-at now :expires-at exp :bytes b}}
    :subscribers {}   ;; {sub-id {:cursor t :acked-at now :status :active|:expired :reason ...}}
    :allocs {}        ;; {alloc-id {:category kw :bytes b :owner ...}}
    :used-bytes 0
    :used-by-cat {}}))

(defn advance-head
  "Advance the tracker's known committed `head-tx`."
  [st head-tx]
  (assoc st :head-tx (max (:head-tx st) head-tx)))

;; ── Reader pins ─────────────────────────────────────────────────────────────

(defn pin-reader
  "Pin database generation `tx` for `reader-id` until `now + ttl-ms`."
  ([st reader-id tx now] (pin-reader st reader-id tx now (:max-pin-ms st)))
  ([st reader-id tx now ttl-ms]
   (let [bounded-ttl (min ttl-ms (:max-pin-ms st))]
     (assoc-in st [:readers reader-id]
               {:id reader-id :tx tx :pinned-at now :expires-at (+ now bounded-ttl)}))))

(defn release-reader
  "Release reader pin `reader-id`."
  [st reader-id]
  (update st :readers dissoc reader-id))

;; ── Replay subscribers & explicit slow-consumer expiry ──────────────────────

(defn register-subscriber
  "Register replay subscriber `sub-id` starting at `cursor-tx`."
  [st sub-id cursor-tx now]
  (assoc-in st [:subscribers sub-id]
            {:id sub-id :cursor cursor-tx :acked-at now :status :active :reason nil}))

(defn ack-subscriber
  "Advance active subscriber `sub-id` to `cursor-tx`. Fails closed with
   `{:kind :resnapshot-required}` if the subscriber was already expired."
  [st sub-id cursor-tx now]
  (let [sub (get-in st [:subscribers sub-id])]
    (cond
      (nil? sub)
      (throw (ex-info (str "Unknown subscriber: " sub-id) {:kind :unknown-subscriber :id sub-id}))

      (= :expired (:status sub))
      (throw (ex-info (str "Subscriber expired; fresh resnapshot required: " sub-id)
                      {:kind :resnapshot-required :id sub-id :reason (:reason sub)
                       :last-cursor (:cursor sub) :head-tx (:head-tx st)}))

      (< cursor-tx (:cursor sub))
      (throw (ex-info "Subscriber cursor cannot move backwards"
                      {:kind :cursor-regression :id sub-id :current (:cursor sub) :given cursor-tx}))

      :else
      (assoc-in st [:subscribers sub-id]
                (assoc sub :cursor cursor-tx :acked-at now)))))

(defn resnapshot-subscriber
  "Re-enroll an expired subscriber at a fresh snapshot `snapshot-tx`."
  [st sub-id snapshot-tx now]
  (register-subscriber st sub-id snapshot-tx now))

(defn safe-reclaim-tx
  "Compute the highest `tx` strictly safe to compact/reclaim without breaking
   any live reader pin or active replay subscriber."
  [st]
  (let [reader-txs (map :tx (vals (:readers st)))
        sub-txs (keep #(when (= :active (:status %)) (:cursor %)) (vals (:subscribers st)))
        pins (concat reader-txs sub-txs)]
    (if (seq pins)
      (apply min (conj pins (:head-tx st)))
      (:head-tx st))))

(defn sweep-stalled
  "Expire overdue reader pins and subscribers exceeding `:max-lag-tx` or
   `:max-idle-ms` at `now`. Returns `{:state next-st :expired-readers [...]
   :expired-subscribers [...] :safe-reclaim-tx n}`."
  [st now]
  (let [head (:head-tx st)
        max-lag (:max-lag-tx st)
        max-idle (:max-idle-ms st)
        [readers2 exp-r]
        (reduce-kv
          (fn [[rs er] id r]
            (if (<= (:expires-at r) now)
              [rs (conj er id)]
              [(assoc rs id r) er]))
          [{} []]
          (:readers st))
        [subs2 exp-s]
        (reduce-kv
          (fn [[ss es] id sub]
            (if (not= :active (:status sub))
              [(assoc ss id sub) es]
              (let [lag (- head (:cursor sub))
                    idle (- now (:acked-at sub))
                    reason (cond
                             (> lag max-lag) :lag-exceeded
                             (> idle max-idle) :idle-exceeded
                             :else nil)]
                (if reason
                  [(assoc ss id (assoc sub :status :expired :reason reason :expired-at now))
                   (conj es {:id id :reason reason :lag lag :idle idle :cursor (:cursor sub)})]
                  [(assoc ss id sub) es]))))
          [{} []]
          (:subscribers st))
        st2 (assoc st :readers readers2 :subscribers subs2)]
    {:state st2
     :expired-readers exp-r
     :expired-subscribers exp-s
     :safe-reclaim-tx (safe-reclaim-tx st2)}))

;; ── Byte-budgeted admission control ─────────────────────────────────────────

(defn admit-bytes
  "Reserve `bytes` under `alloc-id` and `category` (e.g. `:staging`, `:views`).
   Fails closed with `{:kind :budget-exceeded}` if total or category cap would
   be exceeded."
  [st alloc-id category bytes]
  (when-not (and (int? bytes) (>= bytes 0))
    (throw (ex-info "Invalid byte allocation" {:kind :invalid-bytes :bytes bytes})))
  (let [existing (get-in st [:allocs alloc-id])
        prev-b (or (:bytes existing) 0)
        delta (- bytes prev-b)
        next-total (+ (:used-bytes st) delta)
        cat-cap (get-in st [:category-budgets category])
        next-cat (+ (get-in st [:used-by-cat category] 0) delta)]
    (when (> next-total (:max-bytes st))
      (throw (ex-info "Total retention byte budget exceeded"
                      {:kind :budget-exceeded :scope :total :requested bytes
                       :used (:used-bytes st) :limit (:max-bytes st)})))
    (when (and cat-cap (> next-cat cat-cap))
      (throw (ex-info (str "Category byte budget exceeded for " category)
                      {:kind :budget-exceeded :scope category :requested bytes
                       :used (get-in st [:used-by-cat category] 0) :limit cat-cap})))
    (-> st
        (assoc-in [:allocs alloc-id] {:id alloc-id :category category :bytes bytes})
        (assoc :used-bytes next-total)
        (assoc-in [:used-by-cat category] next-cat))))

(defn release-bytes
  "Release previously admitted byte reservation `alloc-id`."
  [st alloc-id]
  (if-let [a (get-in st [:allocs alloc-id])]
    (let [cat (:category a)
          b (:bytes a)]
      (-> st
          (update :allocs dissoc alloc-id)
          (update :used-bytes - b)
          (update-in [:used-by-cat cat] - b)))
    st))

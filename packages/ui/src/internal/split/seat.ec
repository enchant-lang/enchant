;; ui.internal.split.seat — one participant's half of a split app, as a pure reducer.
;;
;; A SEAT is one place a person uses the app from: a browser tab, a terminal,
;; a desktop window. Like the authority (ui.internal.split.authority) it names no app
;; function; everything app-specific is a role of the app value.
;;
;; WHAT A SEAT HOLDS — plain data, so it can be printed, compared and stored:
;;
;;   {:board  the last CONFIRMED board: only ever one the authority sent,
;;            newer than the one before and of the declared snapshot type
;;    :local  this seat's own state (a draft, a filter): the app's :client :init
;;    :sync   what the view reads about the conversation with the authority
;;    :trace  the last steps, newest last, for `ui.split/trace`}
;;
;; WHAT THE VIEW SEES. The confirmed board with every pending intent's
;; PREDICTION applied in order, so an edit shows at once. `:sync` carries
;;
;;   :pending    each intent not yet answered, with :state :queued or :sent
;;   :link       :up or :down
;;   :note       the last thing worth telling the person: {:where :reason}
;;               :where is :client (refused here), :server (the authority
;;               said no), :adjusted (the authority decided differently than
;;               predicted) or :link (no answer)
;;   :revision   the confirmed board's revision
;;   :confirmed  the confirmed board itself, to mark what is not yet so
;;   :me :people :online :recent :history   who and what happened (apps with
;;               :people / :history), all of it the authority's words
;;   :asof       the past revision being viewed, when one is
;;
;; A prediction is a guess. When the authority refuses, the intent leaves
;; :pending and its prediction stops being applied; when the authority's board
;; differs from the prediction, the authority's wins.
;;
;; ONE STEP. `(step app seat input)` answers `[seat' effects]`. Inputs:
;;
;;   [:event e]             a UI event. `[:intent op args]` proposes directly;
;;                          anything else goes through the app's :client :on,
;;                          which answers {:local l' :intent [op args]?}
;;   [:result r]            the authority's answer to the proposal in flight
;;   [:snapshot s]          a commit the authority published
;;   [:unreachable request] no answer came: the link is down
;;   [:online] [:offline]   the link changed
;;   [:presence {:people}]  who has the app open
;;   [:asof {:revision k :board b}]   view a past board, read-only; `[:asof nil]` returns
;;
;; and the only effect a driver must carry out is `[:propose proposal]`: send
;; it to the authority and feed the answer back as `[:result r]`, or
;; `[:unreachable request]` when none comes.
;;
;; THE QUEUE sends one intent at a time, oldest first, and only while the link
;; is up. Just before sending, the head is checked again against the confirmed
;; board. Each proposal carries a NONCE (this seat's tab id and the request
;; number), stable across resends: the authority commits a nonce at most once,
;; so an intent whose answer was lost can be sent again safely.
;;
;;   ok               the head leaves the queue; the next one is sent
;;   stale-revision   another seat committed first: adopt the newer board, and
;;                    the head is checked and sent again (a bounded rebase)
;;   refused          the head leaves the queue; its local change is undone
;;                    unless the person has typed since; the reason is shown
;;   no answer        the head goes back to :queued; new intents keep
;;                    queuing, shown at once; `[:online]` sends them, in order
(ns ui.internal.split.seat
  (:require [ui.internal.split.protocol :as wire] [ui.internal.split.authority :as authority]))

(def max-pending 32)
(def max-tries 3)
(def trace-size 32)

(defn- note [where reason] {:where where :reason reason})

(defn- traced
  "Seat `s` with one more step on its trace."
  [s step]
  (let [t (conj (or (:trace s) []) step)]
    (assoc s :trace (if (< trace-size (count t)) (vec (rest t)) t))))

(defn- predict
  "The board intent `op` expects from `board`, or nil when it predicts none."
  [app op board args]
  (when-let [f (authority/role app op :predict)] (f board args)))

(defn- agrees?
  "Does the confirmed board agree with the prediction? The intent's :agrees?
   says what \"the same\" means when a prediction cannot know a value the
   authority chooses (a new id); otherwise the two are compared as they are."
  [app op predicted confirmed]
  (if-let [f (authority/role app op :agrees?)] (f predicted confirmed) (= predicted confirmed)))

(defn predicted
  "`board` with every pending prediction applied in order. An intent with no
   :predict, or whose prediction would not be a well-typed board, changes
   nothing."
  [app board pending]
  (reduce (fn [b p]
            (let [nb (predict app (:op p) b (:args p))]
              (if (and (some? nb) (wire/board-ok? (:contract app) nb)) nb b)))
          board pending))

(defn shown
  "The board this seat's view renders: a past board while viewing history,
   otherwise the confirmed board with the pending predictions applied."
  [app seat]
  (or (:asof-board (:sync seat))
      (predicted app (:board seat) (:pending (:sync seat)))))

(defn view-sync
  "The `sync` a view reads: the seat's, with the confirmed board in it."
  [seat]
  (dissoc (assoc (:sync seat) :confirmed (:board seat)) :asof-board))

(defn view
  "The seat's screen as data: the app's :client :view of what is shown."
  [app seat]
  ((get-in app [:client :view]) (shown app seat) (:local seat) (view-sync seat)))

(defn- frame-sync
  "The authority-owned parts of `sync` a frame may carry: the activity feed
   and the undo/redo summary. A frame without them leaves them as they were."
  [sync frame]
  (assoc sync
         :recent (if (contains? frame :recent) (:recent frame) (:recent sync))
         :history (if (contains? frame :history) (:history frame) (:history sync))))

(defn- adopt
  "Seat `s` holding the newer of its board and an incoming one: the incoming
   board only if its revision advances and it has the snapshot type."
  [app s incoming-board incoming-revision]
  (if (and (int? incoming-revision) (< (:revision (:sync s)) incoming-revision)
           (wire/board-ok? (:contract app) incoming-board))
    (assoc-in (assoc s :board incoming-board) [:sync :revision] incoming-revision)
    s))

(defn- restore
  "The local state after intent `p` finally fails. The event that proposed it
   also moved the local state (a submit clears the draft); that move is undone
   only if nothing happened since. Newer typing is never overwritten."
  [local p]
  (if (and (contains? p :after) (= local (:after p))) (:before p) local))

(defn- enqueue
  "Check one intent against the board this seat shows and queue it. Answers
   `[:queued seat']` or `[:refused reason detail]`. `before`/`after` are the
   local states around the event (see `restore`)."
  [app s op args before after]
  (let [contract (:contract app)
        sync (:sync s)
        problem (cond
                  (some? (:asof sync)) [:viewing-history nil]
                  (nil? (wire/intent contract op)) [:unknown-intent nil]
                  (not (wire/args-ok? contract op args))
                  [:malformed-args (wire/problem-text (wire/explain-args contract op args))]
                  (<= max-pending (count (:pending sync))) [:too-many-pending nil]
                  :else (when-let [r (authority/check app op (shown app s) args)] [r nil]))]
    (if (some? problem)
      [:refused (first problem) (second problem)]
      (let [req (inc (:next-request sync))]
        [:queued (assoc s :local after
                          :sync (assoc sync :next-request req :note nil
                                            :pending (conj (:pending sync)
                                                           {:request req :op op :args args :tries 0 :state :queued
                                                            :before before :after after})))]))))

(defn- pump
  "Send the head of the queue if the link is up and nothing is in flight. A
   head the confirmed board no longer allows is dropped (its local change
   undone) and the next one is tried. Answers `[seat effects]`."
  [app s fx]
  (let [sync (:sync s)
        pending (:pending sync)
        head (first pending)]
    (if (or (nil? head) (= :down (:link sync)) (= :sent (:state head)))
      [s fx]
      (let [problem (authority/check app (:op head) (:board s) (:args head))]
        (if (some? problem)
          (pump app
                (traced (assoc s :local (restore (:local s) head)
                                 :sync (assoc sync :pending (vec (rest pending)) :note (note :client problem)))
                        {:step :rebase-refused :op (:op head) :reason problem})
                fx)
          (let [proposal {:request (:request head) :revision (:revision sync) :digest (:digest app)
                          :nonce (str (:tab sync) ":" (:request head)) :op (:op head) :args (:args head)}]
            [(traced (assoc s :sync (assoc sync :pending (into [(assoc head :state :sent :sent-board (:board s)
                                                                             :sent-revision (:revision sync))]
                                                               (rest pending))))
                     {:step :proposed :op (:op head) :request (:request head)
                      :revision (:revision sync) :retry (< 0 (:tries head))})
             (conj fx [:propose proposal])]))))))

(defn- in-flight? [s request]
  (let [head (first (:pending (:sync s)))]
    (and (some? head) (= :sent (:state head)) (= request (:request head)))))

(defn- settle
  "The authority answered the proposal in flight: `[seat effects]` after it."
  [app s res]
  (let [head (first (:pending (:sync s)))
        others (vec (rest (:pending (:sync s))))
        s (adopt app s (:board res) (:revision res))]
    (cond
      (= true (:ok res))
      (let [expected (predict app (:op head) (:sent-board head) (:args head))
            ;; only a commit right on top of the board it was predicted from
            ;; is comparable; a duplicate answer carries no commit
            diverged (and (some? expected) (not (= true (:duplicate res)))
                          (= (:revision res) (inc (:sent-revision head)))
                          (not (agrees? app (:op head) expected (:board res))))
            s (traced s {:step :confirmed :op (:op head) :request (:request head)
                         :revision (:revision res) :duplicate (= true (:duplicate res))})
            s (if diverged (traced s {:step :diverged :op (:op head) :request (:request head)}) s)]
        (pump app
              (assoc s :sync (assoc (:sync s) :pending others
                                              :note (if diverged (note :adjusted (:op head)) (:note (:sync s)))))
              []))

      (and (= :stale-revision (:reason res)) (< (:tries head) max-tries))
      ;; another seat won the race: the same intent, checked again on the
      ;; newer board, goes out again
      (pump app
            (traced (assoc s :sync (assoc (:sync s) :pending (into [(assoc head :state :queued :tries (inc (:tries head)))]
                                                                   others)))
                    {:step :rebased :op (:op head) :revision (:revision (:sync s))})
            [])

      :else
      (pump app
            (traced (assoc s :local (restore (:local s) head)
                             :sync (assoc (:sync s) :pending others
                                                    :note (cond-> (note :server (:reason res))
                                                            (some? (:detail res)) (assoc :detail (:detail res)))))
                    {:step :server-refused :op (:op head) :reason (:reason res)})
            []))))

(defn- on-event
  "What the app's :client :on makes of an event: `{:local l' :intent [op args]?}`.
   `[:intent op args]` needs no :on, and an app with no :on changes nothing
   for other events."
  [app local event]
  (cond
    (and (vector? event) (= :intent (first event)) (keyword? (nth event 1 nil)))
    {:local local :intent [(nth event 1) (or (nth event 2 nil) {})]}

    (some? (get-in app [:client :on]))
    (let [out ((get-in app [:client :on]) local event)]
      (if (map? out) out {:local local}))

    :else {:local local}))

(defn open
  "The seat a `hello` opens: the authority's first words to a newcomer,
   `{:digest :revision :board :tab …}` (see `ui.internal.split.authority/current`).
   Raises when the hello comes from another contract or carries a board that
   is not one."
  [app hello]
  (cond
    (not (and (map? hello) (= (:digest app) (:digest hello))))
    (throw (ex-info (str "ui.split: " (:name app) " seat and authority were built from different declarations")
                    {:reason :contract-mismatch}))
    (not (wire/board-ok? (:contract app) (:board hello)))
    (throw (ex-info (str "ui.split: " (:name app) " hello carries a board that is not one — "
                         (wire/problem-text (wire/explain-board (:contract app) (:board hello))))
                    {:reason :bad-snapshot}))
    :else
    {:board (:board hello)
     :local (if-let [f (get-in app [:client :init])] (f) {})
     :sync {:pending [] :note nil :revision (:revision hello) :next-request 0
            :link :up :tab (or (:tab hello) "seat")
            :me (:me hello) :people (or (:people hello) []) :online []
            :recent (or (:recent hello) []) :history (or (:history hello) {})}
     :trace []}))

(defn step
  "One input for seat `s` (see the head of this file): `[seat' effects]`."
  [app s input]
  (let [kind (first input)
        x (nth input 1 nil)
        sync (:sync s)]
    (case kind
      :event
      (let [out (on-event app (:local s) x)
            next-local (:local out)
            intent (:intent out)]
        (if (nil? intent)
          [(traced (assoc s :local next-local) {:step :local :event (if (vector? x) (first x) x)}) []]
          (let [op (first intent)
                r (enqueue app s op (or (nth intent 1 nil) {}) (:local s) next-local)]
            (if (= :refused (first r))
              [(traced (assoc s :sync (assoc sync :note (cond-> (note :client (nth r 1))
                                                          (some? (nth r 2)) (assoc :detail (nth r 2)))))
                       {:step :client-refused :op op :reason (nth r 1)})
               []]
              (let [q (nth r 1)
                    q (if (= :down (:link (:sync q)))
                        (traced q {:step :queued :op op :count (count (:pending (:sync q)))})
                        q)]
                (pump app q []))))))

      :snapshot
      (let [s2 (adopt app s (:board x) (:revision x))]
        (if (= (:revision sync) (:revision (:sync s2)))
          [s []]
          [(traced (assoc s2 :sync (frame-sync (:sync s2) x))
                   {:step :snapshot :revision (:revision (:sync s2)) :op (:op x)})
           []]))

      :result
      (if (not (in-flight? s (:request x)))
        [s []]
        (settle app
                (if (and (int? (:revision x)) (< (:revision sync) (:revision x)))
                  (assoc s :sync (frame-sync sync x))
                  s)
                x))

      :unreachable
      ;; no authoritative answer: never assumed committed. The intent waits at
      ;; the head of the queue for the link; its nonce makes the resend safe
      ;; if it did commit.
      (if (not (in-flight? s x))
        [s []]
        (let [head (first (:pending sync))
              pending (into [(assoc head :state :queued)] (rest (:pending sync)))]
          [(traced (assoc s :sync (assoc sync :link :down :note (note :link :offline) :pending pending))
                   {:step :queued :op (:op head) :count (count pending)})
           []]))

      :offline
      [(assoc s :sync (assoc sync :link :down)) []]

      :online
      (pump app
            (traced (assoc s :sync (assoc sync :link :up
                                               :note (if (= :link (:where (:note sync))) nil (:note sync))))
                    {:step :online :count (count (:pending sync))})
            [])

      :presence
      [(assoc s :sync (assoc sync :online (or (:people x) []))) []]

      :asof
      (let [sync2 (if (and (map? x) (int? (:revision x)) (wire/board-ok? (:contract app) (:board x)))
                    (assoc sync :asof (:revision x) :asof-board (:board x) :note nil)
                    (dissoc sync :asof :asof-board))]
        [(traced (assoc s :sync sync2) {:step :asof :revision (:asof sync2)}) []])

      [s []])))

(defn proposals
  "The proposals among `effects`."
  [effects]
  (keep (fn [e] (when (= :propose (first e)) (second e))) effects))

(defn settled?
  "Is nothing waiting: every intent this seat proposed has been answered?"
  [seat]
  (empty? (:pending (:sync seat))))

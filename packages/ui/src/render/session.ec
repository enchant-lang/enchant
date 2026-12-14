;; Enchant Portable UI — 100% REPL-Driven Live Session & Immediate-Update Engine (`ui.render.session`).
;;
;; Zero hot-reload machinery, zero restarts:
;;   - Every live app registers a session whose `:state`, `:theme`, `:ui`, and `:view`
;;     are live Enchant atoms/functions watched via `add-watch`.
;;   - Any REPL `eval` (in-process via `ec repl`, over the built-in non-blocking
;;     Unix/TCP REPL socket, or from an in-document `#+begin_src enchant` block)
;;     immediately bumps `:rev` and notifies every attached renderer (GPU GUI,
;;     TUI, and Web WebSockets) to repaint on the spot.
;;   - Supports pure time-travel undo/redo snapshots over `:state`.
(ns ^:native ui.render.session
  (:require [clojure.string :as str] [ui.render.engine.region :as region]
            [ui.render.appearance :as appearance]))

(defonce SESSIONS (atom {}))
(defonce ACTIVE (atom nil))

(defn create-session
  "Create a live REPL-driven portable UI session from `app-spec`:
     {:id :org-studio
      :title \"Org Studio\"
      :state-atom (atom ...)  ;; optional external state atom (ideal for REPL `(swap! STATE ...)`)
      :init (fn [] ...)
      :view (fn [state] hiccup)
      :on-event (fn [state ev] state)
      :theme :loom :color-mode :system}"
  [app-spec]
  (let [id         (or (:id app-spec) :default)
        st-atom    (or (:state-atom app-spec)
                       (atom (if (fn? (:init app-spec)) ((:init app-spec)) (or (:state app-spec) {}))))
        view-atom  (atom (:view app-spec))
        ev-atom    (atom (or (:on-event app-spec) (fn [s _] s)))
        theme-atom (atom (or (:theme app-spec) (:theme @st-atom) :loom))
        ui-atom    (atom {:focus (or (:initial-focus app-spec) nil)
                          :cursors {}
                          :scrolls {}
                          :hover nil
                          :target (or (:target app-spec) :tui)})
        rev-atom   (atom 1)
        hist-atom  (atom {:stack [@st-atom] :cursor 0})
        listeners  (atom {})
        repl-log   (atom [])
        notify!    (fn []
                     (let [r (swap! rev-atom inc)]
                       (doseq [[_ f] @listeners]
                         (try (f r) (catch _ nil)))
                       r))
        session    {:id id
                    :ns (:ns app-spec)
                    :title (or (:title app-spec) "Enchant App")
                    :state st-atom
                    :view view-atom
                    :atomic-events (:atomic-events app-spec)
                    :on-event ev-atom
                    :theme theme-atom
                    :color-mode (or (:color-mode app-spec) :system)
                    :appearance (atom nil)
                    :ui ui-atom
                    :rev rev-atom
                    :history hist-atom
                    :editor-history (atom {})
                    :edit-burst (atom nil)
                    :listeners listeners
                    :repl-log repl-log
                    :surface (atom nil)
                    :surfaces (atom {})
                    :notify! notify!}]
    ;; Immediate reactive watches: ANY `swap!` or `reset!` in the REPL repaints immediately!
    (add-watch st-atom :ec-live-state
               (fn [_ _ old-v new-v]
                 (when (not= old-v new-v)
                   (when-let [th (:theme new-v)]
                     (when (not= th @theme-atom)
                       (reset! theme-atom th)))
                   (notify!))))
    (add-watch view-atom  :ec-live-view  (fn [_ _ _ _] (notify!)))
    (add-watch theme-atom :ec-live-theme (fn [_ _ _ _] (notify!)))
    (add-watch ui-atom    :ec-live-ui    (fn [_ _ _ _] (notify!)))
    (when-not (:private-view app-spec)
      (swap! SESSIONS assoc id session)
      (reset! ACTIVE session))
    session))

(defn current-session []
  (or (ec.system.process/pdict-get ::evaluating-session) @ACTIVE))

(defn subscribe!
  "Register a renderer callback `(fn [rev] ...)` invoked immediately on every state/view/REPL change."
  [session key f]
  (swap! (:listeners session) assoc key f)
  key)

(defn unsubscribe! [session key]
  (swap! (:listeners session) dissoc key)
  true)

(defn touch!
  "Force an immediate UI repaint (e.g. after redefining a `defn` in the REPL)."
  ([] (when-let [s (current-session)] (touch! s)))
  ([session]
   (let [before @(:rev session)]
     (swap! (:ui session) update :view-revision (fnil inc 0))
     (when (= before @(:rev session)) ((:notify! session)))
     @(:rev session))))

(defn set-view!
  "Replace the active view function live from the REPL and repaint immediately."
  ([f] (when-let [s (current-session)] (set-view! s f)))
  ([session f] (reset! (:view session) f)))

(defn set-theme!
  "Switch the active Loom theme (`:loom` / `:ledger` / `:reactor`) live."
  ([th] (when-let [s (current-session)] (set-theme! s th)))
  ([session th]
   (reset! (:theme session) th)
   (swap! (:state session) assoc :theme th)
   th))

(defn record-history! [session new-state]
  (swap! (:history session)
         (fn [h]
           (let [cur (:cursor h)
                 stk (:stack h)
                 top (nth stk cur)]
             (if (= top new-state)
               h
               (let [base (subvec stk 0 (inc cur))
                     next-stk (conj base new-state)
                     ;; Cap history at 128 snapshots
                     trimmed (if (> (count next-stk) 128)
                               (subvec next-stk (- (count next-stk) 128))
                               next-stk)]
                 {:stack trimmed :cursor (dec (count trimmed))}))))))

(defn undo! [session]
  (let [h @(:history session)
        c (:cursor h)]
    (when (> c 0)
      (let [nc (dec c)
            st (nth (:stack h) nc)]
        (reset! (:history session) (assoc h :cursor nc))
        (reset! (:state session) st)
        st))))

(defn redo! [session]
  (let [h @(:history session)
        c (:cursor h)
        n (count (:stack h))]
    (when (< c (dec n))
      (let [nc (inc c)
            st (nth (:stack h) nc)]
        (reset! (:history session) (assoc h :cursor nc))
        (reset! (:state session) st)
        st))))

(defn register-surface!
  "Attach a live surface (`:gui`, `:tui`, or `:web`) to `session`.
   Multiple surfaces can run simultaneously on the same session and REPL port!
   Primary `:surface` prefers `:gui`, then `:tui`, then `:web`."
  [session kind sf-map]
  (when-let [sfs (:surfaces session)]
    (swap! sfs assoc kind (assoc sf-map :kind kind))
    (let [all @sfs
          primary (or (get all :gui) (get all :tui) (get all :web) sf-map)]
      (reset! (:surface session) primary)))
  sf-map)

(defn unregister-surface!
  "Detach a live surface (`:gui`, `:tui`, or `:web`) from `session`."
  [session kind]
  (when-let [sfs (:surfaces session)]
    (swap! sfs dissoc kind)
    (let [all @sfs
          primary (or (get all :gui) (get all :tui) (get all :web) (get all :android))]
      (reset! (:surface session) primary)))
  true)

(defn active-surfaces
  "Return the map of all currently attached surfaces `{:gui ... :tui ... :web ...}`."
  [session]
  (if-let [sfs (:surfaces session)]
    @sfs
    (if-let [sf (when-let [sa (:surface session)] @sa)]
      {(or (:kind sf) :primary) sf}
      {})))

(defn repaint-all!
  "Synchronously repaint every attached surface (`:gui`, `:tui`, `:web`) on `session`."
  ([session] (ui.render.session/repaint-all! session true))
  ([session force?]
   (let [sfs (ui.render.session/active-surfaces session)]
     (if (seq sfs)
       (doseq [[_ sf] sfs]
         (when-let [rp (:repaint! sf)]
           (try (rp force?) (catch _ nil))))
       (when-let [sa (:surface session)]
         (when-let [rp (:repaint! @sa)]
           (try (rp force?) (catch _ nil))))))))

(defn render-hiccup
  "Evaluate the session's live `:view` against `@state` + history/target metadata.
   Optional `target-override` lets simultaneous GUI, TUI, and Web surfaces each
   display their own `:ui/target` badge while sharing the exact same state!"
  ([session] (render-hiccup session nil))
  ([session target-override]
   (let [st @(:state session)
         h  @(:history session)
         ui @(:ui session)
         vfn @(:view session)
         target (or target-override (:target ui))
         enriched (assoc st
                         :theme @(:theme session)
                         :ui/target target
                         :ui/color-mode (if (contains? #{:gui :tui} target)
                                          (appearance/native-mode session)
                                          (appearance/preference session))
                         :history/cursor (:cursor h)
                         :history/count (count (:stack h)))]
     (let [tree (vfn enriched)]
       (if (contains? #{:gui :tui} (:ui/target enriched)) (region/project tree (:drafts ui)) tree)))))

(defn eval-code!
  "Evaluate an Enchant expression string live in-process (inside the session's `:ns`
   when set), record the result, and immediately bump `:rev` so ALL attached UIs
   (GUI/TUI/Web) reflect any `def` / `defn` / `swap!` / theme change instantly!"
  [session code-str]
  (when (nil? @ACTIVE)
    (reset! ACTIVE session))
  (let [src (str/trim (str (or code-str "")))]
    (if (empty? src)
      {:ok true :value nil :text "nil"}
      (let [previous (ec.system.process/pdict-get ::evaluating-session)
            ns-sym (:ns session)]
        (ec.system.process/pdict-put ::evaluating-session session)
        (try
          (let [result (ec.eval/eval-captured (when ns-sym (name ns-sym))
                         (str "(try (require '[ui.render.desktop :as gui]) (catch _ nil))\n" src))
                res (assoc result :text (if (:ok result)
                                          (str (:out result) (pr-str (:value result)))
                                          (str (:out result) (:error result))))]
            (swap! (:repl-log session) conj (assoc res :code src))
            (ui.render.session/touch! session)
            (ui.render.session/repaint-all! session true)
            res)
          (finally (ec.system.process/pdict-put ::evaluating-session previous)))))))

(declare dispatch!)

(defn finish-edit! [session id keep?]
  (when-let [draft (get-in @(:ui session) [:drafts id])]
    (when (or (not keep?) (region/valid-draft? draft))
      (swap! (:ui session) update :drafts dissoc id)
      (when-let [ev (and keep? (region/commit-term draft))]
        (dispatch! session ev))
      (touch! session)
      true)))

(defn focus! [session key]
  (let [ui (:ui session) old (:focus @ui)]
    (when (and (not= old key)
               (or (nil? (get-in @ui [:drafts old])) (finish-edit! session old true)))
      (swap! ui assoc :focus key))))

(defn dispatch!
  "Dispatch a portable event term through `:on-event` (handling built-in
   `:history/undo`, `:history/redo`, and `:repl/eval-code` automatically)."
  [session ev]
  (cond
    (and (vector? ev) (= :region/input (first ev)))
    (do
      (swap! (:ui session) update-in [:drafts (second ev)] region/input-draft ev)
      (touch! session)
      @(:state session))

    (and (vector? ev) (= :region/commit (first ev)))
    (do (finish-edit! session (second ev) true) @(:state session))

    (= ev [:history/undo])
    (do (undo! session) @(:state session))

    (= ev [:history/redo])
    (do (redo! session) @(:state session))

    (and (vector? ev) (= (first ev) :repl/eval-code))
    (let [r (eval-code! session (second ev))]
      (swap! (:state session) assoc :repl/last r)
      @(:state session))

    ;; These reducers are pure and can safely retry against a concurrent REPL edit.
    (contains? (:atomic-events session) (if (vector? ev) (first ev) ev))
    (let [before @(:rev session)
          [old next] (swap-vals! (:state session) @(:on-event session) ev)]
      (when (not= old next)
        (record-history! session next)
        (when (= before @(:rev session)) ((:notify! session))))
      next)

    :else
    (let [cur @(:state session)
          efn @(:on-event session)
          nxt (efn cur ev)]
      (when (and (some? nxt) (not= nxt cur))
        (record-history! session nxt)
        (let [before @(:rev session)]
          (reset! (:state session) nxt)
          ;; The dispatch may originate in a different native actor from the watch.
          (when (= before @(:rev session)) ((:notify! session)))))
      @(:state session))))

;; ── Non-Blocking Live REPL Socket Server (TCP or Unix, polled via ec.pty/poll) ─

(defn start-repl-server!
  "Open a non-blocking TCP (`:port`) or Unix (`:socket`) REPL server whose fds
   can be polled directly inside the GUI/TUI/Web event loop."
  [{:keys [port socket]}]
  (let [lfd (cond
              (and (number? port) (pos? port)) (ec.tcp/listen "127.0.0.1" (int port))
              (and (string? socket) (not (str/blank? socket))) (ec.unix/listen socket)
              :else nil)]
    (when lfd
      {:listen-fd lfd
       :kind (if (and (number? port) (pos? port)) :tcp :unix)
       :port port
       :socket socket
       :clients (atom {})})))

(defn repl-poll-fds [srv]
  (if (nil? srv)
    []
    (into [(:listen-fd srv)] (keys @(:clients srv)))))

(defn read-requests
  "Frame newline-delimited UI REPL input. Keep partial UTF-8 bytes and unfinished forms."
  [pending chunk]
  (let [size (ec.str/byte-size chunk)]
    (loop [i 0 start 0 tails (or (:tails pending) []) form (or (:form pending) "") requests []]
      (cond
        (= i size)
        [requests {:tails (if (< start size) (conj tails (ec.data.bytes/part chunk start (- size start))) tails)
                   :form form}]
        (= 10 (ec.data.bytes/at chunk i))
        (let [end (inc i)
              line (ec.data.bytes/from-iolist (conj tails (ec.data.bytes/part chunk start (- end start))))
              src (str form (str line))]
          (case (ec.edn/form-status src)
            :incomplete (recur end end [] src requests)
            :empty (recur end end [] "" (conj requests nil))
            (recur end end [] "" (conj requests src))))
        :else (recur (inc i) start tails form requests)))))

(defn poll-repl-server!
  "Accept new REPL clients and execute complete (single or multi-line!) expressions,
   immediately updating `session` and writing `=> <val>\\n` back to the client."
  [srv session]
  (when srv
    ;; Accept pending connections
    (loop []
      (let [cfd (if (= (:kind srv) :tcp)
                  (ec.tcp/accept (:listen-fd srv))
                  (ec.unix/accept (:listen-fd srv)))]
        (when (and (number? cfd) (>= cfd 0))
          (swap! (:clients srv) assoc cfd {})
          (try (ec.unix/write cfd "enchant-ui-repl> ") (catch _ nil))
          (recur))))
    ;; Read & eval complete balanced forms from connected clients
    (doseq [[cfd prev-buf] @(:clients srv)]
      (let [chunk (ec.unix/read cfd 8192)]
        (cond
          (= chunk :eof)
          (do (try (ec.unix/close cfd) (catch _ nil))
              (swap! (:clients srv) dissoc cfd))

          (some? chunk)
          (let [[requests pending] (read-requests prev-buf chunk)]
            (swap! (:clients srv) assoc cfd pending)
            (doseq [src requests]
              (let [reply (when src
                            (let [r (ui.render.session/eval-code! session src)]
                              (str (if (:ok r) "=> " "ERR: ") (:text r) "\n")))]
                (ec.unix/write cfd (str reply "enchant-ui-repl> ")))))

          :else nil)))))

(defn- close-repl-fds! [srv]
  (when srv
    (doseq [[cfd _] @(:clients srv)]
      (try (ec.unix/close cfd) (catch _ nil)))
    (try (ec.unix/close (:listen-fd srv)) (catch _ nil))
    true))

(defn start-background-repl! [opts session]
  (when-let [srv (start-repl-server! opts)]
    (let [running (atom true) closed (promise)
          worker (spawn
                   (fn []
                     (try
                       (loop []
                         (when @running
                           (ec.pty/poll [] (repl-poll-fds srv) 50)
                           (when @running (poll-repl-server! srv session))
                           (recur)))
                       (finally (close-repl-fds! srv) (deliver closed true)))))]
      (assoc srv :stop! (fn []
                          (reset! running false)
                          (when (not= worker (ec.system.process/self)) @closed))))))


(defn stop-repl-server! [srv]
  (if-let [stop (:stop! srv)] (stop) (close-repl-fds! srv)))

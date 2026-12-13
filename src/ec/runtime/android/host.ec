;; priv/std/ec/android_host.ec — Pure Enchant-Native Android Host Runtime
;;
;; Replaces ALL of Mob's Elixir runtime (`Mob.App`, `Mob.Screen`, `Mob.Socket`,
;; `Mob.Nav.Registry`, `Mob.Sender`, `Mob.Listener`, `Mob.Theme`, `Mob.Permissions`,
;; `Mob.Audio`, `Mob.Clipboard`, `Mob.Dist`) and `bl_android_nif` / `mob_nif`
;; with ~250 lines of pure Enchant over `ec.android/*` (backed by `libenchant_android.so`).
;;
;; Also provides `android.debug` (a tiny loopback TCP eval/reload server for
;; `adb forward`, replacing EPMD / Erlang Distribution in debug builds).

(ns ^:native ec.runtime.android.host)

;; ── Tree-to-Compose-JSON serializer with callback handle registry ───────────

(def ^:private handler-prop-names
  #{"on_tap" "on_long_press" "on_double_tap" "on_dismiss" "on_change"
    "on_focus" "on_blur" "on_submit" "on_swipe" "on_swipe_left"
    "on_swipe_right" "on_swipe_up" "on_swipe_down" "on_scroll"})

(defn- key-str [k]
  (cond
    (keyword? k) (name k)
    (symbol? k) (name k)
    :else (str k)))

(defn- norm-json-val [v]
  (cond
    (nil? v) nil
    (boolean? v) v
    (number? v) v
    (string? v) v
    (keyword? v) (name v)
    (symbol? v) (name v)
    (map? v) (reduce (fn [acc [mk mv]] (assoc acc (key-str mk) (norm-json-val mv))) {} (seq v))
    (or (vector? v) (list? v) (seq? v)) (mapv norm-json-val v)
    (tuple? v) (mapv norm-json-val (ec.lang.collections.tuple/to-list v))
    :else (str v)))

(defn- register-handle! [reg-atom h]
  (let [id (:next @reg-atom)
        entry (cond
                (and (tuple? h) (>= (ec.lang.collections.tuple/size h) 2)) [(elem h 0) (elem h 1)]
                (and (vector? h) (>= (count h) 2)) [(nth h 0) (nth h 1)]
                (ec.runtime.process/pid? h) [h nil]
                :else nil)]
    (if entry
      (do
        (swap! reg-atom (fn [r] (-> r (assoc :next (+ id 1)) (assoc-in [:map id] entry))))
        id)
      nil)))

(defn serialize-tree
  "Walk a `{:type :props :children}` tree from `android.ui`, register every
   handler prop into a fresh `{handle-id -> [pid tag]}` map, and return
   `{:json-map map-for-compose :handles handle-map}`."
  [node]
  (let [reg (atom {:next 1 :map {}})
        walk (fn walk [n]
               (when (map? n)
                 (let [t (key-str (or (:type n) :column))
                       raw-props (or (:props n) {})
                       props (reduce
                               (fn [acc [k v]]
                                 (let [ks (key-str k)]
                                   (if (contains? handler-prop-names ks)
                                     (if-let [hid (register-handle! reg v)]
                                       (assoc acc ks hid)
                                       acc)
                                     (assoc acc ks (norm-json-val v)))))
                               {}
                               (seq raw-props))
                       kids (vec (keep walk (or (:children n) (list))))]
                   {"type" t "props" props "children" kids})))]
    (let [jm (walk node)]
      {:json-map jm
       :handles (:map @reg)})))

;; ── Screen Stack & Actor Runtime (`:android_ui`) ────────────────────────────

(def ^:private host-state (atom {:stack [] :ui-pid nil :app-ns nil}))

(defn- ns-sym-str [m]
  (cond
    (string? m) m
    (keyword? m) (name m)
    (symbol? m) (name m)
    :else (str m)))

(defn- call-screen [ns-str fn-kw args]
  (if (ec.lang.functions/exported? (keyword ns-str) fn-kw (count args))
    (ec.lang.functions/apply (keyword ns-str) fn-kw args)
    nil))

(def ^:private gl-touch-state (atom {:down-y nil :last-y nil :vel-y 0.0 :scroll-y 0.0 :dragged? false}))

(defn gl-frame!
  "Submit either an android.ui tree or a semantic Loom view to the same native surface."
  ([tree width height scroll-y] (gl-frame! tree width height scroll-y {}))
  ([tree width height scroll-y drafts]
   (if (vector? tree)
     (do (require 'ui.render.engine.scene 'ui.render.engine.region)
         (let [{theme :loom/theme nodes :loom/nodes} (meta tree)
               ui {:document-scroll (int scroll-y) :inspect? (some? nodes)}
               frame (ui.render.engine.scene/gl-frame (ui.render.engine.region/project tree drafts)
                                            (int width) (int height) (or theme :loom) ui)]
           (when nodes (reset! nodes (:nodes frame)))
           (ui.render.engine.gl/submit! (dissoc frame :nodes))))
     (ui.render.engine.gl/render! tree width height scroll-y))))

(defn- gl-render-if-loaded! [tree scroll-y drafts]
  (when (or (vector? tree) (ec.lang.functions/exported? :ui.render.engine.gl :render! 4))
    (let [m (ec.gl/metrics)]
      (gl-frame! tree (or (:width m) 360) (or (:height m) 780) (or scroll-y 0) drafts))))

(defn- semantic-handles [hits]
  (let [reg (atom {:next 1 :map {}})]
    (doseq [hit hits term [(:on-change hit) (:on-submit hit)]]
      (when term (register-handle! reg [(ec.runtime.process/self) term])))
    (:map @reg)))

(defn- callback-id [handles handler semantic?]
  (let [entry (cond (nil? handler) nil
                    semantic? [(ec.runtime.process/self) handler]
                    (tuple? handler) (vec (ec.lang.collections.tuple/to-list handler))
                    :else handler)]
    (first (keep (fn [[id stored]] (when (= stored entry) id)) (seq handles)))))

(def ^:private gpu-root-json
  (ec.data.codec.json/encode (:json-map (serialize-tree {:type :gpu_view :props {:fill_width true :fill_height true :system_insets true}}))))

(defn- render-and-push! [entry transition]
  (let [ns-str (:ns entry)
        assigns (or (:assigns (:socket entry)) {})
        tree (or (call-screen ns-str :render (list assigns))
                 {:type :column :props {} :children []})
        gl-res (gl-render-if-loaded! tree (:scroll-y @gl-touch-state) (:drafts entry))
        semantic? (vector? tree)
        native (when-not semantic? (serialize-tree tree))
        json (if semantic? gpu-root-json (ec.data.codec.json/encode (:json-map native)))]
    (when (or (not= json (:last-json entry)) (not= transition "none"))
      (ec.android/set-root! json (or transition "none")))
    (assoc entry :handles (if semantic? (semantic-handles (:hits gl-res)) (:handles native))
           :gl-hits (or (:hits gl-res) []) :last-tree tree :last-json json)))

(defn- mount-entry! [ns-str params]
  (let [me (ec.runtime.process/self)
        init-sock {:assigns {} :screen-pid me :__nav_ops__ []}
        res (call-screen ns-str :mount (list (or params {}) {} init-sock))
        sock (if (and (tuple? res) (= :ok (elem res 0))) (elem res 1) init-sock)]
    {:ns ns-str :socket sock :handles {}}))

(defn- apply-nav-ops [stack top-entry]
  (let [ops (or (:__nav_ops__ (:socket top-entry)) [])
        clean-top (assoc-in top-entry [:socket :__nav_ops__] [])
        base-stack (conj (vec (butlast stack)) clean-top)]
    (reduce
      (fn [[st tr] op]
        (let [kind (first op)]
          (cond
            (= kind :push)
            (let [[_ target-ns params] op
                  new-entry (mount-entry! (ns-sym-str target-ns) params)]
              [(conj st new-entry) "push"])

            (= kind :pop)
            (if (> (count st) 1)
              [(vec (butlast st)) "pop"]
              [st tr])

            :else [st tr])))
      [base-stack "none"]
      ops)))

(defn- handle-screen-msg [stack msg]
  (if (empty? stack)
    stack
    (try
      (let [top (last stack)
            tag (when (and (tuple? msg) (> (ec.lang.collections.tuple/size msg) 1)) (elem msg 1))
            op (when (vector? tag) (first tag))
            change? (and (= op :region/input) (= (elem msg 0) :change))
            commit? (and (= op :region/commit) (= (elem msg 0) :submit))
            id (when (or change? commit?) (second tag))
            draft (get-in top [:drafts id])
            term (when commit? (ui.render.engine.region/commit-term draft))
            updated (cond change? (update-in top [:drafts id] ui.render.engine.region/input-draft (conj tag (elem msg 2)))
                          (and commit? (ui.render.engine.region/valid-draft? draft)) (update top :drafts dissoc id)
                          :else top)
            event (cond term (tuple :tap term) (or change? commit?) nil :else msg)
            res (when event (call-screen (:ns top) :handle_info (list event (:socket top))))
            updated-top (if (and (tuple? res) (>= (ec.lang.collections.tuple/size res) 2))
                          (assoc updated :socket (elem res 1)) updated)
            [next-stack tr] (apply-nav-ops stack updated-top)
            next-top (last next-stack)
            rendered-top (cond
                           (or (not= tr "none") (not (vector? (:last-tree next-top))))
                           (render-and-push! next-top tr)
                           (:needs-paint? next-top) next-top
                           :else (do (ec.runtime.process/send (ec.runtime.process/self) :host-redraw)
                                     (assoc next-top :needs-paint? true)))
            final-stack (conj (vec (butlast next-stack)) rendered-top)]
        (swap! host-state assoc :stack final-stack)
        final-stack)
      (catch e
        (println "[android.host] screen error:" (str e))
        stack))))

(defn- dispatch-handle [stack handle kind & args]
  (let [top (last stack)
        bindings (if (contains? #{:change :submit} kind)
                   (merge (:handles top) (:keyboard-handles top)) (:handles top))]
    (if-let [[pid tag] (get bindings handle)]
      (let [msg (apply tuple kind tag args)]
        (if (or (nil? pid) (= pid (ec.runtime.process/self)))
          (handle-screen-msg stack msg)
          (do (ec.runtime.process/send pid msg) stack)))
      stack)))

(defn- ui-loop [stack]
  (let [next-stack
        (receive
          [:host-start-root ns-str params from tag]
          (try
            (let [root (mount-entry! ns-str params)
                  st [(assoc root :needs-paint? true)]]
              (swap! host-state assoc :stack st)
              ;; The screen is mounted. Queue its first paint before exposing
              ;; the root to callers, just as on subsequent state changes.
              (ec.runtime.process/send (ec.runtime.process/self) :host-redraw)
              (ec.runtime.process/send from (tuple :host-reply tag :ok))
              st)
            (catch error
              (ec.runtime.process/send from (tuple :host-reply tag {:error (str error)}))
              stack))

          :host-redraw
          (let [top (last stack)]
            (if (:needs-paint? top)
              (let [updated (render-and-push! (dissoc top :needs-paint?) "none")
                    st (conj (vec (butlast stack)) updated)]
                (swap! host-state assoc :stack st)
                st)
              stack))

          [:gl_fling dv]
          (if (empty? stack)
            stack
            (let [top (last stack)
                  nsy (max 0.0 (+ (double (or (:scroll-y @gl-touch-state) 0.0)) (double dv)))
                  _ (swap! gl-touch-state assoc :scroll-y nsy)
                  gl-res (gl-render-if-loaded! (:last-tree top) nsy (:drafts top))
                  top' (assoc top :gl-hits (or (:hits gl-res) (:gl-hits top)))
                  st' (conj (vec (butlast stack)) top')]
              (swap! host-state assoc :stack st')
              st'))

          [:gl_touch act x y]
          (if (empty? stack)
            stack
            (let [top (last stack)]
              (cond
                (= act :down)
                (do (swap! gl-touch-state assoc :down-y y :last-y y :vel-y 0.0 :start-scroll (:scroll-y @gl-touch-state) :dragged? false)
                    stack)

                (= act :move)
                (let [ts @gl-touch-state
                      dy (- (double (or (:down-y ts) y)) (double y))
                      step-dy (- (double (or (:last-y ts) y)) (double y))]
                  (swap! gl-touch-state assoc :last-y y :vel-y step-dy)
                  (if (> (abs dy) 10.0)
                    (let [nsy (max 0.0 (+ (double (or (:start-scroll ts) 0.0)) dy))
                          _ (swap! gl-touch-state assoc :scroll-y nsy :dragged? true)
                          gl-res (gl-render-if-loaded! (:last-tree top) nsy (:drafts top))
                          top' (assoc top :gl-hits (or (:hits gl-res) (:gl-hits top)))
                          st' (conj (vec (butlast stack)) top')]
                      (swap! host-state assoc :stack st')
                      st')
                    stack))

                (= act :up)
                (let [ts @gl-touch-state]
                  (if (:dragged? ts)
                    (do
                      (let [v0 (double (or (:vel-y ts) 0.0))
                            me (ec.runtime.process/self)]
                        (swap! gl-touch-state assoc :dragged? false)
                        (when (> (abs v0) 2.5)
                          (spawn
                            (fn []
                              (loop [v (* v0 0.92) steps 0]
                                (when (and (< steps 32) (> (abs v) 0.8))
                                  (ec.runtime.process/sleep 16)
                                  (ec.runtime.process/send me (tuple :gl_fling v))
                                  (recur (* v 0.88) (+ steps 1))))))))
                      stack)
                    (let [hit (try
                                (when (ec.lang.functions/exported? :ui.render.engine.gl :find-hit 3)
                                  (ec.lang.functions/apply :ui.render.engine.gl :find-hit (list (or (:gl-hits top) []) (double x) (double y))))
                                (catch _ nil))]
                      (cond
                        (nil? hit) stack

                        (:input? hit)
                        (let [ch-h (callback-id (:handles top) (:on-change hit) (vector? (:last-tree top)))
                              sb-h (callback-id (:handles top) (:on-submit hit) (vector? (:last-tree top)))]
                          (try
                            (ec.android/ui-call "show_keyboard"
                              (ec.data.codec.json/encode {"change_handle" (or ch-h 0)
                                               "submit_handle" (or sb-h 0)
                                               "text" (or (:value hit) "")
                                               "multiline" (boolean (:multiline? hit))}))
                            (catch _ nil))
                          (let [updated (assoc top :keyboard-handles (select-keys (:handles top) [ch-h sb-h]))
                                st (conj (vec (butlast stack)) updated)]
                            (swap! host-state assoc :stack st)
                            st))

                        (some? (:on-tap hit))
                        (let [ot (:on-tap hit)
                              tag (cond
                                    (:action hit) (:action hit)
                                    (and (tuple? ot) (>= (ec.lang.collections.tuple/size ot) 2)) (elem ot 1)
                                    (and (vector? ot) (>= (count ot) 2)) (nth ot 1)
                                    :else ot)]
                          (swap! gl-touch-state assoc :scroll-y 0.0)
                          (handle-screen-msg stack (tuple :tap tag)))

                        :else stack))))

                :else stack)))

          [:ui_tap handle]
          (dispatch-handle stack handle :tap)

          [:ui_long_press handle]
          (dispatch-handle stack handle :long_press)

          [:ui_double_tap handle]
          (dispatch-handle stack handle :double_tap)

          [:ui_dismiss handle]
          (dispatch-handle stack handle :dismiss)

          [:ui_change handle val]
          (dispatch-handle stack handle :change val)

          [:ui_submit handle]
          (dispatch-handle stack handle :submit)

          [:ui_focus handle]
          (dispatch-handle stack handle :focus)

          [:ui_blur handle]
          (dispatch-handle stack handle :blur)

          :ui_back
          (if (> (count stack) 1)
            (let [st (vec (butlast stack))
                  top (render-and-push! (last st) "pop")
                  final (conj (vec (butlast st)) top)]
              (swap! host-state assoc :stack final)
              final)
            stack)

          [:host-state from tag]
          (do
            (ec.runtime.process/send from (tuple :host-reply tag {:stack-depth (count stack)
                                                       :top-ns (when (seq stack) (:ns (last stack)))
                                                       :handles (when (seq stack) (:handles (last stack)))
                                                       :last-json (when (seq stack) (:last-json (last stack)))}))
            stack)

          [:ui_device_event kind json]
          (let [p (try (ec.data.codec.json/decode json) (catch _ {}))]
            (cond
              (= kind :atom2)
              (handle-screen-msg stack (tuple (keyword (get p "a1")) (keyword (get p "a2"))))
              (= kind :atom3)
              (handle-screen-msg stack (tuple (keyword (get p "a1")) (keyword (get p "a2")) (keyword (get p "a3"))))
              (= kind :file_result)
              (let [ev (keyword (get p "event"))
                    sub (keyword (get p "sub"))
                    raw (get p "json")
                    payload (if (and (string? raw) (not= raw ""))
                              (try (into {} (map (fn [[k v]] [(keyword k) v]) (seq (ec.data.codec.json/decode raw)))) (catch _ {}))
                              {})]
                (handle-screen-msg stack (tuple ev sub payload)))
              :else stack))

          [:host-stop] nil

          other
          (handle-screen-msg stack other))]
    (when (some? next-stack)
      (recur next-stack))))

(defn ensure-ui-actor! []
  (let [existing (ec.runtime.process/whereis :android_ui)]
    (if (ec.runtime.process/pid? existing)
      existing
      (let [p (spawn (fn [] (ui-loop [])))]
        (try (ec.runtime.process/register :android_ui p) (catch _ nil))
        (swap! host-state assoc :ui-pid p)
        p))))

(defn start-root! [ns-str params]
  (let [p (ensure-ui-actor!)
        tag (ec.runtime.process/make-ref)]
    (ec.runtime.process/send p (tuple :host-start-root (ns-sym-str ns-str) (or params {}) (ec.runtime.process/self) tag))
    (receive
      [:host-reply t v] (if (= t tag) v :ok)
      (after 5000 :timeout))))

(defn inspect-ui []
  (let [p (ensure-ui-actor!)
        tag (ec.runtime.process/make-ref)]
    (ec.runtime.process/send p (tuple :host-state (ec.runtime.process/self) tag))
    (receive
      [:host-reply t v] (if (= t tag) v nil)
      (after 2000 nil))))

(defn find-handle-by-tag
  "Find the current numeric Compose handle for a given handler tag keyword."
  [target-tag]
  (let [hs (:handles (inspect-ui))]
    (some (fn [[hid [_pid tag]]] (when (= tag target-tag) hid)) (seq hs))))

(defn simulate-tap! [tag-or-handle]
  (let [hid (if (integer? tag-or-handle) tag-or-handle (find-handle-by-tag tag-or-handle))]
    (when hid
      (ec.runtime.process/send :android_ui (tuple :ui_tap hid))
      hid)))

(defn simulate-change! [tag-or-handle val]
  (let [hid (if (integer? tag-or-handle) tag-or-handle (find-handle-by-tag tag-or-handle))]
    (when hid
      (ec.runtime.process/send :android_ui (tuple :ui_change hid val))
      hid)))

(defn simulate-back! []
  (ec.runtime.process/send :android_ui :ui_back)
  :ok)

;; ── Debug Eval / Live-Reload Loop over `adb forward` (replaces EPMD) ────────

(ns android.debug)

(defn start!
  "Start a loopback TCP eval server on `127.0.0.1:port` (0 = ephemeral).
   Forward with `adb forward tcp:PORT tcp:PORT` for sub-5ms `ec android eval`
   and live namespace hot-reload without EPMD or Erlang Distribution."
  ([] (start! 0))
  ([port] (start! port ec.sys/eval-string))
  ([port evaluate]
   (let [lr (ec.io.net/listen-tcp "127.0.0.1" port :line)]
     (if (not= :ok (elem lr 0))
       lr
       (let [lsock (elem lr 1)
             pr (ec.io.net/port lsock)
             bound (if (= :ok (elem pr 0)) (elem pr 1) port)]
         (spawn
           (fn []
             (loop []
               (let [ar (ec.io.net/accept lsock)]
                 (when (= :ok (elem ar 0))
                   (let [csock (elem ar 1)]
                     (spawn
                       (fn []
                         (try
                           (loop []
                             (let [rr (ec.io.net/recv csock 0 nil)]
                               (when (= :ok (elem rr 0))
                                 (let [expr (ec.str/trim (str (elem rr 1)))]
                                   (when (not= expr "")
                                     (let [ans (try
                                                 (pr-str {:ok (evaluate expr)})
                                                 (catch e (pr-str {:error (ex-message e)})))]
                                       (ec.io.net/send csock (str ans "\n")))))
                                 (recur))))
                           (finally
                             (try (ec.io.net/close csock) (catch _ nil)))))))
                   (recur))))))
         (tuple :ok bound))))))

;; ── Drop-in Native Replacements for `bl_android_nif`, `mob_nif`, & `Mob.*` ──

(ns bl_android_nif)
(defn attached [] (ec.android/attached?))
(defn call [json] (ec.android/bridge-call json))

(ns mob_nif)
(defn platform [] (if (ec.android/attached?) :android :host))

(ns BeamLisp.Emit)
(defn module_for [ns-str] (keyword (str ns-str)))

(ns Mob.App)
(defn configure_ios_inet_db [] :ok)

(ns Mob.NativeLogger)
(defn install [] :ok)

(ns Mob.Nav.Registry)
(defn start_link [_m] (ec.runtime.android.host/ensure-ui-actor!) (tuple :ok (ec.runtime.process/whereis :android_ui)))

(ns Mob.Plugins)
(defn boot [_otp-app] :ok)
(defn start [] :ok)
(defn start_lifecycle [] :ok)

(ns Mob.Dist)
(defn ensure_started [_opts] :ok)

(ns Mob.State)
(defn start_link [] :ok)
(ns Mob.ComponentRegistry)
(defn start_link [] :ok)
(ns Mob.Sender)
(defn start_link [] :ok)
(ns Mob.Listener)
(defn start_link [] :ok)
(ns Mob.Device.IOS)
(defn start_link [] :ok)
(ns Mob.Device.Android)
(defn start_link [] :ok)
(ns Mob.Device)
(defn start_link [] :ok)
(ns Mob.Theme.AdaptiveWatcher)
(defn start_link [] :ok)

(ns Mob.Theme)
(defn set [overrides]
  (let [m (reduce
            (fn [acc pair]
              (cond
                (and (tuple? pair) (>= (ec.lang.collections.tuple/size pair) 2))
                (assoc acc (name (elem pair 0)) (elem pair 1))
                (and (vector? pair) (>= (count pair) 2))
                (assoc acc (name (nth pair 0)) (nth pair 1))
                :else acc))
            {}
            (or overrides (list)))]
    (ec.android/set-theme! (ec.data.codec.json/encode m))
    :ok))
(defn color_scheme [] :dark)

(ns Mob.Screen)
(defn start_root
  ([mod] (start_root mod {}))
  ([mod params] (ec.runtime.android.host/start-root! mod params)))

(ns Mob.Socket)
(defn assign
  ([socket m] (update socket :assigns merge (or m {})))
  ([socket k v] (assoc-in socket [:assigns k] v)))
(defn push_screen
  ([socket mod] (push_screen socket mod {}))
  ([socket mod params] (update socket :__nav_ops__ (fn [ops] (conj (or ops []) [:push mod params])))))
(defn pop_screen [socket]
  (update socket :__nav_ops__ (fn [ops] (conj (or ops []) [:pop]))))

(ns Mob.Permissions)
(defn request [_socket cap]
  (ec.android/ui-call "request_permission" (ec.data.codec.json/encode {"cap" (name cap)}))
  :ok)

(ns Mob.Audio)
(defn start_recording [_socket opts]
  (ec.android/ui-call "audio_start_recording" (ec.data.codec.json/encode {"opts" (pr-str opts)}))
  :ok)
(defn stop_recording [_socket]
  (ec.android/ui-call "audio_stop_recording" "{}")
  :ok)

(ns Mob.Clipboard)
(defn put [_socket text]
  (ec.android/ui-call "clipboard_put" (ec.data.codec.json/encode {"text" (str text)}))
  :ok)
(defn get [_socket]
  (let [r (ec.android/ui-call "clipboard_get" "{}")]
    (if (= :ok (elem r 0))
      (let [m (try (ec.data.codec.json/decode (str (elem r 1))) (catch _ {}))
            t (get m "text")]
        (if (string? t) (tuple :ok :clipboard t) (tuple :error :empty)))
      (tuple :error :unavailable))))

(ns Code)
(defn ensure_loaded? [m]
  (let [nm (if (or (keyword? m) (symbol? m)) (name m) (str m))]
    (or (ec.sys/loaded-ns? nm)
        (try (ec.sys/ensure-loaded nm) true (catch _ false)))))

(ns crypto)
(defn exor [a b]
  (let [n (min (ec.str/byte-size a) (ec.str/byte-size b))]
    (ec.data.bytes/from-iolist
      (loop [i 0 acc (list)]
        (if (>= i n)
          (reverse acc)
          (recur (+ i 1) (conj acc (ec.lang.numbers/bit-xor (ec.data.bytes/at a i) (ec.data.bytes/at b i)))))))))

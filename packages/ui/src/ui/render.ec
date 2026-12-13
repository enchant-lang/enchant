(ns ^:native ui.render
  (:require [ec.runtime.concurrent.actor     :as actor]
            [ui.render.engine.projection :as projection]
            [ec.data.history     :as img]
            [ec.data.lens      :as lens]
            [ui.catalog.audit :as oracle]
            [ui.render.routing :as router]))

;; ============================================================================
;; ui.render — Canonical Unified Zero-JS Isomorphic Live Application Server
;;
;; 100% pure Enchant (0 lines of Rust, 0 `client.js`, 0 JSON on the WS wire!).
;; Unites:
;;   - True single-source isomorphism: auto-serializes live `:view`, `:routes`,
;;     `:lenses`, `:dbsp-plan`, `:on-event`, `:client-vars`, or `:client-files`
;;     straight into `enchant-browser.wasm` (zero `:client-src` duplication!)
;;   - Instant SSR first paint (`ec.html/render`) with multi-route URL matching
;;   - Multi-tenant principal scoping (`:principal` + `:tenant` -> isolated
;;     per-tenant `ec.data.history` + per-tenant `ec.pubsub` topics, zero atom interning!)
;;   - Authoritative closed `:intents` + server `ec.data.lens` guards + client rollback
;;   - General `[e a v]` DBSP indexing (`:dbsp-attr` or `:dbsp-entity-prefix`)
;;   - Binary ETF (`ec.data.bytes/term-encode`) WebSocket datom delta sync running on
;;     160-byte stackless M:N fibers (`ec.ws/upgrade` over shared `epoll` WsReactor)
;;   - Extensible HTTP frame hooks (`:assets`, `:http`, `:around`, `:shell`, `:oracle?`)
;; ============================================================================

(defn resolve-priv-asset [rel-path]
  (let [strip-priv (if (ec.str/starts-with? rel-path "priv/")
                     (ec.str/subs rel-path 5 (count rel-path))
                     rel-path)
        env-priv   (ec.sys/env "ENCHANT_PRIV_DIR")
        core-p     (or (ec.sys/env "ENCHANT_CORE_BL") (ec.sys/env "ENCHANT_CORE"))
        compat-p   (ec.sys/env "ENCHANT_COMPAT_EC")
        lp-cands   (reduce
                     (fn [acc lp]
                       (cond
                         (ec.str/ends-with? lp "/priv/std")  (conj acc (str (ec.io.path/dirname lp) "/" strip-priv))
                         (ec.str/ends-with? lp "/priv/lib")  (conj acc (str (ec.io.path/dirname lp) "/" strip-priv))
                         (ec.str/ends-with? lp "/priv/boot") (conj acc (str (ec.io.path/dirname lp) "/" strip-priv))
                         (ec.str/ends-with? lp "/priv")      (conj acc (str lp "/" strip-priv))
                         :else acc))
                     []
                     (or (ec.sys/load-paths) []))
        c0         [rel-path]
        c1         (if (and (string? env-priv) (not= env-priv ""))
                     (conj c0 (str env-priv "/" strip-priv))
                     c0)
        c2         (if (and (string? core-p) (ec.str/contains? core-p "/priv/"))
                     (conj c1 (str (ec.str/subs core-p 0 (ec.str/index-of core-p "/priv/")) "/" rel-path))
                     c1)
        c3         (if (and (string? compat-p) (ec.str/contains? compat-p "/priv/"))
                     (conj c2 (str (ec.str/subs compat-p 0 (ec.str/index-of compat-p "/priv/")) "/" rel-path))
                     c2)
        cands      (reduce conj c3 lp-cands)]
    (some (fn [cand] (when (and (string? cand) (ec.io.fs/exists? cand)) cand)) cands)))

(defn read-text-safe [path]
  (if-let [resolved (resolve-priv-asset path)]
    (ec.io.fs/read resolved)
    ""))

(defn- norm-tenant-key [t]
  (cond
    (nil? t)      "default"
    (= t :default) "default"
    :else         (projection/term-name t)))

;; ── Single-Source Live-Var Client Code Serializer (Zero `:client-src` Duplication!) ─

(defn- join-space [parts]
  (reduce (fn [acc s] (if (= acc "") s (str acc " " s))) "" parts))

(defn- fn->expr-str [f]
  (let [src (try (ec.fn/source f) (catch _ nil))]
    (if (and (string? src) (ec.str/starts-with? src "(defn "))
      (let [rest-s (ec.str/subs src 6 (count src))]
        (if (ec.str/starts-with? rest-s "anon ")
          (str "(fn " (ec.str/subs rest-s 5 (count rest-s)))
          (str "(fn " rest-s)))
      (str f))))

(declare serialize-expr)

(defn serialize-expr
  "Serialize any live Enchant value (including live `defn`/`fn` closures via
   `ec.fn/source`, maps, vectors, sets, strings, numbers, keywords) into valid
   Enchant source runnable inside `enchant-browser.wasm`!"
  [x]
  (cond
    (nil? x)     "nil"
    (boolean? x) (if x "true" "false")
    (number? x)  (str x)
    (keyword? x) (str x)
    (string? x)  (pr-str x)
    (atom? x)    (str "(atom " (serialize-expr @x) ")")
    (fn? x)      (fn->expr-str x)
    (vector? x)  (str "[" (join-space (mapv serialize-expr x)) "]")
    (map? x)     (str "{" (join-space
                            (mapv (fn [pair]
                                    (str (serialize-expr (first pair)) " "
                                         (serialize-expr (second pair))))
                                  (vec x))) "}")
    (set? x)     (str "#{" (join-space (mapv serialize-expr (vec x))) "}")
    :else        (pr-str x)))

(defn- normalize-client-vars [cvars]
  (cond
    (nil? cvars)    []
    (vector? cvars) cvars
    (map? cvars)    (vec cvars)
    :else           []))

(defn- build-auto-client-src
  "Synthesize the pure-Enchant browser boot module automatically from live
   server values — zero duplicated `:client-src` strings!"
  [spec]
  (let [files-src (reduce (fn [acc fpath] (str acc "\n" (read-text-safe fpath) "\n"))
                          ""
                          (or (:client-files spec) []))
        extra-req (reduce (fn [acc r] (str acc " " (pr-str r)))
                          ""
                          (or (:client-requires spec) []))
        cvar-list (normalize-client-vars (:client-vars spec))
        decl-line (if (empty? cvar-list)
                    ""
                    (str "(declare "
                         (join-space (mapv (fn [pair] (projection/term-name (first pair))) cvar-list))
                         ")\n"))
        defs-src  (reduce (fn [acc pair]
                            (str acc "(def " (projection/term-name (first pair)) " "
                                 (serialize-expr (second pair)) ")\n"))
                          ""
                          cvar-list)
        boot-map  (cond-> {:storage-key (or (:storage-key spec) "ec-app-wal")
                           :dbsp-plan   (or (:dbsp-plan spec) [])
                           :dbsp-attr   (or (:dbsp-attr spec) :row)
                           :lenses      (or (:lenses spec) {})
                           :home        (or (:home spec) "/")}
                    (:dbsp-entity-prefix spec) (assoc :dbsp-entity-prefix (:dbsp-entity-prefix spec))
                    (:view spec)               (assoc :view (:view spec))
                    (:routes spec)             (assoc :routes (:routes spec))
                    (:on-event spec)           (assoc :on-event (:on-event spec)))]
    (str files-src
         "\n(ns app.client\n"
         "  (:require [ui.render.web.browser :as br] [ec.data.history :as img] [ec.data.views :as dbsp]"
         " [ec.data.lens :as lens] [ui.render.engine.diff :as diff] [ui.render.web.dom :as dom]"
         " [ui.render.routing :as router]" extra-req "))\n"
         decl-line
         defs-src
         "(br/boot! " (serialize-expr boot-map) ")\n")))

(defn build-browser-bundle
  "Assemble the canonical pure-Enchant browser WASM bundle (core shims +
   isomorphic stdlib + shared view/boot code)."
  [client-src]
  (str "(ns binary)\n(defn split [s sep & _] (ec.str/split s sep))\n"
       "(ns BeamLisp.Record)\n(defn record? [_] false)\n"
       "(ns BeamLisp.Ns.Rt)\n(defn key_del [m k] (if (map? m) (reduce (fn [acc pair] (if (= (first pair) k) acc (assoc acc (first pair) (second pair)))) {} (vec m)) m))\n"
       "(ns math)\n(defn pow [a b] (ec.math/pow a b))\n(defn cos [x] (ec.math/cos x))\n(defn sin [x] (ec.math/sin x))\n(defn atan2 [y x] (ec.math/atan2 y x))\n(defn sqrt [x] (ec.math/sqrt x))\n(defn floor [x] (ec.math/floor x))\n(defn pi [] 3.141592653589793)\n"
       "(ns String)\n(defn downcase [s] (ec.str/lower (str (or s \"\"))))\n"
       "(ns Enum)\n(defn join ([coll] (ec.str/join \"\" (vec coll))) ([coll sep] (ec.str/join (str sep) (vec coll))))\n"
       "(ns Integer)\n(def ^:private HEX-DIGITS \"0123456789abcdef\")\n(defn to_string ([n] (str (int n))) ([n base] (let [v (int n) b (int base)] (cond (< v 0) (str \"-\" (to_string (- v) b)) (= v 0) \"0\" :else (loop [cur v acc \"\"] (if (= cur 0) acc (let [d (rem cur b)] (recur (quot cur b) (str (ec.str/subs HEX-DIGITS d (+ d 1)) acc)))))))))\n"
       "(ns erlang)\n(defn round [x] (let [d (* 1.0 x)] (if (< d 0.0) (int (- (ec.math/floor (+ (- d) 0.5)))) (int (ec.math/floor (+ d 0.5))))))\n(defn- hex-digit-val [ch] (let [c (ec.str/lower ch)] (cond (= c \"0\") 0 (= c \"1\") 1 (= c \"2\") 2 (= c \"3\") 3 (= c \"4\") 4 (= c \"5\") 5 (= c \"6\") 6 (= c \"7\") 7 (= c \"8\") 8 (= c \"9\") 9 (= c \"a\") 10 (= c \"b\") 11 (= c \"c\") 12 (= c \"d\") 13 (= c \"e\") 14 (= c \"f\") 15 :else 0)))\n(defn binary_to_integer ([s] (let [p (ec.str/parse-int (str s))] (if (number? p) (int p) (int (first p))))) ([s base] (let [t (ec.str/trim (str s)) n (count t) b (int base)] (loop [i 0 acc 0] (if (>= i n) acc (recur (+ i 1) (+ (* acc b) (hex-digit-val (ec.str/subs t i (+ i 1))))))))))\n"
       "(ns core)\n(defmacro declare [& names] nil)\n(defmacro defonce [nm expr] (list 'def nm expr))\n"
       "(defn double [x] (* 1.0 x))\n(defn boolean [x] (if x true false))\n(defn abs [x] (if (< x 0) (- x) x))\n(defn repeat [n x] (mapv (fn [_] x) (range n)))\n"
       "(defn set [coll] (reduce conj #{} (or coll [])))\n"
       "(defn lower-case [s] (ec.str/lower (str (or s \"\"))))\n(defn upper-case [s] (ec.str/upper (str (or s \"\"))))\n"
       "(defn starts-with? [s p] (ec.str/starts-with? (str (or s \"\")) (str (or p \"\"))))\n(defn ends-with? [s p] (ec.str/ends-with? (str (or s \"\")) (str (or p \"\"))))\n"
       "(defn subs ([s start] (ec.str/subs (str s) start (count (str s)))) ([s start end] (ec.str/subs (str s) start end)))\n"
       "(defn join ([coll] (ec.str/join \"\" (vec coll))) ([sep coll] (ec.str/join (str sep) (vec coll))))\n"
       "(defn index-of [s sub] (let [h (str (or s \"\")) nd (str (or sub \"\")) hn (count h) nn (count nd)] (cond (= nn 0) 0 (> nn hn) nil :else (let [lim (- hn nn)] (loop [i 0] (if (> i lim) nil (if (= (ec.str/subs h i (+ i nn)) nd) i (recur (+ i 1)))))))))\n"
       "(defn sort-by [keyfn coll] (let [items (vec coll)] (reduce (fn [sorted item] (let [k (keyfn item) n (count sorted)] (loop [i 0] (if (or (>= i n) (<= (compare k (keyfn (nth sorted i))) 0)) (into (conj (subvec sorted 0 i) item) (subvec sorted i n)) (recur (+ i 1)))))) [] items)))\n"
       "(defn sorted-map? [_] false)\n(defn sorted-set? [_] false)\n(defn sorted? [_] false)\n"
       "(defn map ([f] (fn [rf] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (rf acc (f x)))))) ([f coll] (mapv f coll)) ([f c1 c2] (let [v1 (vec c1) v2 (vec c2) n (min (count v1) (count v2))] (loop [i 0 acc []] (if (>= i n) acc (recur (+ i 1) (conj acc (f (nth v1 i) (nth v2 i))))))))) \n"
       "(defn filter ([pred] (fn [rf] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (if (pred x) (rf acc x) acc))))) ([pred coll] (reduce (fn [acc x] (if (pred x) (conj acc x) acc)) [] coll)))\n"
       "(defn keep ([f] (fn [rf] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (let [v (f x)] (if (nil? v) acc (rf acc v))))))) ([f coll] (reduce (fn [acc x] (let [v (f x)] (if (nil? v) acc (conj acc v)))) [] coll)))\n"
       "(defn map-indexed ([f] (fn [rf] (let [idx (atom -1)] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (rf acc (f (swap! idx inc) x))))))) ([f coll] (let [v (vec coll) n (count v)] (loop [i 0 acc []] (if (>= i n) acc (recur (+ i 1) (conj acc (f i (nth v i)))))))))\n"
       "(defn keep-indexed ([f] (fn [rf] (let [idx (atom -1)] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (let [r (f (swap! idx inc) x)] (if (nil? r) acc (rf acc r)))))))) ([f coll] (let [v (vec coll) n (count v)] (loop [i 0 acc []] (if (>= i n) acc (let [r (f i (nth v i))] (recur (+ i 1) (if (nil? r) acc (conj acc r)))))))))\n"
       "(defn transduce ([xform rf coll] (transduce xform rf (rf) coll)) ([xform rf init coll] (let [f (xform rf)] (f (reduce f init coll)))))\n"
       "(defn into ([] []) ([to] to) ([to from] (reduce conj to from)) ([to xform from] (transduce xform conj to from)))\n"
       "(defn dissoc ([m] m) ([m k] (BeamLisp.Ns.Rt/key_del m k)) ([m k & ks] (reduce (fn [acc x] (BeamLisp.Ns.Rt/key_del acc x)) (BeamLisp.Ns.Rt/key_del m k) ks)))\n"
       "(defn name [x] (let [s (str x) s2 (if (and (> (count s) 0) (= (ec.str/subs s 0 1) \":\")) (ec.str/subs s 1 (count s)) s) parts (ec.str/split s2 \"/\")] (if (> (count parts) 1) (second parts) s2)))\n"
       "(ns user)\n\n"
       (read-text-safe "src/ec/data/lens.ec") "\n\n"
       (read-text-safe "src/ec/data/views.ec") "\n\n"
       (read-text-safe "src/ec/lang/time.ec") "\n\n"
       (read-text-safe "src/ec/data/history.ec") "\n\n"
       (read-text-safe "packages/ui/src/ui/render/engine/projection.ec") "\n\n"
       (read-text-safe "packages/ui/src/ui/render/routing.ec") "\n\n"
       "(ns interop)\n(defn ->json [value] (ec.data.codec.json/encode value))\n"
       (read-text-safe "priv/lib/live/hiccup.bl") "\n\n"
       (read-text-safe "priv/lib/live/diff.bl") "\n\n"
       (read-text-safe "packages/ui/src/ui/render/engine/diff.ec") "\n\n"
       (read-text-safe "packages/ui/src/ui/render/web/dom.ec") "\n\n"
       (read-text-safe "packages/ui/src/ui/render/web/browser.ec") "\n\n"
       (or client-src "")))

(defn render-wasm-document
  "Render SSR HTML document wired directly to `enchant-browser.wasm` + `wasm_abi.js`."
  ([title style-css body-html]
   (render-wasm-document title style-css body-html {}))
  ([title style-css body-html opts]
   (let [wasm-url (or (:wasm-url opts) "/__ec/enchant-browser.wasm")
         boot-url (or (:boot-url opts) "/__ec/app.ec")
         ws-url   (or (:ws-url opts)   "/__ec/ws")
         abi-url  (or (:abi-url opts)  "/__ec/wasm_abi.js")
         ws-path? (:ws-path? opts)
         tenant   (norm-tenant-key (:tenant opts))
         shell-fn (:shell opts)
         root-div (str "<div id=\"ec-live-root\" "
                       "data-ec-wasm=\"" wasm-url "\" "
                       "data-ec-boot=\"" boot-url "\" "
                       "data-ec-ws=\"" ws-url "\""
                       (if ws-path? " data-ec-ws-path=\"1\"" "")
                       (if (not= tenant "default")
                         (str " data-ec-tenant=\"" tenant "\"")
                         "")
                       ">" body-html "</div>"
                       "<script src=\"" abi-url "\"></script>")]
     (if shell-fn
       (shell-fn title root-div (or style-css ""))
       (str "<!doctype html><html><head><meta charset=\"utf-8\">"
            "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
            "<title>" title "</title>"
            "<style id=\"ec-live-style\">" (or style-css "") "</style></head>"
            "<body>" root-div "</body></html>")))))

(defn- validate-datoms-against-lenses [lenses world datoms]
  (reduce (fn [acc d]
            (if (not (:ok acc))
              acc
              (let [op (first d)
                    e  (nth d 1)
                    a  (nth d 2)
                    v  (if (> (count d) 3) (nth d 3) nil)
                    matched (reduce (fn [found pair]
                                      (let [sp (second pair)]
                                        (if (and (= (:entity sp) e) (= (:attr sp) a))
                                          sp
                                          found)))
                                    nil
                                    (vec lenses))]
                (if (and (= op :add) matched (:valid? matched) (not ((:valid? matched) v)))
                  {:ok false :why (str "invariant-violation:" (name a) "=" v)}
                  acc))))
          {:ok true}
          datoms))

(defn- index-intents-by-str [intents]
  (reduce (fn [m pair]
            (assoc m (projection/term-name (first pair)) (second pair)))
          {}
          (vec (or intents {}))))

(defn- lookup-intent [intents-by-str raw-name]
  (get intents-by-str (projection/term-name raw-name)))

(defn- make-tenant-state [spec base-topic tenant-key]
  (let [tk      (norm-tenant-key tenant-key)
        plan    (or (:dbsp-plan spec) [])
        dattr   (or (:dbsp-attr spec) :row)
        depfx   (:dbsp-entity-prefix spec)
        sdir    (:store-dir spec)
        tdir    (when sdir
                  (if (= tk "default") sdir (str sdir "/" tk)))
        img0    (if tdir (img/open-store-image tdir) (img/new-image))
        seed-fn (:seed-fn spec)
        seeds   (if seed-fn (seed-fn tk) (:seed-datoms spec))
        img1    (if (and (= (img/latest-tx img0) 0) (not (empty? seeds)))
                  (:image (img/transact img0 seeds))
                  img0)
        v1      (projection/view-as-of plan img1 nil dattr depfx)
        ttopic  (if (= tk "default")
                  base-topic
                  (str base-topic ":" tk))]
    {:image img1 :view v1 :topic ttopic}))

(defn- ensure-tenant [st spec base-topic tenant-key]
  (let [tk (norm-tenant-key tenant-key)]
    (if (contains? (:tenants st) tk)
      [st (get-in st [:tenants tk])]
      (let [ts  (make-tenant-state spec base-topic tk)
            st2 (assoc-in st [:tenants tk] ts)]
        [st2 ts]))))

(defn mount!
  "Mount a unified Zero-JS Isomorphic Live `ui.render` server over `io_uring`
   HTTP + stackless `epoll` M:N WebSocket fibers.
   `spec`:
     :host               (default \"127.0.0.1\")
     :port               (default 0)
     :title              HTML document title
     :topic              pubsub base topic string
     :store-dir          optional directory for persistent `ec.data.store`-backed `ec.data.history`
     :seed-datoms        optional initial datoms (committed only if image is empty)
     :seed-fn            optional `(fn [tenant-str] [...])` per-tenant seed datoms
     :dbsp-plan          vector of `ec.data.views` pipeline stages
     :dbsp-attr          datom attribute fed to DBSP (default `:row`)
     :dbsp-entity-prefix optional entity prefix string (or `:*`) for general `[e a v]` DBSP
     :lenses             map of lens-name -> `{:entity :attr :default :valid? ...}`
     :queries            named (fn [payload me tenant] data) replies only to requesting socket
     :intents-only?      reject direct datoms, allow sync reads and named intents
     :intents            optional map of intent-name -> `(fn [world payload me] {:ok bool :datoms [...] :why ...})`
     :principal          optional `(fn [conn] principal)`
     :tenant             optional `(fn [conn principal] tenant-key)` for strict multi-tenant isolation
     :view               shared `(fn [ctx] hiccup)` for SSR and WASM
     :routes             optional vector `[[pattern view-fn] ...]`
     :home               default route path (default \"/\")
     :on-event           optional isomorphic `(fn [kind term val st] ...)`
     :on-cmd             optional server silicon hook `(fn [app cmd-val] ...)`
     :client-vars        optional map or `[[sym val] ...]` of helper fns/constants shared with WASM
     :client-files       optional vector of `.ec` paths shared with WASM
     :client-requires    optional extra require vectors for auto-generated WASM bundle
     :client-src         optional explicit client Enchant source (overrides auto-synthesis)
     :style              optional CSS string or `(fn [ctx] css-string)`
     :shell              optional `(fn [title root-div style-css] html)`
     :assets             optional `(fn [conn path] resp-or-nil)`
     :http               optional `(fn [conn path] resp-or-nil)`
     :around             optional `(fn [handler conn] resp)`
     :oracle?            when truthy, exposes `GET /__ec/oracle` Hiccup AST audit!"
  [spec]
  (let [host           (or (:host spec) "127.0.0.1")
        port           (or (:port spec) 0)
        title          (or (:title spec) "Enchant Isomorphic Live")
        base-topic     (or (:topic spec) (str "ui.render:" (ec.lang.time/monotonic :nanosecond)))
        dattr          (or (:dbsp-attr spec) :row)
        depfx          (:dbsp-entity-prefix spec)
        lenses         (or (:lenses spec) {})
        intents-by-str (index-intents-by-str (:intents spec))
        on-cmd         (:on-cmd spec)
        view-fn        (or (:view spec) (fn [_] [:div "Enchant Live"]))
        routes         (or (:routes spec) [])
        home           (or (:home spec) "/")
        style-css      (or (:style spec) "")
        principal-fn   (:principal spec)
        tenant-fn      (:tenant spec)
        assets-fn      (:assets spec)
        http-fn        (:http spec)
        around-fn      (:around spec)
        shell-fn       (:shell spec)
        oracle?        (:oracle? spec)
        client-src     (if (contains? spec :client-src)
                         (:client-src spec)
                         (build-auto-client-src spec))
        bundle         (build-browser-bundle client-src)
        wasm-bytes     (read-text-safe "priv/assets/enchant-browser.wasm")
        abi-js         (read-text-safe "packages/ui/src/ui/render/wasm_abi.js")
        def-ts         (make-tenant-state spec base-topic "default")
        app-ref        (atom nil)
        ;; Authoritative stackless M:N actor owning per-tenant bitemporal images + DBSP!
        hub-pid
        (actor/start-server
          {:tenants {"default" def-ts} :lenses lenses :intents intents-by-str}
          {:call (fn [req st]
                   (let [op (first req)]
                     (cond
                       (= op :tenant-topic)
                       (let [tk      (norm-tenant-key (second req))
                             [st1 t] (ensure-tenant st spec base-topic tk)]
                         [(:topic t) st1])

                       (= op :transact)
                       (let [datoms  (nth req 1)
                             tk      (norm-tenant-key (if (> (count req) 2) (nth req 2) "default"))
                             [st1 t] (ensure-tenant st spec base-topic tk)
                             prev-w  (img/current-world (:image t))
                             chk     (validate-datoms-against-lenses (:lenses st1) prev-w datoms)]
                         (if (not (:ok chk))
                           [{:ok false :why (:why chk)} st1]
                           (let [txr (img/transact (:image t) datoms)
                                 v2  (projection/step-dbsp-datoms (:view t) prev-w datoms dattr depfx)
                                 bin (ec.data.bytes/term-encode {:op :sync-delta
                                                            :tx (:tx-id txr)
                                                            :datoms datoms})]
                             (ec.pubsub/broadcast (:topic t) [:ui.render/broadcast bin])
                             [{:ok true :tx (:tx-id txr) :totals (:group-totals v2)}
                              (assoc-in st1 [:tenants tk] (assoc t :image (:image txr) :view v2))])))

                       (= op :client-sync)
                       (let [since   (or (nth req 1) 0)
                             datoms  (or (nth req 2) [])
                             sender  (nth req 3)
                             tk      (norm-tenant-key (if (> (count req) 4) (nth req 4) "default"))
                             [st1 t] (ensure-tenant st spec base-topic tk)
                             prev-w  (img/current-world (:image t))
                             chk     (if (and (:intents-only? spec) (not (empty? datoms)))
                                       {:ok false :why "use-named-intents"}
                                       (validate-datoms-against-lenses (:lenses st1) prev-w datoms))]
                         (if (not (:ok chk))
                           [{:ok false :why (:why chk)} st1]
                           (let [missing (img/deltas-since (:image t) since)
                                 t2      (if (empty? datoms)
                                           t
                                           (let [txr (img/transact (:image t) datoms)
                                                 v2  (projection/step-dbsp-datoms (:view t) prev-w datoms dattr depfx)
                                                 bct (ec.data.bytes/term-encode {:op :sync-delta
                                                                            :tx (:tx-id txr)
                                                                            :datoms datoms})]
                                             (ec.pubsub/broadcast (:topic t) [:ui.render/broadcast-except sender bct])
                                             (when on-cmd
                                               (doseq [d datoms]
                                                 (when (and (= (first d) :add) (= (nth d 1) :cmd/req))
                                                   (let [cmd-val (nth d 3)]
                                                     (ec.runtime.process/spawn-fiber
                                                       (fn []
                                                         (try
                                                           (when-let [a @app-ref] (on-cmd a cmd-val))
                                                           (catch e
                                                             (println "[ui.render] on-cmd error:" e)))))))))
                                             (assoc t :image (:image txr) :view v2)))
                                 new-tx  (img/latest-tx (:image t2))
                                 reply   (ec.data.bytes/term-encode {:op     :sync-delta
                                                                :tx     new-tx
                                                                :ack?   true
                                                                :datoms missing})]
                             [{:ok true :tx new-tx :reply-bin reply}
                              (assoc-in st1 [:tenants tk] t2)])))

                       (= op :intent)
                       (let [iname   (nth req 1)
                             payload (nth req 2)
                             me      (nth req 3)
                             tk      (norm-tenant-key (nth req 4))
                             [st1 t] (ensure-tenant st spec base-topic tk)
                             ifn     (lookup-intent (:intents st1) iname)]
                         (if (nil? ifn)
                           [{:ok false :why (str "unknown-intent:" iname)} st1]
                           (let [prev-w (img/current-world (:image t))
                                 res    (try (ifn prev-w payload me)
                                             (catch e {:ok false :why (str e)}))]
                             (if (not (:ok res))
                               [{:ok false :why (or (:why res) "intent-denied")} st1]
                               (let [datoms (vec (or (:datoms res) []))
                                     chk    (validate-datoms-against-lenses (:lenses st1) prev-w datoms)]
                                 (if (not (:ok chk))
                                   [{:ok false :why (:why chk)} st1]
                                   (let [t2     (if (empty? datoms)
                                                  t
                                                  (let [txr (img/transact (:image t) datoms)
                                                        v2  (projection/step-dbsp-datoms (:view t) prev-w datoms dattr depfx)
                                                        bct (ec.data.bytes/term-encode {:op :sync-delta
                                                                                   :tx (:tx-id txr)
                                                                                   :datoms datoms})]
                                                    (ec.pubsub/broadcast (:topic t) [:ui.render/broadcast bct])
                                                    (assoc t :image (:image txr) :view v2)))
                                         new-tx (img/latest-tx (:image t2))]
                                     (when (and on-cmd (:cmd res))
                                       (let [cv (:cmd res)]
                                         (ec.runtime.process/spawn-fiber
                                           (fn []
                                             (try
                                               (when-let [a @app-ref] (on-cmd a cv))
                                               (catch e (println "[ui.render] intent cmd error:" e)))))))
                                     [{:ok true :tx new-tx}
                                      (assoc-in st1 [:tenants tk] t2)])))))))

                       (= op :init-sync)
                       (let [tk      (norm-tenant-key (if (> (count req) 1) (nth req 1) "default"))
                             [st1 t] (ensure-tenant st spec base-topic tk)
                             im      (:image t)
                             tx      (img/latest-tx im)
                             ds      (img/deltas-since im 0)
                             bin     (ec.data.bytes/term-encode {:op     :sync-delta
                                                            :tx     tx
                                                            :init?  true
                                                            :datoms ds})]
                         [{:ok true :tx tx :reply-bin bin} st1])

                       (= op :snapshot)
                       (let [tk      (norm-tenant-key (if (> (count req) 1) (nth req 1) "default"))
                             [st1 t] (ensure-tenant st spec base-topic tk)
                             im      (:image t)
                             tx      (img/latest-tx im)]
                         [{:tx        tx
                           :latest-tx tx
                           :world     (img/current-world im)
                           :totals    (:group-totals (:view t))
                           :counts    (:group-counts (:view t))
                           :locals    {}
                           :connected? true
                           :pending   0}
                          st1])

                       (= op :as-of)
                       (let [tx      (nth req 1)
                             tk      (norm-tenant-key (if (> (count req) 2) (nth req 2) "default"))
                             [st1 t] (ensure-tenant st spec base-topic tk)]
                         [{:tx tx :world (img/as-of (:image t) tx)} st1])

                       (= op :close-store)
                       (do
                         (doseq [pair (vec (:tenants st))]
                           (img/close-image! (:image (second pair))))
                         [:closed st])

                       :else [{:error :unknown-op} st])))})
        resolve-tenant
        (fn [conn me query-map]
          (let [qt (get query-map "tenant")]
            (cond
              tenant-fn (norm-tenant-key (tenant-fn conn me))
              (and (string? qt) (not= qt "")) qt
              :else "default")))
        core-handler
        (fn [conn]
          (let [m      (:method conn)
                raw-p  (or (:path conn) "/")
                qs     (or (:query-string conn) "")
                full-u (if (and (string? qs) (not= qs "") (not (ec.str/contains? raw-p "?")))
                         (str raw-p "?" qs)
                         raw-p)
                parsed (router/parse-url full-u)
                p      (:path parsed)
                me     (if principal-fn (principal-fn conn) :local)
                tk     (resolve-tenant conn me (:query parsed))]
            (or
              (when assets-fn (assets-fn conn p))
              (when http-fn   (http-fn conn p))
              (cond
                (and (= m "HEAD") (= p "/"))
                {:status 200 :headers {"content-type" "text/html; charset=utf-8"} :resp-body ""}

                (and (= m "GET") (= p "/__ec/enchant-browser.wasm"))
                {:status    200
                 :headers   {"content-type" "application/wasm"}
                 :resp-body wasm-bytes}

                (and (= m "GET") (= p "/__ec/wasm_abi.js"))
                {:status    200
                 :headers   {"content-type" "application/javascript; charset=utf-8"}
                 :resp-body abi-js}

                (and (= m "GET") (= p "/__ec/app.ec"))
                {:status    200
                 :headers   {"content-type" "text/plain; charset=utf-8"}
                 :resp-body bundle}

                (and oracle? (= m "GET") (= p "/__ec/oracle"))
                (let [snap  (actor/call hub-pid [:snapshot tk] 2000)
                      rm    (if (empty? routes)
                              {:view view-fn :params {} :path home :query {}}
                              (router/match-route routes home view-fn))
                      tree  ((:view rm) (assoc snap :me me :path (:path rm) :params (:params rm) :query (:query rm)))
                      audit (oracle/audit-hiccup tree)]
                  {:status    200
                   :headers   {"content-type" "application/json; charset=utf-8"}
                   :resp-body (ec.data.codec.json/encode audit)})

                (= p "/__ec/ws")
                (let [ttopic (actor/call hub-pid [:tenant-topic tk] 2000)]
                  (ec.ws/upgrade
                    conn
                    {:init
                     (fn [_]
                       (let [me-pid (ec.runtime.process/self)
                             _      (ec.pubsub/subscribe ttopic me-pid)
                             res    (actor/call hub-pid [:init-sync tk] 2000)]
                         (if (:ok res)
                           [:push :binary (:reply-bin res) {:pid me-pid :tenant tk :topic ttopic :me me}]
                           {:pid me-pid :tenant tk :topic ttopic :me me})))
                     :handle-in
                     (fn [[payload kind] ws-st]
                       (if (= kind :binary)
                         (let [msg (ec.data.bytes/term-decode payload)
                               mop (:op msg)]
                           (cond
                             (= mop :client-sync)
                             (let [res (actor/call hub-pid
                                                   [:client-sync (:since-tx msg) (:datoms msg)
                                                    (:pid ws-st) (:tenant ws-st)]
                                                   2000)]
                               (if (:ok res)
                                 [:push :binary (:reply-bin res) ws-st]
                                 [:push :binary
                                  (ec.data.bytes/term-encode {:op :denied :why (:why res)})
                                  ws-st]))

                             ;; Stateless, connection-local replies never enter sync or pubsub.
                             (and (= mop :query) (get (:queries spec) (:name msg)))
                             (let [ask (get (:queries spec) (:name msg))
                                   reply (try (ask (:payload msg) (:me ws-st) (:tenant ws-st))
                                              (catch _ {:error :query-failed}))]
                               [:push :binary (ec.data.bytes/term-encode
                                 {:op :answer :name (:name msg) :payload reply}) ws-st])

                             (= mop :intent)
                             (let [res (actor/call hub-pid
                                                   [:intent (:name msg) (:payload msg)
                                                    (:me ws-st) (:tenant ws-st)]
                                                   2000)]
                               (if (:ok res)
                                 [:ok ws-st]
                                 [:push :binary
                                  (ec.data.bytes/term-encode {:op :denied :why (:why res)})
                                  ws-st]))

                             :else [:ok ws-st]))
                         [:ok ws-st]))
                     :handle-info
                     (fn [msg ws-st]
                       (if (vector? msg)
                         (let [tag (first msg)]
                           (cond
                             (= tag :ui.render/broadcast)
                             [:push :binary (second msg) ws-st]

                             (and (= tag :ui.render/broadcast-except)
                                  (not= (second msg) (:pid ws-st)))
                             [:push :binary (nth msg 2) ws-st]

                             :else [:ok ws-st]))
                         [:ok ws-st]))
                     :terminate
                     (fn [_ ws-st]
                       (ec.pubsub/unsubscribe (:topic ws-st) (:pid ws-st))
                       :ok)}))

                ;; SSR route match (supports single `/` view OR multi-route `:routes`)
                (and (= m "GET")
                     (or (= p "/")
                         (and (not (empty? routes))
                              (some? (reduce (fn [hit pair]
                                               (or hit (router/match-pattern (first pair) p)))
                                             nil
                                             routes)))))
                (let [eff-u (if (and (= p "/") (not= home "/") (not (empty? routes))) home full-u)
                      rm    (if (empty? routes)
                              {:view view-fn :params {} :path p :query (:query parsed)}
                              (router/match-route routes eff-u view-fn))
                      snap  (actor/call hub-pid [:snapshot tk] 2000)
                      ctx      (assoc snap :me me :path (:path rm) :params (:params rm) :query (:query rm))
                      html     (ec.html/render ((:view rm) ctx))
                      page-css (if (fn? style-css) (style-css ctx) style-css)]
                  {:status    200
                   :headers   {"content-type" "text/html; charset=utf-8"}
                   :resp-body (render-wasm-document title page-css html
                                                    {:tenant tk :shell shell-fn})})

                :else
                {:status 404 :resp-body "not found"}))))
        handler (if around-fn (fn [conn] (around-fn core-handler conn)) core-handler)
        srv     (ec.http/serve! host port handler)]
    (let [app-map {:server  srv
                   :hub     hub-pid
                   :topic   base-topic
                   :port    (:port srv)
                   :reactor (:reactor srv)
                   :url     (str "http://" host ":" (:port srv))}]
      (reset! app-ref app-map)
      app-map)))

(defn transact!
  "Authoritatively commit `datoms` on the server (optionally for `tenant`) and
   push O(|Delta|) binary ETF frames immediately to every connected WASM tab!"
  ([app datoms]
   (actor/call (:hub app) [:transact datoms "default"] 2000))
  ([app datoms tenant]
   (actor/call (:hub app) [:transact datoms tenant] 2000)))

(defn snapshot
  "Read the current server snapshot (O(1) world + DBSP materialized totals)."
  ([app]
   (actor/call (:hub app) [:snapshot "default"] 2000))
  ([app tenant]
   (actor/call (:hub app) [:snapshot tenant] 2000)))

(defn as-of
  "Time-travel query against the server's bitemporal `ec.data.history`."
  ([app tx-id]
   (actor/call (:hub app) [:as-of tx-id "default"] 2000))
  ([app tx-id tenant]
   (actor/call (:hub app) [:as-of tx-id tenant] 2000)))

(defn stop!
  "Gracefully shut down HTTP/WS server, checkpoint `ec.data.store`, and stop hub actor."
  [app]
  (ec.http/stop! (:id (:server app)))
  (actor/call (:hub app) [:close-store] 2000)
  (actor/stop! (:hub app))
  :stopped)

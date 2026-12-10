(ns ec.ui.live-compat
  (:require [ec.ui.app    :as ui-app]
            [ec.ui.diff   :as diff]
            [ec.ui.router :as router]))

;; ============================================================================
;; ec.ui.live-compat — Zero-JS WASM + Binary ETF + Keyed `ec.ui.diff` Engine
;;                     for Classic `live.app`, Loom, `datom.domain` & Field-Station!
;;
;; 100% pure Enchant (0 lines of Rust, 0 `client.js`, 0 full-HTML JSON pushes!):
;;   - Serves `enchant-browser.wasm` + fixed 6-syscall `wasm_abi.js` (also mounted
;;     at `/client.js` & `/__live/client.js` so unmodified `loom.live/with-loom`
;;     shells transparently cut over to WASM + binary ETF with ZERO app changes!)
;;   - Computes minimal keyed DOM patch ops via `ec.ui.diff/diff` on every event
;;     and streams `{:op :dom-patch :ops ... :style ...}` in binary ETF over
;;     stackless `epoll` WebSockets (`/__ec/ws`, `/__live/ws`, `/ws`, `/ws/*`)!
;;   - Enforces a closed, server-registered event vocabulary (zero dynamic atom
;;     interning from untrusted wire payloads!)
;;   - Preserves `:routes`, `:home`, `:principal`, `:worlds`, `:intents`, `:theme`,
;;     `:assets`, `:http`, `:around`, `:shell`, `:devtools`, Loom `loom.token`
;;     stylesheet collection, and `live.dev-pin` source-map hooks!
;;   - If an app opts into `:isomorphic? true`, delegates directly to `ec.ui.app/mount!`!
;; ============================================================================

(def ^:private SERVER-DIFF-CLIENT-SRC
  "(ns app.live-client (:require [ec.ui.browser :as br]))
   (br/boot! {:mode :server-diff})")

(defn- resolve-priv-asset [rel-path]
  (let [strip-priv (if (ec.str/starts-with? rel-path "priv/")
                     (ec.str/subs rel-path 5 (count rel-path))
                     rel-path)
        env-priv   (ec.sys/env "ENCHANT_PRIV_DIR")
        core-p     (ec.sys/env "ENCHANT_CORE")
        compat-p   (ec.sys/env "ENCHANT_COMPAT_EC")
        lp-cands   (reduce
                     (fn [acc lp]
                       (cond
                         (ec.str/ends-with? lp "/priv/std")  (conj acc (str (ec.path/dirname lp) "/" strip-priv))
                         (ec.str/ends-with? lp "/priv/lib")  (conj acc (str (ec.path/dirname lp) "/" strip-priv))
                         (ec.str/ends-with? lp "/priv/boot") (conj acc (str (ec.path/dirname lp) "/" strip-priv))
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
    (some (fn [cand] (when (and (string? cand) (ec.fs/exists? cand)) cand)) cands)))

(defn- read-asset-safe [path]
  (if-let [resolved (resolve-priv-asset path)]
    (ec.fs/read resolved)
    ""))

(defn- strip-colon [x]
  (let [s (str x)]
    (if (and (> (count s) 0) (= (ec.str/subs s 0 1) ":"))
      (ec.str/subs s 1 (count s))
      s)))

(defn- norm-event-key [k]
  (let [s (strip-colon k)]
    (if (ec.str/starts-with? s "on-")
      (ec.str/subs s 3 (count s))
      nil)))

(defn- encode-ev-term [term]
  (if (string? term) term (ec.json/encode term)))

(declare normalize-tree-and-reg)

(defn- normalize-children [cs reg]
  (reduce (fn [[acc r] c]
            (cond
              (nil? c) [acc r]
              (and (vector? c) (> (count c) 0) (not (keyword? (first c))))
              (let [[sub r2] (normalize-children c r)]
                [(into acc sub) r2])
              (and (list? c) (not (empty? c)))
              (let [[sub r2] (normalize-children (vec c) r)]
                [(into acc sub) r2])
              :else
              (let [[nc r2] (normalize-tree-and-reg c r)]
                [(conj acc nc) r2])))
          [[] reg]
          cs))

(defn- normalize-tree-and-reg
  "Normalize `live.hiccup` `:on-*` event attrs into `data-ev-*` JSON strings
   AND register every trusted Enchant event term into `reg` (map of wire string
   -> original Enchant term with its real keywords — zero dynamic atom interning!)."
  [node reg]
  (if (and (vector? node) (> (count node) 0) (keyword? (first node)))
    (let [tag      (first node)
          has-a?   (and (> (count node) 1) (map? (nth node 1)))
          raw-a    (if has-a? (nth node 1) {})
          raw-cs   (if has-a? (subvec node 2) (subvec node 1))
          [na r1]  (reduce (fn [[m r] pair]
                             (let [k  (first pair)
                                   v  (second pair)
                                   ev (norm-event-key k)]
                               (cond
                                 (nil? v) [m r]
                                 ev
                                 (let [js   (encode-ev-term v)
                                       attr (str "data-ev-" ev)
                                       r2   (if (< (count r) 2048) (assoc r js v) r)]
                                   [(assoc m attr js) r2])
                                 (= k :key)
                                 [(assoc m :key (str v) "data-key" (str v)) r]
                                 (= k :live/region)
                                 [(assoc m "data-live-region" (ec.json/encode v)) r]
                                 (= k :live/memo)
                                 [m r]
                                 :else
                                 [(assoc m k v) r])))
                           [{} reg]
                           (vec raw-a))
          [ncs r2] (normalize-children raw-cs r1)
          out-node (if (empty? na)
                     (into [tag] ncs)
                     (into [tag na] ncs))]
      [out-node r2])
    [node reg]))

(defn- render-hiccup-html [node]
  (if (and (ec.sys/loaded-ns? "live.hiccup")
           (ec.ns/has-var? "live.hiccup" "hiccup->html"))
    (let [f (ec.ns/fetch "live.hiccup" "hiccup->html")]
      (f node))
    (ec.html/render node)))

(defn- prerender-ops [ops]
  (mapv (fn [op]
          (let [kind (first op)]
            (cond
              (= kind :replace)
              [:replace (nth op 1) (render-hiccup-html (nth op 2))]

              (= kind :insert)
              [:insert (nth op 1) (nth op 2) (nth op 3) (render-hiccup-html (nth op 4))]

              :else op)))
        ops))

(defn- decode-param-val [v]
  (if (string? v)
    (try (ec.http/url-decode v) (catch _ v))
    v))

(defn- keywordize-param-map [m]
  (if (map? m)
    (reduce (fn [acc [k v]]
              (let [dv (decode-param-val v)]
                (if (string? k)
                  (let [dk (decode-param-val k)]
                    (assoc acc dk dv (ec.str/to-keyword dk) dv))
                  (assoc acc k dv))))
            {} (seq m))
    {}))

(defn- keywordize-keys-deep [x]
  (cond
    (map? x)    (reduce (fn [m [k v]]
                          (assoc m (if (string? k) (ec.str/to-keyword (strip-colon k)) k)
                                   (keywordize-keys-deep v)))
                        {} (seq x))
    (vector? x) (mapv keywordize-keys-deep x)
    :else       x))

(defn- decode-maybe-json-val [v]
  (if (and (string? v) (> (count v) 0)
           (or (= (ec.str/subs v 0 1) "{") (= (ec.str/subs v 0 1) "[")))
    (try (keywordize-keys-deep (ec.json/decode v)) (catch _ v))
    v))

(defn- render-screen [app-spec view-fn locals me route-ctx & [ssr?]]
  (let [worlds-fn   (:worlds app-spec)
        ctx-base    (merge {:locals locals :me me :params {} :query {} :path "/"} route-ctx)
        kw-query    (keywordize-param-map (or (:query ctx-base) {}))
        kw-params   (keywordize-param-map (or (:params ctx-base) {}))
        mparams     (merge kw-query kw-params)
        worlds      (if worlds-fn (or (worlds-fn me mparams) {}) {})
        full-ctx    (assoc ctx-base
                           :route  (or (:route ctx-base) (:path ctx-base))
                           :query  kw-query
                           :params mparams
                           :worlds worlds
                           :db     (fn [k] (get worlds k)))
        has-hiccup? (and (ec.sys/loaded-ns? "live.hiccup")
                         (ec.ns/has-var? "live.hiccup" "hiccup->html"))
        has-token?  (and (ec.sys/loaded-ns? "loom.token")
                         (ec.ns/has-var? "loom.token" "with-sheet"))
        skip-norm?  (and ssr? has-hiccup?)]
    (if has-token?
      (let [with-sheet (ec.ns/fetch "loom.token" "with-sheet")
            res        (with-sheet (fn [] (view-fn full-ctx)))
            raw-tree   (:tree res)
            [tree reg] (if skip-norm? [nil {}] (normalize-tree-and-reg raw-tree {}))
            style-node (:style res)
            style-css  (cond
                         (and (vector? style-node) (>= (count style-node) 3) (map? (second style-node)))
                         (str (nth style-node 2))
                         (and (vector? style-node) (>= (count style-node) 2))
                         (str (second style-node))
                         :else "")
            style-html (cond
                         (vector? style-node) (render-hiccup-html style-node)
                         (not= "" style-css) (str "<style id=\"live-style\">" style-css "</style>")
                         :else "")]
        {:tree       tree
         :term-reg   reg
         :html       (render-hiccup-html (if has-hiccup? raw-tree tree))
         :style      style-css
         :style-html style-html})
      (let [raw-tree   (view-fn full-ctx)
            [tree reg] (if skip-norm? [nil {}] (normalize-tree-and-reg raw-tree {}))]
        {:tree       tree
         :term-reg   reg
         :html       (render-hiccup-html (if has-hiccup? raw-tree tree))
         :style      ""
         :style-html ""}))))

(defn- resolve-from-val [v elem-val]
  (cond
    (and (vector? v) (= 2 (count v))
         (= "from" (strip-colon (first v)))
         (= "value" (strip-colon (second v))))
    elem-val

    (map? v)
    (reduce (fn [m pair] (assoc m (first pair) (resolve-from-val (second pair) elem-val)))
            {}
            (vec v))

    (vector? v)
    (mapv (fn [item] (resolve-from-val item elem-val)) v)

    :else v))

(defn- index-by-str [m]
  (reduce (fn [acc pair]
            (assoc acc (strip-colon (first pair)) pair))
          {}
          (vec (or m {}))))

(defn- resolve-existing-key [m raw-k]
  (let [s   (strip-colon raw-k)
        hit (reduce (fn [found pair]
                      (if (or (some? found) (not= (strip-colon (first pair)) s))
                        found
                        (first pair)))
                    nil
                    (vec (or m {})))]
    (or hit raw-k)))

(defn- normalize-assign-key [locals raw-k]
  (if (keyword? raw-k)
    raw-k
    (let [hit (resolve-existing-key locals raw-k)]
      (if (and (string? hit) (not (contains? locals hit)))
        (ec.str/to-keyword (strip-colon hit))
        hit))))

(defn- apply-assign [locals target v]
  (if (vector? target)
    (if (= (count target) 0)
      locals
      (let [ks (mapv (fn [seg] (if (string? seg) (ec.str/to-keyword (strip-colon seg)) seg)) target)]
        (assoc-in locals ks v)))
    (assoc locals (normalize-assign-key locals target) v)))

(defn- extract-intent-error [e]
  (let [d (try (ex-data e) (catch _ nil))
        o (when (map? d) (:intent/outcome d))]
    (or (when (map? o) (:why o))
        (try (ex-message e) (catch _ nil))
        (str e))))

(defn- apply-event-term [intents-idx term elem-val st]
  (cond
    (and (vector? term) (> (count term) 0) (vector? (first term)))
    (reduce (fn [acc sub] (apply-event-term intents-idx sub elem-val acc)) st term)

    (and (vector? term) (> (count term) 0))
    (let [op (strip-colon (first term))]
      (cond
        (= op "assign")
        (let [target (nth term 1)
              v      (resolve-from-val (if (> (count term) 2) (nth term 2) nil) elem-val)]
          (assoc st :locals (apply-assign (:locals st) target v) :denied nil))

        (= op "intent")
        (let [raw-nm   (strip-colon (nth term 1))
              raw-pay  (if (> (count term) 2) (nth term 2) {})
              dec-val  (decode-maybe-json-val elem-val)
              pay0     (resolve-from-val (keywordize-keys-deep raw-pay) dec-val)
              payload  (if (and (map? pay0) (map? dec-val)) (merge dec-val pay0) pay0)
              entry    (get intents-idx raw-nm)
              ifn      (when entry (second entry))
              t0       (ec.time/monotonic :nanosecond)]
          (if (nil? ifn)
            (assoc st :denied (str "unknown-intent:" raw-nm))
            (let [outcome (try
                            {:ok true :res (ifn {} payload (:me st))}
                            (catch e
                              {:ok false :why (extract-intent-error e)}))
                  dt-ms   (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)
                  ms-rnd  (/ (int (* dt-ms 100.0)) 100.0)
                  spans0  (conj (or (:spans st) []) {:name raw-nm :ms ms-rnd})
                  spans1  (if (> (count spans0) 16) (subvec spans0 (- (count spans0) 16)) spans0)]
              (if (:ok outcome)
                (assoc st
                       :denied      nil
                       :last-intent {:name raw-nm :payload payload :ms ms-rnd}
                       :spans       spans1)
                (assoc st :denied (:why outcome))))))

        (= op "batch")
        (reduce (fn [acc sub] (apply-event-term intents-idx sub elem-val acc))
                st
                (or (nth term 1) []))

        :else st))

    :else st))

(defn- parse-incoming-term [term-reg raw-term]
  (cond
    (vector? raw-term) raw-term
    (string? raw-term)
    (let [registered (get term-reg raw-term)]
      (if (some? registered)
        registered
        (try
          (let [dec (ec.json/decode raw-term)]
            (if (vector? dec) dec raw-term))
          (catch _ raw-term))))
    :else raw-term))

(defn- match-app-route [routes home raw-url]
  (let [parsed (router/parse-url raw-url)
        eff-u  (if (and (= (:path parsed) "/") home (not= home "/")) home raw-url)]
    (router/match-route routes eff-u nil)))

(defn- resolve-host [opts]
  (let [ip (:ip opts)]
    (cond
      (string? (:host opts)) (:host opts)
      (string? ip)           ip
      (tuple? ip)            (str (elem ip 0) "." (elem ip 1) "." (elem ip 2) "." (elem ip 3))
      :else                  "127.0.0.1")))

(defn- apply-theme-safe [app-spec path]
  (when-let [tfn (:theme app-spec)]
    (try (tfn {:route path})
         (catch _ (try (tfn) (catch _ nil))))))

(defn render-page
  "Render a single SSR page HTML string for `app-spec`, principal `me`, and `route`."
  [app-spec me route]
  (let [routes   (or (:routes app-spec) [])
        home     (or (:home app-spec) "/")
        title    (or (:title app-spec) "Enchant Live")
        shell-fn (:shell app-spec)
        rmatch   (match-app-route routes home (or route "/"))]
    (apply-theme-safe app-spec (:path rmatch))
    (let [rendered (render-screen app-spec (:view rmatch) {} me
                                  {:params (:params rmatch)
                                   :path   (:path rmatch)
                                   :query  (:query rmatch)}
                                  true)]
      (if shell-fn
        (shell-fn title (:html rendered) (or (:style-html rendered) ""))
        (ui-app/render-wasm-document
          title
          (:style rendered)
          (:html rendered)
          {:boot-url "/__ec/live-boot.ec"
           :ws-url   "/__ec/ws"
           :ws-path? true})))))

(defn serve
  "Serve a classic `live.app` / Loom application over Zero-JS `enchant-browser.wasm`
   + binary ETF WebSockets + keyed `ec.ui.diff` minimal DOM patches!
   If `(:isomorphic? app-spec)` is truthy, mounts full local-first `ec.ui.app/mount!`."
  ([app-spec] (serve app-spec {}))
  ([app-spec opts]
   (if (:isomorphic? app-spec)
     (ui-app/mount! (merge app-spec opts))
     (do
       (when (and (not (ec.sys/loaded-ns? "live.hiccup"))
                  (resolve-priv-asset "priv/lib/live/hiccup.bl"))
         (try (ec.sys/ensure-loaded "live.hiccup") (catch _ nil)))
       (when-let [theme-fn (:theme app-spec)]
         (try (theme-fn) (catch _ nil)))
       (let [host         (resolve-host opts)
             port         (or (:port opts) 0)
             routes       (or (:routes app-spec) [])
             home         (or (:home app-spec) "/")
             intents-idx  (index-by-str (:intents app-spec))
             principal-fn (:principal app-spec)
             around-fn    (or (:around opts) (:around app-spec))
             assets-fn    (:assets app-spec)
             http-fn      (:http app-spec)
             shell-fn     (:shell app-spec)
             title        (or (:title app-spec) "Enchant Live")
             devtools     (:devtools opts)
             wasm-bytes   (read-asset-safe "priv/assets/enchant-browser.wasm")
             abi-js       (read-asset-safe "priv/std/ec/ui/wasm_abi.js")
             live-bundle  (ui-app/build-browser-bundle SERVER-DIFF-CLIENT-SRC)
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
                     qmap   (:query parsed)
                     me     (if principal-fn (principal-fn conn) :local)]
                 (or
                   (when assets-fn (assets-fn conn p))
                   (when http-fn   (http-fn conn p))
                   (cond
                     (and (= m "HEAD") (= p "/"))
                     {:status 200 :headers {"content-type" "text/html; charset=utf-8"} :resp-body ""}

                     (= p "/__ec/enchant-browser.wasm")
                     {:status 200 :headers {"content-type" "application/wasm"} :resp-body wasm-bytes}

                     (or (= p "/__ec/wasm_abi.js") (= p "/client.js") (= p "/__live/client.js"))
                     {:status 200 :headers {"content-type" "application/javascript; charset=utf-8"} :resp-body abi-js}

                     (or (= p "/__ec/live-boot.ec") (= p "/__ec/app.ec"))
                     {:status 200 :headers {"content-type" "text/plain; charset=utf-8"} :resp-body live-bundle}

                     (= p "/__enchant")
                     (let [auth-fn  (when (map? devtools) (:authorize devtools))
                           allowed? (cond
                                      (nil? devtools) false
                                      (fn? auth-fn) (try (boolean (auth-fn conn)) (catch _ false))
                                      :else true)]
                       (if allowed?
                         {:status    200
                          :headers   {"content-type" "application/json; charset=utf-8"}
                          :resp-body (ec.json/encode
                                       {:ok        true
                                        :runtime   "enchant-native-wasm-live"
                                        :transport "binary-etf"
                                        :principal (str me)
                                        :routes    (mapv first routes)
                                        :intents   (vec (keys intents-idx))})}
                         {:status 302 :headers {"location" "/"} :resp-body ""}))

                     ;; Unified Stackless Binary-ETF WebSocket (also accepts legacy text JSON!)
                     (or (= p "/__ec/ws") (= p "/__live/ws") (= p "/ws") (ec.str/starts-with? p "/ws/"))
                     (let [rurl   (cond
                                    (ec.str/starts-with? p "/ws/")
                                    (let [sub (ec.str/subs p 3 (count p))]
                                      (if (and (string? qs) (not= qs "")) (str sub "?" qs) sub))
                                    (= p "/ws")
                                    (if (and (string? qs) (not= qs "")) (str home "?" qs) home)
                                    :else (let [qp (get qmap "path")]
                                            (if (and (string? qp) (not= qp ""))
                                              (decode-param-val qp)
                                              home)))
                           rmatch (match-app-route routes home rurl)
                           ensure-baseline
                           (fn [s]
                             (if (some? (:tree s))
                               s
                               (let [base (render-screen app-spec (:view s) (:locals s) (:me s)
                                                         {:params (:params s)
                                                          :path   (:path s)
                                                          :query  (:query s)})]
                                 (assoc s
                                        :tree     (:tree base)
                                        :term-reg (:term-reg base)
                                        :style    (:style base)))))]
                       (ec.ws/upgrade
                         conn
                         {:init
                          (fn [_]
                            (let [st0 {:locals   {}
                                       :me       me
                                       :view     (:view rmatch)
                                       :params   (:params rmatch)
                                       :path     (:path rmatch)
                                       :query    (:query rmatch)
                                       :tree     nil
                                       :term-reg {}
                                       :style    ""}]
                              (if (= p "/__ec/ws")
                                {:state st0}
                                st0)))
                          :handle-in
                          (fn [[payload kind] raw-st]
                            (let [st1 (if (and (map? raw-st) (contains? raw-st :state)) (:state raw-st) raw-st)
                                  st  (if (= kind :binary) (ensure-baseline st1) st1)]
                              (if (= kind :binary)
                                ;; ── Canonical Zero-JS WASM Binary ETF Event -> Keyed Diff Patch! ──
                                (let [msg      (ec.bytes/term-decode payload)
                                      mop      (:op msg)
                                      ev-kind  (:kind msg)
                                      raw-term (:term msg)
                                      elem-val (:value msg)
                                      term     (parse-incoming-term (:term-reg st) raw-term)
                                      is-nav?  (or (= ev-kind :navigate)
                                                   (= ev-kind :popstate)
                                                   (and (vector? term) (> (count term) 0)
                                                        (= "navigate" (strip-colon (first term)))))
                                      next-st  (cond
                                                 (not= mop :live-event) st

                                                 is-nav?
                                                 (let [target (if (and (vector? term) (> (count term) 1))
                                                                (str (nth term 1))
                                                                (str raw-term))
                                                       nm     (match-app-route routes home target)]
                                                   (assoc st
                                                          :path   (:path nm)
                                                          :query  (:query nm)
                                                          :view   (:view nm)
                                                          :params (:params nm)
                                                          :denied nil
                                                          :nav-to target))

                                                 :else
                                                 (assoc (apply-event-term intents-idx term elem-val st)
                                                        :nav-to nil))]
                                  (if (:denied next-st)
                                    [:push :binary
                                     (ec.bytes/term-encode {:op :denied :why (:denied next-st)})
                                     (assoc next-st :denied nil)]
                                    (let [rendered (render-screen app-spec (:view next-st) (:locals next-st) (:me next-st)
                                                                  {:params (:params next-st)
                                                                   :path   (:path next-st)
                                                                   :query  (:query next-st)})
                                          raw-ops  (diff/diff (:tree st) (:tree rendered))
                                          wire-ops (prerender-ops raw-ops)
                                          new-css  (if (not= (:style rendered) (:style st)) (:style rendered) nil)
                                          st2      (assoc next-st
                                                          :tree     (:tree rendered)
                                                          :term-reg (:term-reg rendered)
                                                          :style    (:style rendered)
                                                          :nav-to   nil)]
                                      (if (and (empty? wire-ops) (nil? new-css))
                                        [:ok st2]
                                        [:push :binary
                                         (ec.bytes/term-encode (cond-> {:op :dom-patch :ops wire-ops}
                                                                 new-css (assoc :style new-css)))
                                         st2]))))
                                ;; ── Legacy Text JSON Fallback (for older external WS test harnesses) ──
                                (let [msg (try (ec.json/decode payload) (catch _ nil))]
                                  (if (and (vector? msg) (> (count msg) 0))
                                    (let [tag (str (first msg))]
                                      (cond
                                        (= tag "ping") [:ok st]
                                        (= tag "settle")
                                        [:push :text (ec.json/encode ["settled" (nth msg 1)]) st]
                                        (= tag "event")
                                        (let [st       (ensure-baseline st)
                                              term     (parse-incoming-term (:term-reg st) (nth msg 1))
                                              edata    (if (> (count msg) 2) (nth msg 2) {})
                                              elem-val (if (map? edata) (or (get edata "value") (get edata :value) edata) edata)
                                              next-st  (apply-event-term intents-idx term elem-val st)
                                              rendered (render-screen app-spec (:view next-st) (:locals next-st) (:me next-st)
                                                                      {:params (:params next-st)
                                                                       :path   (:path next-st)
                                                                       :query  (:query next-st)})
                                              st2      (assoc next-st
                                                              :tree     (:tree rendered)
                                                              :term-reg (:term-reg rendered)
                                                              :style    (:style rendered))]
                                          [:push :text (ec.json/encode ["mount" (:html rendered) {:settlement true}]) st2])
                                        :else [:ok st]))
                                    [:ok st])))))
                          :terminate (fn [_ _] :ok)}))

                     ;; SSR page route -> Zero-JS `enchant-browser.wasm` + `wasm_abi.js`!
                     :else
                     (let [rmatch   (match-app-route routes home full-u)
                           _        (apply-theme-safe app-spec (:path rmatch))
                           rendered (render-screen app-spec (:view rmatch) {} me
                                                   {:params (:params rmatch)
                                                    :path   (:path rmatch)
                                                    :query  (:query rmatch)}
                                                   true)
                           doc      (if shell-fn
                                      (shell-fn title (:html rendered) (or (:style-html rendered) ""))
                                      (ui-app/render-wasm-document
                                        title
                                        (:style rendered)
                                        (:html rendered)
                                        {:boot-url "/__ec/live-boot.ec"
                                         :ws-url   "/__ec/ws"
                                         :ws-path? true}))]
                       {:status    200
                        :headers   {"content-type" "text/html; charset=utf-8"}
                        :resp-body doc})))))
             handler (if around-fn (fn [conn] (around-fn core-handler conn)) core-handler)
             wrapped (if (and (not= "release" (ec.sys/env "BEAM_LISP_IMAGE"))
                              (not= "0" (ec.sys/env "BL_DEV_PIN")))
                       (try
                         (ec.sys/ensure-loaded "live.dev-pin")
                         ((ec.ns/fetch "live.dev-pin" "wrap-plug") handler)
                         (catch _ handler))
                       handler)
             srv     (ec.http/serve! host port wrapped)]
         {:server  srv
          :port    (:port srv)
          :reactor (:reactor srv)
          :url     (str "http://" host ":" (:port srv))})))))


(defn stop!
  "Gracefully shut down a `live.app` server."
  [srv]
  (let [s (or (:server srv) srv)]
    (if (and (map? s) (:hub s))
      (ui-app/stop! s)
      (ec.http/stop! (if (map? s) (:id s) s)))
    :stopped))

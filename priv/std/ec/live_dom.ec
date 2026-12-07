(ns ec.live-dom
  (:require [ec.actor :as actor]
            [ec.image :as img]
            [ec.live-reactive :as lr]))

;; ============================================================================
;; ec.live-dom — Production Live End-to-End DBSP DOM + Browser Putback Server
;;
;; 100% pure Enchant (0 lines of Rust, 0 JS build toolchain).
;; Mounts a fused `ec.dbsp-graph` + bitemporal `ec.image` + validated
;; `ec.image/putback` lenses onto `ec.http/serve!` (io_uring-backed) and
;; `ec.pubsub/*`, emitting O(|delta|) HTML DOM patches with provenance tags.
;; ============================================================================

(defn render-group-row
  "Render a single minimal DOM row fragment tagged with `data-ec-group`."
  [grp total]
  (str "<tr data-ec-group=\"" (name grp) "\"><td>" (name grp) "</td><td>" total "</td></tr>"))

(defn render-patches-html
  "Translate O(|delta|) DBSP patch frames into minimal HTML row fragments."
  [patches]
  (reduce (fn [acc p]
            (if (= (:op p) :group-sum-patch)
              (str acc (render-group-row (:group p) (:total p)))
              acc))
          ""
          patches))

(defn render-editable-span
  "Render a provenance-tagged editable DOM element bound to a named lens."
  [lens-key current-val]
  (str "<span data-ec-lens=\"" (name lens-key) "\" contenteditable=\"true\">"
       current-val
       "</span>"))

(defn render-page
  "Render full SSR HTML page with provenance-tagged editable lenses,
   materialized DBSP rows, and a zero-dependency browser putback micro-client."
  [title lenses snap]
  (let [rows (reduce (fn [acc pair]
                       (str acc (render-group-row (first pair) (second pair))))
                     ""
                     (vec (:totals snap)))
        world (:world snap)
        edits (reduce (fn [acc pair]
                        (let [lk    (first pair)
                              spec  (second pair)
                              cur   (or (get-in world [(:entity spec) (:attr spec)])
                                        (:default spec))]
                          (str acc (render-editable-span lk cur))))
                      ""
                      (vec lenses))]
    (str "<!doctype html><html><head><meta charset=\"utf-8\"><title>" title "</title></head><body>"
         "<section data-ec-lenses>" edits "</section>"
         "<table><tbody data-ec-rows>" rows "</tbody></table>"
         "<script>document.querySelectorAll('[data-ec-lens]').forEach(el=>el.addEventListener('blur',()=>{"
         "fetch('/putback',{method:'POST',headers:{'content-type':'application/json'},"
         "body:JSON.stringify({lens:el.dataset.ecLens,value:Number(el.textContent)})});}));</script>"
         "</body></html>")))

(defn- decode-allowlisted
  "Look up an incoming JSON string against an explicit finite allowlist map
   (guarantees zero dynamic keyword interning from untrusted wire input)."
  [allowlist raw fallback]
  (or (get allowlist raw) fallback))

(defn mount-app!
  "Mount a live DBSP DOM + browser putback HTTP app.
   `opts` keys:
     :host          (default \"127.0.0.1\")
     :port          (default 0)
     :title         (default \"Enchant Live DOM\")
     :topic         pubsub topic string (default \"live-dom:default\")
     :stages        vector of `ec.dbsp-graph` stage maps
     :group-allow   finite map of wire string -> keyword (e.g. {\"eu\" :eu \"us\" :us})
     :group-default fallback keyword (default :other)
     :lenses        finite map of wire string -> {:key kw :entity eid :attr attr
                                                  :default v :get fn :put fn :valid? fn}"
  [opts]
  (let [host       (or (:host opts) "127.0.0.1")
        port       (or (:port opts) 0)
        title      (or (:title opts) "Enchant Live DOM")
        topic      (or (:topic opts) "live-dom:default")
        stages     (or (:stages opts) [])
        g-allow    (or (:group-allow opts) {})
        g-default  (or (:group-default opts) :other)
        lenses     (or (:lenses opts) {})
        lens-by-kw (reduce (fn [acc pair]
                             (let [spec (second pair)]
                               (assoc acc (:key spec) spec)))
                           {}
                           (vec lenses))
        live       (lr/mount-dbsp! topic stages)
        srv        (ec.http/serve!
                     host
                     port
                     (fn [conn]
                       (let [path   (:path conn)
                             method (:method conn)]
                         (cond
                           (and (= method "GET") (= path "/"))
                           {:status    200
                            :resp-body (render-page title lens-by-kw (lr/snapshot live))}

                           (and (= method "GET") (= path "/snapshot"))
                           (let [snap (lr/snapshot live)]
                             {:status    200
                              :resp-body (ec.json/encode {:tx      (:tx snap)
                                                          :fusions (:fusions snap)
                                                          :totals  (:totals snap)})})

                           (and (= method "POST") (= path "/delta"))
                           (let [body  (ec.json/decode (:body conn))
                                 grp   (decode-allowlisted g-allow (get body "group") g-default)
                                 row   {:id    (get body "id")
                                        :group grp
                                        :amt   (or (get body "amt") 0)
                                        :void? (or (get body "void") false)}
                                 w     (or (get body "weight") 1)
                                 frame (lr/push-delta! live row w)
                                 html  (render-patches-html (:patches frame))]
                             {:status    200
                              :resp-body (ec.json/encode {:tx        (:tx frame)
                                                          :dom_patch html})})

                           (and (= method "POST") (= path "/putback"))
                           (let [body (ec.json/decode (:body conn))
                                 spec (get lenses (get body "lens"))]
                             (if (nil? spec)
                               {:status    400
                                :resp-body (ec.json/encode {:ok false :error "unknown-lens"})}
                               (let [new-v (get body "value")
                                     snap  (lr/snapshot live)
                                     cur   (or (get-in (:world snap) [(:entity spec) (:attr spec)])
                                               (:default spec))
                                     proj  (img/project-editable
                                             {:db/id (:entity spec) (:attr spec) cur}
                                             (:attr spec)
                                             (or (:get spec) identity)
                                             (or (:put spec) identity)
                                             (or (:valid? spec) (fn [_] true)))
                                     res   (lr/apply-putback! live proj new-v)]
                                 (if (= (:op res) :live/putback-committed)
                                   {:status    200
                                    :resp-body (ec.json/encode {:ok    true
                                                                :tx    (:tx res)
                                                                :value new-v})}
                                   {:status    422
                                    :resp-body (ec.json/encode {:ok    false
                                                                :error "invariant-violation"})}))))

                           (and (= method "GET") (ec.str/starts-with? path "/as-of/"))
                           (let [raw-tx (ec.str/subs path 7 (count path))
                                 parsed (ec.str/parse-int raw-tx)
                                 tx-id  (if (and parsed (first parsed)) (first parsed) 0)
                                 w      (lr/as-of live tx-id)]
                             {:status    200
                              :resp-body (ec.json/encode {:tx       tx-id
                                                          :entities (count w)})})

                           :else
                           {:status 404 :resp-body "not found"}))))]
    {:server  srv
     :live    live
     :topic   topic
     :port    (:port srv)
     :reactor (:reactor srv)
     :url     (str "http://" host ":" (:port srv))}))

(defn stop-app!
  "Gracefully shut down both the HTTP server and stackless live DBSP actor."
  [app]
  (ec.http/stop! (:id (:server app)))
  (actor/stop! (:live app))
  :stopped)

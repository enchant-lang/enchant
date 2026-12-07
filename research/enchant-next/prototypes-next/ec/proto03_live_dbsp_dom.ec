(ns research.prototypes-next.proto03-live-dbsp-dom
  (:require [ec.live-reactive :as lr]
            [ec.image :as img]
            [ec.actor :as actor]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 3 Prototype (100% Pure Enchant):
;;   Live End-to-End HTTP + Fused DBSP Minimal HTML DOM Patches +
;;   Bidirectional `ec.image/putback` Lens + Time-Travel `as-of`
;; ============================================================================

(defn render-group-row [grp total]
  (str "<tr data-ec-group=\"" (name grp) "\"><td>" (name grp) "</td><td>" total "</td></tr>"))

(defn render-page [snap]
  (let [rows (reduce (fn [acc pair]
                       (str acc (render-group-row (first pair) (second pair))))
                     ""
                     (vec (:totals snap)))
        tax  (or (get-in (:world snap) [:cfg/tax :bps]) 500)]
    (str "<!doctype html><html><body>"
         "<span data-ec-provenance=\"cfg/tax:bps\" contenteditable=\"true\">" tax "</span>"
         "<table><tbody>" rows "</tbody></table></body></html>")))

(defn render-patches-html [patches]
  (reduce (fn [acc p]
            (if (= (:op p) :group-sum-patch)
              (str acc (render-group-row (:group p) (:total p)))
              acc))
          ""
          patches))

;; 1. Mount fused DBSP + bitemporal image on a stackless M:N fiber
(let [topic "live-dom:sales"
      _     (ec.pubsub/subscribe topic (ec.proc/self))
      live  (lr/mount-dbsp!
              topic
              [{:op :filter    :pred (fn [r] (> (:amt r) 0))}
               {:op :filter    :pred (fn [r] (not (:void? r)))}
               {:op :map       :fn   (fn [r] (assoc r :net (* (:amt r) 10)))}
               {:op :group-sum :group-fn :region :val-fn :net}])
      tax-lens (fn [cur-bps]
                 (img/project-editable
                   {:db/id :cfg/tax :bps cur-bps}
                   :bps
                   (fn [bps] bps)
                   (fn [bps] bps)
                   (fn [bps] (and (int? bps) (>= bps 0) (<= bps 5000)))))
      ;; 2. Spin up REAL HTTP/1.1 server wired to the stackless live DBSP actor!
      srv (ec.http/serve!
            "127.0.0.1" 0
            (fn [conn]
              (let [path   (:path conn)
                    method (:method conn)]
                (cond
                  (and (= method "GET") (= path "/"))
                  {:status 200 :resp-body (render-page (lr/snapshot live))}

                  (and (= method "POST") (= path "/delta"))
                  (let [body  (ec.json/decode (:body conn))
                        row   {:id     (get body "id")
                               :region (or (get {"eu" :eu "us" :us "apac" :apac} (get body "region")) :other)
                               :amt    (get body "amt")
                               :void?  false}
                        w     (or (get body "weight") 1)
                        frame (lr/push-delta! live row w)
                        html  (render-patches-html (:patches frame))]
                    {:status 200
                     :resp-body (ec.json/encode {:tx (:tx frame) :dom_patch html})})

                  (and (= method "POST") (= path "/putback"))
                  (let [body   (ec.json/decode (:body conn))
                        new-v  (get body "bps")
                        snap   (lr/snapshot live)
                        cur    (or (get-in (:world snap) [:cfg/tax :bps]) 500)
                        res    (lr/apply-putback! live (tax-lens cur) new-v)]
                    (if (= (:op res) :live/putback-committed)
                      {:status 200
                       :resp-body (ec.json/encode {:ok true :tx (:tx res) :bps new-v})}
                      {:status 422
                       :resp-body (ec.json/encode {:ok false :error "invariant-violation"})}))

                  (and (= method "GET") (ec.str/starts-with? path "/as-of/"))
                  (let [tx-id (first (ec.str/parse-int (ec.str/subs path 7 (count path))))
                        w     (lr/as-of live tx-id)]
                    {:status 200
                     :resp-body (ec.json/encode {:tx tx-id :has_tax (some? (get w :cfg/tax))})})

                  :else
                  {:status 404 :resp-body "not found"}))))
      base (str "http://127.0.0.1:" (:port srv))]

  ;; 3. Drive real HTTP requests end-to-end!
  (let [t0  (ec.time/monotonic :nanosecond)
        r1  (ec.http/request {:method "POST" :url (str base "/delta")
                              :body (ec.json/encode {:id 1 :region "eu" :amt 140 :weight 1})})
        p1  (ec.json/decode (:body r1))
        ;; Subscriber fiber received live O(|delta|) broadcast simultaneously!
        sub-frame (receive msg msg (after 1000 :timeout))
        ;; Invalid putback (> 5000 bps) rejected with HTTP 422!
        r-bad (ec.http/request {:method "POST" :url (str base "/putback")
                                :body (ec.json/encode {:bps 99999})})
        ;; Valid putback (1250 bps) committed with HTTP 200!
        r-ok  (ec.http/request {:method "POST" :url (str base "/putback")
                                :body (ec.json/encode {:bps 1250})})
        _     (receive msg msg (after 1000 :timeout))
        ;; Full HTML render reflects updated tax + EU row
        r-html (ec.http/request {:method "GET" :url (str base "/")})
        ;; Time-travel as-of tx 1 (before putback!)
        r-t1   (ec.http/request {:method "GET" :url (str base "/as-of/1")})
        t1-obj (ec.json/decode (:body r-t1))
        dt-ms  (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)]
    (wb/assert-eq! "POST /delta HTTP 200" (:status r1) 200)
    (wb/assert-eq! "minimal O(|delta|) DOM patch returned"
                   (get p1 "dom_patch")
                   "<tr data-ec-group=\"eu\"><td>eu</td><td>1400</td></tr>")
    (wb/assert-eq! "live subscriber received DBSP patch" (:op sub-frame) :live/dbsp-patches)
    (wb/assert-eq! "invalid browser putback rejected 422" (:status r-bad) 422)
    (wb/assert-eq! "valid browser putback committed 200" (:status r-ok) 200)
    (wb/assert-eq! "GET / contains updated provenance value 1250"
                   (ec.str/contains? (:body r-html) ">1250</span>") true)
    (wb/assert-eq! "GET /as-of/1 time-travels before putback" (get t1-obj "has_tax") false)
    (println (str "[proto03_live_dbsp_dom] PASS | 5 live HTTP/DBSP/Putback/Time-Travel calls in "
                  dt-ms " ms | minimal DOM patch=" (get p1 "dom_patch"))))

  (ec.http/stop! (:id srv))
  (ec.pubsub/unsubscribe topic (ec.proc/self))
  (actor/stop! live))

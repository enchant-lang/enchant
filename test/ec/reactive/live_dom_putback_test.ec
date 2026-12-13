(ns test.ec.reactive.live-dom-putback-test
  (:require [ui.render.web.reactive :as dom]))

;; ============================================================================
;; Frontier 3 Production Test (100% Pure Enchant — Zero-JS WASM Cutover):
;;   `ui.render.web.reactive/mount-app!` backed by unified `ui.render`:
;;   - Zero inline `<script>fetch('/putback')</script>` (serves `enchant-browser.wasm`!)
;;   - Fused DBSP minimal HTML DOM patches + live pubsub + binary ETF WS
;;   - Validated bidirectional browser putback (`400`/`422`/`200`) + bitemporal `as-of`
;; ============================================================================

(let [topic "live-dom:test-sales"
      _     (ec.pubsub/subscribe topic (ec.runtime.process/self))
      app   (dom/mount!
              {:title         "Sales Live View"
               :topic         topic
               :stages        [{:op :filter    :pred (fn [r] (> (:amt r) 0))}
                               {:op :filter    :pred (fn [r] (not (:void? r)))}
                               {:op :map       :fn   (fn [r] (assoc r :net (* (:amt r) 10)))}
                               {:op :group-sum :group-fn :group :val-fn :net}]
               :group-allow   {"eu" :eu "us" :us "apac" :apac}
               :group-default :other
               :lenses        {"tax-bps" {:key     :tax-bps
                                          :entity  :cfg/tax
                                          :attr    :bps
                                          :default 500
                                          :valid?  (fn [v] (and (int? v) (>= v 0) (<= v 5000)))}}})
      base  (:url app)]
  (try
    ;; 1. Push delta -> minimal O(|delta|) HTML DOM patch + live pubsub broadcast
    (let [r1  (ec.http/request {:method "POST"
                                :url    (str base "/delta")
                                :body   (ec.data.codec.json/encode {:id 1 :group "eu" :amt 140 :weight 1})})
          p1  (ec.data.codec.json/decode (:body r1))
          sub (receive msg msg (after 1000 :timeout))]
      (assert (= (:status r1) 200))
      (assert (= (get p1 "dom_patch")
                 "<tr data-ec-group=\"eu\"><td>eu</td><td>1400</td></tr>"))
      (assert (= (:op sub) :live/dbsp-patches)))

    ;; 2. Unknown lens rejected 400; invalid putback rejected 422; valid putback committed 200
    (let [r-unk (ec.http/request {:method "POST"
                                  :url    (str base "/putback")
                                  :body   (ec.data.codec.json/encode {:lens "nonexistent" :value 10})})
          r-bad (ec.http/request {:method "POST"
                                  :url    (str base "/putback")
                                  :body   (ec.data.codec.json/encode {:lens "tax-bps" :value 99999})})
          r-ok  (ec.http/request {:method "POST"
                                  :url    (str base "/putback")
                                  :body   (ec.data.codec.json/encode {:lens "tax-bps" :value 1250})})
          sub2  (receive msg msg (after 1000 :timeout))]
      (assert (= (:status r-unk) 400))
      (assert (= (:status r-bad) 422))
      (assert (= (:status r-ok) 200))
      (assert (= (:op sub2) :live/putback-committed)))

    ;; 3. Full SSR HTML page reflects live lens value, DBSP rows, and Zero-JS WASM boot!
    (let [r-html (ec.http/request {:method "GET" :url (str base "/")})
          html   (:body r-html)]
      (assert (= (:status r-html) 200))
      (assert (ec.str/contains? html "data-ec-lens=\"tax-bps\""))
      (assert (ec.str/contains? html ">1250</span>"))
      (assert (ec.str/contains? html "data-ec-group=\"eu\""))
      (assert (ec.str/contains? html "<td>1400</td>"))
      (assert (ec.str/contains? html "enchant-browser.wasm"))
      (assert (ec.str/contains? html "/__ec/wasm_abi.js"))
      (assert (not (ec.str/contains? html "fetch('/putback'"))))

    ;; 4. Bitemporal time-travel: tx 1 had only 1 entity (:id 1), tx 2 added :cfg/tax (2 entities)
    (let [t1 (ec.data.codec.json/decode (:body (ec.http/request {:method "GET" :url (str base "/as-of/1")})))
          t2 (ec.data.codec.json/decode (:body (ec.http/request {:method "GET" :url (str base "/as-of/2")})))]
      (assert (= (get t1 "entities") 1))
      (assert (= (get t2 "entities") 2)))

    (println "ALL live_dom_putback_test checks passed (Zero-JS WASM cutover)!" {:reactor (:reactor app)})
    (finally
      (dom/stop! app)
      (ec.pubsub/unsubscribe topic (ec.runtime.process/self)))))

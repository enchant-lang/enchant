(ns api.atomic-feed-test
  (:require [datom :as d] [integrations.sync.keep :as keep] [integrations.sync.console :as console]
            [integrations.providers.google.drive :as drive]
            [integrations.providers.google.fake-drive :as fake]))

(let [source (fake/make {:page-size 1})
      c (d/connect (keep/full-schema))
      feed (drive/feed "test")
      key (fn [id] [:gdrive "test" id])
      mirror {:conn c :feed feed :get (fake/get-fn source)
              :roots (fn [_] [(key "east") (key "west")])}
      title (fn [id] (:file/name (d/entity (d/db c) [:conn/key (key id)])))
      basis #(d/basis-t (d/db c))
      cursor #(keep/cursor (d/db c) feed)]
  (try
    (fake/add! source "east" {:name "East" :folder? true :parent "root"})
    (fake/add! source "a" {:name "Draft" :parent "east" :content "draft"})
    ;; The second root cannot seed. No item or marker from the first leaks.
    (assert (:error (keep/step! mirror)))
    (assert (nil? (title "a")))
    (assert (nil? (cursor)))
    (assert (nil? (d/lookup-ref (d/db c) [:root/seeded (key "east")])))
    (fake/add! source "west" {:name "West" :folder? true :parent "root"})
    (fake/add! source "b" {:name "Notes" :parent "west" :content "notes"})
    (let [before (basis)]
      (assert (= :seeded (:ok (keep/step! mirror))))
      (assert (= (inc before) (basis)))
      (assert (= ["Draft" "Notes"] [(title "a") (title "b")])))
    (let [prior (cursor) before (basis)
          item (fn [name] {:key (key "a") :name name :parents ["east"]})
          first-page {:items [(item "Intermediate")] :next "more"}
          last-page {:items [(item "Final")] :cursor "done"}
          read-page (fn [_ token]
                      (assert (= before (basis)))
                      (assert (= "Draft" (title "a")))
                      {:ok (if (= prior token) first-page last-page)})
          run (assoc-in mirror [:feed :changes] read-page)
          size #(ec.data.bytes/size (ec.data.bytes/term-encode %))]
      ;; A budget that fits just one page, or both pages but no forms.
      (doseq [limit [(size first-page) (+ (size first-page) (size last-page))]]
        (assert (= {:error :step-limit} (keep/step! (assoc run :max-step-bytes limit))))
        (assert (= [before prior "Draft"] [(basis) (cursor) (title "a")])))
      (doseq [check! [(fn [] nil) (fn [] false)
                      #(throw (ex-info "Changed" {:reason :connection-changed}))]]
        (assert (= {:error :connection-changed}
                   (keep/step! (assoc run :check-scope! check!)))))
      (assert (= before (basis)))
      (let [result (keep/step! run)]
        (assert (= [:paged 2 1] [(:ok result) (:pages result) (:items result)]))
        (assert (= [(inc before) "done" "Final"] [(basis) (cursor) (title "a")]))
        (assert (empty? (d/q '[:find ?e :where [?e :file/name "Intermediate"]]
                             (d/history (d/db c)))))))
    (finally (d/close! c))))

;; The caller receives the private diagnostic. A durable failure record
;; must never become a second location for the uncommitted provider page.
(let [c (d/connect (into (keep/full-schema) console/schema))
      failure {:status 503 :headers {"fixture" "private"} :body "private" :reason "private"}
      feed {:provider :fixture :namespace "demo" :start-token (fn [_] {:error failure})}
      mirror {:conn c :feed feed :roots (fn [_] [])}
      key (keep/feed-key feed)
      result #(get (first (console/events (d/db c) key 1)) :sync.event/result)]
  (try
    (assert (= {:error failure} (console/timed-step! c mirror)))
    (assert (= {:error {:status 503}} (result)))
    (assert (= (str {:status 503}) (:error (keep/status (d/db c) feed []))))
    (assert (= {:failed 1 :errors [{:reason :provider-error}]}
               (console/compact {:cursor "private" :items "private" :root "private"
                                 :failed 1 :errors [{:src-key "private" :error "private"}]})))
    (assert (= {:reason :provider-error} (keep/error-summary {:status 9999 :reason :unknown})))
    (finally (d/close! c))))

(let [event {:sync.event/kind :keep :sync.event/at 100 :sync.event/ms 2
             :sync.event/result {:error {:status 503 :body "private"} :cursor "private"}}
      f {:cursor "private" :error "private" :events [event]}]
  (doseq [text [(console/render {:at 110 :feed f :events [event]})
                (console/render-summary {:at 110 :feeds [f]})]]
    (assert (not (includes? text "private")))
    (assert (includes? text "503"))))

;; Disk-backed staging removes the 16 MiB in-memory buffer limit while keeping
;; single-transaction atomic visibility and scope checks.
(let [sdir (str (ec.sys/tmp-dir) "/keep-disk-stage-" (ec.sys/unique-id))
      source (fake/make {:page-size 2})
      c (d/connect (keep/full-schema))
      feed (drive/feed "disk-staged")
      key (fn [id] [:gdrive "disk-staged" id])
      mirror {:conn c :feed feed :get (fake/get-fn source) :staging-dir sdir
              :roots (fn [_] [(key "rootf")])}]
  (try
    (fake/add! source "rootf" {:name "Root" :folder? true :parent "root"})
    (doseq [i (range 6)]
      (fake/add! source (str "f" i) {:name (str "Doc-" i) :parent "rootf" :content "x"}))
    (let [before (d/basis-t (d/db c))
          r (keep/step! mirror)]
      (assert (= :seeded (:ok r)))
      (assert (= 7 (:items r)))
      (assert (= (inc before) (d/basis-t (d/db c))))
      (assert (= 7 (count (d/q '[:find ?e :where [?e :file/name _]] (d/db c))))))
    (finally
      (d/close! c)
      (ec.io.files/rm-rf sdir))))

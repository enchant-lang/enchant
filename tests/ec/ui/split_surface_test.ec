;; ui.split on a web surface: every tab is a seat, and a page may send only
;; what its seat's view offers.
;;
;;   ec test tests/ec/ui/split_surface_test.ec
(ns test.ec.ui.split-surface-test
  (:require [clojure.test :refer [deftest is testing run-ns-report]]
            [ui.split :as split]
            [ui.render.portable :as portable]))

(ec.sys/add-load-path "examples/split")
(require '[shopping])

(def tree
  [:div {}
   [:button {:on-click [:intent :tick {:id 1 :got true}]} "tick"]
   [:input {:on-input [:draft] :on-keydown.enter [:submit]}]
   [:button {:on-click [:repl/eval-code "(+ 1 1)"]} "eval"]])

(deftest a-page-may-send-only-what-the-view-offers
  (testing "an offered click resolves to the server's own term"
    (is (= [:intent :tick {:id 1 :got true}]
           (portable/visible-term tree :offered (pr-str [:intent :tick {:id 1 :got true}]) :on-click))))
  (testing "a forged term is nothing"
    (is (nil? (portable/visible-term tree :offered (pr-str [:intent :clear {}]) :on-click)))
    (is (nil? (portable/visible-term tree :offered (pr-str [:intent :tick {:id 2 :got true}]) :on-click))))
  (testing "a term offered for typing is not a click"
    (is (nil? (portable/visible-term tree :offered (pr-str [:draft]) :on-click)))
    (is (= [:draft] (portable/visible-term tree :offered (pr-str [:draft]) :on-input)))
    (is (= [:submit] (portable/visible-term tree :offered (pr-str [:submit]) :on-keydown.enter))))
  (testing "code evaluation is never offered, even by a view that shows it"
    (is (nil? (portable/visible-term tree :offered (pr-str [:repl/eval-code "(+ 1 1)"]) :on-click))))
  (testing "a tag set still admits only its tags"
    (is (nil? (portable/visible-term tree #{:other} (pr-str [:intent :tick {:id 1 :got true}]) :on-click)))
    (is (some? (portable/visible-click tree #{:intent} (pr-str [:intent :tick {:id 1 :got true}]))))))

(defn fetch [url] (ec.http/request {:method "GET" :url url :timeout-ms 4000}))

(deftest a-split-app-runs-on-the-web-surface
  (let [w (split/run! shopping/shopping {:target :web :port 0 :non-blocking true})
        url (:url w)]
    (try
      (testing "the page shows the board"
        (let [r (fetch url)]
          (is (= 200 (:status r)))
          (is (ec.str/contains? (:body r) "Oat milk"))
          (is (ec.str/contains? (:body r) "data-private-view"))))
      (testing "the page cannot evaluate code"
        (let [r (ec.http/request {:method "POST" :url (str url "/repl") :timeout-ms 4000
                                  :headers {"content-type" "text/plain"} :body "(+ 1 1)"})]
          (is (= 404 (:status r)))))
      (finally (portable/stop-web! w)))))

(let [r (run-ns-report "test.ec.ui.split-surface-test")]
  (println (str "__EC_TEST_DETAIL__\t" (count (:passed r)) " deftests, " (:assertions r) " asserts"))
  (doseq [f (:failed r)] (println "FAILED" (pr-str f)))
  (assert (= 0 (count (:failed r))))
  (assert (< 0 (count (:passed r)))))

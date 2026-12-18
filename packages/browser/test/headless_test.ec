(ns browser.headless-test (:require [clojure.test :refer [deftest is run-ns-report]] [browser.page :as page] [browser.port :as port]))

(deftest headless-needs-no-display-tools-and-closes-its-profile-cleanly
  (let [root (str (System/tmp_dir!) "/bl-headless-" (ec.system/unique-id (list :positive)))
        p (page/open! {:launch {"displayBackend" "headless"
                               "profile" (str root "/profile") "runtime" (str root "/runtime")
                               "chromium" (System/get_env "CHROMIUM")}})]
    (try
      (page/navigate! p "data:text/html,<textarea id='notes'></textarea>")
      (page/wait! p "!!document.querySelector('#notes')")
      (page/fill! p "#notes" "Native headless · مرحبا")
      (is (= "Native headless · مرحبا" (page/evaluate! p "document.querySelector('#notes').value")))
      (is (nil? (get (port/request (:port p) {"op" "info"}) "vncSocket")))
      (is (= true (get (port/request (:port p) {"op" "stop"}) "saved")))
      (is (File/exists? (str root "/profile/.bl-saved")))
      (is (not (File/exists? (str root "/runtime/vnc.sock"))))
      (finally (page/close! p) (File/rm_rf! root)))))

(let [r (run-ns-report "browser.headless-test")]
  (println (str "__EC_TEST_DETAIL__\t" (count (:passed r)) " deftests, " (:assertions r) " asserts"))
  (assert (= 0 (count (:failed r))))
  (assert (= 1 (count (:passed r)))))

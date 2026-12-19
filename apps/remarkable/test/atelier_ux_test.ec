(ns remarkable.atelier-ux-test
  (:require [clojure.string :as str]
            [clojure.test :refer [deftest is testing]]
            [remarkable.atelier :as atelier]
            [remarkable.bujo :as bujo]
            [remarkable.store :as store]))

(deftest atelier-bujo-and-drop-zone-end-to-end-test
  (let [tmp (str "/tmp/ec-rm-atelier-test-" (ec.core.time/unix-now :millisecond))
        st (store/open! :memory)
        s0 (atelier/init-state st {:data-dir tmp})]
    (try
      ;; 1. Rapid-log a Top-3 bullet from shorthand
      (let [s1 (-> s0
                   (atelier/handle-event [:set-rapid-draft "* Finish xochitl declutter #Paper"])
                   (atelier/handle-event [:submit-rapid]))]
        (is (= "" (:rapid-draft s1)))
        (is (str/includes? (or (:toast s1) "") "Logged"))
        ;; Render BuJo screen cleanly
        (let [tree (atelier/screen s1 :web)
              html (ec.html/render tree)]
          (is (str/includes? html "Enchant Paper"))
          (is (str/includes? html "Finish xochitl declutter"))
          (is (str/includes? html "Top 3 Focus")))
        ;; 2. Pre-Drop Zone -> datom.world sandbox preview -> Confirm -> Build Calibre PDF!
        (let [s2 (-> s1
                     (atelier/handle-event [:set-tab :drops])
                     (atelier/handle-event [:set-drop-draft "Compare GL16 vs DU latency on reMarkable 2"])
                     (atelier/handle-event [:prepare-drop :prism]))]
          (is (some? (:proposal s2)))
          (is (true? (get-in s2 [:proposal :speculation :safe?])))
          (let [s3 (atelier/handle-event s2 [:commit-drop])
                prisms (store/entities-with (store/db st) :prism/id)
                pid (:prism/id (first prisms))
                s4 (atelier/handle-event s3 [:generate-prism-pdf pid])]
            (is (= 1 (count prisms)))
            (is (str/includes? (or (:toast s4) "") "Generated Calibre PDF"))
            ;; 3. All 4 tabs render cleanly to HTML
            (doseq [tab [:bujo :drops :interbeing :library]]
              (let [html (ec.html/render (atelier/screen (assoc s4 :tab tab) :web))]
                (is (> (count html) 200) (str "Tab " tab " rendered empty HTML")))))))
      (finally
        (ec.io.files/rm-rf tmp)))))

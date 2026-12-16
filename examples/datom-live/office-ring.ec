(ns example.office-ring
  "Three independent stores exchange one edit per pull. No central writer."
  (:require [datom.store :as store] [examples.datom-live.office :as office]))

(def root (store/fresh-path ".ring"))
(def names ["east" "west" "south"])
(def expected {"free" 1 "busy" 1})

(defn with-site [name f]
  (let [site (office/open-site root name)]
    (try (f site) (finally (office/close! site)))))

(defn pull! [a b]
  (let [page (office/repair-page! a b 1)]
    (assert (<= (:through page) 3))
    (:pending page)))

(try
  ;; Each author works offline. Neither task author owns the calendar.
  (let [ids (into #{} (map (fn [[name edits]]
                             (with-site name #(office/commit! % 1 edits))))
                  [["east" (office/tasks 1)] ["west" (office/calendars 1)]
                   ["south" [["other" :task/owner :put "Bo"]]]])]
    (assert (= 3 (count ids)))
    ;; West sees one task. East has a calendar but cannot see the second
    ;; task yet. Stop both before they finish exchanging histories.
    (with-site "east"
      (fn [east]
        (with-site "west"
          (fn [west]
            (pull! west east)
            (assert (= 1 (pull! east west)))
            (assert (= {"free" 1 "busy" 0} (office/refresh! east 2)))))))
    ;; Reopen with the saved cursor. Each office only pulls from one peer.
    (with-site "south"
      (fn [south]
        (with-site "east"
          (fn [east]
            (with-site "west"
              (fn [west]
                (dotimes [_ 4]
                  (pull! west south)
                  (pull! east west)
                  (pull! south east))
                (doseq [site [east west south]]
                  (assert (= 3 (:high (office/head site))))
                  (assert (= expected (office/refresh! site 3))))))))))
    (doseq [name names]
      (assert (= ids (office/recovered-ids root name expected 3))))
    (println "All offices retained the three original edits after restart" expected))
  (finally
    (doseq [name names suffix ["" ".blobs" "-counts" "-counts.blobs"]]
      (ec.io.files/rm-rf (str root name suffix)))))

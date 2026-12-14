(ns example.attributes
  (:require [datom :as d] [datom.replica.audit :as audit]
            [datom.replica.attributes :as a] [datom.store.durable :as disk]))
(def path (str (ec.sys/tmp-dir) "/attrs-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(def p (a/plan "desk.1" {:owner :register :contacts :set :hours :counter}))
(def c (d/connect-with (disk/open path {:layout :paged-ranges}) a/schema))
(try
  (let [start (a/prepare (a/snapshot! c p) p "initial" [["job" :contacts :insert "Ada"]])
        _ (a/accept! c p start)
        shared (a/snapshot! c p)
        west (a/prepare shared p "w1" [["job" :owner :put "Bo"] ["job" :hours :add 3]
                                       ["job" :contacts :remove "Ada"]])
        east (a/prepare shared p "e1" [["job" :owner :put "Ada"] ["job" :hours :add 5]
                                       ["job" :contacts :insert "Ada"]])]
    (doseq [e [west east east]] (println (:nonce e) "changes" (:delta (a/accept! c p e))))
    (let [db (a/snapshot! c p [(:id west) (:id east)])]
      (println "Hours" (:value (a/inspect db p "job" :hours)))
      (println "Contacts" (:value (a/inspect db p "job" :contacts)))
      (let [audit-cut (audit/compare-cut db p)]
        (println "Contributions still live" (count (:live audit-cut))
                 "Conflicts" (:conflicts audit-cut)))
      (println "Owner" (:status (a/inspect db p "job" :owner)))
      (assert (= 8 (:value (a/inspect db p "job" :hours))))
      (assert (= ["Ada"] (:value (a/inspect db p "job" :contacts))))
      (assert (= :conflict (:status (a/inspect db p "job" :owner))))
      (a/accept! c p (a/prepare db p "review" [["job" :owner :put "Ada"]]))
      (println "After review" (a/inspect (a/snapshot! c p) p "job" :owner))))
  (finally (d/close! c) (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))

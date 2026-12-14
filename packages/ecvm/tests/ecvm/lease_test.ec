(ns ecvm.lease-test
  (:require [ecvm.control.fleet :as f]))

(defn restore-fields []
  (assert (= "" (f/disk-args {})))
  (assert (= " work=/w" (f/disk-args {:work "/w"})))
  (assert (= " work=/w profile=/p" (f/disk-args {:work "/w" :profile "/p"}))))

(defn queue-and-cancel []
  (let [request {:action "open" :token "test"}]
    (f/lease-command! request)
    (f/lease-command! request)
    (assert (= 1 (count @f/pending)))
    (assert (= :queued (:state (f/lease-view "test" 0))))
    (f/lease-command! {:token "test" :action "close"})
    (assert (= :absent (:state (f/lease-view "test" 0))))))

(defn private-results []
  (let [id "vm-test"
        text (apply str (repeat 5000 "A"))]
    (swap! f/leases assoc "owner" id)
    (swap! f/fleet assoc-in [:vms id]
           {:id id :kind :vm :lease "owner" :output "" :buf "" :status :running
            :state :running :timeline [] :until 0})
    (f/consume id text)
    (f/consume id (str f/RS-STR "17\n"))
    (assert (= text (:output (f/lease-view "owner" 0))))
    (assert (= 17 (:exit (f/lease-view "owner" 0))))
    (assert (= :busy (:state (f/lease-view "owner" 1))))
    (assert (= :absent (:state (f/lease-view "other" 0))))
    (f/publish!)
    (assert (empty? (:vms @f/view)))
    (f/cmd-clear {})
    (assert (= 17 (:exit (f/lease-view "owner" 0))))
    (f/update-vm! id assoc :reaped true)
    (f/expire-leases!)
    (assert (nil? (get-in @f/fleet [:vms id])))
    (assert (empty? @f/leases))))

(restore-fields)
(queue-and-cancel)
(private-results)
(println "ECVM lease tests passed")

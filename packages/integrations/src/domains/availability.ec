(ns ^:native integrations.domains.availability
  "Named Calendar windows for Enchant Connections. Keep raw intervals private."
  (:require [integrations.sync.connected :as connected] [clojure.instant :as instant]
            [veritas :as v]))

(defn- millis [s]
  (when-not (and (string? s)
                 (re-matches #"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-5][0-9](\.[0-9]{1,3})?(Z|[+-][0-9]{2}:[0-9]{2})" s))
    (throw (ex-info "Unsupported Calendar timestamp" {})))
  (:ms (instant/read-instant-date s)))

(defn- bounds [start end]
  (let [a (millis start) b (millis end)]
    (when-not (< a b) (throw (ex-info "Empty Calendar window" {})))
    [a b]))

(defn- project [{:keys [calendar start end] :as args} body]
  (let [row (get-in body ["calendars" calendar])
        [a b] (bounds start end)]
    (when (and (= a (millis (get body "timeMin"))) (= b (millis (get body "timeMax")))
               (or (not (contains? row "errors")) (= [] (get row "errors"))))
      (let [busy ((:project connected/calendar-busy) args body)]
        (when (every? (fn [[lo hi]]
                        (let [[x y] (bounds lo hi)] (and (< x b) (< a y)))) busy)
          (if (seq busy) :busy :free))))))

(defn operation
  "Trusted label -> {calendar start end}. Use absolute RFC 3339 timestamps
   with millisecond precision or coarser. Missing coverage fails closed."
  [windows]
  (when-not (and (map? windows) (<= 1 (count windows) 64)
                 (every? #(and (string? %) (seq %)) (keys windows)))
    (throw (ex-info "Invalid Calendar labels" {})))
  (doseq [w (vals windows)]
    (bounds (:start w) (:end w))
    ((:request connected/calendar-busy) w))
  {:provider "google" :revision "2" :effect :read
   :resource (apply v/one-of (vec (keys windows))) :result (v/one-of :busy :free)
   :read (assoc connected/calendar-busy :revision 2
           :request (fn [label] ((:request connected/calendar-busy) (get windows label)))
           :project (fn [label body] (project (get windows label) body)))})

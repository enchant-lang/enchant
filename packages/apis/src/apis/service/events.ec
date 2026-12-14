;; ec/api/events.ec — what happened, told once, heard by whoever listens.
;;
;; Every decision becomes one event. The audit writer is the first listener;
;; usage meters, cost, allowance and transcripts subscribe the same way. A
;; request never waits on a listener: `emit!` is a message send, so a slow
;; or broken subscriber can fall behind or die without touching requests.
;;
;; Audit lines are JSON (the format Station already reads): metadata only —
;; uid, program, route, method, path without query, status, sizes, DLP hits —
;; never a query string, a body or a credential.
(ns ^:native apis.service.events
  (:require [bl.json :as json]))

(def NAME :ec-api-events)

(defn- now-ms [] (ec.core.time/system-time :millisecond))

(defn- jsonable [e]
  (into {} (keep (fn [[k v]]
                   (when (some? v)
                     [(name k) (cond (keyword? v) (name v)
                                     (set? v) (vec (map #(if (keyword? %) (name %) %) v))
                                     :else v)]))
                 e)))

(defn- writer [audit-path]
  (loop [subs #{}]
    (receive
      [:subscribe pid] (recur (conj subs pid))
      [:unsubscribe pid] (recur (disj subs pid))
      [:event e]
      (do (when audit-path
            (try (ec.io.files/append audit-path (str (json/encode (jsonable e)) "\n"))
                 (catch err nil)))
          (doseq [p subs] (try (ec.system.process/send p [:apis.client/event e]) (catch err nil)))
          (recur (set (filter ec.system.process/alive? subs))))
      _ (recur subs))))

(defn start!
  "Start the single writer (idempotent). `audit-path` may be nil."
  [audit-path]
  (or (ec.system.process/whereis NAME)
      (let [p (ec.system.process/spawn (fn [] (writer audit-path)))]
        (ec.system.process/register NAME p)
        p)))

(defn emit!
  "Tell everyone, wait for no one."
  [e]
  (when-let [p (ec.system.process/whereis NAME)]
    (ec.system.process/send p [:event (assoc e :at (now-ms))])))

(defn subscribe!
  "Deliver every later event to `pid` as [:apis.client/event e]."
  [pid]
  (when-let [p (ec.system.process/whereis NAME)] (ec.system.process/send p [:subscribe pid])))

(ns ^:native ec.data.history.owner
  (:require [ec.runtime.concurrent.actor :as actor] [ec.data.history :as img]))

(defn start!
  "Take ownership of an image. Only the mailbox writes the backing store."
  [image]
  (let [head (atom image)
        pid (actor/start-server
              nil
              {:call (fn [[op expected f] state]
                       (try
                         (let [im @head
                               basis (img/latest-tx im)]
                           (cond
                             (= op :close)
                             (do (img/close-image! im) [:stop :normal {:ok true}])
                             (and (some? expected) (not= expected basis))
                             [{:ok false :error :stale-head :tx-id basis} state]
                             :else
                             (let [[datoms reply window] (f im)
                                   next-image (if (nil? datoms) im (:image (img/transact im datoms window)))]
                               (reset! head next-image)
                               [{:ok true :tx-id (img/latest-tx next-image) :value reply} state])))
                         (catch e [{:ok false :error :refused :detail (str e)} state])))})]
    {:pid pid :image head}))

(defn change!
  "At the expected head (nil accepts the current head), calculate [datoms reply].
   nil datoms returns a read-only result. An empty vector records an empty commit."
  [owner expected transition]
  (actor/call (:pid owner) [:change expected transition] 30000))

(defn close! [owner] (actor/call (:pid owner) [:close nil nil] 30000))

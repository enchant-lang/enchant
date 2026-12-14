;; The only effect ports admitted by the namespace prototype. Handlers belong
;; to the authenticated provider invocation, never to a value from the wire.
(ns auth.policy.resource (:require [effect]))
(defn read [resource]
 (effect/call :auth/resources :read [resource]
  (fn [] (throw (ex-info "No authenticated resource scope" {:kind :auth/denied})))))
(defn query
 "Read an explicitly enrolled port with bounded native query data. The host
  keeps the principal/resource separate; queries carry no authority."
 [resource value]
 (effect/call :auth/resources :query [resource value]
  (fn [] (throw (ex-info "No authenticated query scope" {:kind :auth/denied})))))
(defn perform! [resource value]
 (effect/call :auth/resources :perform [resource value]
  (fn [] (throw (ex-info "No authenticated effect scope" {:kind :auth/denied})))))

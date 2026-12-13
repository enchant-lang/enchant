;; Android screen protocol for an existing portable app session.
(ns ^:native ui.render.android
  (:require [ui.render.session :as live] [ui.render.engine.scene] [ui.render.engine.region]))

(defn mount [params _socket-env socket]
  (let [session (get @live/SESSIONS (:id params)) pid (ec.runtime.process/self) queued (atom false)
        repaint (fn [_] (when (and (not= pid (ec.runtime.process/self))
                                   (not (first (reset-vals! queued true))))
                          (ec.runtime.process/send pid :ui/repaint)))]
    (live/subscribe! session :android repaint)
    (live/register-surface! session :android {:kind :android :repaint! repaint :nodes-atom (atom [])})
    (tuple :ok (assoc socket :assigns {:session-id (:id params) :queued queued}))))

(defn render [assigns]
  (let [session (get @live/SESSIONS (:session-id assigns))
        tree (live/render-hiccup session :android)]
    (with-meta tree (assoc (meta tree) :loom/theme @(:theme session)
                           :loom/nodes (get-in (live/active-surfaces session) [:android :nodes-atom])))))

(defn handle_info [msg socket]
  (when (= msg :ui/repaint) (reset! (get-in socket [:assigns :queued]) false))
  (when (tuple? msg)
    (let [kind (elem msg 0) term (elem msg 1)
          ev (case kind
               :tap term
               :submit term
               :change (conj (if (vector? term) term [term]) (elem msg 2))
               nil)]
      (when ev (live/dispatch! (get @live/SESSIONS (get-in socket [:assigns :session-id])) ev))))
  (tuple :noreply socket))

(defn attach! [session]
  (require 'ec.runtime.android.host)
  (let [result (ec.runtime.android.host/start-root! 'ui.render.android {:id (:id session)})]
    (when (not= result :ok) (throw (str "Android surface did not mount: " result)))
    session))

(defn start-repl! [session port]
  (android.debug/start! port
    (fn [expr]
      (let [result (live/eval-code! session expr)]
        (if (:ok result) (:value result) (throw (:error result)))))))

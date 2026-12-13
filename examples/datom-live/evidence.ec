(ns example.evidence
  (:require [ec.dev.check.verify.model :as model] [ec.dev.check.verify.evidence :as e]))

;; One remaining slot cannot cover a group reservation.
(def broken (model/forall (model/gen-int 0 1000)
              (fn [n] (>= (if (>= n 1) (+ n -8) n) 0)) {:found [7]}))
(assert (= :refuted (:modality broken)))
(println "Replayed failing reservation" (:witness broken) "Minimal" (:shrunk broken))
(assert (= 1 (:shrunk broken)))
(def files {"desk.ec" "(ns desk) (defn reserve [n] (if (>= n 1) (+ n -8) n))"
            "other.ec" "(ns other) (defn reserve [n] (if (>= n 8) (+ n -8) n))"})
(defn claim [root guard]
  {:root root :schema "slots.v1" :plan "reserve.v1" :policy "owner.v1"
   :target "integer-model" :assumptions "n >= 0" :verifier "guard.v1"
   :term {:guard guard :delta -8 :bindings [{:name :ticket :grade 1 :uses 1}]}})
(def specs {:desk (claim "desk/reserve" 1) :other (claim "other/reserve" 8)})
(def ledger (e/start files specs))
(println "Blocked" (:outstanding ledger))
(assert (= #{:desk} (:outstanding ledger)))
(def edit {"desk.ec" "(ns desk) (defn reserve [n] (if (>= n 8) (+ n -8) n))"})
(def correction {:desk (claim "desk/reserve" 8)})
(def fixed (e/advance ledger edit correction))
(println "Rechecked" (:rechecked fixed) "Blocked" (:outstanding fixed))
(assert (= #{:desk} (:rechecked fixed)))
(assert (e/audit fixed (merge files edit) (merge specs correction)))
(def revoked (e/advance fixed {} {:desk (dissoc (:desk correction) :policy)}))
(println "After policy removal" (:outstanding revoked))
(assert (= #{:desk} (:outstanding revoked)))

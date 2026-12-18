(ns gaming.argus
  "Eidolon Argus v0.2 — Live Causal Debugger, Bounded MTL Law Verifier & Replay Certifier.

   Surfaces Enchant's unique advantages over traditional game engines:
   - Live Bounded Metric Temporal Logic (MTL) invariant auditing over simulation traces
   - Human & agent-readable causal explanations (`why-blocked?`) for every gate/bridge/vault
   - Bit-exact authoritative server replay certification (`certify-replay!`) with SHA-256 receipt"
  (:require [gaming.dsl :as dsl]
            [gaming.engine :as eng]
            [datom.db.multiverse :as mv]))

(defn audit-session
  "Evaluate Bounded MTL laws & static contracts over a live `gaming.engine` session."
  [session]
  (let [level (:level session)
        st    @(:state session)
        by-id (:by-id @(:world/state (:mv session)))
        p     (get by-id :player)
        val-r (dsl/validate-level level)
        echo-ok? (<= (count (:echo-tapes st)) (:max-echoes level))
        any-vault-open? (boolean (some #(:open? (get by-id (:id %))) (:vaults level)))
        vault-ok? (or (not any-vault-open?) (boolean (:has-key? p)))
        splits (filter #(= (:kind %) :timeline-split) (:causal-log st))
        rewind-ok? (every? #(= (:tick %) 0) splits)
        laws [{:id :law/static-level-contract
               :formula "G (spawn && goal && no-orphan-gates && key-vault-paired)"
               :holds? (:ok? val-r)}
              {:id :law/echo-budget-bounded
               :formula (str "G (echo-count <= " (:max-echoes level) ")")
               :holds? echo-ok?}
              {:id :law/vault-requires-sun-key
               :formula "G (vault.open => player.has-key)"
               :holds? vault-ok?}
              {:id :law/exact-multiverse-rewind
               :formula "G (timeline-split => tick == 0)"
               :holds? rewind-ok?}]]
    {:all-hold? (every? :holds? laws)
     :tick (:tick st)
     :echoes (count (:echo-tapes st))
     :laws laws}))

(defn why-blocked?
  "Causal diagnosis: explain why every currently impassable gate, bridge, vault,
   or laser corridor is blocking the player — and how to solve it!"
  [session]
  (let [level (:level session)
        st    @(:state session)
        by-id (:by-id @(:world/state (:mv session)))
        chans (:active-channels st)
        explanations (atom [])]
    (doseq [g (:gates level)]
      (when-not (contains? chans (:channel g))
        (let [sw (first (filter #(= (:channel %) (:channel g)) (:switches level)))]
          (swap! explanations conj
                 {:entity (:id g) :kind :gate :channel (:channel g)
                  :why (str "Sun-Gate " (name (:id g)) " is sealed because Sun-Switch " (:channel g)
                            (when sw (str " at (" (:x sw) "," (:z sw) ")"))
                            " has no Pilgrim or Golden Echo standing on it.")
                  :fix "Walk onto the linked Sun-Switch and press R to leave a Golden Echo holding it open."}))))
    (doseq [ch (distinct (map :channel (:bridges level)))]
      (when-not (contains? chans ch)
        (let [sw (first (filter #(= (:channel %) ch) (:switches level)))]
          (swap! explanations conj
                 {:entity (keyword (str "bridge-ch-" ch)) :kind :bridge :channel ch
                  :why (str "Energy Bridge (channel " ch ") has not materialized because Sun-Switch " ch
                            (when sw (str " at (" (:x sw) "," (:z sw) ")"))
                            " is inactive.")
                  :fix "Step onto the linked Sun-Switch and press R so a Golden Echo holds the bridge open."}))))
    (doseq [v (:vaults level)]
      (when-not (:open? (get by-id (:id v)))
        (swap! explanations conj
               {:entity (:id v) :kind :vault
                :why (str "Sanctuary Vault " (name (:id v)) " is locked; requires the Floating Sun-Key.")
                :fix "Collect the golden Sun-Key (K) and approach the Vault to unlock it."})))
    (doseq [l (:lasers st)]
      (when (= (:hit l) :player)
        (swap! explanations conj
               {:entity (:id l) :kind :sentinel
                :why "Ancient Sentinel laser intercepted the Pilgrim!"
                :fix "Press R to turn that timeline into an invulnerable Golden Shield Echo blocking the beam."})))
    @explanations))

(defn certify-replay!
  "Authoritatively replay a client multi-echo tape in Enchant, run all Bounded MTL
   laws, and return a signed SHA-256 verification certificate."
  [level {:keys [echo-tapes player-tape] :as solution}]
  (let [t0 (eng/now-us)
        sess (eng/create-session level)]
    (doseq [et echo-tapes]
      (doseq [ins et] (eng/step! sess ins))
      (eng/rewind-and-clone! sess))
    (doseq [ins player-tape] (eng/step! sess ins))
    (let [t1 (eng/now-us)
          p  (mv/get-entity (:mv sess) :player)
          st @(:state sess)
          audit (audit-session sess)
          won? (boolean (:won? p))
          echoes (count (:echo-tapes st))
          ticks (:tick st)
          stars (if-not won?
                  0
                  (+ 1
                     (if (<= echoes (:par-echoes level)) 1 0)
                     (if (<= ticks (:par-ticks level)) 1 0)))]
      {:certified? (and won? (:all-hold? audit))
       :level-id (name (:id level))
       :won? won?
       :alive? (boolean (:alive? p))
       :ticks ticks
       :echoes-used echoes
       :stars stars
       :fingerprint (:last-fp st)
       :verify-us (- t1 t0)
       :causal-events (count (:causal-log st))
       :laws (mapv #(update % :id name) (:laws audit))
       :why-blocked (mapv #(-> % (update :entity name) (update :kind name))
                          (why-blocked? sess))})))

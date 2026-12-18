(ns gaming
  "Eidolon v0.3 — Pure-Enchant Multiverse, Procedural 3D Diorama & Thrill-Engine.

   Ergonomic public API surface for humans AND AI agents:
     - `level`            : Compile declarative ASCII + mood metadata into Level IR
     - `validate`         : Static contract critic over a level
     - `compile-diorama`  : Compile Level IR into renderer-agnostic 3D Diorama Scene IR
     - `session`          : Boot a deterministic 60 Hz `datom.db.multiverse` world
     - `step!`            : Advance deterministic simulation by 1 tick
     - `rewind-and-clone!`: O(Δ) multiverse rewind + leading-idle trim + Golden Echo promotion
     - `pop-last-echo!`   : Partial undo (unweave most recent Echo, keeping earlier Echoes)
     - `choreograph`      : Compile semantic waypoint plans (`:to-switch`, `:to-portal`, `:to-goal`) into 60 Hz tapes
     - `rate-level`       : Mathematical Thrill Formula (0..100) + Dead-Time % + Octalysis 8-Drive profile
     - `rate-campaign`    : Rate pacing curve across an entire campaign
     - `why-blocked?`     : Live causal explanation for closed gates/bridges/vaults
     - `audit`            : Evaluate Bounded MTL invariants over live simulation trace
     - `certify!`         : Headless authoritative replay + SHA-256 verification + 3-Star rating
     - `serve!`           : Launch 3D WebGL2 + Menu + Sanctuary Map + Thrill Lab + Level Forge server"
  (:require [gaming.dsl :as dsl]
            [gaming.engine :as eng]
            [gaming.scene :as scene]
            [gaming.argus :as argus]
            [gaming.thrill :as thr]
            [gaming.thrill.ecosystem :as eco]
            [gaming.web :as web]
            [gaming.levels.sunspire :as sunspire]
            [gaming.leyforge.world :as lf-world]
            [gaming.leyforge.sim :as lf-sim]
            [gaming.leyforge.web :as lf-web]
            [gaming.hd2d.engine :as hd2d-eng]
            [gaming.hd2d.swarm :as hd2d-swarm]
            [gaming.hd2d.web :as hd2d-web]
            [gaming.gpu :as gpu]
            [gaming.ledger :as ledger]
            [gaming.proof :as proof]
            [gaming.ux :as gux]))

(def moods dsl/moods)
(def level dsl/parse-level)
(def validate dsl/validate-level)
(def compile-diorama scene/compile-diorama)

(def session eng/create-session)
(def step! eng/step!)
(def rewind-and-clone! eng/rewind-and-clone!)
(def pop-last-echo! eng/pop-last-echo!)
(def verify-solution! eng/verify-solution!)

(def choreograph thr/choreograph)
(def rate-level thr/rate-level)
(def rate-campaign thr/rate-campaign)
(def octalysis-profile thr/octalysis-profile)
(def prove-4h-thrill! eco/prove-4h-thrill!)

(def audit argus/audit-session)
(def why-blocked? argus/why-blocked?)
(def certify! argus/certify-replay!)

(def make-handler web/make-handler)
(def serve! web/serve!)
(def sunspire-campaign sunspire/campaign)
(def sunspire-plans sunspire/canonical-plans)

;; Leyforge Cel-Shaded Fantasy Factorio APIs
(def leyforge-world lf-world/default-world-map)
(def leyforge-create lf-sim/create-factory)
(def leyforge-place! lf-sim/place-machine!)
(def leyforge-step! lf-sim/step!)
(def leyforge-forecast! lf-sim/forecast!)
(def leyforge-serve! lf-web/serve!)

;; Sunforge Valley HD-2D Hand-Painted Normal-Mapped Pure-Enchant APIs
(def sunforge-create hd2d-eng/create-world)
(def sunforge-place! hd2d-eng/place!)
(def sunforge-drag-belt! hd2d-eng/drag-belt!)
(def sunforge-step! hd2d-eng/step!)
(def sunforge-undo! hd2d-eng/undo!)
(def sunforge-forecast! hd2d-eng/forecast!)
(def sunforge-swarm! hd2d-swarm/run-playtester-swarm!)
(def sunforge-serve! hd2d-web/serve!)

;; Enchant v0.98 Native GPU, Datom Ledger, DBSP, Formal Proofs & `scenario.ux`
(def verify-gpu-frame! gpu/compile-and-verify-gpu-frame!)
(def open-ledger! ledger/open-ledger!)
(def inspect-world ledger/inspect-world)
(def prove-all! proof/prove-all-games!)
(def evaluate-suite-ux gux/evaluate-gaming-suite-app)

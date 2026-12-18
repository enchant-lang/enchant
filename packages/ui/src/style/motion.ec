;; packages/ui/src/style/motion.ec — Declarative 120 FPS Spring & Motion Language for UI.
;;
;; Shared across Android (`ec-launcher`), Wayland (`ecwm/gl_shell.ec`), and Loomux.
;; Nodes declare `:id` + `:motion` (e.g. `:motion :snappy` or `{:spring :sheet}`)
;; and `gl_ec.rs` integrates `[x y w h alpha]` natively in Rust at display refresh
;; rate (60/120 FPS) without per-frame Enchant re-layout.

(ns ui.style.motion
  "Declarative 120 FPS spring physics, easing transitions, and motion choreography for UI nodes.")

(def springs
  "Critically-damped & expressive spring presets (`stiffness`, `damping`, `mass`)."
  {:snappy  {:stiffness 420.0 :damping 32.0 :mass 1.0}
   :sheet   {:stiffness 260.0 :damping 28.0 :mass 1.0}
   :ambient {:stiffness  90.0 :damping 18.0 :mass 1.0}
   :inertia {:stiffness 180.0 :damping 24.0 :mass 1.0}
   :none    {:stiffness   0.0 :damping  0.0 :mass 1.0}})

(defn resolve-spring
  "Resolve a spring spec (keyword preset, `{:spring :sheet}`, or `{:stiffness k :damping c}`)
   into `{:stiffness k :damping c}`."
  [spec]
  (cond
    (nil? spec) {:stiffness 0.0 :damping 0.0}
    (keyword? spec) (or (get springs spec) {:stiffness 0.0 :damping 0.0})
    (map? spec)
    (let [base (if (keyword? (:spring spec))
                 (or (get springs (:spring spec)) {:stiffness 0.0 :damping 0.0})
                 {:stiffness 0.0 :damping 0.0})]
      {:stiffness (double (or (:stiffness spec) (:stiffness base) 0.0))
       :damping   (double (or (:damping spec)   (:damping base)   0.0))})
    :else {:stiffness 0.0 :damping 0.0}))

(defn with-motion
  "Attach keyed 120 FPS spring metadata (`:id` + `:motion`) to a UI props map."
  ([props id] (with-motion props id :snappy))
  ([props id spring-spec]
   (assoc (or props {}) :id id :motion spring-spec)))

(defn step-spring
  "Pure-Enchant symplectic Euler spring step for headless tests & non-GL consumers.
   `state` is `{:x f :v f}`."
  [state target stiffness damping dt]
  (let [x (double (or (:x state) target))
        v (double (or (:v state) 0.0))
        k (double stiffness)
        c (double damping)
        h (double dt)]
    (if (<= k 0.0)
      {:x (double target) :v 0.0}
      (let [acc (- (* k (- (double target) x)) (* c v))
            nv (+ v (* acc h))
            nx (+ x (* nv h))]
        {:x nx :v nv}))))

(defn step-transform-spring
  "Integrate a 2D transform spring `{:tx :ty :scale :rot :vtx :vty :vscale :vrot}`
   toward `target` (`{:tx :ty :scale :rot}`) over timestep `dt`."
  [state target stiffness damping dt]
  (let [st (or state {})
        tg (or target {})
        s-tx (step-spring {:x (or (:tx st) 0.0) :v (or (:vtx st) 0.0)} (or (:tx tg) 0.0) stiffness damping dt)
        s-ty (step-spring {:x (or (:ty st) 0.0) :v (or (:vty st) 0.0)} (or (:ty tg) 0.0) stiffness damping dt)
        s-sc (step-spring {:x (or (:scale st) 1.0) :v (or (:vscale st) 0.0)} (or (:scale tg) 1.0) stiffness damping dt)
        s-rt (step-spring {:x (or (:rot st) 0.0) :v (or (:vrot st) 0.0)} (or (:rot tg) 0.0) stiffness damping dt)]
    {:tx (:x s-tx) :vtx (:v s-tx)
     :ty (:x s-ty) :vty (:v s-ty)
     :scale (:x s-sc) :vscale (:v s-sc)
     :rot (:x s-rt) :vrot (:v s-rt)}))

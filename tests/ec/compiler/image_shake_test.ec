(ns ec.compiler.image-shake-test
  "Unit tests for the pure-Enchant `.ecimg` reachability tree-shaker
   (`compiler.image.shake`), covering transitive closure, reflection var
   retention with closure captures, constant-folded protocols/multimethods,
   qualified `protocol-methods`, implicit runtime boot roots, and `:explain?`."
  (:require [compiler.image.shake :as shake]))

(let [graph
      {:fns
       [;; 0: app/main -> calls fn 1 (captured helper via direct CallUserFn), uses const-sym "-update",
        ;;    and references aliased protocol `ds/Store`
        {:def-ns "app"
         :name "main"
         :edges {:fns [1]
                 :const-syms ["-update"]
                 :syms ["ds/Store"]}}
        ;; 1: app/helper -> named fn whose ns-var holds a closure capturing fn 2!
        {:def-ns "app"
         :name "helper"
         :edges {}}
        ;; 2: app/captured-by-helper -> ONLY reachable through app/helper's ns-var closure capture!
        {:def-ns "app"
         :name "captured-by-helper"
         :edges {}}
        ;; 3: datom.store/update-impl -> protocol impl for "-update"
        {:def-ns "datom.store"
         :name "update-impl"
         :edges {}}
        ;; 4: datom.store/put-impl -> protocol impl for "-put" (via ds/Store protocol-methods)
        {:def-ns "datom.store"
         :name "put-impl"
         :edges {}}
        ;; 5: ec.system/boot! -> implicit runtime lifecycle root
        {:def-ns "ec.system"
         :name "boot!"
         :edges {:cells [0]}}
        ;; 6: app/dead -> unreachable dead function
        {:def-ns "app"
         :name "dead"
         :edges {}}
        ;; 7: app/boot-hook -> reachable through ec.system/boot!'s atom cell
        {:def-ns "app"
         :name "boot-hook"
         :edges {}}
        ;; 8: ec.system.process/lock -> implicit ephemeral-lock runtime root
        {:def-ns "ec.system.process"
         :name "lock"
         :edges {}}
        ;; 9: ec.system.process/with-lock -> implicit ephemeral-lock runtime root
        {:def-ns "ec.system.process"
         :name "with-lock"
         :edges {}}]

       :ns-vars
       {"app" {"main" {:fn-id 0 :edges {:fns [0]}}
               "helper" {:fn-id 1 :edges {:fns [1 2]}}
               "captured-by-helper" {:fn-id 2 :edges {:fns [2]}}
               "dead" {:fn-id 6 :edges {:fns [6]}}}
        "ec.system" {"boot!" {:fn-id 5 :edges {:fns [5]}}}
        "ec.system.process" {"lock" {:fn-id 8 :edges {:fns [8]}}
                             "with-lock" {:fn-id 9 :edges {:fns [9]}}}}

       :globals {}
       :ns-aliases {"app" {"ds" "datom.store"}}
       :ns-refers {}
       :protocols {"-update" {:fns [3]}
                   "-put" {:fns [4]}
                   "-unused" {:fns [6]}}
       :protocol-methods {"datom.store/Store" ["-put"]}
       :cells [{:fns [7]}]
       :envs []
       :boxed []}

      res (shake/explain graph ["app/main"])]

  ;; 1. Core reachability + dead code elimination
  (assert (contains? (:fns res) 0) "root fn kept")
  (assert (contains? (:fns res) 1) "direct callee fn kept")
  (assert (not (contains? (:fns res) 6)) "dead fn pruned")
  (assert (not (contains? (get (:ns-vars res) "app") "dead")) "dead var pruned")

  ;; 2. Reflection ns-var retention AND tracing closure captures on mark-fn
  (assert (contains? (get (:ns-vars res) "app") "helper") "named direct callee retains ns-var")
  (assert (contains? (:fns res) 2) "closure capture of retained ns-var is traced")

  ;; 3. Constant-folded protocol symbol preserves protocol impl
  (assert (contains? (:protocols res) "-update") "const-folded protocol method kept")
  (assert (contains? (:fns res) 3) "const-folded protocol impl kept")
  (assert (not (contains? (:protocols res) "-unused")) "unused protocol pruned")

  ;; 4. Qualified aliased protocol name preserves protocol-methods + alias
  (assert (contains? (get (:ns-aliases res) "app") "ds") "used alias kept")
  (assert (contains? (:protocols res) "-put") "qualified protocol-methods kept")
  (assert (contains? (:fns res) 4) "qualified protocol impl kept")

  ;; 5. Implicit runtime lifecycle & ephemeral-lock roots (`ec.system/boot!`, `ec.system.process/{lock,with-lock}`)
  (assert (contains? (get (:ns-vars res) "ec.system") "boot!") "runtime boot! root kept")
  (assert (contains? (:fns res) 5) "boot! fn kept")
  (assert (contains? (:fns res) 7) "boot hook referenced via cell kept")
  (assert (contains? (get (:ns-vars res) "ec.system.process") "lock") "runtime lock root kept")
  (assert (contains? (get (:ns-vars res) "ec.system.process") "with-lock") "runtime with-lock root kept")
  (assert (contains? (:fns res) 8) "lock fn kept")
  (assert (contains? (:fns res) 9) "with-lock fn kept")

  ;; 6. Provenance explanations
  (assert (= [:root "app/main"] (get (:reasons res) [:var "app" "main"])))
  (assert (= [:fn-var 1] (get (:reasons res) [:var "app" "helper"])))
  (assert (= [:const-sym "app" "-update"] (get (:reasons res) [:protocol "-update"])))

  ;; 7. Custom `:runtime-roots []` omits implicit runtime roots when requested
  (let [minimal (shake/shake graph ["app/main"] {:runtime-roots []})]
    (assert (not (contains? (:fns minimal) 5)) "boot! omitted when :runtime-roots []")
    (assert (not (contains? (:fns minimal) 7)) "boot hook omitted when :runtime-roots []")
    (assert (not (contains? (:fns minimal) 8)) "lock omitted when :runtime-roots []")
    (assert (not (contains? (:fns minimal) 9)) "with-lock omitted when :runtime-roots []")))

:ok

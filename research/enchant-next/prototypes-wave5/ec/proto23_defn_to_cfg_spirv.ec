(ns research.prototypes-wave5.proto23-defn-to-cfg-spirv
  (:require [ec.spirv     :as spirv]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 23 Prototype (100% Pure Enchant — 0 lines of Rust!):
;;   Direct Unannotated `(defn ...)` -> `ec.anf/inspect` Purity & Witness Gate
;;   -> Structured-CFG SPIR-V 1.3 GPU Compiler!
;;
;;   Supports real Enchant syntax directly from source string:
;;     - `(defn name [x scale bias] body)`
;;     - `(let [a expr1 b expr2 ...] body)` with arbitrary lexical bindings
;;     - `+`, `-`, `*`, `/` with IEEE-754 f32 constants & locals
;;     - `>`, `<`, `>=`, `<=` comparisons
;;     - Arbitrary nested `(if cond then-expr else-expr)` -> `OpSelectionMerge` + `OpPhi`
;;     - `(loop [i 0 acc init] (if (< i N) (recur (+ i 1) step-expr) acc))` -> `OpLoopMerge` + `OpPhi`
;; ============================================================================

(def SYM_ALU {'+ 129 '- 131 '* 133 '/ 136})
(def SYM_CMP {'> 186 '< 184 '>= 190 '<= 188})

(defn- op1 [opcode args]
  (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))

(defn- add-f32-const [st val id-f32]
  (let [bits (spirv/f64->ieee754-f32-u32 val)
        prev (get (:const-map st) bits)]
    (if prev
      [prev st]
      (let [cid (:next-id st)]
        [cid (-> st
                 (assoc :next-id (+ cid 1))
                 (assoc :const-map (assoc (:const-map st) bits cid))
                 (assoc :const-ops (into (:const-ops st) (op1 43 [id-f32 cid bits]))))]))))

(defn- add-u32-const [st val id-u32]
  (let [key  [:u32 val]
        prev (get (:const-map st) key)]
    (if prev
      [prev st]
      (let [cid (:next-id st)]
        [cid (-> st
                 (assoc :next-id (+ cid 1))
                 (assoc :const-map (assoc (:const-map st) key cid))
                 (assoc :const-ops (into (:const-ops st) (op1 43 [id-u32 cid val]))))]))))

(defn- lower-form
  "Recursively lower an Enchant form into structured-CFG SPIR-V instructions,
   maintaining `:cur-label` so nested `if/else` produces valid `OpPhi` predecessors!"
  [form env st ids]
  (let [id-bool (:bool ids)
        id-u32  (:u32 ids)
        id-f32  (:f32 ids)]
    (cond
      (symbol? form)
      (let [v (get env form)]
        (if v
          (assoc st :res-id v)
          (throw (str "proto23: unbound symbol " form))))

      (number? form)
      (let [pair (add-f32-const st form id-f32)]
        (assoc (second pair) :res-id (first pair)))

      (seq? form)
      (let [head (first form)
            args (vec (rest form))]
        (cond
          (= head 'let)
          (let [bindings (nth args 0)
                body     (nth args 1)
                n-b      (quot (count bindings) 2)
                res      (loop [k 0 e env s st]
                           (if (>= k n-b)
                             [e s]
                             (let [sym (nth bindings (* 2 k))
                                   rhs (nth bindings (+ (* 2 k) 1))
                                   s1  (lower-form rhs e s ids)]
                               (recur (+ k 1) (assoc e sym (:res-id s1)) s1))))]
            (lower-form body (first res) (second res) ids))

          (get SYM_ALU head)
          (let [opc (get SYM_ALU head)
                s1  (lower-form (nth args 0) env st ids)
                lid (:res-id s1)
                s2  (lower-form (nth args 1) env s1 ids)
                rid (:res-id s2)
                oid (:next-id s2)]
            (-> s2
                (assoc :next-id (+ oid 1))
                (assoc :ops (into (:ops s2) (op1 opc [id-f32 oid lid rid])))
                (assoc :res-id oid)))

          (= head 'if)
          (let [cform  (nth args 0)
                tform  (nth args 1)
                eform  (nth args 2)
                cmp-op (get SYM_CMP (first cform))
                _      (when (nil? cmp-op) (throw (str "proto23: unsupported cmp " (first cform))))
                s1     (lower-form (nth (vec (rest cform)) 0) env st ids)
                cl     (:res-id s1)
                s2     (lower-form (nth (vec (rest cform)) 1) env s1 ids)
                cr     (:res-id s2)
                cid    (:next-id s2)
                lbl-t  (+ cid 1)
                lbl-e  (+ cid 2)
                lbl-m  (+ cid 3)
                s3     (-> s2
                           (assoc :next-id (+ cid 4))
                           (assoc :ops (into (:ops s2)
                                             (concat
                                               (op1 cmp-op [id-bool cid cl cr])
                                               (op1 247 [lbl-m 0])
                                               (op1 250 [cid lbl-t lbl-e])
                                               (op1 248 [lbl-t]))))
                           (assoc :cur-label lbl-t))
                st-t   (lower-form tform env s3 ids)
                tid    (:res-id st-t)
                t-end  (:cur-label st-t)
                s4     (-> st-t
                           (assoc :ops (into (:ops st-t)
                                             (concat
                                               (op1 249 [lbl-m])
                                               (op1 248 [lbl-e]))))
                           (assoc :cur-label lbl-e))
                st-e   (lower-form eform env s4 ids)
                eid    (:res-id st-e)
                e-end  (:cur-label st-e)
                phi-id (:next-id st-e)]
            (-> st-e
                (assoc :next-id (+ phi-id 1))
                (assoc :ops (into (:ops st-e)
                                  (concat
                                    (op1 249 [lbl-m])
                                    (op1 248 [lbl-m])
                                    (op1 245 [id-f32 phi-id tid t-end eid e-end]))))
                (assoc :cur-label lbl-m)
                (assoc :res-id phi-id)))

          (= head 'loop)
          (let [binds      (nth args 0)
                lbody      (nth args 1)
                acc-sym    (nth binds 2)
                init-expr  (nth binds 3)
                if-args    (vec (rest lbody))
                cmp-form   (nth if-args 0)
                iters      (nth (vec (rest cmp-form)) 1)
                recur-form (nth if-args 1)
                step-expr  (nth (vec (rest recur-form)) 1)
                exit-expr  (nth if-args 2)
                s-init     (lower-form init-expr env st ids)
                init-id    (:res-id s-init)
                pre-lbl    (:cur-label s-init)
                c-pair     (add-u32-const s-init iters id-u32)
                citers-id  (first c-pair)
                s0         (second c-pair)
                nid        (:next-id s0)
                lbl-hdr    nid
                lbl-body   (+ nid 1)
                lbl-cont   (+ nid 2)
                lbl-exit   (+ nid 3)
                id-i       (+ nid 4)
                id-acc     (+ nid 5)
                id-lt      (+ nid 6)
                id-i-next  (+ nid 7)
                s-hdr      (-> s0
                               (assoc :next-id (+ nid 8))
                               (assoc :cur-label lbl-body))
                s-b        (lower-form step-expr (assoc env acc-sym id-acc)
                                       (assoc s-hdr :ops []) ids)
                acc-next   (:res-id s-b)
                body-ops   (:ops s-b)
                loop-ops
                (concat
                  (op1 249 [lbl-hdr])
                  (op1 248 [lbl-hdr])
                  (op1 245 [id-u32 id-i (:u0 ids) pre-lbl id-i-next lbl-cont])
                  (op1 245 [id-f32 id-acc init-id pre-lbl acc-next lbl-cont])
                  (op1 176 [id-bool id-lt id-i citers-id])
                  (op1 246 [lbl-exit lbl-cont 0])
                  (op1 250 [id-lt lbl-body lbl-exit])
                  (op1 248 [lbl-body])
                  body-ops
                  (op1 249 [lbl-cont])
                  (op1 248 [lbl-cont])
                  (op1 128 [id-u32 id-i-next id-i (:u1 ids)])
                  (op1 249 [lbl-hdr])
                  (op1 248 [lbl-exit]))
                s-exit     (-> s-b
                               (assoc :ops (into (:ops s-hdr) loop-ops))
                               (assoc :cur-label lbl-exit))]
            (lower-form exit-expr (assoc env acc-sym id-acc) s-exit ids))

          :else
          (throw (str "proto23: unsupported form " head))))

      :else
      (throw (str "proto23: unsupported AST node " form)))))

(defn compile-defn-source->spirv
  "Proof-gated compilation of a literal Enchant `(defn name [x scale bias] body)`
   string straight into an executable SPIR-V 1.3 Vulkan compute shader!"
  [src local-x]
  (let [insp   (ec.anf/inspect src)
        summ   (first (:summaries insp))
        wits   (get-in insp [:deep :witnesses])]
    (when (not (:pure summ))
      (throw (str "proto23: refused impure defn " (:name summ))))
    (when (not (empty? wits))
      (throw (str "proto23: refused defn with concolic witnesses: " wits)))
    (let [form   (read-string src)
          fname  (nth (vec form) 1)
          params (nth (vec form) 2)
          body   (nth (vec form) 3)
          id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-f32 5 id-v3u 6
          id-pin-v3u 7 id-pin-u32 8 id-arr-f32 9 id-ssbo-st 10 id-psb-st 11 id-psb-f32 12
          id-c0 13 id-c1 14
          id-gid-var 15 id-in-var 16 id-par-var 17 id-out-var 18
          id-main 19 id-entry 20
          id-p-gidx 21 id-gidx 22
          id-p-in 23 id-x 24 id-p-sc 25 id-sc 26 id-p-bi 27 id-bi 28
          env    {(nth params 0) id-x
                  (nth params 1) id-sc
                  (nth params 2) id-bi}
          ids    {:bool id-bool :u32 id-u32 :f32 id-f32 :u0 id-c0 :u1 id-c1}
          st-end (lower-form body env {:next-id 29 :cur-label id-entry
                                       :const-map {} :const-ops [] :ops []} ids)
          res-id (:res-id st-end)
          p-out  (:next-id st-end)
          bound  (+ p-out 1)
          header [spirv/SPIRV_MAGIC spirv/SPIRV_VERSION_1_3 0x00454300 bound 0]
          words
          (vec
            (concat
              header
              (op1 17 [1]) (op1 14 [0 1])
              (op1 15 [5 id-main 0x6E69616D 0 id-gid-var])
              (op1 16 [id-main 17 local-x 1 1])
              (op1 71 [id-gid-var 11 28]) (op1 71 [id-arr-f32 6 4])
              (op1 72 [id-ssbo-st 0 35 0]) (op1 71 [id-ssbo-st 2])
              (op1 71 [id-in-var  34 0]) (op1 71 [id-in-var  33 0])
              (op1 71 [id-par-var 34 0]) (op1 71 [id-par-var 33 1])
              (op1 71 [id-out-var 34 0]) (op1 71 [id-out-var 33 2])
              (op1 19 [id-void]) (op1 33 [id-fn-t id-void]) (op1 20 [id-bool])
              (op1 21 [id-u32 32 0]) (op1 22 [id-f32 32]) (op1 23 [id-v3u id-u32 3])
              (op1 32 [id-pin-v3u 1 id-v3u]) (op1 32 [id-pin-u32 1 id-u32])
              (op1 29 [id-arr-f32 id-f32]) (op1 30 [id-ssbo-st id-arr-f32])
              (op1 32 [id-psb-st 12 id-ssbo-st]) (op1 32 [id-psb-f32 12 id-f32])
              (op1 43 [id-u32 id-c0 0]) (op1 43 [id-u32 id-c1 1])
              (:const-ops st-end)
              (op1 59 [id-pin-v3u id-gid-var 1])
              (op1 59 [id-psb-st id-in-var 12]) (op1 59 [id-psb-st id-par-var 12]) (op1 59 [id-psb-st id-out-var 12])
              (op1 54 [id-void id-main 0 id-fn-t])
              (op1 248 [id-entry])
              (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-c0]) (op1 61 [id-u32 id-gidx id-p-gidx])
              (op1 65 [id-psb-f32 id-p-in   id-in-var  id-c0 id-gidx]) (op1 61 [id-f32 id-x id-p-in])
              (op1 65 [id-psb-f32 id-p-sc   id-par-var id-c0 id-c0])   (op1 61 [id-f32 id-sc id-p-sc])
              (op1 65 [id-psb-f32 id-p-bi   id-par-var id-c0 id-c1])   (op1 61 [id-f32 id-bi id-p-bi])
              (:ops st-end)
              (op1 65 [id-psb-f32 p-out id-out-var id-c0 id-gidx]) (op1 62 [p-out res-id])
              (op1 253 []) (op1 56 [])))
          bytes  (spirv/words->le-bytes words)]
      {:fn fname :pure true :witnesses 0 :words words :bytes bytes
       :byte-len (* 4 (count words)) :hash (ec.crypto/sha256 bytes)})))

(defn approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

(def src-piecewise
  "(defn clamp-curve [x scale bias]
     (let [v (+ (* x scale) bias)]
       (if (> v 10.0)
         10.0
         (if (< v 0.0)
           0.0
           v))))")

(def src-iter-poly
  "(defn iter-poly [x scale bias]
     (loop [i 0 acc x]
       (if (< i 4)
         (recur (+ i 1)
                (let [scaled (* acc scale)]
                  (+ scaled bias)))
         acc)))")

(let [sh1  (compile-defn-source->spirv src-piecewise 64)
      sh2  (compile-defn-source->spirv src-iter-poly 64)
      info (ec.gpu/info)]
  (wb/assert-eq! "nested-if defn SPIR-V valid" (:ok (spirv/validate-words (:words sh1))) true)
  (wb/assert-eq! "loop-recur defn SPIR-V valid" (:ok (spirv/validate-words (:words sh2))) true)

  (when (:available info)
    (let [n     256
          xs    (mapv (fn [i] (- (* (double i) 0.1) 6.0)) (range n))
          b-in  (ec.gpu/alloc-ssbo xs)
          b-par (ec.gpu/alloc-ssbo [2.0 1.5 0.0 0.0])
          b-out (ec.gpu/alloc-ssbo (vec (repeat n 0.0)))]
      (try
        (let [us1  (ec.gpu/dispatch! (:bytes sh1) [b-in b-par b-out] 4)
              got1 (ec.gpu/read-ssbo b-out 0 n)]
          (dotimes [i n]
            (let [x   (nth xs i)
                  v   (+ (* x 2.0) 1.5)
                  exp (if (> v 10.0) 10.0 (if (< v 0.0) 0.0 v))]
              (wb/assert-eq! "nested-if GPU == CPU" (approx= (nth got1 i) exp 0.001) true)))

          (ec.gpu/patch-ssbo! b-par 0 [1.2 0.5])
          (let [us2  (ec.gpu/dispatch! (:bytes sh2) [b-in b-par b-out] 4)
                got2 (ec.gpu/read-ssbo b-out 0 n)]
            (dotimes [i n]
              (let [x   (nth xs i)
                    exp (loop [k 0 acc x]
                          (if (< k 4)
                            (recur (+ k 1) (+ (* acc 1.2) 0.5))
                            acc))]
                (wb/assert-eq! "loop-recur defn GPU == CPU" (approx= (nth got2 i) exp 0.01) true)))
            (println (str "[proto23_defn_to_cfg_spirv] PASS | LIVE GPU=" (first (:gpus info))
                          " | proof-gated unannotated defns compiled straight to SPIR-V 1.3!"
                          " | clamp-curve (let+nested if)=" (:byte-len sh1) "B (" us1 " us)"
                          " | iter-poly (loop/recur+let)=" (:byte-len sh2) "B (" us2 " us)"))))
        (finally
          (ec.gpu/free-ssbo! b-in)
          (ec.gpu/free-ssbo! b-par)
          (ec.gpu/free-ssbo! b-out))))))

(ns proto.spirv-dsl
  "100% Pure-Enchant SPIR-V 1.3 3D Graphics & Compute Shader Compiler DSL.

   Compiles composable Enchant shader functions (SDF primitives, PBR lighting,
   volumetric raymarching, ocean waves, ACES filmic tone mapping, SSBO loops)
   directly to validated Vulkan SPIR-V 1.3 binary modules — ZERO GLSL, ZERO
   shaderc, ZERO Rust compiler code!

   Every emitted shader targets Vulkan `compute.gpu/dispatch!` with:
     - Binding 0: `u32[]` output ARGB8888 (`0xFFRRGGBB`) framebuffer
     - Binding 1: `f32[]` uniform buffer (`[w, h, time, camX, camY, camZ, ...]`)"
  (:require [compute.backend.spirv :as spirv]))

;; ── Core SPIR-V 1.3 Opcodes & Constants ─────────────────────────────────────

(def OP_EXT_INST_IMPORT   11)
(def OP_EXT_INST          12)
(def OP_MEMORY_MODEL      14)
(def OP_ENTRY_POINT       15)
(def OP_EXECUTION_MODE    16)
(def OP_CAPABILITY        17)
(def OP_TYPE_VOID         19)
(def OP_TYPE_BOOL         20)
(def OP_TYPE_INT          21)
(def OP_TYPE_FLOAT        22)
(def OP_TYPE_VECTOR       23)
(def OP_TYPE_RT_ARRAY     29)
(def OP_TYPE_STRUCT       30)
(def OP_TYPE_POINTER      32)
(def OP_TYPE_FUNCTION     33)
(def OP_CONST_TRUE        41)
(def OP_CONST_FALSE       42)
(def OP_CONSTANT          43)
(def OP_CONST_COMPOSITE   44)
(def OP_FUNCTION          54)
(def OP_FUNCTION_END      56)
(def OP_VARIABLE          59)
(def OP_LOAD              61)
(def OP_STORE             62)
(def OP_ACCESS_CHAIN      65)
(def OP_DECORATE          71)
(def OP_MEMBER_DECORATE   72)
(def OP_COMPOSITE_CONSTRUCT 80)
(def OP_COMPOSITE_EXTRACT   81)
(def OP_CONVERT_F_TO_U   109)
(def OP_CONVERT_U_TO_F   112)
(def OP_FNEGATE          127)
(def OP_IADD             128)
(def OP_FADD             129)
(def OP_ISUB             130)
(def OP_FSUB             131)
(def OP_IMUL             132)
(def OP_FMUL             133)
(def OP_UDIV             134)
(def OP_FDIV             136)
(def OP_UMOD             137)
(def OP_VEC_TIMES_SCALAR 142)
(def OP_DOT              148)
(def OP_SELECT           169)
(def OP_ULESS_THAN       176)
(def OP_FORD_LT          184)
(def OP_FORD_GT          186)
(def OP_FORD_LE          188)
(def OP_FORD_GE          190)
(def OP_SHL              196)
(def OP_BIT_OR           197)
(def OP_LOOP_MERGE       246)
(def OP_SELECTION_MERGE  247)
(def OP_LABEL            248)
(def OP_BRANCH           249)
(def OP_BRANCH_COND      250)
(def OP_RETURN           253)

;; GLSL.std.450 Extended Instruction IDs
(def GLSL_FABS        4)
(def GLSL_FLOOR       8)
(def GLSL_FRACT      10)
(def GLSL_SIN        13)
(def GLSL_COS        14)
(def GLSL_POW        26)
(def GLSL_EXP        27)
(def GLSL_SQRT       31)
(def GLSL_FMIN       37)
(def GLSL_FMAX       40)
(def GLSL_FCLAMP     43)
(def GLSL_FMIX       46)
(def GLSL_SMOOTHSTEP 49)
(def GLSL_LENGTH     66)
(def GLSL_CROSS      68)
(def GLSL_NORMALIZE  69)
(def GLSL_REFLECT    71)

;; Storage Classes
(def SC_INPUT    1)
(def SC_FUNCTION 7)
(def SC_STORAGE 12)

(defn- op [opcode args]
  (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))

;; ── Shader Module Builder ───────────────────────────────────────────────────

(defn create-builder
  "Create a stateful SPIR-V 1.3 shader builder with deduplicated constants,
   typed SSBO bindings (`:u32` or `:f32`), GLSL.std.450 import, and automatic
   entry-block `OpVariable Function` hoisting."
  [binding-specs]
  (let [next-id (atom 1)
        alloc!  (fn [] (let [id @next-id] (swap! next-id inc) id))
        glsl-id (alloc!)
        ;; Core types
        t-void     (alloc!)
        t-fn       (alloc!)
        t-bool     (alloc!)
        t-u32      (alloc!)
        t-f32      (alloc!)
        t-v3u      (alloc!)
        t-v3f      (alloc!)
        ;; Input & Function pointer types
        t-pin-v3u  (alloc!)
        t-pin-u32  (alloc!)
        t-pfn-f32  (alloc!)
        t-pfn-u32  (alloc!)
        t-pfn-v3f  (alloc!)
        t-pfn-bool (alloc!)
        ;; StorageBuffer types for u32[] and f32[]
        t-arr-u32  (alloc!)
        t-st-u32   (alloc!)
        t-psb-stu  (alloc!)
        t-psb-u32  (alloc!)
        t-arr-f32  (alloc!)
        t-st-f32   (alloc!)
        t-psb-stf  (alloc!)
        t-psb-f32  (alloc!)
        ;; Globals
        v-gid      (alloc!)
        bindings   (mapv (fn [idx kind]
                           {:binding idx :kind kind :var-id (alloc!)})
                         (range (count binding-specs))
                         binding-specs)
        f-main     (alloc!)
        lbl-entry  (alloc!)
        b {:next-id next-id
           :alloc! alloc!
           :glsl glsl-id
           :types {:void t-void :fn t-fn :bool t-bool :u32 t-u32 :f32 t-f32
                   :v3u t-v3u :v3f t-v3f
                   :pin-v3u t-pin-v3u :pin-u32 t-pin-u32
                   :pfn-f32 t-pfn-f32 :pfn-u32 t-pfn-u32 :pfn-v3f t-pfn-v3f :pfn-bool t-pfn-bool
                   :arr-u32 t-arr-u32 :st-u32 t-st-u32 :psb-stu t-psb-stu :psb-u32 t-psb-u32
                   :arr-f32 t-arr-f32 :st-f32 t-st-f32 :psb-stf t-psb-stf :psb-f32 t-psb-f32}
           :v-gid v-gid
           :bindings bindings
           :f-main f-main
           :lbl-entry lbl-entry
           :consts-u32 (atom {})
           :consts-f32 (atom {})
           :consts-decls (atom [])
           :locals (atom [])
           :body (atom [])}]
    b))

(defn alloc-id! [b] ((:alloc! b)))
(defn ty [b k] (get (:types b) k))

(defn emit! [b opcode & args]
  (swap! (:body b) into (op opcode args))
  nil)

(defn u32-c [b n]
  (let [n (int n)
        m @(:consts-u32 b)]
    (if-let [id (get m n)]
      id
      (let [id (alloc-id! b)]
        (swap! (:consts-u32 b) assoc n id)
        (swap! (:consts-decls b) into (op OP_CONSTANT [(ty b :u32) id n]))
        id))))

(defn f32-c [b x]
  (let [bits (spirv/f64->ieee754-f32-u32 (double x))
        m @(:consts-f32 b)]
    (if-let [id (get m bits)]
      id
      (let [id (alloc-id! b)]
        (swap! (:consts-f32 b) assoc bits id)
        (swap! (:consts-decls b) into (op OP_CONSTANT [(ty b :f32) id bits]))
        id))))

(defn local-var!
  "Hoist an `OpVariable Function` declaration to the top of `lbl-entry` and initialize it."
  [b kind init-id]
  (let [ptr-ty (case kind
                 :f32  (ty b :pfn-f32)
                 :u32  (ty b :pfn-u32)
                 :v3f  (ty b :pfn-v3f)
                 :bool (ty b :pfn-bool))
        vid (alloc-id! b)]
    (swap! (:locals b) into (op OP_VARIABLE [ptr-ty vid SC_FUNCTION]))
    (when init-id
      (emit! b OP_STORE vid init-id))
    {:var-id vid :kind kind}))

(defn ld [b v]
  (let [r (alloc-id! b)]
    (emit! b OP_LOAD (ty b (:kind v)) r (:var-id v))
    r))

(defn st! [b v val-id]
  (emit! b OP_STORE (:var-id v) val-id)
  val-id)

;; ── Scalar & Vector Arithmetic Primitives ───────────────────────────────────

(defn binop [b opcode res-ty x y]
  (let [r (alloc-id! b)] (emit! b opcode res-ty r x y) r))

(defn unop [b opcode res-ty x]
  (let [r (alloc-id! b)] (emit! b opcode res-ty r x) r))

(defn glsl1 [b ext-op res-ty x]
  (let [r (alloc-id! b)] (emit! b OP_EXT_INST res-ty r (:glsl b) ext-op x) r))

(defn glsl2 [b ext-op res-ty x y]
  (let [r (alloc-id! b)] (emit! b OP_EXT_INST res-ty r (:glsl b) ext-op x y) r))

(defn glsl3 [b ext-op res-ty x y z]
  (let [r (alloc-id! b)] (emit! b OP_EXT_INST res-ty r (:glsl b) ext-op x y z) r))

;; f32 helpers
(defn f+ [b x y] (binop b OP_FADD (ty b :f32) x y))
(defn f- [b x y] (binop b OP_FSUB (ty b :f32) x y))
(defn f* [b x y] (binop b OP_FMUL (ty b :f32) x y))
(defn fdiv [b x y] (binop b OP_FDIV (ty b :f32) x y))
(defn fneg [b x] (unop b OP_FNEGATE (ty b :f32) x))
(defn fabs [b x] (glsl1 b GLSL_FABS (ty b :f32) x))
(defn ffloor [b x] (glsl1 b GLSL_FLOOR (ty b :f32) x))
(defn ffract [b x] (glsl1 b GLSL_FRACT (ty b :f32) x))
(defn fsin [b x] (glsl1 b GLSL_SIN (ty b :f32) x))
(defn fcos [b x] (glsl1 b GLSL_COS (ty b :f32) x))
(defn fsqrt [b x] (glsl1 b GLSL_SQRT (ty b :f32) x))
(defn fexp [b x] (glsl1 b GLSL_EXP (ty b :f32) x))
(defn fpow [b x y] (glsl2 b GLSL_POW (ty b :f32) x y))
(defn fmin [b x y] (glsl2 b GLSL_FMIN (ty b :f32) x y))
(defn fmax [b x y] (glsl2 b GLSL_FMAX (ty b :f32) x y))
(defn fclamp [b x lo hi] (glsl3 b GLSL_FCLAMP (ty b :f32) x lo hi))
(defn fmix [b x y a] (glsl3 b GLSL_FMIX (ty b :f32) x y a))
(defn fsmoothstep [b e0 e1 x] (glsl3 b GLSL_SMOOTHSTEP (ty b :f32) e0 e1 x))

(defn flt [b x y] (binop b OP_FORD_LT (ty b :bool) x y))
(defn fgt [b x y] (binop b OP_FORD_GT (ty b :bool) x y))
(defn fle [b x y] (binop b OP_FORD_LE (ty b :bool) x y))
(defn fge [b x y] (binop b OP_FORD_GE (ty b :bool) x y))
(defn fsel [b c t f]
  (let [r (alloc-id! b)] (emit! b OP_SELECT (ty b :f32) r c t f) r))

;; u32 helpers
(defn u+ [b x y] (binop b OP_IADD (ty b :u32) x y))
(defn u* [b x y] (binop b OP_IMUL (ty b :u32) x y))
(defn udiv [b x y] (binop b OP_UDIV (ty b :u32) x y))
(defn umod [b x y] (binop b OP_UMOD (ty b :u32) x y))
(defn ult [b x y] (binop b OP_ULESS_THAN (ty b :bool) x y))
(defn ushl [b x s] (binop b OP_SHL (ty b :u32) x s))
(defn uor [b x y] (binop b OP_BIT_OR (ty b :u32) x y))
(defn u->f [b x] (unop b OP_CONVERT_U_TO_F (ty b :f32) x))
(defn f->u [b x] (unop b OP_CONVERT_F_TO_U (ty b :u32) x))

;; vec3 helpers
(defn vec3 [b x y z]
  (let [r (alloc-id! b)] (emit! b OP_COMPOSITE_CONSTRUCT (ty b :v3f) r x y z) r))
(defn v3c [b x y z] (vec3 b (f32-c b x) (f32-c b y) (f32-c b z)))
(defn vx [b v] (let [r (alloc-id! b)] (emit! b OP_COMPOSITE_EXTRACT (ty b :f32) r v 0) r))
(defn vy [b v] (let [r (alloc-id! b)] (emit! b OP_COMPOSITE_EXTRACT (ty b :f32) r v 1) r))
(defn vz [b v] (let [r (alloc-id! b)] (emit! b OP_COMPOSITE_EXTRACT (ty b :f32) r v 2) r))
(defn v+ [b x y] (binop b OP_FADD (ty b :v3f) x y))
(defn v- [b x y] (binop b OP_FSUB (ty b :v3f) x y))
(defn v* [b x y] (binop b OP_FMUL (ty b :v3f) x y))
(defn vscale [b v s] (binop b OP_VEC_TIMES_SCALAR (ty b :v3f) v s))
(defn vneg [b v] (unop b OP_FNEGATE (ty b :v3f) v))
(defn vdot [b x y] (binop b OP_DOT (ty b :f32) x y))
(defn vlen [b v] (glsl1 b GLSL_LENGTH (ty b :f32) v))
(defn vnorm [b v] (glsl1 b GLSL_NORMALIZE (ty b :v3f) v))
(defn vcross [b x y] (glsl2 b GLSL_CROSS (ty b :v3f) x y))
(defn vreflect [b i n] (glsl2 b GLSL_REFLECT (ty b :v3f) i n))
(defn vabs [b v] (glsl1 b GLSL_FABS (ty b :v3f) v))
(defn vmax [b x y] (glsl2 b GLSL_FMAX (ty b :v3f) x y))
(defn vmin [b x y] (glsl2 b GLSL_FMIN (ty b :v3f) x y))
(defn vclamp [b v lo hi] (glsl3 b GLSL_FCLAMP (ty b :v3f) v lo hi))
(defn vmix [b x y a]
  (let [av (vec3 b a a a)]
    (glsl3 b GLSL_FMIX (ty b :v3f) x y av)))
(defn vpow [b v e] (glsl2 b GLSL_POW (ty b :v3f) v (vec3 b e e e)))
(defn vsel [b c t f]
  (let [r (alloc-id! b)] (emit! b OP_SELECT (ty b :v3f) r c t f) r))

;; ── SSBO Loads & Stores ─────────────────────────────────────────────────────

(defn gid-x [b]
  (let [p (alloc-id! b) r (alloc-id! b)]
    (emit! b OP_ACCESS_CHAIN (ty b :pin-u32) p (:v-gid b) (u32-c b 0))
    (emit! b OP_LOAD (ty b :u32) r p)
    r))

(defn ssbo-load-f32 [b bind-idx idx-u32]
  (let [var-id (:var-id (nth (:bindings b) bind-idx))
        p (alloc-id! b) r (alloc-id! b)]
    (emit! b OP_ACCESS_CHAIN (ty b :psb-f32) p var-id (u32-c b 0) idx-u32)
    (emit! b OP_LOAD (ty b :f32) r p)
    r))

(defn ssbo-store-u32! [b bind-idx idx-u32 val-u32]
  (let [var-id (:var-id (nth (:bindings b) bind-idx))
        p (alloc-id! b)]
    (emit! b OP_ACCESS_CHAIN (ty b :psb-u32) p var-id (u32-c b 0) idx-u32)
    (emit! b OP_STORE p val-u32)))

;; ── Structured Control Flow (`if-then`, `if-else`, `for-u32`) ───────────────

(defn if-then!
  "Structured SPIR-V `if (cond) { body-fn }`."
  [b cond-id body-fn]
  (let [lbl-t (alloc-id! b)
        lbl-m (alloc-id! b)]
    (emit! b OP_SELECTION_MERGE lbl-m 0)
    (emit! b OP_BRANCH_COND cond-id lbl-t lbl-m)
    (emit! b OP_LABEL lbl-t)
    (body-fn)
    (emit! b OP_BRANCH lbl-m)
    (emit! b OP_LABEL lbl-m)))

(defn if-else!
  "Structured SPIR-V `if (cond) { then-fn } else { else-fn }`."
  [b cond-id then-fn else-fn]
  (let [lbl-t (alloc-id! b)
        lbl-e (alloc-id! b)
        lbl-m (alloc-id! b)]
    (emit! b OP_SELECTION_MERGE lbl-m 0)
    (emit! b OP_BRANCH_COND cond-id lbl-t lbl-e)
    (emit! b OP_LABEL lbl-t)
    (then-fn)
    (emit! b OP_BRANCH lbl-m)
    (emit! b OP_LABEL lbl-e)
    (else-fn)
    (emit! b OP_BRANCH lbl-m)
    (emit! b OP_LABEL lbl-m)))

(defn for-u32!
  "Structured SPIR-V `for (i = 0; i < count-u32; i++) { (body-fn i-id) }`."
  [b count-u32 body-fn]
  (let [iv (local-var! b :u32 (u32-c b 0))
        lbl-hdr  (alloc-id! b)
        lbl-body (alloc-id! b)
        lbl-cont (alloc-id! b)
        lbl-exit (alloc-id! b)]
    (emit! b OP_BRANCH lbl-hdr)
    (emit! b OP_LABEL lbl-hdr)
    (let [cur (ld b iv)
          ok? (ult b cur count-u32)]
      (emit! b OP_LOOP_MERGE lbl-exit lbl-cont 0)
      (emit! b OP_BRANCH_COND ok? lbl-body lbl-exit)
      (emit! b OP_LABEL lbl-body)
      (body-fn cur)
      (emit! b OP_BRANCH lbl-cont)
      (emit! b OP_LABEL lbl-cont)
      (st! b iv (u+ b (ld b iv) (u32-c b 1)))
      (emit! b OP_BRANCH lbl-hdr)
      (emit! b OP_LABEL lbl-exit))))

;; ── Reusable Pure-Enchant 3D Graphics Combinators ───────────────────────────

(defn pack-argb8888
  "Convert linear HDR `vec3` -> ACES filmic tone map -> sRGB gamma -> `0xFFRRGGBB` u32."
  [b hdr-col]
  (let [;; ACES fitted filmic curve: (x*(2.51x + 0.03)) / (x*(2.43x + 0.59) + 0.14)
        c251 (v3c b 2.51 2.51 2.51)
        c003 (v3c b 0.03 0.03 0.03)
        c243 (v3c b 2.43 2.43 2.43)
        c059 (v3c b 0.59 0.59 0.59)
        c014 (v3c b 0.14 0.14 0.14)
        num  (v* b hdr-col (v+ b (v* b hdr-col c251) c003))
        den  (v+ b (v* b hdr-col (v+ b (v* b hdr-col c243) c059)) c014)
        ;; component-wise divide
        tm   (vec3 b
                   (fdiv b (vx b num) (vx b den))
                   (fdiv b (vy b num) (vy b den))
                   (fdiv b (vz b num) (vz b den)))
        cl   (vclamp b tm (v3c b 0.0 0.0 0.0) (v3c b 1.0 1.0 1.0))
        ;; sRGB gamma 1/2.2
        gm   (vpow b cl (f32-c b (/ 1.0 2.2)))
        c255 (f32-c b 255.0)
        r-u  (f->u b (f* b (vx b gm) c255))
        g-u  (f->u b (f* b (vy b gm) c255))
        b-u  (f->u b (f* b (vz b gm) c255))
        a-u  (u32-c b 4278190080)] ;; 0xFF000000
    (uor b a-u
         (uor b (ushl b r-u (u32-c b 16))
              (uor b (ushl b g-u (u32-c b 8)) b-u)))))

;; Pure-Enchant 3D Signed Distance Field (SDF) Primitives!

(defn sd-sphere [b p r]
  (f- b (vlen b p) r))

(defn sd-box [b p half-ext]
  (let [q (v- b (vabs b p) half-ext)
        z (v3c b 0.0 0.0 0.0)
        out-d (vlen b (vmax b q z))
        in-d  (fmin b (fmax b (vx b q) (fmax b (vy b q) (vz b q))) (f32-c b 0.0))]
    (f+ b out-d in-d)))

(defn sd-torus
  "Torus in XZ plane centered at origin with major radius `ra`, minor radius `rb`."
  [b p ra rb]
  (let [px (vx b p) py (vy b p) pz (vz b p)
        q-x (f- b (fsqrt b (f+ b (f* b px px) (f* b pz pz))) ra)]
    (f- b (fsqrt b (f+ b (f* b q-x q-x) (f* b py py))) rb)))

(defn sd-cylinder-y
  "Capped vertical cylinder around Y axis with radius `r` and half-height `h`."
  [b p r h]
  (let [px (vx b p) py (vy b p) pz (vz b p)
        dx (f- b (fsqrt b (f+ b (f* b px px) (f* b pz pz))) r)
        dy (f- b (fabs b py) h)
        mx (fmax b dx (f32-c b 0.0))
        my (fmax b dy (f32-c b 0.0))]
    (f+ b (fmin b (fmax b dx dy) (f32-c b 0.0))
        (fsqrt b (f+ b (f* b mx mx) (f* b my my))))))

(defn sd-octahedron
  "Exact L1 octahedron / crystal monolith centered at origin of size `s`."
  [b p s]
  (let [ap (vabs b p)]
    (f* b (f- b (f+ b (vx b ap) (f+ b (vy b ap) (vz b ap))) s)
        (f32-c b 0.57735027))))

(defn op-smin
  "Polynomial smooth minimum (organic blending between SDF shapes!)."
  [b d1 d2 k]
  (let [h (fclamp b (f+ b (f32-c b 0.5)
                        (fdiv b (f* b (f32-c b 0.5) (f- b d2 d1)) k))
                  (f32-c b 0.0) (f32-c b 1.0))]
    (f- b (fmix b d2 d1 h)
        (f* b (f* b k h) (f- b (f32-c b 1.0) h)))))

(defn sd-capsule
  "3D line-segment capsule from point `a` to point `b-pt` with radius `r` (used for 3D glowing Multiverse arcs!)."
  [b p a b-pt r]
  (let [pa (v- b p a)
        ba (v- b b-pt a)
        h  (fclamp b (fdiv b (vdot b pa ba) (fmax b (vdot b ba ba) (f32-c b 1.0e-5)))
                   (f32-c b 0.0) (f32-c b 1.0))]
    (f- b (vlen b (v- b pa (vscale b ba h))) r)))

;; ── Finalize Builder -> Validated SPIR-V 1.3 Binary ─────────────────────────

(defn build-shader
  "Assemble the complete SPIR-V 1.3 GLCompute binary module from `b`."
  ([b] (build-shader b 64))
  ([b local-x]
   (let [decs (atom [])
         emit-d! (fn [opcode & args] (swap! decs into (op opcode args)))
         t-decls (atom [])
         emit-t! (fn [opcode & args] (swap! t-decls into (op opcode args)))
         ;; Decorations
         _ (emit-d! OP_DECORATE (:v-gid b) 11 28)               ;; BuiltIn GlobalInvocationId
         _ (emit-d! OP_DECORATE (ty b :arr-u32) 6 4)            ;; ArrayStride 4
         _ (emit-d! OP_MEMBER_DECORATE (ty b :st-u32) 0 35 0)   ;; Offset 0
         _ (emit-d! OP_DECORATE (ty b :st-u32) 2)               ;; Block
         _ (emit-d! OP_DECORATE (ty b :arr-f32) 6 4)            ;; ArrayStride 4
         _ (emit-d! OP_MEMBER_DECORATE (ty b :st-f32) 0 35 0)   ;; Offset 0
         _ (emit-d! OP_DECORATE (ty b :st-f32) 2)               ;; Block
         _ (doseq [{:keys [binding var-id]} (:bindings b)]
             (emit-d! OP_DECORATE var-id 34 0)                  ;; DescriptorSet 0
             (emit-d! OP_DECORATE var-id 33 binding))           ;; Binding N
         ;; Types
         _ (emit-t! OP_TYPE_VOID (ty b :void))
         _ (emit-t! OP_TYPE_FUNCTION (ty b :fn) (ty b :void))
         _ (emit-t! OP_TYPE_BOOL (ty b :bool))
         _ (emit-t! OP_TYPE_INT (ty b :u32) 32 0)
         _ (emit-t! OP_TYPE_FLOAT (ty b :f32) 32)
         _ (emit-t! OP_TYPE_VECTOR (ty b :v3u) (ty b :u32) 3)
         _ (emit-t! OP_TYPE_VECTOR (ty b :v3f) (ty b :f32) 3)
         _ (emit-t! OP_TYPE_POINTER (ty b :pin-v3u) SC_INPUT (ty b :v3u))
         _ (emit-t! OP_TYPE_POINTER (ty b :pin-u32) SC_INPUT (ty b :u32))
         _ (emit-t! OP_TYPE_POINTER (ty b :pfn-f32) SC_FUNCTION (ty b :f32))
         _ (emit-t! OP_TYPE_POINTER (ty b :pfn-u32) SC_FUNCTION (ty b :u32))
         _ (emit-t! OP_TYPE_POINTER (ty b :pfn-v3f) SC_FUNCTION (ty b :v3f))
         _ (emit-t! OP_TYPE_POINTER (ty b :pfn-bool) SC_FUNCTION (ty b :bool))
         _ (emit-t! OP_TYPE_RT_ARRAY (ty b :arr-u32) (ty b :u32))
         _ (emit-t! OP_TYPE_STRUCT (ty b :st-u32) (ty b :arr-u32))
         _ (emit-t! OP_TYPE_POINTER (ty b :psb-stu) SC_STORAGE (ty b :st-u32))
         _ (emit-t! OP_TYPE_POINTER (ty b :psb-u32) SC_STORAGE (ty b :u32))
         _ (emit-t! OP_TYPE_RT_ARRAY (ty b :arr-f32) (ty b :f32))
         _ (emit-t! OP_TYPE_STRUCT (ty b :st-f32) (ty b :arr-f32))
         _ (emit-t! OP_TYPE_POINTER (ty b :psb-stf) SC_STORAGE (ty b :st-f32))
         _ (emit-t! OP_TYPE_POINTER (ty b :psb-f32) SC_STORAGE (ty b :f32))
         ;; Global variables (Input + StorageBuffers)
         globals (atom [])
         _ (swap! globals into (op OP_VARIABLE [(ty b :pin-v3u) (:v-gid b) SC_INPUT]))
         _ (doseq [{:keys [kind var-id]} (:bindings b)]
             (swap! globals into (op OP_VARIABLE [(ty b (if (= kind :u32) :psb-stu :psb-stf))
                                                  var-id SC_STORAGE])))
         ;; Entry point interface lists Input var (SPIR-V 1.3)
         bound @(:next-id b)
         header [spirv/SPIRV_MAGIC spirv/SPIRV_VERSION_1_3 spirv/ENCHANT_GEN_ID bound 0]
         preamble (reduce into []
                          [(op OP_CAPABILITY [spirv/CAP_SHADER])
                           (op OP_EXT_INST_IMPORT (into [(:glsl b)] (spirv/encode-utf8-words "GLSL.std.450")))
                           (op OP_MEMORY_MODEL [spirv/ADDR_LOGICAL spirv/MEM_GLSL450])
                           (op OP_ENTRY_POINT (into [spirv/EXEC_GLCOMPUTE (:f-main b)]
                                                    (into (spirv/encode-utf8-words "main") [(:v-gid b)])))
                           (op OP_EXECUTION_MODE [(:f-main b) spirv/MODE_LOCAL_SIZE local-x 1 1])])
         fn-hdr (reduce into []
                        [(op OP_FUNCTION [(ty b :void) (:f-main b) 0 (ty b :fn)])
                         (op OP_LABEL [(:lbl-entry b)])])
         fn-end (reduce into []
                        [(op OP_RETURN [])
                         (op OP_FUNCTION_END [])])
         words (reduce into [] [header preamble @decs @t-decls @(:consts-decls b) @globals
                                fn-hdr @(:locals b) @(:body b) fn-end])
         bytes (spirv/words->le-bytes words)]
     {:words words
      :bytes bytes
      :word-count (count words)
      :byte-len (* 4 (count words))
      :local-x local-x
      :validation (spirv/validate-words words)})))

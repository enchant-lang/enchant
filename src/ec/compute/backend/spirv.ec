(ns ^:native ec.compute.backend.spirv)

;; ============================================================================
;; ec.compute.backend.spirv — 100% Pure Enchant Cross-Vendor SPIR-V 1.3 Compute Binary Emitter
;;            & Offline Structural Validator (Vulkan / WebGPU / AMD / Intel / Apple)
;;
;; Emits valid little-endian SPIR-V 1.3 word streams directly from declarative
;; Enchant kernel descriptors with ZERO lines of Rust emitter code!
;; ============================================================================

(def SPIRV_MAGIC       119734787) ;; 0x07230203
(def SPIRV_VERSION_1_3 66304)     ;; 0x00010300
(def ENCHANT_GEN_ID    1162756947) ;; "ENCT"

;; SPIR-V Opcodes (Khronos SPIR-V 1.3 Spec)
(def OP_CAPABILITY     17)
(def OP_MEMORY_MODEL   14)
(def OP_ENTRY_POINT    15)
(def OP_EXECUTION_MODE 16)
(def OP_TYPE_VOID      19)
(def OP_TYPE_FLOAT     22)
(def OP_TYPE_FUNCTION  33)
(def OP_CONSTANT       43)
(def OP_FUNCTION       54)
(def OP_FUNCTION_END   56)
(def OP_FADD           129)
(def OP_FSUB           131)
(def OP_FMUL           133)
(def OP_LABEL          248)
(def OP_RETURN         253)

(def CAP_SHADER        1)
(def ADDR_LOGICAL      0)
(def MEM_GLSL450       1)
(def EXEC_GLCOMPUTE    5)
(def MODE_LOCAL_SIZE   17)

(defn inst
  "Pack a SPIR-V instruction word `((word-count << 16) | opcode)` followed by operand words."
  [opcode operands]
  (let [wc   (+ 1 (count operands))
        head (+ (* wc 65536) opcode)]
    (into [head] operands)))

(defn encode-utf8-words
  "Pack a NUL-terminated ASCII/UTF-8 string into little-endian SPIR-V u32 words."
  [s]
  (let [n     (ec.str/byte-size s)
        bytes (loop [i 0 acc []]
                (if (< i n)
                  (recur (+ i 1) (conj acc (ec.data.bytes/at s i)))
                  (conj acc 0)))
        rem4  (rem (count bytes) 4)
        padded (if (= rem4 0)
                 bytes
                 (loop [k (- 4 rem4) acc bytes]
                   (if (> k 0) (recur (- k 1) (conj acc 0)) acc)))]
    (loop [i 0 out []]
      (if (< i (count padded))
        (let [w (+ (nth padded i)
                   (* (nth padded (+ i 1)) 256)
                   (* (nth padded (+ i 2)) 65536)
                   (* (nth padded (+ i 3)) 16777216))]
          (recur (+ i 4) (conj out w)))
        out))))

(defn u32->le4 [w]
  (let [b0 (rem w 256)
        w1 (quot w 256)
        b1 (rem w1 256)
        w2 (quot w1 256)
        b2 (rem w2 256)
        b3 (rem (quot w2 256) 256)]
    [b0 b1 b2 b3]))

(defn words->le-bytes
  "Serialize a vector of u32 SPIR-V words into an exact 4*N-byte little-endian buffer."
  [words]
  (let [bytes (reduce (fn [acc w] (into acc (u32->le4 w))) [] words)]
    (ec.data.bytes/from-iolist bytes)))

(defn emit-compute-kernel
  "Emit a valid SPIR-V 1.3 GLCompute binary module for a pure kernel descriptor:
   `{:name \"main\" :local-size [64 1 1] :op :fadd|:fmul|:fsub}`.
   Returns `{:words [...] :bytes <binary> :word-count N :byte-len B :bound ID}`."
  [spec]
  (let [kname    (or (:name spec) "main")
        ls       (or (:local-size spec) [64 1 1])
        op-kw    (or (:op spec) :fadd)
        alu-op   (cond
                   (= op-kw :fmul) OP_FMUL
                   (= op-kw :fsub) OP_FSUB
                   :else           OP_FADD)
        ;; SSA IDs:
        ;; %1 = void, %2 = fn() -> void, %3 = f32, %4 = const 1.0f (0x3f800000),
        ;; %5 = const 2.0f (0x40000000), %6 = main fn, %7 = entry label, %8 = alu result
        id-void  1
        id-fn-ty 2
        id-f32   3
        id-c1    4
        id-c2    5
        id-main  6
        id-lbl   7
        id-res   8
        bound    9
        name-ws  (encode-utf8-words kname)
        header   [SPIRV_MAGIC SPIRV_VERSION_1_3 ENCHANT_GEN_ID bound 0]
        body     (reduce into
                   []
                   [(inst OP_CAPABILITY     [CAP_SHADER])
                    (inst OP_MEMORY_MODEL   [ADDR_LOGICAL MEM_GLSL450])
                    (inst OP_ENTRY_POINT    (into [EXEC_GLCOMPUTE id-main] name-ws))
                    (inst OP_EXECUTION_MODE [id-main MODE_LOCAL_SIZE (nth ls 0) (nth ls 1) (nth ls 2)])
                    (inst OP_TYPE_VOID      [id-void])
                    (inst OP_TYPE_FUNCTION  [id-fn-ty id-void])
                    (inst OP_TYPE_FLOAT     [id-f32 32])
                    (inst OP_CONSTANT       [id-f32 id-c1 1065353216]) ;; IEEE-754 1.0f
                    (inst OP_CONSTANT       [id-f32 id-c2 1073741824]) ;; IEEE-754 2.0f
                    (inst OP_FUNCTION       [id-void id-main 0 id-fn-ty])
                    (inst OP_LABEL          [id-lbl])
                    (inst alu-op            [id-f32 id-res id-c1 id-c2])
                    (inst OP_RETURN         [])
                    (inst OP_FUNCTION_END   [])])
        words    (into header body)
        bytes    (words->le-bytes words)]
    {:words      words
     :bytes      bytes
     :word-count (count words)
     :byte-len   (ec.str/byte-size bytes)
     :bound      bound}))

(defn validate-words
  "Structurally validate a SPIR-V 1.3 binary word stream:
   checks header magic, version, bound > 0, and exact instruction word-count framing."
  [words]
  (cond
    (< (count words) 5)
    {:ok false :error :header-too-short}

    (not= (nth words 0) SPIRV_MAGIC)
    {:ok false :error :bad-magic :got (nth words 0)}

    (not= (nth words 1) SPIRV_VERSION_1_3)
    {:ok false :error :bad-version :got (nth words 1)}

    (<= (nth words 3) 0)
    {:ok false :error :invalid-bound}

    :else
    (let [n (count words)]
      (loop [pc 5 inst-count 0]
        (if (= pc n)
          {:ok true :instructions inst-count :words n :bound (nth words 3)}
          (let [w  (nth words pc)
                wc (quot w 65536)]
            (if (or (<= wc 0) (> (+ pc wc) n))
              {:ok false :error :truncated-instruction :pc pc :word-count wc}
              (recur (+ pc wc) (+ inst-count 1)))))))))

(defn emit-ssbo-kernel
  "Compile a real executable SPIR-V 1.3 GLCompute SSBO shader in 100% pure Enchant.
   Bindings (DescriptorSet 0):
     Binding 0 = input f32[]   (in)
     Binding 1 = params f32[]  (params[0]=scale, params[1]=bias)
     Binding 2 = output f32[]  (out)
   `mode` `:affine` emits `out[gid] = in[gid] * scale + bias`.
   `mode` `:quad`   emits `out[gid] = (in[gid] * in[gid]) * scale + bias`."
  ([mode] (emit-ssbo-kernel mode 64))
  ([mode local-x]
   (let [op1 (fn [opcode args]
               (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))
         id-void 1 id-fn-t 2 id-u32 3 id-f32 4 id-v3u 5
         id-pin-v3u 6 id-pin-u32 7 id-arr-f32 8 id-ssbo-st 9
         id-psb-st 10 id-psb-f32 11 id-c0 12 id-c1 13
         id-gid-var 14 id-in-var 15 id-par-var 16 id-out-var 17
         id-main 18 id-entry 19 id-p-gidx 20 id-gidx 21
         id-p-in 22 id-x 23 id-p-sc 24 id-sc 25
         id-p-bi 26 id-bi 27 id-x2 28 id-prod 29 id-res 30 id-p-out 31
         bound 32
         header [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
         alu    (if (= mode :quad)
                  (vec (concat (op1 133 [id-f32 id-x2   id-x  id-x])
                               (op1 133 [id-f32 id-prod id-x2 id-sc])
                               (op1 129 [id-f32 id-res  id-prod id-bi])))
                  (vec (concat (op1 133 [id-f32 id-prod id-x    id-sc])
                               (op1 129 [id-f32 id-res  id-prod id-bi]))))
         words  (vec
                  (concat
                    header
                    (op1 17 [1])
                    (op1 14 [0 1])
                    (op1 15 [5 id-main 0x6E69616D 0 id-gid-var])
                    (op1 16 [id-main 17 local-x 1 1])
                    (op1 71 [id-gid-var 11 28])
                    (op1 71 [id-arr-f32 6 4])
                    (op1 72 [id-ssbo-st 0 35 0])
                    (op1 71 [id-ssbo-st 2])
                    (op1 71 [id-in-var  34 0])
                    (op1 71 [id-in-var  33 0])
                    (op1 71 [id-par-var 34 0])
                    (op1 71 [id-par-var 33 1])
                    (op1 71 [id-out-var 34 0])
                    (op1 71 [id-out-var 33 2])
                    (op1 19 [id-void])
                    (op1 33 [id-fn-t id-void])
                    (op1 21 [id-u32 32 0])
                    (op1 22 [id-f32 32])
                    (op1 23 [id-v3u id-u32 3])
                    (op1 32 [id-pin-v3u 1 id-v3u])
                    (op1 32 [id-pin-u32 1 id-u32])
                    (op1 29 [id-arr-f32 id-f32])
                    (op1 30 [id-ssbo-st id-arr-f32])
                    (op1 32 [id-psb-st  12 id-ssbo-st])
                    (op1 32 [id-psb-f32 12 id-f32])
                    (op1 43 [id-u32 id-c0 0])
                    (op1 43 [id-u32 id-c1 1])
                    (op1 59 [id-pin-v3u id-gid-var 1])
                    (op1 59 [id-psb-st  id-in-var  12])
                    (op1 59 [id-psb-st  id-par-var 12])
                    (op1 59 [id-psb-st  id-out-var 12])
                    (op1 54 [id-void id-main 0 id-fn-t])
                    (op1 248 [id-entry])
                    (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-c0])
                    (op1 61 [id-u32     id-gidx   id-p-gidx])
                    (op1 65 [id-psb-f32 id-p-in   id-in-var id-c0 id-gidx])
                    (op1 61 [id-f32     id-x      id-p-in])
                    (op1 65 [id-psb-f32 id-p-sc   id-par-var id-c0 id-c0])
                    (op1 61 [id-f32     id-sc     id-p-sc])
                    (op1 65 [id-psb-f32 id-p-bi   id-par-var id-c0 id-c1])
                    (op1 61 [id-f32     id-bi     id-p-bi])
                    alu
                    (op1 65 [id-psb-f32 id-p-out  id-out-var id-c0 id-gidx])
                    (op1 62 [id-p-out id-res])
                    (op1 253 [])
                    (op1 56 [])))
         bytes  (words->le-bytes words)]
     {:mode       mode
      :local-x    local-x
      :words      words
      :bytes      bytes
      :word-count (count words)
      :byte-len   (* 4 (count words))
      :hash       (ec.io.crypto/sha256 bytes)
      :bound      bound})))

(defn f64->ieee754-f32-u32
  "Pure-Enchant IEEE-754 single-precision float32 bit encoder."
  [v]
  (let [fv (double v)]
    (if (= fv 0.0)
      0
      (let [sign  (if (< fv 0.0) 1 0)
            abs-v (if (< fv 0.0) (- 0.0 fv) fv)
            pair  (loop [m abs-v e 127]
                    (cond
                      (>= m 2.0) (recur (/ m 2.0) (+ e 1))
                      (< m 1.0)  (recur (* m 2.0) (- e 1))
                      :else      [m e]))
            norm  (first pair)
            exp   (second pair)
            frac  (int (+ (* (- norm 1.0) 8388608.0) 0.5))]
        (+ (* sign 2147483648) (* exp 8388608) frac)))))

(defn emit-dirty-ssbo-kernel
  "Emit a 4-binding SPIR-V 1.3 dirty-index GLCompute shader for true O(|Delta|)
   GPU DBSP via `vkCmdDispatchIndirect`:
     Binding 0 = in f32[], Binding 1 = params f32[], Binding 2 = out f32[],
     Binding 3 = dirty_indices u32[].
   Each thread processes `idx = dirty_indices[gid]` -> `out[idx] = in[idx] * scale + bias`."
  ([] (emit-dirty-ssbo-kernel 64))
  ([local-x]
   (let [op1 (fn [opcode args]
               (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))
         id-void 1 id-fn-t 2 id-u32 3 id-f32 4 id-v3u 5
         id-pin-v3u 6 id-pin-u32 7
         id-arr-f32 8 id-ssbo-f32 9 id-psb-f32-st 10 id-psb-f32 11
         id-arr-u32 12 id-ssbo-u32 13 id-psb-u32-st 14 id-psb-u32 15
         id-c0 16 id-c1 17
         id-gid-var 18 id-in-var 19 id-par-var 20 id-out-var 21 id-dirty-var 22
         id-main 23 id-entry 24
         id-p-gidx 25 id-gidx 26
         id-p-didx 27 id-idx 28
         id-p-in 29 id-x 30
         id-p-sc 31 id-sc 32
         id-p-bi 33 id-bi 34
         id-prod 35 id-res 36
         id-p-out 37
         bound 38
         header [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
         words
         (vec
           (concat
             header
             (op1 17 [1])
             (op1 14 [0 1])
             (op1 15 [5 id-main 0x6E69616D 0 id-gid-var])
             (op1 16 [id-main 17 local-x 1 1])
             (op1 71 [id-gid-var 11 28])
             (op1 71 [id-arr-f32 6 4])
             (op1 72 [id-ssbo-f32 0 35 0])
             (op1 71 [id-ssbo-f32 2])
             (op1 71 [id-arr-u32 6 4])
             (op1 72 [id-ssbo-u32 0 35 0])
             (op1 71 [id-ssbo-u32 2])
             (op1 71 [id-in-var    34 0]) (op1 71 [id-in-var    33 0])
             (op1 71 [id-par-var   34 0]) (op1 71 [id-par-var   33 1])
             (op1 71 [id-out-var   34 0]) (op1 71 [id-out-var   33 2])
             (op1 71 [id-dirty-var 34 0]) (op1 71 [id-dirty-var 33 3])
             (op1 19 [id-void])
             (op1 33 [id-fn-t id-void])
             (op1 21 [id-u32 32 0])
             (op1 22 [id-f32 32])
             (op1 23 [id-v3u id-u32 3])
             (op1 32 [id-pin-v3u 1 id-v3u])
             (op1 32 [id-pin-u32 1 id-u32])
             (op1 29 [id-arr-f32 id-f32])
             (op1 30 [id-ssbo-f32 id-arr-f32])
             (op1 32 [id-psb-f32-st 12 id-ssbo-f32])
             (op1 32 [id-psb-f32    12 id-f32])
             (op1 29 [id-arr-u32 id-u32])
             (op1 30 [id-ssbo-u32 id-arr-u32])
             (op1 32 [id-psb-u32-st 12 id-ssbo-u32])
             (op1 32 [id-psb-u32    12 id-u32])
             (op1 43 [id-u32 id-c0 0])
             (op1 43 [id-u32 id-c1 1])
             (op1 59 [id-pin-v3u    id-gid-var   1])
             (op1 59 [id-psb-f32-st id-in-var    12])
             (op1 59 [id-psb-f32-st id-par-var   12])
             (op1 59 [id-psb-f32-st id-out-var   12])
             (op1 59 [id-psb-u32-st id-dirty-var 12])
             (op1 54 [id-void id-main 0 id-fn-t])
             (op1 248 [id-entry])
             (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-c0])
             (op1 61 [id-u32     id-gidx   id-p-gidx])
             (op1 65 [id-psb-u32 id-p-didx id-dirty-var id-c0 id-gidx])
             (op1 61 [id-u32     id-idx    id-p-didx])
             (op1 65 [id-psb-f32 id-p-in   id-in-var    id-c0 id-idx])
             (op1 61 [id-f32     id-x      id-p-in])
             (op1 65 [id-psb-f32 id-p-sc   id-par-var   id-c0 id-c0])
             (op1 61 [id-f32     id-sc     id-p-sc])
             (op1 65 [id-psb-f32 id-p-bi   id-par-var   id-c0 id-c1])
             (op1 61 [id-f32     id-bi     id-p-bi])
             (op1 133 [id-f32 id-prod id-x    id-sc])
             (op1 129 [id-f32 id-res  id-prod id-bi])
             (op1 65  [id-psb-f32 id-p-out id-out-var id-c0 id-idx])
             (op1 62  [id-p-out id-res])
             (op1 253 [])
             (op1 56 [])))
         bytes (words->le-bytes words)]
     {:mode       :dirty-affine
      :local-x    local-x
      :words      words
      :bytes      bytes
      :word-count (count words)
      :byte-len   (* 4 (count words))
      :hash       (ec.io.crypto/sha256 bytes)
      :bound      bound})))

(def EXPR_ALU_OPS {:+ 129 :- 131 :* 133 :/ 136})

(defn compile-expr-kernel
  "Compile an arbitrary pure numeric Enchant expression AST over `:x`, `:scale`,
   `:bias`, float literals, and nested `[:+ | :- | :* | :/ lhs rhs]` into a
   complete, executable SPIR-V 1.3 GLCompute SSBO binary in 100% pure Enchant."
  ([ast] (compile-expr-kernel ast 64))
  ([ast local-x]
   (let [op1 (fn [opcode args]
               (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))
         id-void 1 id-fn-t 2 id-u32 3 id-f32 4 id-v3u 5
         id-pin-v3u 6 id-pin-u32 7 id-arr-f32 8 id-ssbo-st 9
         id-psb-st 10 id-psb-f32 11 id-c0 12 id-c1 13
         id-gid-var 14 id-in-var 15 id-par-var 16 id-out-var 17
         id-main 18 id-entry 19 id-p-gidx 20 id-gidx 21
         id-p-in 22 id-x 23 id-p-sc 24 id-sc 25 id-p-bi 26 id-bi 27
         lower (fn lower-rec [node st]
                 (cond
                   (= node :x)     (assoc st :res-id id-x)
                   (= node :scale) (assoc st :res-id id-sc)
                   (= node :bias)  (assoc st :res-id id-bi)

                   (number? node)
                   (let [bits (f64->ieee754-f32-u32 node)
                         prev (get (:const-map st) bits)]
                     (if prev
                       (assoc st :res-id prev)
                       (let [cid (:next-id st)]
                         (-> st
                             (assoc :next-id (+ cid 1))
                             (assoc :const-map (assoc (:const-map st) bits cid))
                             (assoc :const-ops (into (:const-ops st) (op1 43 [id-f32 cid bits])))
                             (assoc :res-id cid)))))

                   (vector? node)
                   (let [opc (get EXPR_ALU_OPS (nth node 0))
                         st1 (lower-rec (nth node 1) st)
                         lid (:res-id st1)
                         st2 (lower-rec (nth node 2) st1)
                         rid (:res-id st2)
                         oid (:next-id st2)]
                     (if (nil? opc)
                       (throw (str "ec.compute.backend.spirv/compile-expr-kernel: unsupported op " (nth node 0)))
                       (-> st2
                           (assoc :next-id (+ oid 1))
                           (assoc :alu-ops (into (:alu-ops st2) (op1 opc [id-f32 oid lid rid])))
                           (assoc :res-id oid))))

                   :else
                   (throw (str "ec.compute.backend.spirv/compile-expr-kernel: unsupported AST node " node))))
         lowered (lower ast {:next-id 28 :const-map {} :const-ops [] :alu-ops []})
         res-id  (:res-id lowered)
         p-out   (:next-id lowered)
         bound   (+ p-out 1)
         header  [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
         words
         (vec
           (concat
             header
             (op1 17 [1])
             (op1 14 [0 1])
             (op1 15 [5 id-main 0x6E69616D 0 id-gid-var])
             (op1 16 [id-main 17 local-x 1 1])
             (op1 71 [id-gid-var 11 28])
             (op1 71 [id-arr-f32 6 4])
             (op1 72 [id-ssbo-st 0 35 0])
             (op1 71 [id-ssbo-st 2])
             (op1 71 [id-in-var  34 0]) (op1 71 [id-in-var  33 0])
             (op1 71 [id-par-var 34 0]) (op1 71 [id-par-var 33 1])
             (op1 71 [id-out-var 34 0]) (op1 71 [id-out-var 33 2])
             (op1 19 [id-void])
             (op1 33 [id-fn-t id-void])
             (op1 21 [id-u32 32 0])
             (op1 22 [id-f32 32])
             (op1 23 [id-v3u id-u32 3])
             (op1 32 [id-pin-v3u 1 id-v3u])
             (op1 32 [id-pin-u32 1 id-u32])
             (op1 29 [id-arr-f32 id-f32])
             (op1 30 [id-ssbo-st id-arr-f32])
             (op1 32 [id-psb-st  12 id-ssbo-st])
             (op1 32 [id-psb-f32 12 id-f32])
             (op1 43 [id-u32 id-c0 0])
             (op1 43 [id-u32 id-c1 1])
             (:const-ops lowered)
             (op1 59 [id-pin-v3u id-gid-var 1])
             (op1 59 [id-psb-st  id-in-var  12])
             (op1 59 [id-psb-st  id-par-var 12])
             (op1 59 [id-psb-st  id-out-var 12])
             (op1 54 [id-void id-main 0 id-fn-t])
             (op1 248 [id-entry])
             (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-c0])
             (op1 61 [id-u32     id-gidx   id-p-gidx])
             (op1 65 [id-psb-f32 id-p-in   id-in-var id-c0 id-gidx])
             (op1 61 [id-f32     id-x      id-p-in])
             (op1 65 [id-psb-f32 id-p-sc   id-par-var id-c0 id-c0])
             (op1 61 [id-f32     id-sc     id-p-sc])
             (op1 65 [id-psb-f32 id-p-bi   id-par-var id-c0 id-c1])
             (op1 61 [id-f32     id-bi     id-p-bi])
             (:alu-ops lowered)
             (op1 65 [id-psb-f32 p-out id-out-var id-c0 id-gidx])
             (op1 62 [p-out res-id])
             (op1 253 [])
             (op1 56 [])))
         bytes (words->le-bytes words)]
     {:mode       :expr
      :local-x    local-x
      :words      words
      :bytes      bytes
      :word-count (count words)
      :byte-len   (* 4 (count words))
      :hash       (ec.io.crypto/sha256 bytes)
      :bound      bound})))

(defn emit-atomic-group-sum-kernel
  "Emit an executable SPIR-V 1.3 `OpAtomicIAdd` GPU DBSP incremental group-sum
   shader (Binding 0 = delta_groups u32[], Binding 1 = delta_amounts i32[],
   Binding 2 = persistent VRAM group_totals i32[]). With lookup enabled, binding 3
   maps dense join keys to output groups before the atomic add."
  ([] (emit-atomic-group-sum-kernel 64))
  ([local-x] (emit-atomic-group-sum-kernel local-x false))
  ([local-x lookup?]
   (let [op1 (fn [opcode args]
               (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))
         id-void 1 id-fn-t 2 id-u32 3 id-i32 4 id-v3u 5
         id-pin-v3u 6 id-pin-u32 7
         id-arr-u32 8  id-ssbo-u32 9  id-psb-u32-st 10 id-psb-u32 11
         id-arr-i32 12 id-ssbo-i32 13 id-psb-i32-st 14 id-psb-i32 15
         id-c0 16 id-c1 17
         id-gid-var 18 id-grp-var 19 id-amt-var 20 id-tot-var 21
         id-main 22 id-entry 23
         id-p-gidx 24 id-gidx 25 id-p-grp 26 id-grp 27 id-p-amt 28 id-amt 29
         id-p-tot 30 id-old 31
         id-lookup 32 id-p-slot 33 id-slot 34
         bound (if lookup? 35 32)
         header [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
         words
         (vec
           (concat
             header
             (op1 17 [1]) (op1 14 [0 1])
             (op1 15 [5 id-main 0x6E69616D 0 id-gid-var])
             (op1 16 [id-main 17 local-x 1 1])
             (op1 71 [id-gid-var 11 28])
             (op1 71 [id-arr-u32 6 4]) (op1 72 [id-ssbo-u32 0 35 0]) (op1 71 [id-ssbo-u32 2])
             (op1 71 [id-arr-i32 6 4]) (op1 72 [id-ssbo-i32 0 35 0]) (op1 71 [id-ssbo-i32 2])
             (op1 71 [id-grp-var 34 0]) (op1 71 [id-grp-var 33 0])
             (op1 71 [id-amt-var 34 0]) (op1 71 [id-amt-var 33 1])
             (op1 71 [id-tot-var 34 0]) (op1 71 [id-tot-var 33 2])
             (if lookup? (concat (op1 71 [id-lookup 34 0]) (op1 71 [id-lookup 33 3])) [])
             (op1 19 [id-void]) (op1 33 [id-fn-t id-void])
             (op1 21 [id-u32 32 0]) (op1 21 [id-i32 32 1])
             (op1 23 [id-v3u id-u32 3])
             (op1 32 [id-pin-v3u 1 id-v3u]) (op1 32 [id-pin-u32 1 id-u32])
             (op1 29 [id-arr-u32 id-u32]) (op1 30 [id-ssbo-u32 id-arr-u32])
             (op1 32 [id-psb-u32-st 12 id-ssbo-u32]) (op1 32 [id-psb-u32 12 id-u32])
             (op1 29 [id-arr-i32 id-i32]) (op1 30 [id-ssbo-i32 id-arr-i32])
             (op1 32 [id-psb-i32-st 12 id-ssbo-i32]) (op1 32 [id-psb-i32 12 id-i32])
             (op1 43 [id-u32 id-c0 0]) (op1 43 [id-u32 id-c1 1])
             (op1 59 [id-pin-v3u    id-gid-var 1])
             (op1 59 [id-psb-u32-st id-grp-var 12])
             (op1 59 [id-psb-i32-st id-amt-var 12])
             (op1 59 [id-psb-i32-st id-tot-var 12])
             (if lookup? (op1 59 [id-psb-u32-st id-lookup 12]) [])
             (op1 54 [id-void id-main 0 id-fn-t])
             (op1 248 [id-entry])
             (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-c0]) (op1 61 [id-u32 id-gidx id-p-gidx])
             (op1 65 [id-psb-u32 id-p-grp  id-grp-var id-c0 id-gidx]) (op1 61 [id-u32 id-grp id-p-grp])
             (op1 65 [id-psb-i32 id-p-amt  id-amt-var id-c0 id-gidx]) (op1 61 [id-i32 id-amt id-p-amt])
             (if lookup?
               (concat (op1 65 [id-psb-u32 id-p-slot id-lookup id-c0 id-grp])
                       (op1 61 [id-u32 id-slot id-p-slot])) [])
             (op1 65 [id-psb-i32 id-p-tot id-tot-var id-c0 (if lookup? id-slot id-grp)])
             (op1 234 [id-i32 id-old id-p-tot id-c1 id-c0 id-amt])
             (op1 253 []) (op1 56 [])))
         bytes (words->le-bytes words)]
     {:mode :atomic-group-sum :local-x local-x :words words :bytes bytes
      :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.io.crypto/sha256 bytes) :bound bound})))

(defn emit-if-relu-kernel
  "Emit a structured-CFG (`OpSelectionMerge` + `OpPhi`) SPIR-V 1.3 GLCompute
   shader: `(if (> x 0.0) (* x scale) bias)`."
  ([] (emit-if-relu-kernel 64))
  ([local-x]
   (let [op1 (fn [opcode args]
               (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))
         id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-f32 5 id-v3u 6
         id-pin-v3u 7 id-pin-u32 8 id-arr-f32 9 id-ssbo-st 10 id-psb-st 11 id-psb-f32 12
         id-c0 13 id-c1 14 id-f0 15
         id-gid-var 16 id-in-var 17 id-par-var 18 id-out-var 19
         id-main 20 id-entry 21 id-then 22 id-else 23 id-merge 24
         id-p-gidx 25 id-gidx 26 id-p-in 27 id-x 28 id-p-sc 29 id-sc 30 id-p-bi 31 id-bi 32
         id-cond 33 id-tval 34 id-res 35 id-p-out 36
         bound 37
         header [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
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
             (op1 43 [id-u32 id-c0 0]) (op1 43 [id-u32 id-c1 1]) (op1 43 [id-f32 id-f0 0])
             (op1 59 [id-pin-v3u id-gid-var 1])
             (op1 59 [id-psb-st id-in-var 12]) (op1 59 [id-psb-st id-par-var 12]) (op1 59 [id-psb-st id-out-var 12])
             (op1 54 [id-void id-main 0 id-fn-t])
             (op1 248 [id-entry])
             (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-c0]) (op1 61 [id-u32 id-gidx id-p-gidx])
             (op1 65 [id-psb-f32 id-p-in   id-in-var  id-c0 id-gidx]) (op1 61 [id-f32 id-x id-p-in])
             (op1 65 [id-psb-f32 id-p-sc   id-par-var id-c0 id-c0])   (op1 61 [id-f32 id-sc id-p-sc])
             (op1 65 [id-psb-f32 id-p-bi   id-par-var id-c0 id-c1])   (op1 61 [id-f32 id-bi id-p-bi])
             (op1 186 [id-bool id-cond id-x id-f0])
             (op1 247 [id-merge 0]) (op1 250 [id-cond id-then id-else])
             (op1 248 [id-then]) (op1 133 [id-f32 id-tval id-x id-sc]) (op1 249 [id-merge])
             (op1 248 [id-else]) (op1 249 [id-merge])
             (op1 248 [id-merge])
             (op1 245 [id-f32 id-res id-tval id-then id-bi id-else])
             (op1 65 [id-psb-f32 id-p-out id-out-var id-c0 id-gidx]) (op1 62 [id-p-out id-res])
             (op1 253 []) (op1 56 [])))
         bytes (words->le-bytes words)]
     {:mode :if-relu :local-x local-x :words words :bytes bytes
      :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.io.crypto/sha256 bytes) :bound bound})))

(defn emit-loop-recur-kernel
  "Emit a structured-CFG (`OpLoopMerge` + `OpPhi`) SPIR-V 1.3 GLCompute shader:
   `(loop [i 0 acc x] (if (< i iters) (recur (+ i 1) (+ (* acc scale) bias)) acc))`."
  ([iters] (emit-loop-recur-kernel iters 64))
  ([iters local-x]
   (let [op1 (fn [opcode args]
               (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))
         id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-f32 5 id-v3u 6
         id-pin-v3u 7 id-pin-u32 8 id-arr-f32 9 id-ssbo-st 10 id-psb-st 11 id-psb-f32 12
         id-c0 13 id-c1 14 id-citers 15
         id-gid-var 16 id-in-var 17 id-par-var 18 id-out-var 19
         id-main 20 id-entry 21 id-header 22 id-body 23 id-cont 24 id-exit 25
         id-p-gidx 26 id-gidx 27 id-p-in 28 id-x 29 id-p-sc 30 id-sc 31 id-p-bi 32 id-bi 33
         id-i 34 id-acc 35 id-lt 36 id-prod 37 id-acc-next 38 id-i-next 39 id-p-out 40
         bound 41
         header [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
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
             (op1 43 [id-u32 id-c0 0]) (op1 43 [id-u32 id-c1 1]) (op1 43 [id-u32 id-citers iters])
             (op1 59 [id-pin-v3u id-gid-var 1])
             (op1 59 [id-psb-st id-in-var 12]) (op1 59 [id-psb-st id-par-var 12]) (op1 59 [id-psb-st id-out-var 12])
             (op1 54 [id-void id-main 0 id-fn-t])
             (op1 248 [id-entry])
             (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-c0]) (op1 61 [id-u32 id-gidx id-p-gidx])
             (op1 65 [id-psb-f32 id-p-in   id-in-var  id-c0 id-gidx]) (op1 61 [id-f32 id-x id-p-in])
             (op1 65 [id-psb-f32 id-p-sc   id-par-var id-c0 id-c0])   (op1 61 [id-f32 id-sc id-p-sc])
             (op1 65 [id-psb-f32 id-p-bi   id-par-var id-c0 id-c1])   (op1 61 [id-f32 id-bi id-p-bi])
             (op1 249 [id-header])
             (op1 248 [id-header])
             (op1 245 [id-u32 id-i id-c0 id-entry id-i-next id-cont])
             (op1 245 [id-f32 id-acc id-x id-entry id-acc-next id-cont])
             (op1 176 [id-bool id-lt id-i id-citers])
             (op1 246 [id-exit id-cont 0]) (op1 250 [id-lt id-body id-exit])
             (op1 248 [id-body])
             (op1 133 [id-f32 id-prod id-acc id-sc]) (op1 129 [id-f32 id-acc-next id-prod id-bi])
             (op1 249 [id-cont])
             (op1 248 [id-cont])
             (op1 128 [id-u32 id-i-next id-i id-c1]) (op1 249 [id-header])
             (op1 248 [id-exit])
             (op1 65 [id-psb-f32 id-p-out id-out-var id-c0 id-gidx]) (op1 62 [id-p-out id-acc])
             (op1 253 []) (op1 56 [])))
         bytes (words->le-bytes words)]
     {:mode :loop-recur :iters iters :local-x local-x :words words :bytes bytes
      :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.io.crypto/sha256 bytes) :bound bound})))

;; ============================================================================
;; Wave-5 Pure-Enchant SPIR-V 1.3 Compilers:
;;   - Frontier 22: `emit-fused-grad-accum-kernel` & `emit-sgd-step-kernel`
;;     (100% GPU-resident fused loss + Q16.16 OpAtomicIAdd + in-VRAM SGD step!)
;;   - Frontier 23: `compile-defn->spirv`
;;     (Proof-gated `ec.anf/inspect` unannotated `(defn ...)` -> Structured-CFG
;;      SPIR-V 1.3 supporting `let`, `+ - * /`, `> < >= <=`, nested `if/else`,
;;      and counted `loop/recur`!)
;; ============================================================================

(defn emit-fused-grad-accum-kernel
  "Compile `(fwd-ast, ds-ast, db-ast)` into ONE fused SPIR-V 1.3 GLCompute
   shader that computes `err = fwd(x) - y`, `err*ds`, `err*db`, converts to
   Q16.16 `i32`, and atomically sums into `grad_acc[0..1]` via `OpAtomicIAdd`."
  ([fwd-ast ds-ast db-ast] (emit-fused-grad-accum-kernel fwd-ast ds-ast db-ast 64))
  ([fwd-ast ds-ast db-ast local-x]
   (let [op1 (fn [opcode args]
               (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))
         id-void 1 id-fn-t 2 id-u32 3 id-i32 4 id-f32 5 id-v3u 6
         id-pin-v3u 7 id-pin-u32 8
         id-arr-f32 9 id-ssbo-f32 10 id-psb-f32-st 11 id-psb-f32 12
         id-arr-i32 13 id-ssbo-i32 14 id-psb-i32-st 15 id-psb-i32 16
         id-u0 17 id-u1 18 id-i0 19 id-i1 20 id-fscale 21
         id-gid-var 22 id-xs-var 23 id-ys-var 24 id-par-var 25 id-gacc-var 26
         id-main 27 id-entry 28
         id-p-gidx 29 id-gidx 30
         id-p-x 31 id-x 32 id-p-y 33 id-y 34
         id-p-sc 35 id-sc 36 id-p-bi 37 id-bi 38
         lower (fn lower-rec [node st]
                 (cond
                   (= node :x)     (assoc st :res-id id-x)
                   (= node :scale) (assoc st :res-id id-sc)
                   (= node :bias)  (assoc st :res-id id-bi)
                   (number? node)
                   (let [bits (f64->ieee754-f32-u32 node)
                         prev (get (:const-map st) bits)]
                     (if prev
                       (assoc st :res-id prev)
                       (let [cid (:next-id st)]
                         (-> st
                             (assoc :next-id (+ cid 1))
                             (assoc :const-map (assoc (:const-map st) bits cid))
                             (assoc :const-ops (into (:const-ops st) (op1 43 [id-f32 cid bits])))
                             (assoc :res-id cid)))))
                   (vector? node)
                   (let [opc (get EXPR_ALU_OPS (nth node 0))
                         st1 (lower-rec (nth node 1) st)
                         lid (:res-id st1)
                         st2 (lower-rec (nth node 2) st1)
                         rid (:res-id st2)
                         oid (:next-id st2)]
                     (if (nil? opc)
                       (throw (str "ec.compute.backend.spirv/emit-fused-grad-accum-kernel: unsupported op " (nth node 0)))
                       (-> st2
                           (assoc :next-id (+ oid 1))
                           (assoc :alu-ops (into (:alu-ops st2) (op1 opc [id-f32 oid lid rid])))
                           (assoc :res-id oid))))
                   :else (throw (str "ec.compute.backend.spirv/emit-fused-grad-accum-kernel: unsupported node " node))))
         st0     {:next-id 39 :const-map {} :const-ops [] :alu-ops []}
         st-fwd  (lower fwd-ast st0)
         id-pred (:res-id st-fwd)
         st-ds   (lower ds-ast st-fwd)
         id-ds   (:res-id st-ds)
         st-db   (lower db-ast st-ds)
         id-db   (:res-id st-db)
         nid     (:next-id st-db)
         id-err    nid
         id-eds    (+ nid 1)
         id-edb    (+ nid 2)
         id-eds-fp (+ nid 3)
         id-edb-fp (+ nid 4)
         id-gs-i32 (+ nid 5)
         id-gb-i32 (+ nid 6)
         id-p-g0   (+ nid 7)
         id-old0   (+ nid 8)
         id-p-g1   (+ nid 9)
         id-old1   (+ nid 10)
         bound     (+ nid 11)
         header    [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
         words
         (vec
           (concat
             header
             (op1 17 [1]) (op1 14 [0 1])
             (op1 15 [5 id-main 0x6E69616D 0 id-gid-var])
             (op1 16 [id-main 17 local-x 1 1])
             (op1 71 [id-gid-var 11 28])
             (op1 71 [id-arr-f32 6 4]) (op1 72 [id-ssbo-f32 0 35 0]) (op1 71 [id-ssbo-f32 2])
             (op1 71 [id-arr-i32 6 4]) (op1 72 [id-ssbo-i32 0 35 0]) (op1 71 [id-ssbo-i32 2])
             (op1 71 [id-xs-var   34 0]) (op1 71 [id-xs-var   33 0])
             (op1 71 [id-ys-var   34 0]) (op1 71 [id-ys-var   33 1])
             (op1 71 [id-par-var  34 0]) (op1 71 [id-par-var  33 2])
             (op1 71 [id-gacc-var 34 0]) (op1 71 [id-gacc-var 33 3])
             (op1 19 [id-void]) (op1 33 [id-fn-t id-void])
             (op1 21 [id-u32 32 0]) (op1 21 [id-i32 32 1]) (op1 22 [id-f32 32])
             (op1 23 [id-v3u id-u32 3])
             (op1 32 [id-pin-v3u 1 id-v3u]) (op1 32 [id-pin-u32 1 id-u32])
             (op1 29 [id-arr-f32 id-f32]) (op1 30 [id-ssbo-f32 id-arr-f32])
             (op1 32 [id-psb-f32-st 12 id-ssbo-f32]) (op1 32 [id-psb-f32 12 id-f32])
             (op1 29 [id-arr-i32 id-i32]) (op1 30 [id-ssbo-i32 id-arr-i32])
             (op1 32 [id-psb-i32-st 12 id-ssbo-i32]) (op1 32 [id-psb-i32 12 id-i32])
             (op1 43 [id-u32 id-u0 0]) (op1 43 [id-u32 id-u1 1])
             (op1 43 [id-i32 id-i0 0]) (op1 43 [id-i32 id-i1 1])
             (op1 43 [id-f32 id-fscale (f64->ieee754-f32-u32 65536.0)])
             (:const-ops st-db)
             (op1 59 [id-pin-v3u    id-gid-var  1])
             (op1 59 [id-psb-f32-st id-xs-var   12])
             (op1 59 [id-psb-f32-st id-ys-var   12])
             (op1 59 [id-psb-f32-st id-par-var  12])
             (op1 59 [id-psb-i32-st id-gacc-var 12])
             (op1 54 [id-void id-main 0 id-fn-t])
             (op1 248 [id-entry])
             (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-u0]) (op1 61 [id-u32 id-gidx id-p-gidx])
             (op1 65 [id-psb-f32 id-p-x    id-xs-var  id-u0 id-gidx]) (op1 61 [id-f32 id-x id-p-x])
             (op1 65 [id-psb-f32 id-p-y    id-ys-var  id-u0 id-gidx]) (op1 61 [id-f32 id-y id-p-y])
             (op1 65 [id-psb-f32 id-p-sc   id-par-var id-u0 id-u0])   (op1 61 [id-f32 id-sc id-p-sc])
             (op1 65 [id-psb-f32 id-p-bi   id-par-var id-u0 id-u1])   (op1 61 [id-f32 id-bi id-p-bi])
             (:alu-ops st-db)
             (op1 131 [id-f32 id-err    id-pred id-y])
             (op1 133 [id-f32 id-eds    id-err  id-ds])
             (op1 133 [id-f32 id-edb    id-err  id-db])
             (op1 133 [id-f32 id-eds-fp id-eds  id-fscale])
             (op1 133 [id-f32 id-edb-fp id-edb  id-fscale])
             (op1 110 [id-i32 id-gs-i32 id-eds-fp])
             (op1 110 [id-i32 id-gb-i32 id-edb-fp])
             (op1 65  [id-psb-i32 id-p-g0 id-gacc-var id-u0 id-u0])
             (op1 234 [id-i32 id-old0 id-p-g0 id-u1 id-u0 id-gs-i32])
             (op1 65  [id-psb-i32 id-p-g1 id-gacc-var id-u0 id-u1])
             (op1 234 [id-i32 id-old1 id-p-g1 id-u1 id-u0 id-gb-i32])
             (op1 253 []) (op1 56 [])))
         bytes (words->le-bytes words)]
     {:mode :fused-grad-accum :local-x local-x :words words :bytes bytes
      :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.io.crypto/sha256 bytes) :bound bound})))

(defn emit-sgd-step-kernel
  "Emit a 1-thread SPIR-V 1.3 GLCompute shader that performs an in-VRAM SGD
   parameter update `params[0..1] -= grad_acc[0..1] * params[2]` and resets
   `grad_acc[0..1] = 0` directly in DEVICE_LOCAL memory."
  []
  (let [op1 (fn [opcode args]
              (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))
        id-void 1 id-fn-t 2 id-u32 3 id-i32 4 id-f32 5
        id-arr-f32 6 id-ssbo-f32 7 id-psb-f32-st 8 id-psb-f32 9
        id-arr-i32 10 id-ssbo-i32 11 id-psb-i32-st 12 id-psb-i32 13
        id-u0 14 id-u1 15 id-u2 16 id-i0 17
        id-par-var 18 id-gacc-var 19 id-main 20 id-entry 21
        id-p-sc 22 id-sc 23 id-p-bi 24 id-bi 25 id-p-lr 26 id-lr 27
        id-p-g0 28 id-g0i 29 id-g0f 30 id-d0 31 id-sc-new 32
        id-p-g1 33 id-g1i 34 id-g1f 35 id-d1 36 id-bi-new 37
        bound 38
        header [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
        words
        (vec
          (concat
            header
            (op1 17 [1]) (op1 14 [0 1])
            (op1 15 [5 id-main 0x6E69616D 0])
            (op1 16 [id-main 17 1 1 1])
            (op1 71 [id-arr-f32 6 4]) (op1 72 [id-ssbo-f32 0 35 0]) (op1 71 [id-ssbo-f32 2])
            (op1 71 [id-arr-i32 6 4]) (op1 72 [id-ssbo-i32 0 35 0]) (op1 71 [id-ssbo-i32 2])
            (op1 71 [id-par-var  34 0]) (op1 71 [id-par-var  33 0])
            (op1 71 [id-gacc-var 34 0]) (op1 71 [id-gacc-var 33 1])
            (op1 19 [id-void]) (op1 33 [id-fn-t id-void])
            (op1 21 [id-u32 32 0]) (op1 21 [id-i32 32 1]) (op1 22 [id-f32 32])
            (op1 29 [id-arr-f32 id-f32]) (op1 30 [id-ssbo-f32 id-arr-f32])
            (op1 32 [id-psb-f32-st 12 id-ssbo-f32]) (op1 32 [id-psb-f32 12 id-f32])
            (op1 29 [id-arr-i32 id-i32]) (op1 30 [id-ssbo-i32 id-arr-i32])
            (op1 32 [id-psb-i32-st 12 id-ssbo-i32]) (op1 32 [id-psb-i32 12 id-i32])
            (op1 43 [id-u32 id-u0 0]) (op1 43 [id-u32 id-u1 1]) (op1 43 [id-u32 id-u2 2])
            (op1 43 [id-i32 id-i0 0])
            (op1 59 [id-psb-f32-st id-par-var  12])
            (op1 59 [id-psb-i32-st id-gacc-var 12])
            (op1 54 [id-void id-main 0 id-fn-t])
            (op1 248 [id-entry])
            (op1 65 [id-psb-f32 id-p-sc id-par-var id-u0 id-u0]) (op1 61 [id-f32 id-sc id-p-sc])
            (op1 65 [id-psb-f32 id-p-bi id-par-var id-u0 id-u1]) (op1 61 [id-f32 id-bi id-p-bi])
            (op1 65 [id-psb-f32 id-p-lr id-par-var id-u0 id-u2]) (op1 61 [id-f32 id-lr id-p-lr])
            (op1 65 [id-psb-i32 id-p-g0 id-gacc-var id-u0 id-u0]) (op1 61 [id-i32 id-g0i id-p-g0])
            (op1 111 [id-f32 id-g0f id-g0i])
            (op1 133 [id-f32 id-d0 id-g0f id-lr])
            (op1 131 [id-f32 id-sc-new id-sc id-d0])
            (op1 62  [id-p-sc id-sc-new])
            (op1 62  [id-p-g0 id-i0])
            (op1 65 [id-psb-i32 id-p-g1 id-gacc-var id-u0 id-u1]) (op1 61 [id-i32 id-g1i id-p-g1])
            (op1 111 [id-f32 id-g1f id-g1i])
            (op1 133 [id-f32 id-d1 id-g1f id-lr])
            (op1 131 [id-f32 id-bi-new id-bi id-d1])
            (op1 62  [id-p-bi id-bi-new])
            (op1 62  [id-p-g1 id-i0])
            (op1 253 []) (op1 56 [])))
        bytes (words->le-bytes words)]
    {:mode :sgd-step :local-x 1 :words words :bytes bytes
     :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.io.crypto/sha256 bytes) :bound bound}))

(def DEFN_SYM_ALU {'+ 129 '- 131 '* 133 '/ 136})
(def DEFN_SYM_CMP {'> 186 '< 184 '>= 190 '<= 188})

(defn- spv-op [opcode args]
  (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))

(defn- spv-add-f32-const [st val id-f32]
  (let [bits (f64->ieee754-f32-u32 val)
        prev (get (:const-map st) bits)]
    (if prev
      [prev st]
      (let [cid (:next-id st)]
        [cid (-> st
                 (assoc :next-id (+ cid 1))
                 (assoc :const-map (assoc (:const-map st) bits cid))
                 (assoc :const-ops (into (:const-ops st) (spv-op 43 [id-f32 cid bits]))))]))))

(defn- spv-add-u32-const [st val id-u32]
  (let [key  [:u32 val]
        prev (get (:const-map st) key)]
    (if prev
      [prev st]
      (let [cid (:next-id st)]
        [cid (-> st
                 (assoc :next-id (+ cid 1))
                 (assoc :const-map (assoc (:const-map st) key cid))
                 (assoc :const-ops (into (:const-ops st) (spv-op 43 [id-u32 cid val]))))]))))

(defn- lower-defn-form [form env st ids]
  (let [id-bool (:bool ids)
        id-u32  (:u32 ids)
        id-f32  (:f32 ids)]
    (cond
      (symbol? form)
      (let [v (get env form)]
        (if v
          (assoc st :res-id v)
          (throw (str "ec.compute.backend.spirv/compile-defn->spirv: unbound symbol " form))))

      (number? form)
      (let [pair (spv-add-f32-const st form id-f32)]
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
                                   s1  (lower-defn-form rhs e s ids)]
                               (recur (+ k 1) (assoc e sym (:res-id s1)) s1))))]
            (lower-defn-form body (first res) (second res) ids))

          (get DEFN_SYM_ALU head)
          (let [opc (get DEFN_SYM_ALU head)
                s1  (lower-defn-form (nth args 0) env st ids)
                lid (:res-id s1)
                s2  (lower-defn-form (nth args 1) env s1 ids)
                rid (:res-id s2)
                oid (:next-id s2)]
            (-> s2
                (assoc :next-id (+ oid 1))
                (assoc :ops (into (:ops s2) (spv-op opc [id-f32 oid lid rid])))
                (assoc :res-id oid)))

          (= head 'if)
          (let [cform  (nth args 0)
                tform  (nth args 1)
                eform  (nth args 2)
                cmp-op (get DEFN_SYM_CMP (first cform))
                _      (when (nil? cmp-op) (throw (str "ec.compute.backend.spirv/compile-defn->spirv: unsupported cmp " (first cform))))
                s1     (lower-defn-form (nth (vec (rest cform)) 0) env st ids)
                cl     (:res-id s1)
                s2     (lower-defn-form (nth (vec (rest cform)) 1) env s1 ids)
                cr     (:res-id s2)
                cid    (:next-id s2)
                lbl-t  (+ cid 1)
                lbl-e  (+ cid 2)
                lbl-m  (+ cid 3)
                s3     (-> s2
                           (assoc :next-id (+ cid 4))
                           (assoc :ops (into (:ops s2)
                                             (concat
                                               (spv-op cmp-op [id-bool cid cl cr])
                                               (spv-op 247 [lbl-m 0])
                                               (spv-op 250 [cid lbl-t lbl-e])
                                               (spv-op 248 [lbl-t]))))
                           (assoc :cur-label lbl-t))
                st-t   (lower-defn-form tform env s3 ids)
                tid    (:res-id st-t)
                t-end  (:cur-label st-t)
                s4     (-> st-t
                           (assoc :ops (into (:ops st-t)
                                             (concat
                                               (spv-op 249 [lbl-m])
                                               (spv-op 248 [lbl-e]))))
                           (assoc :cur-label lbl-e))
                st-e   (lower-defn-form eform env s4 ids)
                eid    (:res-id st-e)
                e-end  (:cur-label st-e)
                phi-id (:next-id st-e)]
            (-> st-e
                (assoc :next-id (+ phi-id 1))
                (assoc :ops (into (:ops st-e)
                                  (concat
                                    (spv-op 249 [lbl-m])
                                    (spv-op 248 [lbl-m])
                                    (spv-op 245 [id-f32 phi-id tid t-end eid e-end]))))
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
                s-init     (lower-defn-form init-expr env st ids)
                init-id    (:res-id s-init)
                pre-lbl    (:cur-label s-init)
                c-pair     (spv-add-u32-const s-init iters id-u32)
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
                s-b        (lower-defn-form step-expr (assoc env acc-sym id-acc)
                                            (assoc s-hdr :ops []) ids)
                acc-next   (:res-id s-b)
                body-ops   (:ops s-b)
                loop-ops
                (concat
                  (spv-op 249 [lbl-hdr])
                  (spv-op 248 [lbl-hdr])
                  (spv-op 245 [id-u32 id-i (:u0 ids) pre-lbl id-i-next lbl-cont])
                  (spv-op 245 [id-f32 id-acc init-id pre-lbl acc-next lbl-cont])
                  (spv-op 176 [id-bool id-lt id-i citers-id])
                  (spv-op 246 [lbl-exit lbl-cont 0])
                  (spv-op 250 [id-lt lbl-body lbl-exit])
                  (spv-op 248 [lbl-body])
                  body-ops
                  (spv-op 249 [lbl-cont])
                  (spv-op 248 [lbl-cont])
                  (spv-op 128 [id-u32 id-i-next id-i (:u1 ids)])
                  (spv-op 249 [lbl-hdr])
                  (spv-op 248 [lbl-exit]))
                s-exit     (-> s-b
                               (assoc :ops (into (:ops s-hdr) loop-ops))
                               (assoc :cur-label lbl-exit))]
            (lower-defn-form exit-expr (assoc env acc-sym id-acc) s-exit ids))

          :else
          (throw (str "ec.compute.backend.spirv/compile-defn->spirv: unsupported form " head))))

      :else
      (throw (str "ec.compute.backend.spirv/compile-defn->spirv: unsupported AST node " form)))))

(defn compile-defn->spirv
  "Proof-gated compiler from an ordinary unannotated pure Enchant
   `(defn name [x scale bias] body)` source string straight to a validated
   SPIR-V 1.3 GLCompute binary! Refuses impure or buggy functions via
   `ec.anf/inspect` before emitting a single SPIR-V word."
  ([fn-or-src] (compile-defn->spirv fn-or-src 64))
  ([fn-or-src local-x]
   (let [src    (if (string? fn-or-src) fn-or-src (ec.fn/source fn-or-src))
         insp   (ec.anf/inspect src)
         summ   (first (:summaries insp))
         wits   (get-in insp [:deep :witnesses])]
     (when (not (:pure summ))
       (throw (str "ec.compute.backend.spirv/compile-defn->spirv: refused impure defn " (:name summ))))
     (when (not (empty? wits))
       (throw (str "ec.compute.backend.spirv/compile-defn->spirv: refused defn with concolic witnesses: " wits)))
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
           st-end (lower-defn-form body env {:next-id 29 :cur-label id-entry
                                             :const-map {} :const-ops [] :ops []} ids)
           res-id (:res-id st-end)
           p-out  (:next-id st-end)
           bound  (+ p-out 1)
           header [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
           words
           (vec
             (concat
               header
               (spv-op 17 [1]) (spv-op 14 [0 1])
               (spv-op 15 [5 id-main 0x6E69616D 0 id-gid-var])
               (spv-op 16 [id-main 17 local-x 1 1])
               (spv-op 71 [id-gid-var 11 28]) (spv-op 71 [id-arr-f32 6 4])
               (spv-op 72 [id-ssbo-st 0 35 0]) (spv-op 71 [id-ssbo-st 2])
               (spv-op 71 [id-in-var  34 0]) (spv-op 71 [id-in-var  33 0])
               (spv-op 71 [id-par-var 34 0]) (spv-op 71 [id-par-var 33 1])
               (spv-op 71 [id-out-var 34 0]) (spv-op 71 [id-out-var 33 2])
               (spv-op 19 [id-void]) (spv-op 33 [id-fn-t id-void]) (spv-op 20 [id-bool])
               (spv-op 21 [id-u32 32 0]) (spv-op 22 [id-f32 32]) (spv-op 23 [id-v3u id-u32 3])
               (spv-op 32 [id-pin-v3u 1 id-v3u]) (spv-op 32 [id-pin-u32 1 id-u32])
               (spv-op 29 [id-arr-f32 id-f32]) (spv-op 30 [id-ssbo-st id-arr-f32])
               (spv-op 32 [id-psb-st 12 id-ssbo-st]) (spv-op 32 [id-psb-f32 12 id-f32])
               (spv-op 43 [id-u32 id-c0 0]) (spv-op 43 [id-u32 id-c1 1])
               (:const-ops st-end)
               (spv-op 59 [id-pin-v3u id-gid-var 1])
               (spv-op 59 [id-psb-st id-in-var 12]) (spv-op 59 [id-psb-st id-par-var 12]) (spv-op 59 [id-psb-st id-out-var 12])
               (spv-op 54 [id-void id-main 0 id-fn-t])
               (spv-op 248 [id-entry])
               (spv-op 65 [id-pin-u32 id-p-gidx id-gid-var id-c0]) (spv-op 61 [id-u32 id-gidx id-p-gidx])
               (spv-op 65 [id-psb-f32 id-p-in   id-in-var  id-c0 id-gidx]) (spv-op 61 [id-f32 id-x id-p-in])
               (spv-op 65 [id-psb-f32 id-p-sc   id-par-var id-c0 id-c0])   (spv-op 61 [id-f32 id-sc id-p-sc])
               (spv-op 65 [id-psb-f32 id-p-bi   id-par-var id-c0 id-c1])   (spv-op 61 [id-f32 id-bi id-p-bi])
               (:ops st-end)
               (spv-op 65 [id-psb-f32 p-out id-out-var id-c0 id-gidx]) (spv-op 62 [p-out res-id])
               (spv-op 253 []) (spv-op 56 [])))
           bytes (words->le-bytes words)]
       {:mode :defn-cfg :fn fname :pure true :witnesses 0 :local-x local-x
        :words words :bytes bytes :word-count (count words) :byte-len (* 4 (count words))
        :hash (ec.io.crypto/sha256 bytes) :bound bound}))))

;; ============================================================================
;; Wave-6 Frontier 27: Workgroup Shared-Memory (`StorageClass Workgroup` +
;; `OpControlBarrier`) Parallel Reduction & 4-Parameter Multi-Weight SGD!
;; ============================================================================

(defn emit-workgroup-linear4-grad-kernel
  "Emit a SPIR-V 1.3 GLCompute shader (`local_size_x = 64`) using on-chip
   `StorageClass Workgroup` shared memory `[256]f32` + `OpControlBarrier`
   to reduce 4 multivariate gradients `(gw0, gw1, gw2, gb)` with 64x fewer
   global VRAM atomics!
   Bindings:
     0 = xs f32[] (packed 4 floats/row: [x0, x1, x2, y])
     1 = weights f32[] ([w0, w1, w2, b, inv_scale])
     2 = grad_acc i32[] ([acc0, acc1, acc2, acc3])"
  []
  (let [id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-i32 5 id-f32 6 id-v3u 7
        id-pin-v3u 8 id-pin-u32 9
        id-arr-f32 10 id-ssbo-f32 11 id-psb-f32-st 12 id-psb-f32 13
        id-arr-i32 14 id-ssbo-i32 15 id-psb-i32-st 16 id-psb-i32 17
        id-u256 18 id-sh-arr 19 id-pwg-arr 20 id-pwg-f32 21
        id-u0 22 id-u1 23 id-u2 24 id-u3 25 id-u4 26 id-u64 27 id-u264 28
        id-fscale 29 id-f0 30
        id-gid-var 31 id-lid-var 32
        id-xs-var 33 id-w-var 34 id-gacc-var 35 id-sh-var 36
        id-main 37 id-entry 38
        id-then 39 id-hdr 40 id-body 41 id-cont 42 id-exit 43 id-merge 44
        id-p-gid 45 id-gid 46 id-p-lid 47 id-lid 48
        id-base4 49 id-idx1 50 id-idx2 51 id-idx3 52
        id-px0 53 id-x0 54 id-px1 55 id-x1 56 id-px2 57 id-x2 58 id-py 59 id-y 60
        id-pw0 61 id-w0 62 id-pw1 63 id-w1 64 id-pw2 65 id-w2 66 id-pb 67 id-b 68
        id-m0 69 id-m1 70 id-m2 71 id-s01 72 id-s012 73 id-pred 74 id-err 75
        id-g0 76 id-g1 77 id-g2 78
        id-lbase 79 id-li1 80 id-li2 81 id-li3 82
        id-ps0 83 id-ps1 84 id-ps2 85 id-ps3 86
        id-is0 87
        id-k 88 id-a0 89 id-a1 90 id-a2 91 id-a3 92
        id-lt 93 id-k4 94 id-k41 95 id-k42 96 id-k43 97
        id-rp0 98 id-rv0 99 id-rp1 100 id-rv1 101 id-rp2 102 id-rv2 103 id-rp3 104 id-rv3 105
        id-a0n 106 id-a1n 107 id-a2n 108 id-a3n 109 id-kn 110
        id-q0f 111 id-q1f 112 id-q2f 113 id-q3f 114
        id-q0i 115 id-q1i 116 id-q2i 117 id-q3i 118
        id-pa0 119 id-o0 120 id-pa1 121 id-o1 122 id-pa2 123 id-o2 124 id-pa3 125 id-o3 126
        bound 127
        header [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
        words
        (vec
          (concat
            header
            (spv-op 17 [1]) (spv-op 14 [0 1])
            (spv-op 15 [5 id-main 0x6E69616D 0 id-gid-var id-lid-var])
            (spv-op 16 [id-main 17 64 1 1])
            (spv-op 71 [id-gid-var 11 28]) (spv-op 71 [id-lid-var 11 27])
            (spv-op 71 [id-arr-f32 6 4]) (spv-op 72 [id-ssbo-f32 0 35 0]) (spv-op 71 [id-ssbo-f32 2])
            (spv-op 71 [id-arr-i32 6 4]) (spv-op 72 [id-ssbo-i32 0 35 0]) (spv-op 71 [id-ssbo-i32 2])
            (spv-op 71 [id-xs-var   34 0]) (spv-op 71 [id-xs-var   33 0])
            (spv-op 71 [id-w-var    34 0]) (spv-op 71 [id-w-var    33 1])
            (spv-op 71 [id-gacc-var 34 0]) (spv-op 71 [id-gacc-var 33 2])
            (spv-op 19 [id-void]) (spv-op 33 [id-fn-t id-void]) (spv-op 20 [id-bool])
            (spv-op 21 [id-u32 32 0]) (spv-op 21 [id-i32 32 1]) (spv-op 22 [id-f32 32])
            (spv-op 23 [id-v3u id-u32 3])
            (spv-op 32 [id-pin-v3u 1 id-v3u]) (spv-op 32 [id-pin-u32 1 id-u32])
            (spv-op 29 [id-arr-f32 id-f32]) (spv-op 30 [id-ssbo-f32 id-arr-f32])
            (spv-op 32 [id-psb-f32-st 12 id-ssbo-f32]) (spv-op 32 [id-psb-f32 12 id-f32])
            (spv-op 29 [id-arr-i32 id-i32]) (spv-op 30 [id-ssbo-i32 id-arr-i32])
            (spv-op 32 [id-psb-i32-st 12 id-ssbo-i32]) (spv-op 32 [id-psb-i32 12 id-i32])
            (spv-op 43 [id-u32 id-u256 256])
            (spv-op 28 [id-sh-arr id-f32 id-u256])
            (spv-op 32 [id-pwg-arr 4 id-sh-arr])
            (spv-op 32 [id-pwg-f32 4 id-f32])
            (spv-op 43 [id-u32 id-u0 0]) (spv-op 43 [id-u32 id-u1 1])
            (spv-op 43 [id-u32 id-u2 2]) (spv-op 43 [id-u32 id-u3 3])
            (spv-op 43 [id-u32 id-u4 4]) (spv-op 43 [id-u32 id-u64 64])
            (spv-op 43 [id-u32 id-u264 264])
            (spv-op 43 [id-f32 id-fscale (f64->ieee754-f32-u32 65536.0)])
            (spv-op 43 [id-f32 id-f0 0])
            (spv-op 59 [id-pin-v3u    id-gid-var  1])
            (spv-op 59 [id-pin-v3u    id-lid-var  1])
            (spv-op 59 [id-psb-f32-st id-xs-var   12])
            (spv-op 59 [id-psb-f32-st id-w-var    12])
            (spv-op 59 [id-psb-i32-st id-gacc-var 12])
            (spv-op 59 [id-pwg-arr    id-sh-var   4])
            (spv-op 54 [id-void id-main 0 id-fn-t])
            (spv-op 248 [id-entry])
            (spv-op 65 [id-pin-u32 id-p-gid id-gid-var id-u0]) (spv-op 61 [id-u32 id-gid id-p-gid])
            (spv-op 65 [id-pin-u32 id-p-lid id-lid-var id-u0]) (spv-op 61 [id-u32 id-lid id-p-lid])
            (spv-op 132 [id-u32 id-base4 id-gid id-u4])
            (spv-op 128 [id-u32 id-idx1 id-base4 id-u1])
            (spv-op 128 [id-u32 id-idx2 id-base4 id-u2])
            (spv-op 128 [id-u32 id-idx3 id-base4 id-u3])
            (spv-op 65 [id-psb-f32 id-px0 id-xs-var id-u0 id-base4]) (spv-op 61 [id-f32 id-x0 id-px0])
            (spv-op 65 [id-psb-f32 id-px1 id-xs-var id-u0 id-idx1])  (spv-op 61 [id-f32 id-x1 id-px1])
            (spv-op 65 [id-psb-f32 id-px2 id-xs-var id-u0 id-idx2])  (spv-op 61 [id-f32 id-x2 id-px2])
            (spv-op 65 [id-psb-f32 id-py  id-xs-var id-u0 id-idx3])  (spv-op 61 [id-f32 id-y  id-py])
            (spv-op 65 [id-psb-f32 id-pw0 id-w-var id-u0 id-u0]) (spv-op 61 [id-f32 id-w0 id-pw0])
            (spv-op 65 [id-psb-f32 id-pw1 id-w-var id-u0 id-u1]) (spv-op 61 [id-f32 id-w1 id-pw1])
            (spv-op 65 [id-psb-f32 id-pw2 id-w-var id-u0 id-u2]) (spv-op 61 [id-f32 id-w2 id-pw2])
            (spv-op 65 [id-psb-f32 id-pb  id-w-var id-u0 id-u3]) (spv-op 61 [id-f32 id-b  id-pb])
            (spv-op 133 [id-f32 id-m0 id-w0 id-x0])
            (spv-op 133 [id-f32 id-m1 id-w1 id-x1])
            (spv-op 133 [id-f32 id-m2 id-w2 id-x2])
            (spv-op 129 [id-f32 id-s01 id-m0 id-m1])
            (spv-op 129 [id-f32 id-s012 id-s01 id-m2])
            (spv-op 129 [id-f32 id-pred id-s012 id-b])
            (spv-op 131 [id-f32 id-err id-pred id-y])
            (spv-op 133 [id-f32 id-g0 id-err id-x0])
            (spv-op 133 [id-f32 id-g1 id-err id-x1])
            (spv-op 133 [id-f32 id-g2 id-err id-x2])
            (spv-op 132 [id-u32 id-lbase id-lid id-u4])
            (spv-op 128 [id-u32 id-li1 id-lbase id-u1])
            (spv-op 128 [id-u32 id-li2 id-lbase id-u2])
            (spv-op 128 [id-u32 id-li3 id-lbase id-u3])
            (spv-op 65 [id-pwg-f32 id-ps0 id-sh-var id-lbase]) (spv-op 62 [id-ps0 id-g0])
            (spv-op 65 [id-pwg-f32 id-ps1 id-sh-var id-li1])   (spv-op 62 [id-ps1 id-g1])
            (spv-op 65 [id-pwg-f32 id-ps2 id-sh-var id-li2])   (spv-op 62 [id-ps2 id-g2])
            (spv-op 65 [id-pwg-f32 id-ps3 id-sh-var id-li3])   (spv-op 62 [id-ps3 id-err])
            (spv-op 224 [id-u2 id-u2 id-u264])
            (spv-op 170 [id-bool id-is0 id-lid id-u0])
            (spv-op 247 [id-merge 0])
            (spv-op 250 [id-is0 id-then id-merge])
            (spv-op 248 [id-then])
            (spv-op 249 [id-hdr])
            (spv-op 248 [id-hdr])
            (spv-op 245 [id-u32 id-k  id-u0 id-then id-kn  id-cont])
            (spv-op 245 [id-f32 id-a0 id-f0 id-then id-a0n id-cont])
            (spv-op 245 [id-f32 id-a1 id-f0 id-then id-a1n id-cont])
            (spv-op 245 [id-f32 id-a2 id-f0 id-then id-a2n id-cont])
            (spv-op 245 [id-f32 id-a3 id-f0 id-then id-a3n id-cont])
            (spv-op 176 [id-bool id-lt id-k id-u64])
            (spv-op 246 [id-exit id-cont 0])
            (spv-op 250 [id-lt id-body id-exit])
            (spv-op 248 [id-body])
            (spv-op 132 [id-u32 id-k4 id-k id-u4])
            (spv-op 128 [id-u32 id-k41 id-k4 id-u1])
            (spv-op 128 [id-u32 id-k42 id-k4 id-u2])
            (spv-op 128 [id-u32 id-k43 id-k4 id-u3])
            (spv-op 65 [id-pwg-f32 id-rp0 id-sh-var id-k4])  (spv-op 61 [id-f32 id-rv0 id-rp0])
            (spv-op 65 [id-pwg-f32 id-rp1 id-sh-var id-k41]) (spv-op 61 [id-f32 id-rv1 id-rp1])
            (spv-op 65 [id-pwg-f32 id-rp2 id-sh-var id-k42]) (spv-op 61 [id-f32 id-rv2 id-rp2])
            (spv-op 65 [id-pwg-f32 id-rp3 id-sh-var id-k43]) (spv-op 61 [id-f32 id-rv3 id-rp3])
            (spv-op 129 [id-f32 id-a0n id-a0 id-rv0])
            (spv-op 129 [id-f32 id-a1n id-a1 id-rv1])
            (spv-op 129 [id-f32 id-a2n id-a2 id-rv2])
            (spv-op 129 [id-f32 id-a3n id-a3 id-rv3])
            (spv-op 249 [id-cont])
            (spv-op 248 [id-cont])
            (spv-op 128 [id-u32 id-kn id-k id-u1])
            (spv-op 249 [id-hdr])
            (spv-op 248 [id-exit])
            (spv-op 133 [id-f32 id-q0f id-a0 id-fscale]) (spv-op 110 [id-i32 id-q0i id-q0f])
            (spv-op 133 [id-f32 id-q1f id-a1 id-fscale]) (spv-op 110 [id-i32 id-q1i id-q1f])
            (spv-op 133 [id-f32 id-q2f id-a2 id-fscale]) (spv-op 110 [id-i32 id-q2i id-q2f])
            (spv-op 133 [id-f32 id-q3f id-a3 id-fscale]) (spv-op 110 [id-i32 id-q3i id-q3f])
            (spv-op 65 [id-psb-i32 id-pa0 id-gacc-var id-u0 id-u0]) (spv-op 234 [id-i32 id-o0 id-pa0 id-u1 id-u0 id-q0i])
            (spv-op 65 [id-psb-i32 id-pa1 id-gacc-var id-u0 id-u1]) (spv-op 234 [id-i32 id-o1 id-pa1 id-u1 id-u0 id-q1i])
            (spv-op 65 [id-psb-i32 id-pa2 id-gacc-var id-u0 id-u2]) (spv-op 234 [id-i32 id-o2 id-pa2 id-u1 id-u0 id-q2i])
            (spv-op 65 [id-psb-i32 id-pa3 id-gacc-var id-u0 id-u3]) (spv-op 234 [id-i32 id-o3 id-pa3 id-u1 id-u0 id-q3i])
            (spv-op 249 [id-merge])
            (spv-op 248 [id-merge])
            (spv-op 253 []) (spv-op 56 [])))
        bytes (words->le-bytes words)]
    {:mode :workgroup-linear4-grad :local-x 64 :words words :bytes bytes
     :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.io.crypto/sha256 bytes) :bound bound}))

(defn emit-multi4-sgd-step-kernel
  "1-thread SPIR-V 1.3 GLCompute shader: updates `weights[0..3] -= grad_acc[0..3] * weights[4]`
   and resets `grad_acc[0..3] = 0` directly in DEVICE_LOCAL VRAM."
  []
  (let [id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-i32 5 id-f32 6
        id-arr-f32 7 id-ssbo-f32 8 id-psb-f32-st 9 id-psb-f32 10
        id-arr-i32 11 id-ssbo-i32 12 id-psb-i32-st 13 id-psb-i32 14
        id-u0 15 id-u1 16 id-u4 17 id-i0 18
        id-w-var 19 id-gacc-var 20 id-main 21
        id-entry 22 id-hdr 23 id-body 24 id-cont 25 id-exit 26
        id-plr 27 id-lr 28 id-j 29 id-lt 30 id-pw 31 id-w 32
        id-pg 33 id-gi 34 id-gf 35 id-dl 36 id-wn 37 id-jn 38
        bound 39
        header [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
        words
        (vec
          (concat
            header
            (spv-op 17 [1]) (spv-op 14 [0 1])
            (spv-op 15 [5 id-main 0x6E69616D 0])
            (spv-op 16 [id-main 17 1 1 1])
            (spv-op 71 [id-arr-f32 6 4]) (spv-op 72 [id-ssbo-f32 0 35 0]) (spv-op 71 [id-ssbo-f32 2])
            (spv-op 71 [id-arr-i32 6 4]) (spv-op 72 [id-ssbo-i32 0 35 0]) (spv-op 71 [id-ssbo-i32 2])
            (spv-op 71 [id-w-var    34 0]) (spv-op 71 [id-w-var    33 0])
            (spv-op 71 [id-gacc-var 34 0]) (spv-op 71 [id-gacc-var 33 1])
            (spv-op 19 [id-void]) (spv-op 33 [id-fn-t id-void]) (spv-op 20 [id-bool])
            (spv-op 21 [id-u32 32 0]) (spv-op 21 [id-i32 32 1]) (spv-op 22 [id-f32 32])
            (spv-op 29 [id-arr-f32 id-f32]) (spv-op 30 [id-ssbo-f32 id-arr-f32])
            (spv-op 32 [id-psb-f32-st 12 id-ssbo-f32]) (spv-op 32 [id-psb-f32 12 id-f32])
            (spv-op 29 [id-arr-i32 id-i32]) (spv-op 30 [id-ssbo-i32 id-arr-i32])
            (spv-op 32 [id-psb-i32-st 12 id-ssbo-i32]) (spv-op 32 [id-psb-i32 12 id-i32])
            (spv-op 43 [id-u32 id-u0 0]) (spv-op 43 [id-u32 id-u1 1]) (spv-op 43 [id-u32 id-u4 4])
            (spv-op 43 [id-i32 id-i0 0])
            (spv-op 59 [id-psb-f32-st id-w-var    12])
            (spv-op 59 [id-psb-i32-st id-gacc-var 12])
            (spv-op 54 [id-void id-main 0 id-fn-t])
            (spv-op 248 [id-entry])
            (spv-op 65 [id-psb-f32 id-plr id-w-var id-u0 id-u4]) (spv-op 61 [id-f32 id-lr id-plr])
            (spv-op 249 [id-hdr])
            (spv-op 248 [id-hdr])
            (spv-op 245 [id-u32 id-j id-u0 id-entry id-jn id-cont])
            (spv-op 176 [id-bool id-lt id-j id-u4])
            (spv-op 246 [id-exit id-cont 0])
            (spv-op 250 [id-lt id-body id-exit])
            (spv-op 248 [id-body])
            (spv-op 65 [id-psb-f32 id-pw id-w-var    id-u0 id-j]) (spv-op 61 [id-f32 id-w  id-pw])
            (spv-op 65 [id-psb-i32 id-pg id-gacc-var id-u0 id-j]) (spv-op 61 [id-i32 id-gi id-pg])
            (spv-op 111 [id-f32 id-gf id-gi])
            (spv-op 133 [id-f32 id-dl id-gf id-lr])
            (spv-op 131 [id-f32 id-wn id-w id-dl])
            (spv-op 62 [id-pw id-wn])
            (spv-op 62 [id-pg id-i0])
            (spv-op 249 [id-cont])
            (spv-op 248 [id-cont])
            (spv-op 128 [id-u32 id-jn id-j id-u1])
            (spv-op 249 [id-hdr])
            (spv-op 248 [id-exit])
            (spv-op 253 []) (spv-op 56 [])))
        bytes (words->le-bytes words)]
    {:mode :multi4-sgd :local-x 1 :words words :bytes bytes
     :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.io.crypto/sha256 bytes) :bound bound}))

;; ============================================================================
;; Phase B Pure-Enchant SPIR-V 1.3 Breakthroughs (0 lines of Rust!):
;;   - Frontier 34: `emit-mlp-2x4x1-grad-kernel` & `emit-multi-n-sgd-step-kernel`
;;     (Real 2-layer ReLU MLP 2->4(ReLU)->1 with full hidden-layer backprop +
;;      17 trainable weights trained in ONE single Vulkan command buffer!)
;;   - Frontier 37: `emit-subgroup-linear4-grad-kernel`
;;     (Vulkan 1.1+ Hardware Warp-Shuffle `OpGroupNonUniformFAdd` replacing the
;;      64-step SRAM loop with 1 hardware warp instruction per 32 threads!)
;; ============================================================================

(defn emit-multi-n-sgd-step-kernel
  "1-thread SPIR-V 1.3 GLCompute shader: updates `weights[0..n-1] -= grad_acc[0..n-1] * weights[n]`
   and resets `grad_acc[0..n-1] = 0` directly in DEVICE_LOCAL VRAM for any `n` weights!"
  [n-weights]
  (let [id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-i32 5 id-f32 6
        id-arr-f32 7 id-ssbo-f32 8 id-psb-f32-st 9 id-psb-f32 10
        id-arr-i32 11 id-ssbo-i32 12 id-psb-i32-st 13 id-psb-i32 14
        id-u0 15 id-u1 16 id-un 17 id-i0 18
        id-w-var 19 id-gacc-var 20 id-main 21
        id-entry 22 id-hdr 23 id-body 24 id-cont 25 id-exit 26
        id-plr 27 id-lr 28 id-j 29 id-lt 30 id-pw 31 id-w 32
        id-pg 33 id-gi 34 id-gf 35 id-dl 36 id-wn 37 id-jn 38
        bound 39
        header [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
        words
        (vec
          (concat
            header
            (spv-op 17 [1]) (spv-op 14 [0 1])
            (spv-op 15 [5 id-main 0x6E69616D 0])
            (spv-op 16 [id-main 17 1 1 1])
            (spv-op 71 [id-arr-f32 6 4]) (spv-op 72 [id-ssbo-f32 0 35 0]) (spv-op 71 [id-ssbo-f32 2])
            (spv-op 71 [id-arr-i32 6 4]) (spv-op 72 [id-ssbo-i32 0 35 0]) (spv-op 71 [id-ssbo-i32 2])
            (spv-op 71 [id-w-var    34 0]) (spv-op 71 [id-w-var    33 0])
            (spv-op 71 [id-gacc-var 34 0]) (spv-op 71 [id-gacc-var 33 1])
            (spv-op 19 [id-void]) (spv-op 33 [id-fn-t id-void]) (spv-op 20 [id-bool])
            (spv-op 21 [id-u32 32 0]) (spv-op 21 [id-i32 32 1]) (spv-op 22 [id-f32 32])
            (spv-op 29 [id-arr-f32 id-f32]) (spv-op 30 [id-ssbo-f32 id-arr-f32])
            (spv-op 32 [id-psb-f32-st 12 id-ssbo-f32]) (spv-op 32 [id-psb-f32 12 id-f32])
            (spv-op 29 [id-arr-i32 id-i32]) (spv-op 30 [id-ssbo-i32 id-arr-i32])
            (spv-op 32 [id-psb-i32-st 12 id-ssbo-i32]) (spv-op 32 [id-psb-i32 12 id-i32])
            (spv-op 43 [id-u32 id-u0 0]) (spv-op 43 [id-u32 id-u1 1]) (spv-op 43 [id-u32 id-un n-weights])
            (spv-op 43 [id-i32 id-i0 0])
            (spv-op 59 [id-psb-f32-st id-w-var    12])
            (spv-op 59 [id-psb-i32-st id-gacc-var 12])
            (spv-op 54 [id-void id-main 0 id-fn-t])
            (spv-op 248 [id-entry])
            (spv-op 65 [id-psb-f32 id-plr id-w-var id-u0 id-un]) (spv-op 61 [id-f32 id-lr id-plr])
            (spv-op 249 [id-hdr])
            (spv-op 248 [id-hdr])
            (spv-op 245 [id-u32 id-j id-u0 id-entry id-jn id-cont])
            (spv-op 176 [id-bool id-lt id-j id-un])
            (spv-op 246 [id-exit id-cont 0])
            (spv-op 250 [id-lt id-body id-exit])
            (spv-op 248 [id-body])
            (spv-op 65 [id-psb-f32 id-pw id-w-var    id-u0 id-j]) (spv-op 61 [id-f32 id-w  id-pw])
            (spv-op 65 [id-psb-i32 id-pg id-gacc-var id-u0 id-j]) (spv-op 61 [id-i32 id-gi id-pg])
            (spv-op 111 [id-f32 id-gf id-gi])
            (spv-op 133 [id-f32 id-dl id-gf id-lr])
            (spv-op 131 [id-f32 id-wn id-w id-dl])
            (spv-op 62 [id-pw id-wn])
            (spv-op 62 [id-pg id-i0])
            (spv-op 249 [id-cont])
            (spv-op 248 [id-cont])
            (spv-op 128 [id-u32 id-jn id-j id-u1])
            (spv-op 249 [id-hdr])
            (spv-op 248 [id-exit])
            (spv-op 253 []) (spv-op 56 [])))
        bytes (words->le-bytes words)]
    {:mode :multi-n-sgd :n-weights n-weights :local-x 1 :words words :bytes bytes
     :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.io.crypto/sha256 bytes) :bound bound}))

(defn emit-mlp-2x4x1-grad-kernel
  "Frontier 34: Complete 2-Layer ReLU MLP (`2 -> 4 (ReLU) -> 1`, 17 trainable weights)
   Forward + Full Hidden-Layer Analytical Reverse-Mode Backprop + Q16.16 `OpAtomicIAdd`
   in 100% Pure Enchant SPIR-V 1.3!
   Bindings:
     0 = data f32[] (packed 4 floats/sample: [x0, x1, y, 0.0])
     1 = weights f32[18] ([w1_00 w1_01 b1_0 ... w1_30 w1_31 b1_3, w2_0..3, b2, inv_scale])
     2 = grad_acc i32[17]"
  ([] (emit-mlp-2x4x1-grad-kernel 4))
  ([local-x]
   (let [id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-i32 5 id-f32 6 id-v3u 7
         id-pin-v3u 8 id-pin-u32 9
         id-arr-f32 10 id-ssbo-f32 11 id-psb-f32-st 12 id-psb-f32 13
         id-arr-i32 14 id-ssbo-i32 15 id-psb-i32-st 16 id-psb-i32 17
         id-f0 18 id-f1 19 id-fscale 20
         id-gid-var 21 id-data-var 22 id-w-var 23 id-gacc-var 24
         id-main 25 id-entry 26
         ;; u32 constants 0..16 occupy IDs 27..43 (uconst k = (+ 27 k))
         uconst (fn [k] (+ 27 k))
         uconst-ops (vec (mapcat (fn [k] (spv-op 43 [id-u32 (+ 27 k) k])) (range 17)))
         ;; Dynamic SSA allocator starting at ID 44
         alloc-id (fn [st] [(:nid st) (assoc st :nid (+ (:nid st) 1))])
         emit-op  (fn [st opcode args]
                    (let [p  (alloc-id st)
                          id (first p)
                          s1 (second p)]
                      [id (assoc s1 :ops (into (:ops s1) (spv-op opcode args)))]))
         emit-raw (fn [st opcode args]
                    (assoc st :ops (into (:ops st) (spv-op opcode args))))
         emit-atomic-add
         (fn [st w-idx grad-f32-id]
           (let [p1 (alloc-id st) id-qf (first p1) s1 (second p1)
                 s1 (emit-raw s1 133 [id-f32 id-qf grad-f32-id id-fscale])
                 p2 (alloc-id s1) id-qi (first p2) s2 (second p2)
                 s2 (emit-raw s2 110 [id-i32 id-qi id-qf])
                 p3 (alloc-id s2) id-pg (first p3) s3 (second p3)
                 s3 (emit-raw s3 65 [id-psb-i32 id-pg id-gacc-var (uconst 0) (uconst w-idx)])
                 p4 (alloc-id s3) id-old (first p4) s4 (second p4)
                 s4 (emit-raw s4 234 [id-i32 id-old id-pg (uconst 1) (uconst 0) id-qi])]
             s4))
         ;; Emit prologue: load gid, x0, x1, y
         st0 {:nid 44 :ops []}
         p-pgid (alloc-id st0) id-pgid (first p-pgid) st (emit-raw (second p-pgid) 65 [id-pin-u32 id-pgid id-gid-var (uconst 0)])
         p-gid  (alloc-id st)  id-gid  (first p-gid)  st (emit-raw (second p-gid)  61 [id-u32 id-gid id-pgid])
         p-b4   (alloc-id st)  id-b4   (first p-b4)   st (emit-raw (second p-b4)  132 [id-u32 id-b4 id-gid (uconst 4)])
         p-i1   (alloc-id st)  id-i1   (first p-i1)   st (emit-raw (second p-i1)  128 [id-u32 id-i1 id-b4 (uconst 1)])
         p-i2   (alloc-id st)  id-i2   (first p-i2)   st (emit-raw (second p-i2)  128 [id-u32 id-i2 id-b4 (uconst 2)])
         p-px0  (alloc-id st)  id-px0  (first p-px0)  st (emit-raw (second p-px0)  65 [id-psb-f32 id-px0 id-data-var (uconst 0) id-b4])
         p-x0   (alloc-id st)  id-x0   (first p-x0)   st (emit-raw (second p-x0)   61 [id-f32 id-x0 id-px0])
         p-px1  (alloc-id st)  id-px1  (first p-px1)  st (emit-raw (second p-px1)  65 [id-psb-f32 id-px1 id-data-var (uconst 0) id-i1])
         p-x1   (alloc-id st)  id-x1   (first p-x1)   st (emit-raw (second p-x1)   61 [id-f32 id-x1 id-px1])
         p-py   (alloc-id st)  id-py   (first p-py)   st (emit-raw (second p-py)   65 [id-psb-f32 id-py id-data-var (uconst 0) id-i2])
         p-y    (alloc-id st)  id-y    (first p-y)    st (emit-raw (second p-y)    61 [id-f32 id-y id-py])
         ;; Load all 17 weights w[0..16]
         w-res  (loop [k 0 s st ids []]
                  (if (>= k 17)
                    [ids s]
                    (let [pp (alloc-id s) pid (first pp) s1 (emit-raw (second pp) 65 [id-psb-f32 pid id-w-var (uconst 0) (uconst k)])
                          pv (alloc-id s1) vid (first pv) s2 (emit-raw (second pv) 61 [id-f32 vid pid])]
                      (recur (+ k 1) s2 (conj ids vid)))))
         w-ids  (first w-res)
         st     (second w-res)
         ;; Forward hidden layer (4 ReLU neurons, branchless OpSelect = 169!)
         h-res  (loop [j 0 s st h-ids [] dr-ids []]
                  (if (>= j 4)
                    [h-ids dr-ids s]
                    (let [w0 (nth w-ids (* j 3))
                          w1 (nth w-ids (+ (* j 3) 1))
                          b1 (nth w-ids (+ (* j 3) 2))
                          pm0 (alloc-id s)   m0 (first pm0) s1 (emit-raw (second pm0) 133 [id-f32 m0 w0 id-x0])
                          pm1 (alloc-id s1)  m1 (first pm1) s2 (emit-raw (second pm1) 133 [id-f32 m1 w1 id-x1])
                          ps0 (alloc-id s2)  s0 (first ps0) s3 (emit-raw (second ps0) 129 [id-f32 s0 m0 m1])
                          pz  (alloc-id s3)  z  (first pz)  s4 (emit-raw (second pz)  129 [id-f32 z  s0 b1])
                          pgt (alloc-id s4)  gt (first pgt) s5 (emit-raw (second pgt) 186 [id-bool gt z id-f0])
                          ph  (alloc-id s5)  h  (first ph)  s6 (emit-raw (second ph)  169 [id-f32 h  gt z id-f0])
                          pdr (alloc-id s6)  dr (first pdr) s7 (emit-raw (second pdr) 169 [id-f32 dr gt id-f1 id-f0])]
                      (recur (+ j 1) s7 (conj h-ids h) (conj dr-ids dr)))))
         h-ids  (nth h-res 0)
         dr-ids (nth h-res 1)
         st     (nth h-res 2)
         ;; Forward output layer: pred = sum_j(w2[j] * h[j]) + b2; err = pred - y
         o-res  (loop [j 0 s st acc (nth w-ids 16)]
                  (if (>= j 4)
                    [acc s]
                    (let [pw (nth w-ids (+ 12 j))
                          ph (nth h-ids j)
                          pm (alloc-id s)  m  (first pm) s1 (emit-raw (second pm) 133 [id-f32 m pw ph])
                          pa (alloc-id s1) an (first pa) s2 (emit-raw (second pa) 129 [id-f32 an acc m])]
                      (recur (+ j 1) s2 an))))
         id-pred (first o-res)
         st      (second o-res)
         p-err   (alloc-id st) id-err (first p-err) st (emit-raw (second p-err) 131 [id-f32 id-err id-pred id-y])
         ;; Backprop output bias b2 (weight 16)
         st      (emit-atomic-add st 16 id-err)
         ;; Backprop all 4 hidden neurons -> atomic add into grad_acc[0..15]
         st-end  (loop [j 0 s st]
                   (if (>= j 4)
                     s
                     (let [h-j  (nth h-ids j)
                           dr-j (nth dr-ids j)
                           w2-j (nth w-ids (+ 12 j))
                           pdw2 (alloc-id s)  dw2 (first pdw2) s1 (emit-raw (second pdw2) 133 [id-f32 dw2 id-err h-j])
                           s2   (emit-atomic-add s1 (+ 12 j) dw2)
                           pew  (alloc-id s2) ew  (first pew)  s3 (emit-raw (second pew)  133 [id-f32 ew id-err w2-j])
                           pdz  (alloc-id s3) dz  (first pdz)  s4 (emit-raw (second pdz)  133 [id-f32 dz ew dr-j])
                           pd0  (alloc-id s4) d0  (first pd0)  s5 (emit-raw (second pd0)  133 [id-f32 d0 dz id-x0])
                           pd1  (alloc-id s5) d1  (first pd1)  s6 (emit-raw (second pd1)  133 [id-f32 d1 dz id-x1])
                           s7   (emit-atomic-add s6 (* j 3) d0)
                           s8   (emit-atomic-add s7 (+ (* j 3) 1) d1)
                           s9   (emit-atomic-add s8 (+ (* j 3) 2) dz)]
                       (recur (+ j 1) s9))))
         bound  (:nid st-end)
         header [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
         words
         (vec
           (concat
             header
             (spv-op 17 [1]) (spv-op 14 [0 1])
             (spv-op 15 [5 id-main 0x6E69616D 0 id-gid-var])
             (spv-op 16 [id-main 17 local-x 1 1])
             (spv-op 71 [id-gid-var 11 28])
             (spv-op 71 [id-arr-f32 6 4]) (spv-op 72 [id-ssbo-f32 0 35 0]) (spv-op 71 [id-ssbo-f32 2])
             (spv-op 71 [id-arr-i32 6 4]) (spv-op 72 [id-ssbo-i32 0 35 0]) (spv-op 71 [id-ssbo-i32 2])
             (spv-op 71 [id-data-var 34 0]) (spv-op 71 [id-data-var 33 0])
             (spv-op 71 [id-w-var    34 0]) (spv-op 71 [id-w-var    33 1])
             (spv-op 71 [id-gacc-var 34 0]) (spv-op 71 [id-gacc-var 33 2])
             (spv-op 19 [id-void]) (spv-op 33 [id-fn-t id-void]) (spv-op 20 [id-bool])
             (spv-op 21 [id-u32 32 0]) (spv-op 21 [id-i32 32 1]) (spv-op 22 [id-f32 32])
             (spv-op 23 [id-v3u id-u32 3])
             (spv-op 32 [id-pin-v3u 1 id-v3u]) (spv-op 32 [id-pin-u32 1 id-u32])
             (spv-op 29 [id-arr-f32 id-f32]) (spv-op 30 [id-ssbo-f32 id-arr-f32])
             (spv-op 32 [id-psb-f32-st 12 id-ssbo-f32]) (spv-op 32 [id-psb-f32 12 id-f32])
             (spv-op 29 [id-arr-i32 id-i32]) (spv-op 30 [id-ssbo-i32 id-arr-i32])
             (spv-op 32 [id-psb-i32-st 12 id-ssbo-i32]) (spv-op 32 [id-psb-i32 12 id-i32])
             (spv-op 43 [id-f32 id-f0 0])
             (spv-op 43 [id-f32 id-f1 (f64->ieee754-f32-u32 1.0)])
             (spv-op 43 [id-f32 id-fscale (f64->ieee754-f32-u32 65536.0)])
             uconst-ops
             (spv-op 59 [id-pin-v3u    id-gid-var  1])
             (spv-op 59 [id-psb-f32-st id-data-var 12])
             (spv-op 59 [id-psb-f32-st id-w-var    12])
             (spv-op 59 [id-psb-i32-st id-gacc-var 12])
             (spv-op 54 [id-void id-main 0 id-fn-t])
             (spv-op 248 [id-entry])
             (:ops st-end)
             (spv-op 253 []) (spv-op 56 [])))
         bytes (words->le-bytes words)]
     {:mode :mlp-2x4x1-grad :local-x local-x :words words :bytes bytes
      :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.io.crypto/sha256 bytes) :bound bound})))

(defn emit-subgroup-linear4-grad-kernel
  "Reduce four gradients per Vulkan subgroup. One elected invocation per subgroup
   adds the partial sums to the global accumulators."
  []
  (let [id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-i32 5 id-f32 6 id-v3u 7
        id-pin-v3u 8 id-pin-u32 9
        id-arr-f32 10 id-ssbo-f32 11 id-psb-f32-st 12 id-psb-f32 13
        id-arr-i32 14 id-ssbo-i32 15 id-psb-i32-st 16 id-psb-i32 17
        id-u0 18 id-u1 19 id-u2 20 id-u3 21 id-u4 22 id-fscale 23
        id-gid-var 24 id-xs-var 26 id-w-var 27 id-gacc-var 28
        id-main 29 id-entry 30 id-then 31 id-merge 32
        id-p-gid 33 id-gid 34
        id-b4 37 id-i1 38 id-i2 39 id-i3 40
        id-px0 41 id-x0 42 id-px1 43 id-x1 44 id-px2 45 id-x2 46 id-py 47 id-y 48
        id-pw0 49 id-w0 50 id-pw1 51 id-w1 52 id-pw2 53 id-w2 54 id-pb 55 id-b 56
        id-m0 57 id-m1 58 id-m2 59 id-s01 60 id-s012 61 id-pred 62 id-err 63
        id-g0 64 id-g1 65 id-g2 66
        id-sg0 67 id-sg1 68 id-sg2 69 id-sg3 70
        id-elected 71
        id-q0f 72 id-q1f 73 id-q2f 74 id-q3f 75
        id-q0i 76 id-q1i 77 id-q2i 78 id-q3i 79
        id-pa0 80 id-o0 81 id-pa1 82 id-o1 83 id-pa2 84 id-o2 85 id-pa3 86 id-o3 87
        bound 88
        header [SPIRV_MAGIC SPIRV_VERSION_1_3 0x00454300 bound 0]
        words
        (vec
          (concat
            header
            ;; OpCapability Shader(1), GroupNonUniform(61), GroupNonUniformArithmetic(64)
            (spv-op 17 [1]) (spv-op 17 [61]) (spv-op 17 [64])
            (spv-op 14 [0 1])
            (spv-op 15 [5 id-main 0x6E69616D 0 id-gid-var])
            (spv-op 16 [id-main 17 32 1 1])
            (spv-op 71 [id-gid-var 11 28])
            (spv-op 71 [id-arr-f32 6 4]) (spv-op 72 [id-ssbo-f32 0 35 0]) (spv-op 71 [id-ssbo-f32 2])
            (spv-op 71 [id-arr-i32 6 4]) (spv-op 72 [id-ssbo-i32 0 35 0]) (spv-op 71 [id-ssbo-i32 2])
            (spv-op 71 [id-xs-var   34 0]) (spv-op 71 [id-xs-var   33 0])
            (spv-op 71 [id-w-var    34 0]) (spv-op 71 [id-w-var    33 1])
            (spv-op 71 [id-gacc-var 34 0]) (spv-op 71 [id-gacc-var 33 2])
            (spv-op 19 [id-void]) (spv-op 33 [id-fn-t id-void]) (spv-op 20 [id-bool])
            (spv-op 21 [id-u32 32 0]) (spv-op 21 [id-i32 32 1]) (spv-op 22 [id-f32 32])
            (spv-op 23 [id-v3u id-u32 3])
            (spv-op 32 [id-pin-v3u 1 id-v3u]) (spv-op 32 [id-pin-u32 1 id-u32])
            (spv-op 29 [id-arr-f32 id-f32]) (spv-op 30 [id-ssbo-f32 id-arr-f32])
            (spv-op 32 [id-psb-f32-st 12 id-ssbo-f32]) (spv-op 32 [id-psb-f32 12 id-f32])
            (spv-op 29 [id-arr-i32 id-i32]) (spv-op 30 [id-ssbo-i32 id-arr-i32])
            (spv-op 32 [id-psb-i32-st 12 id-ssbo-i32]) (spv-op 32 [id-psb-i32 12 id-i32])
            (spv-op 43 [id-u32 id-u0 0]) (spv-op 43 [id-u32 id-u1 1])
            (spv-op 43 [id-u32 id-u2 2]) (spv-op 43 [id-u32 id-u3 3])
            (spv-op 43 [id-u32 id-u4 4])
            (spv-op 43 [id-f32 id-fscale (f64->ieee754-f32-u32 65536.0)])
            (spv-op 59 [id-pin-v3u    id-gid-var  1])
            (spv-op 59 [id-psb-f32-st id-xs-var   12])
            (spv-op 59 [id-psb-f32-st id-w-var    12])
            (spv-op 59 [id-psb-i32-st id-gacc-var 12])
            (spv-op 54 [id-void id-main 0 id-fn-t])
            (spv-op 248 [id-entry])
            (spv-op 65 [id-pin-u32 id-p-gid id-gid-var id-u0]) (spv-op 61 [id-u32 id-gid id-p-gid])
            (spv-op 132 [id-u32 id-b4 id-gid id-u4])
            (spv-op 128 [id-u32 id-i1 id-b4 id-u1])
            (spv-op 128 [id-u32 id-i2 id-b4 id-u2])
            (spv-op 128 [id-u32 id-i3 id-b4 id-u3])
            (spv-op 65 [id-psb-f32 id-px0 id-xs-var id-u0 id-b4]) (spv-op 61 [id-f32 id-x0 id-px0])
            (spv-op 65 [id-psb-f32 id-px1 id-xs-var id-u0 id-i1]) (spv-op 61 [id-f32 id-x1 id-px1])
            (spv-op 65 [id-psb-f32 id-px2 id-xs-var id-u0 id-i2]) (spv-op 61 [id-f32 id-x2 id-px2])
            (spv-op 65 [id-psb-f32 id-py  id-xs-var id-u0 id-i3]) (spv-op 61 [id-f32 id-y  id-py])
            (spv-op 65 [id-psb-f32 id-pw0 id-w-var id-u0 id-u0]) (spv-op 61 [id-f32 id-w0 id-pw0])
            (spv-op 65 [id-psb-f32 id-pw1 id-w-var id-u0 id-u1]) (spv-op 61 [id-f32 id-w1 id-pw1])
            (spv-op 65 [id-psb-f32 id-pw2 id-w-var id-u0 id-u2]) (spv-op 61 [id-f32 id-w2 id-pw2])
            (spv-op 65 [id-psb-f32 id-pb  id-w-var id-u0 id-u3]) (spv-op 61 [id-f32 id-b  id-pb])
            (spv-op 133 [id-f32 id-m0 id-w0 id-x0])
            (spv-op 133 [id-f32 id-m1 id-w1 id-x1])
            (spv-op 133 [id-f32 id-m2 id-w2 id-x2])
            (spv-op 129 [id-f32 id-s01 id-m0 id-m1])
            (spv-op 129 [id-f32 id-s012 id-s01 id-m2])
            (spv-op 129 [id-f32 id-pred id-s012 id-b])
            (spv-op 131 [id-f32 id-err id-pred id-y])
            (spv-op 133 [id-f32 id-g0 id-err id-x0])
            (spv-op 133 [id-f32 id-g1 id-err id-x1])
            (spv-op 133 [id-f32 id-g2 id-err id-x2])
            ;; Hardware Warp-Shuffle Reduce: OpGroupNonUniformFAdd (350) Scope=Subgroup(id-u3=3), Reduce(0)!
            (spv-op 350 [id-f32 id-sg0 id-u3 0 id-g0])
            (spv-op 350 [id-f32 id-sg1 id-u3 0 id-g1])
            (spv-op 350 [id-f32 id-sg2 id-u3 0 id-g2])
            (spv-op 350 [id-f32 id-sg3 id-u3 0 id-err])
            ;; OpGroupNonUniformElect selects one writer for each reduced sum.
            (spv-op 333 [id-bool id-elected id-u3])
            (spv-op 247 [id-merge 0])
            (spv-op 250 [id-elected id-then id-merge])
            (spv-op 248 [id-then])
            (spv-op 133 [id-f32 id-q0f id-sg0 id-fscale]) (spv-op 110 [id-i32 id-q0i id-q0f])
            (spv-op 133 [id-f32 id-q1f id-sg1 id-fscale]) (spv-op 110 [id-i32 id-q1i id-q1f])
            (spv-op 133 [id-f32 id-q2f id-sg2 id-fscale]) (spv-op 110 [id-i32 id-q2i id-q2f])
            (spv-op 133 [id-f32 id-q3f id-sg3 id-fscale]) (spv-op 110 [id-i32 id-q3i id-q3f])
            (spv-op 65 [id-psb-i32 id-pa0 id-gacc-var id-u0 id-u0]) (spv-op 234 [id-i32 id-o0 id-pa0 id-u1 id-u0 id-q0i])
            (spv-op 65 [id-psb-i32 id-pa1 id-gacc-var id-u0 id-u1]) (spv-op 234 [id-i32 id-o1 id-pa1 id-u1 id-u0 id-q1i])
            (spv-op 65 [id-psb-i32 id-pa2 id-gacc-var id-u0 id-u2]) (spv-op 234 [id-i32 id-o2 id-pa2 id-u1 id-u0 id-q2i])
            (spv-op 65 [id-psb-i32 id-pa3 id-gacc-var id-u0 id-u3]) (spv-op 234 [id-i32 id-o3 id-pa3 id-u1 id-u0 id-q3i])
            (spv-op 249 [id-merge])
            (spv-op 248 [id-merge])
            (spv-op 253 []) (spv-op 56 [])))
        bytes (words->le-bytes words)]
    {:mode :subgroup-linear4-grad :local-x 32 :words words :bytes bytes
     :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.io.crypto/sha256 bytes) :bound bound}))

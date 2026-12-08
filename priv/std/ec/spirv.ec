(ns ec.spirv)

;; ============================================================================
;; ec.spirv — 100% Pure Enchant Cross-Vendor SPIR-V 1.3 Compute Binary Emitter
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
                  (recur (+ i 1) (conj acc (ec.bytes/at s i)))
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
    (ec.bytes/from-iolist bytes)))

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
      :hash       (ec.crypto/sha256 bytes)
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
      :hash       (ec.crypto/sha256 bytes)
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
                       (throw (str "ec.spirv/compile-expr-kernel: unsupported op " (nth node 0)))
                       (-> st2
                           (assoc :next-id (+ oid 1))
                           (assoc :alu-ops (into (:alu-ops st2) (op1 opc [id-f32 oid lid rid])))
                           (assoc :res-id oid))))

                   :else
                   (throw (str "ec.spirv/compile-expr-kernel: unsupported AST node " node))))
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
      :hash       (ec.crypto/sha256 bytes)
      :bound      bound})))

(defn emit-atomic-group-sum-kernel
  "Emit an executable SPIR-V 1.3 `OpAtomicIAdd` GPU DBSP incremental group-sum
   shader (Binding 0 = delta_groups u32[], Binding 1 = delta_amounts i32[],
   Binding 2 = persistent VRAM group_totals i32[])."
  ([] (emit-atomic-group-sum-kernel 64))
  ([local-x]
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
         bound 32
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
             (op1 54 [id-void id-main 0 id-fn-t])
             (op1 248 [id-entry])
             (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-c0]) (op1 61 [id-u32 id-gidx id-p-gidx])
             (op1 65 [id-psb-u32 id-p-grp  id-grp-var id-c0 id-gidx]) (op1 61 [id-u32 id-grp id-p-grp])
             (op1 65 [id-psb-i32 id-p-amt  id-amt-var id-c0 id-gidx]) (op1 61 [id-i32 id-amt id-p-amt])
             (op1 65 [id-psb-i32 id-p-tot  id-tot-var id-c0 id-grp])
             (op1 234 [id-i32 id-old id-p-tot id-c1 id-c0 id-amt])
             (op1 253 []) (op1 56 [])))
         bytes (words->le-bytes words)]
     {:mode :atomic-group-sum :local-x local-x :words words :bytes bytes
      :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.crypto/sha256 bytes) :bound bound})))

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
      :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.crypto/sha256 bytes) :bound bound})))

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
      :word-count (count words) :byte-len (* 4 (count words)) :hash (ec.crypto/sha256 bytes) :bound bound})))

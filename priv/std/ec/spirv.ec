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

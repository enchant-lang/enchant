;; Memory-guarded scoring and tensor graphs share a local ONNX worker.
;; No model download happens here. Each worker request owns one ORT session.
(ns ec.compute.ml.onnx
  (:require [bl.json :as json]))

;; ── constants & defaults ────────────────────────────────────────────────────

(def DEFAULT-WARN-HEADROOM-MB 768)
(def DEFAULT-CRITICAL-HEADROOM-MB 320)
(def DEFAULT-RUNTIME-OVERHEAD-MB 96)
(def DEFAULT-BATCH-SIZE 16)
(def DEFAULT-MAX-TOKENS 512)
(def DEFAULT-THREADS 2)

(def ^:private RUNNER-KEY :onnx/test-runner)

(def ^:private MODEL-CANDIDATES
  ["model_quantized.onnx"
   "model_int8.onnx"
   "model_q4.onnx"
   "onnx/model_quantized.onnx"
   "onnx/model_int8.onnx"
   "onnx/model.onnx"
   "model.onnx"])

(def ^:private QUANT-MULTIPLIER
  {:int8 1.25
   :q4   1.30
   :fp16 1.20
   :fp32 1.15})

;; ── math helpers ────────────────────────────────────────────────────────────

(defn sigmoid
  "Numerically stable logistic sigmoid, mapping a raw logit to (0.0, 1.0)."
  [x]
  (let [v (if (number? x) (* 1.0 x) 0.0)]
    (cond
      (>= v 40.0) 1.0
      (<= v -40.0) 0.0
      (>= v 0.0) (/ 1.0 (+ 1.0 (math/exp (- 0.0 v))))
      :else (let [ez (math/exp v)] (/ ez (+ 1.0 ez))))))

(defn softmax-positive
  "2-class softmax probability for the positive class given `[neg pos]` logits."
  [neg pos]
  (let [a (* 1.0 neg)
        b (* 1.0 pos)
        m (if (> a b) a b)
        ea (math/exp (- a m))
        eb (math/exp (- b m))]
    (/ eb (+ ea eb))))

(defn calibrate-score
  "Normalize a raw model output according to `activation` (:sigmoid | :softmax | :raw)."
  [activation value]
  (case activation
    :raw     (if (number? value) (* 1.0 value) 0.0)
    :softmax (if (and (sequential? value) (>= (count value) 2))
               (softmax-positive (nth value 0) (nth value 1))
               (sigmoid (if (sequential? value) (first value) value)))
    (sigmoid (if (sequential? value) (last value) value))))

;; ── injectable runner seam (for deterministic tests) ────────────────────────

(defn with-runner
  "Execute `thunk` with `runner-fn` handling ONNX session ops in this process.
   `runner-fn` receives `{:op :open|:score|:close|:info ...}`."
  [runner-fn thunk]
  (let [prev (Process/get RUNNER-KEY)]
    (Process/put RUNNER-KEY runner-fn)
    (try
      (thunk)
      (finally
        (if (nil? prev)
          (Process/delete RUNNER-KEY)
          (Process/put RUNNER-KEY prev))))))

(defn- current-runner [] (Process/get RUNNER-KEY))

;; ── backend discovery ───────────────────────────────────────────────────────

(defn worker-bin
  "Use an explicit local worker path or discover ec-onnx-worker on PATH."
  []
  (let [path (or (ec.sys/env "ENCHANT_ONNX_WORKER")
                 (ec.sys/env "ONNX_WORKER")
                 (ec.sys/env "BEAM_LISP_ONNX_WORKER"))]
    (if (and (string? path) (not= "" path))
      (when (ec.io.fs/file? path) path)
      (ec.sys/find-exec "ec-onnx-worker"))))

(defn backend []
  (cond (some? (current-runner)) :runner
        (some? (worker-bin)) :worker
        :else :none))

(defn available?
  "Whether ONNX inference can execute on this host right now."
  []
  (not= :none (backend)))

(defn why-unavailable
  "Actionable diagnosis when ONNX inference is unavailable, or nil when ready."
  []
  (when-not (available?)
    "Set ENCHANT_ONNX_WORKER or install ec-onnx-worker on PATH."))

;; ── model directory inspection ──────────────────────────────────────────────

(defn find-model-file
  "Locate the preferred ONNX graph file inside `dir`, or return `dir` if it is
   already a `.onnx` file. Returns nil when not found."
  [dir]
  (when (and (string? dir) (not= "" (String/trim dir)))
    (let [p (String/trim dir)]
      (cond
        (and (String/ends_with? p ".onnx") (File/regular? p)) p
        (File/dir? p)
        (first (keep (fn [rel]
                       (let [full (Path/join p rel)]
                         (when (File/regular? full) full)))
                     MODEL-CANDIDATES))
        :else nil))))

(defn find-tokenizer-file
  "Locate `tokenizer.json` for a model directory or `.onnx` file path."
  [dir-or-file]
  (when (and (string? dir-or-file) (not= "" (String/trim dir-or-file)))
    (let [base (if (File/dir? dir-or-file) dir-or-file (Path/dirname dir-or-file))
          direct (Path/join base "tokenizer.json")
          parent (Path/join (Path/dirname base) "tokenizer.json")]
      (cond
        (File/regular? direct) direct
        (File/regular? parent) parent
        :else nil))))

(defn model-present?
  "True when both an ONNX model file and `tokenizer.json` exist at `dir`."
  [dir]
  (and (some? (find-model-file dir))
       (some? (find-tokenizer-file dir))))

(defn file-size-bytes
  "Byte size of `path`, or nil when unreadable."
  [path]
  (when (and (string? path) (File/regular? path))
    (try
      (let [st (File/stat! path)]
        (get st :size))
      (catch _e nil))))

;; ── OS, cgroup, and BEAM memory introspection ───────────────────────────────

(defn- bytes->mb [b]
  (when (number? b)
    (ec.lang.numbers/round (/ (* 1.0 b) 1048576.0))))

(defn- safe-read-file [path]
  (when (File/regular? path)
    (try (File/read! path) (catch _e nil))))

(defn- parse-int-trim [s]
  (when (string? s)
    (let [t (String/trim s)]
      (when (and (not= "" t) (not= "max" t) (Regex/match? (Regex/compile! "^[0-9]+$") t))
        (try (ec.data.codec/parse-integer t) (catch _e nil))))))

(defn parse-meminfo
  "Parse Linux `/proc/meminfo` text into `{:total-bytes :available-bytes :free-bytes}`."
  [text]
  (when (string? text)
    (let [re (Regex/compile! "^([A-Za-z0-9_()]+):\\s+([0-9]+)\\s*kB")
          parsed (reduce
                   (fn [acc line]
                     (if-let [m (Regex/run re line)]
                       (assoc acc (nth m 1) (* 1024 (ec.data.codec/parse-integer (nth m 2))))
                       acc))
                   {}
                   (String/split text "\n"))
          total (get parsed "MemTotal")
          avail (or (get parsed "MemAvailable")
                    (when (and (get parsed "MemFree") (get parsed "Cached"))
                      (+ (get parsed "MemFree") (get parsed "Cached") (or (get parsed "Buffers") 0)))
                    (get parsed "MemFree"))]
      (when (and (some? total) (some? avail))
        {:total-bytes total
         :available-bytes avail
         :free-bytes (get parsed "MemFree")}))))

(defn parse-cgroup-memory
  "Parse cgroup v2 or v1 limit/current strings into `{:limit-bytes :used-bytes :headroom-bytes}`.
   An unlimited cgroup (`\"max\"` or sentinel >= 2^50) yields nil limit."
  [max-text current-text]
  (let [lim (parse-int-trim max-text)
        cur (parse-int-trim current-text)
        ;; cgroup v1 uses ~9e18 for unlimited; ignore limits > 1 PiB
        finite-lim (when (and (some? lim) (> lim 0) (< lim 1125899906842624)) lim)]
    (when (some? finite-lim)
      (let [used (or cur 0)
            headroom (max 0 (- finite-lim used))]
        {:limit-bytes finite-lim
         :used-bytes used
         :headroom-bytes headroom}))))

(defn system-memory
  "Inspect current host, cgroup, and BEAM memory in MiB.

   Optional `overrides` map lets callers and tests supply deterministic inputs:
     {:meminfo <string> :cgroup-max <string> :cgroup-current <string>
      :beam-bytes <int> :total-mb <int> :available-mb <int> :cgroup-headroom-mb <int>}"
  ([] (system-memory {}))
  ([overrides]
   (let [o (or overrides {})
         beam-bytes (or (:beam-bytes o) (ec.runtime.system/memory :total))
         meminfo-str (if (contains? o :meminfo) (:meminfo o) (safe-read-file "/proc/meminfo"))
         mi (parse-meminfo meminfo-str)
         cg (cond
              (or (contains? o :cgroup-max) (contains? o :cgroup-current))
              (parse-cgroup-memory (:cgroup-max o) (:cgroup-current o))
              :else
              (or (parse-cgroup-memory (safe-read-file "/sys/fs/cgroup/memory.max")
                                       (safe-read-file "/sys/fs/cgroup/memory.current"))
                  (parse-cgroup-memory (safe-read-file "/sys/fs/cgroup/memory/memory.limit_in_bytes")
                                       (safe-read-file "/sys/fs/cgroup/memory/memory.usage_in_bytes"))))
         total-mb (or (:total-mb o) (bytes->mb (:total-bytes mi)))
         avail-mb (or (:available-mb o) (bytes->mb (:available-bytes mi)))
         cg-limit-mb (or (:cgroup-limit-mb o) (bytes->mb (:limit-bytes cg)))
         cg-used-mb (or (:cgroup-used-mb o) (bytes->mb (:used-bytes cg)))
         cg-headroom-mb (or (:cgroup-headroom-mb o) (bytes->mb (:headroom-bytes cg)))
         effective-avail (cond
                           (and (some? avail-mb) (some? cg-headroom-mb)) (min avail-mb cg-headroom-mb)
                           (some? cg-headroom-mb) cg-headroom-mb
                           (some? avail-mb) avail-mb
                           :else nil)
         effective-total (cond
                           (and (some? total-mb) (some? cg-limit-mb)) (min total-mb cg-limit-mb)
                           (some? cg-limit-mb) cg-limit-mb
                           (some? total-mb) total-mb
                           :else nil)
         source (cond
                  (or (contains? o :available-mb) (contains? o :meminfo)) :override
                  (some? mi) :linux-proc
                  :else :beam-only)]
     {:source source
      :total-mb effective-total
      :host-total-mb total-mb
      :available-mb avail-mb
      :beam-mb (bytes->mb beam-bytes)
      :cgroup-limit-mb cg-limit-mb
      :cgroup-used-mb cg-used-mb
      :cgroup-headroom-mb cg-headroom-mb
      :effective-available-mb effective-avail})))

;; ── footprint estimation & OOM preflight ────────────────────────────────────

(defn estimate-footprint
  "Estimate resident RAM (MiB) required to load and run an ONNX model.

   `spec` keys:
     :ram-mb              declared model weight footprint (MiB); takes precedence
     :dir / :model-path   inspected on disk when :ram-mb is absent
     :quantization        :int8 (default) | :q4 | :fp16 | :fp32
     :batch-size          pairs per forward pass (default 16)
     :max-tokens          max sequence length (default 512)
     :runtime-overhead-mb ORT arena + tokenizer reserve (default 96)"
  [spec]
  (let [s (or spec {})
        quant (or (:quantization s) :int8)
        mult (get QUANT-MULTIPLIER quant 1.25)
        batch (max 1 (or (:batch-size s) DEFAULT-BATCH-SIZE))
        max-tok (max 64 (or (:max-tokens s) DEFAULT-MAX-TOKENS))
        disk-bytes (when (nil? (:ram-mb s))
                     (or (file-size-bytes (:model-path s))
                         (file-size-bytes (find-model-file (:dir s)))))
        weights-mb (cond
                     (number? (:ram-mb s)) (ec.lang.numbers/round (* 1.0 (:ram-mb s)))
                     (number? disk-bytes) (max 16 (ec.lang.numbers/round (* (/ (* 1.0 disk-bytes) 1048576.0) mult)))
                     :else 300)
        overhead-mb (or (:runtime-overhead-mb s) DEFAULT-RUNTIME-OVERHEAD-MB)
        ;; Activation memory scales roughly linearly with batch * seq_len
        activation-mb (max 24 (ec.lang.numbers/round (* batch max-tok 0.004)))
        required-mb (+ weights-mb overhead-mb activation-mb)]
    {:weights-mb weights-mb
     :runtime-overhead-mb overhead-mb
     :activation-mb activation-mb
     :required-mb required-mb
     :quantization quant
     :batch-size batch
     :max-tokens max-tok}))

(defn memory-check
  "Evaluate whether this system has safe memory headroom for ONNX model `spec`.

   `opts`:
     :memory             pre-fetched `(system-memory)` snapshot or override map
     :already-loaded?    true when the model's weights are already resident
                         (only checks activation + safety headroom, not double-counting weights)
     :warn-headroom-mb   override warning threshold
     :critical-headroom-mb override critical threshold

   Returns:
     {:status :ok|:warn|:critical|:unknown
      :severity :info|:warning|:error
      :alert? bool
      :allow-load? bool
      :available-mb n :required-mb n :headroom-mb n
      :warn-headroom-mb n :critical-headroom-mb n
      :recommended-batch n
      :footprint {...} :memory {...}
      :message str :recommendations [...]}"
  ([spec] (memory-check spec {}))
  ([spec opts]
   (let [s (or spec {})
         o (or opts {})
         mem (if (and (map? (:memory o)) (contains? (:memory o) :effective-available-mb))
               (:memory o)
               (system-memory (:memory o)))
         fp (estimate-footprint s)
         avail (:effective-available-mb mem)
         already? (= true (:already-loaded? o))
         needed-now (if already? (:activation-mb fp) (:required-mb fp))
         warn-floor (or (:warn-headroom-mb o) (:min-headroom-mb s) DEFAULT-WARN-HEADROOM-MB)
         crit-floor (or (:critical-headroom-mb o)
                        (:critical-headroom-mb s)
                        (min DEFAULT-CRITICAL-HEADROOM-MB (max 128 (ec.lang.numbers/quot warn-floor 2))))
         label (or (:label s) (:id s) (:model s) "local ONNX model")]
     (if (nil? avail)
       {:status :unknown
        :severity :warning
        :alert? true
        :allow-load? true
        :available-mb nil
        :required-mb needed-now
        :headroom-mb nil
        :warn-headroom-mb warn-floor
        :critical-headroom-mb crit-floor
        :recommended-batch (min 8 (:batch-size fp))
        :footprint fp
        :memory mem
        :message (str "System memory availability could not be determined for " label
                      "; running with conservative batch size.")
        :recommendations ["Verify host RAM or switch to a ZDR remote reranker if host memory is constrained."]}
       (let [headroom (- avail needed-now)]
         (cond
           (< headroom crit-floor)
           {:status :critical
            :severity :error
            :alert? true
            :allow-load? false
            :available-mb avail
            :required-mb needed-now
            :headroom-mb headroom
            :warn-headroom-mb warn-floor
            :critical-headroom-mb crit-floor
            :recommended-batch 0
            :footprint fp
            :memory mem
            :message (str "Memory critically low for " label ": " avail " MiB available, "
                          needed-now " MiB required (" headroom " MiB headroom < "
                          crit-floor " MiB safety floor). Refusing local load to protect VM.")
            :recommendations ["Switch reranker to a lighter INT8 model (e.g. mmarco-mminilm-v2-int8 ~115 MiB)"
                              "Or switch reranker mode to ZDR remote (zero local RAM overhead)"
                              "Or increase host RAM / cgroup memory limit"]}

           (< headroom warn-floor)
           {:status :warn
            :severity :warning
            :alert? true
            :allow-load? true
            :available-mb avail
            :required-mb needed-now
            :headroom-mb headroom
            :warn-headroom-mb warn-floor
            :critical-headroom-mb crit-floor
            :recommended-batch (min 8 (:batch-size fp))
            :footprint fp
            :memory mem
            :message (str "Memory potentially too low for " label ": " avail " MiB available, "
                          needed-now " MiB required (" headroom " MiB headroom < "
                          warn-floor " MiB recommended). Clamping batch size and monitoring pressure.")
            :recommendations ["Consider a lighter local INT8 reranker or ZDR remote reranker"
                              "Watch host RSS during concurrent ingestion and search bursts"]}

           :else
           {:status :ok
            :severity :info
            :alert? false
            :allow-load? true
            :available-mb avail
            :required-mb needed-now
            :headroom-mb headroom
            :warn-headroom-mb warn-floor
            :critical-headroom-mb crit-floor
            :recommended-batch (:batch-size fp)
            :footprint fp
            :memory mem
            :message (str "Memory healthy for " label ": " avail " MiB available, "
                          needed-now " MiB required (" headroom " MiB headroom).")
            :recommendations []}))))))

;; ── packed f32 binary decoding ─────────────────────────────

(defn decode-f32-le
  "Decode a packed little-endian float32 binary of `n` elements into a vector of floats."
  [bin]
  (let [total (ec.str/byte-size bin)]
    (loop [off 0 acc []]
      (if (> (+ off 4) total)
        acc
        (let [chunk (ec.lang.functions/apply :binary :part (list bin off 4))
              ;; Decode IEEE-754 little-endian 32-bit float via pure BEAM binary match fallback
              ;; Use JSON/term or bit extraction for full portability
              b0 (ec.lang.functions/apply :binary :at (list chunk 0))
              b1 (ec.lang.functions/apply :binary :at (list chunk 1))
              b2 (ec.lang.functions/apply :binary :at (list chunk 2))
              b3 (ec.lang.functions/apply :binary :at (list chunk 3))
              sign (if (>= b3 128) -1.0 1.0)
              exp (+ (* (ec.lang.numbers/bit-and b3 127) 2) (ec.lang.numbers/shift-right b2 7))
              frac (+ (* (ec.lang.numbers/bit-and b2 127) 65536) (* b1 256) b0)
              val (cond
                    (and (= exp 0) (= frac 0)) 0.0
                    (= exp 255) (if (= frac 0) (* sign 1.0e38) 0.0)
                    (= exp 0) (* sign (/ (* 1.0 frac) 8388608.0) (math/pow 2.0 -126.0))
                    :else (* sign (+ 1.0 (/ (* 1.0 frac) 8388608.0)) (math/pow 2.0 (- exp 127.0))))]
          (recur (+ off 4) (conj acc val)))))))

;; ── external OS worker protocol (one JSON request on stdin, one JSON reply on stdout) ────────

(defn- worker-request [bin request]
  (let [[out code] (ec.sys/cmd bin [] {:stdin (json/encode request)})]
    (when-not (zero? code)
      (throw (ex-info "ONNX worker failed" {:kind :onnx-worker-failed :code code})))
    (let [reply (json/decode out)]
      (when-let [message (get reply "error")]
        (throw (ex-info message {:kind :onnx-worker-error})))
      reply)))

(defn- worker-score-batch [bin model-path tok-path query texts max-tokens threads]
  (let [reply (worker-request bin {:op "score_pairs" :model_path model-path
                                   :tokenizer_path tok-path :query (str query)
                                   :texts (vec texts) :max_tokens max-tokens :threads threads})
        scores (get reply "scores")]
    (when-not (and (= (count texts) (count scores)) (every? number? scores))
      (throw (ex-info "Expected a score for each input" {:kind :onnx-worker-error})))
    (vec scores)))

;; ── session lifecycle & cross-encoder scoring ───────────────────────────────

(defn open-session
  "Open a memory-checked ONNX session.

   `spec` keys:
     :id / :label        human/catalogue model name
     :dir                directory containing `model*.onnx` and `tokenizer.json`
     :model-path         optional explicit `.onnx` path
     :tokenizer-path     optional explicit `tokenizer.json` path
     :ram-mb             declared memory footprint (MiB)
     :quantization       :int8 | :q4 | :fp16 | :fp32
     :max-tokens         default 512
     :batch-size         default 16
     :threads            intra-op CPU threads (default 2)
     :activation         :sigmoid (default) | :softmax | :raw
     :force?             bypass `:critical` memory refusal (default false)
     :memory             optional memory snapshot override for preflight

   Returns a session map `{:backend :handle :spec :memory-check :model-path :tokenizer-path}`."
  [spec]
  (let [s (or spec {})
        chk (memory-check s (select-keys s [:memory :warn-headroom-mb :critical-headroom-mb]))
        b (backend)]
    (when (and (not (:allow-load? chk)) (not= true (:force? s)))
      (throw (ex-info (:message chk)
                      {:kind :onnx-memory-critical
                       :memory-check chk
                       :spec (select-keys s [:id :label :ram-mb])})))
    (when (= :none b)
      (throw (ex-info (why-unavailable)
                      {:kind :onnx-unavailable :memory-check chk})))
    (let [model-path (or (:model-path s) (find-model-file (:dir s)))
          tok-path (or (:tokenizer-path s) (find-tokenizer-file (or (:dir s) model-path)))
          threads (or (:threads s) DEFAULT-THREADS)
          max-tokens (or (:max-tokens s) DEFAULT-MAX-TOKENS)
          batch-size (max 1 (min (or (:batch-size s) DEFAULT-BATCH-SIZE)
                                 (max 1 (:recommended-batch chk))))
          session-spec (assoc s :batch-size batch-size :max-tokens max-tokens :threads threads)]
      (case b
        :runner
        (let [handle ((current-runner) {:op :open :spec session-spec :model-path model-path
                                        :tokenizer-path tok-path :memory-check chk})]
          {:backend :runner :handle handle :spec session-spec
           :model-path model-path :tokenizer-path tok-path :memory-check chk})

        :worker
        (do
          (when (or (nil? model-path) (nil? tok-path))
            (throw (ex-info "ONNX model or tokenizer.json not found on disk"
                            {:kind :onnx-model-missing :dir (:dir s) :model-path model-path :tokenizer-path tok-path})))
          {:backend :worker :handle (worker-bin) :spec session-spec
           :model-path model-path :tokenizer-path tok-path :memory-check chk})))))

(defn close-session
  "Release native resources held by an ONNX session."
  [session]
  (when (map? session)
    (case (:backend session)
      :runner (when-let [r (current-runner)] (r {:op :close :handle (:handle session)}))
      :worker :ok
      :ok))
  :ok)

(defn- partition-vec [n xs]
  (loop [rem xs out []]
    (if (empty? rem)
      out
      (recur (vec (drop n rem)) (conj out (vec (take n rem)))))))

(defn score-pairs
  "Score `(query, passage)` pairs with an open cross-encoder ONNX `session`.

   Returns a vector of calibrated float scores aligned positionally with `texts`.
   Respects `:batch-size`, `:max-tokens`, and `:activation` (:sigmoid default)."
  ([session query texts] (score-pairs session query texts {}))
  ([session query texts opts]
   (let [ts (vec (or texts []))]
     (if (empty? ts)
       []
       (let [spec (:spec session)
             batch-size (max 1 (or (:batch-size opts) (:batch-size spec) DEFAULT-BATCH-SIZE))
             max-tokens (max 32 (or (:max-tokens opts) (:max-tokens spec) DEFAULT-MAX-TOKENS))
             activation (or (:activation opts) (:activation spec) :sigmoid)
             threads (or (:threads opts) (:threads spec) DEFAULT-THREADS)
             batches (partition-vec batch-size ts)
             raw-scores
             (reduce
               (fn [acc batch]
                 (let [scores
                       (case (:backend session)
                         :runner
                         (vec ((current-runner) {:op :score :handle (:handle session)
                                                 :query (str query) :texts batch
                                                 :max-tokens max-tokens :spec spec}))
                         :worker
                         (worker-score-batch (:handle session) (:model-path session)
                                             (:tokenizer-path session) query batch max-tokens threads)
                         (throw (ex-info "Invalid ONNX session backend" {:kind :onnx-invalid-session})))]
                   (into acc scores)))
               []
               batches)]
         (mapv (fn [v] (calibrate-score activation v)) raw-scores))))))


;; ── packed tensor codecs (little-endian f32 / i64 / i32 / u8) ───────────────

(defn- float->f32-bytes [x]
  (let [v (* 1.0 (if (number? x) x 0.0))]
    (if (= v 0.0)
      [0 0 0 0]
      (let [sign (if (< v 0.0) 1 0)
            av (if (< v 0.0) (- 0.0 v) v)
            ;; find exponent e such that 1.0 <= av / 2^e < 2.0
            e0 (ec.lang.numbers/truncate (math/floor (/ (math/log av) (math/log 2.0))))
            p2 (math/pow 2.0 e0)
            m0 (/ av p2)
            [e m] (cond
                    (>= m0 2.0) [(+ e0 1) (/ m0 2.0)]
                    (< m0 1.0)  [(- e0 1) (* m0 2.0)]
                    :else       [e0 m0])
            biased (+ e 127)]
        (cond
          (<= biased 0) [0 0 0 (* sign 128)]
          (>= biased 255) [0 0 128 (+ (* sign 128) 127)]
          :else
          (let [mant (min 8388607 (max 0 (ec.lang.numbers/round (* (- m 1.0) 8388608.0))))
                b0 (ec.lang.numbers/bit-and mant 255)
                b1 (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right mant 8) 255)
                b2 (ec.lang.numbers/bit-or (ec.lang.numbers/shift-left (ec.lang.numbers/bit-and biased 1) 7)
                               (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right mant 16) 127))
                b3 (ec.lang.numbers/bit-or (ec.lang.numbers/shift-left sign 7) (ec.lang.numbers/shift-right biased 1))]
            [b0 b1 b2 b3]))))))

(defn encode-f32-le
  "Pack a sequence of numbers into a little-endian IEEE-754 float32 binary."
  [xs]
  (ec.data.bytes/from-iolist
    (to-list
      (reduce (fn [acc x] (into acc (float->f32-bytes x))) [] (or xs [])))))

(defn encode-i64-le
  "Pack a sequence of integers into a little-endian signed 64-bit integer binary."
  [xs]
  (ec.data.bytes/from-iolist
    (to-list
      (reduce
        (fn [acc x]
          (let [n (ec.lang.numbers/truncate (or x 0))
                u (if (< n 0) (+ n 18446744073709551616) n)]
            (into acc [(ec.lang.numbers/bit-and u 255)
                       (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right u 8) 255)
                       (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right u 16) 255)
                       (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right u 24) 255)
                       (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right u 32) 255)
                       (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right u 40) 255)
                       (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right u 48) 255)
                       (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right u 56) 255)])))
        []
        (or xs [])))))

(defn decode-i64-le
  "Decode a packed little-endian signed 64-bit integer binary into a vector of ints."
  [bin]
  (let [total (ec.str/byte-size bin)]
    (loop [off 0 acc []]
      (if (> (+ off 8) total)
        acc
        (let [u (+ (ec.lang.functions/apply :binary :at (list bin off))
                   (ec.lang.numbers/shift-left (ec.lang.functions/apply :binary :at (list bin (+ off 1))) 8)
                   (ec.lang.numbers/shift-left (ec.lang.functions/apply :binary :at (list bin (+ off 2))) 16)
                   (ec.lang.numbers/shift-left (ec.lang.functions/apply :binary :at (list bin (+ off 3))) 24)
                   (ec.lang.numbers/shift-left (ec.lang.functions/apply :binary :at (list bin (+ off 4))) 32)
                   (ec.lang.numbers/shift-left (ec.lang.functions/apply :binary :at (list bin (+ off 5))) 40)
                   (ec.lang.numbers/shift-left (ec.lang.functions/apply :binary :at (list bin (+ off 6))) 48)
                   (ec.lang.numbers/shift-left (ec.lang.functions/apply :binary :at (list bin (+ off 7))) 56))
              v (if (>= u 9223372036854775808) (- u 18446744073709551616) u)]
          (recur (+ off 8) (conj acc v)))))))

(defn encode-i32-le
  "Pack a sequence of integers into a little-endian signed 32-bit integer binary."
  [xs]
  (ec.data.bytes/from-iolist
    (to-list
      (reduce
        (fn [acc x]
          (let [n (ec.lang.numbers/truncate (or x 0))
                u (if (< n 0) (+ n 4294967296) n)]
            (into acc [(ec.lang.numbers/bit-and u 255)
                       (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right u 8) 255)
                       (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right u 16) 255)
                       (ec.lang.numbers/bit-and (ec.lang.numbers/shift-right u 24) 255)])))
        []
        (or xs [])))))

(defn decode-i32-le
  "Decode a packed little-endian signed 32-bit integer binary into a vector of ints."
  [bin]
  (let [total (ec.str/byte-size bin)]
    (loop [off 0 acc []]
      (if (> (+ off 4) total)
        acc
        (let [u (+ (ec.lang.functions/apply :binary :at (list bin off))
                   (ec.lang.numbers/shift-left (ec.lang.functions/apply :binary :at (list bin (+ off 1))) 8)
                   (ec.lang.numbers/shift-left (ec.lang.functions/apply :binary :at (list bin (+ off 2))) 16)
                   (ec.lang.numbers/shift-left (ec.lang.functions/apply :binary :at (list bin (+ off 3))) 24))
              v (if (>= u 2147483648) (- u 4294967296) u)]
          (recur (+ off 4) (conj acc v)))))))

;; ── generic tensor graph lifecycle (OCR / vision / layout / embeddings) ─────

(defn open-graph
  "Open a generic ONNX tensor graph (no `tokenizer.json` required), guarded by
   `memory-check`. Supports vision/OCR models (e.g. Datalab Indra OCR 1.2.0),
   layout detectors, and custom ONNX graphs.

   `spec` keys:
     :dir | :model-path   `.onnx` file or directory containing one
     :ram-mb              declared RAM footprint (MiB)
     :quantization        :int8 | :q4 | :fp16 | :fp32
     :threads             intra-op CPU threads (default 2)
     :force?              bypass `:critical` memory refusal (default false)
     :memory              optional memory snapshot override for preflight"
  [spec]
  (let [s (or spec {})
        chk (memory-check s (select-keys s [:memory :warn-headroom-mb :critical-headroom-mb]))
        b (backend)]
    (when (and (not (:allow-load? chk)) (not= true (:force? s)))
      (throw (ex-info (:message chk)
                      {:kind :onnx-memory-critical
                       :memory-check chk
                       :spec (select-keys s [:id :label :ram-mb])})))
    (when (= :none b)
      (throw (ex-info (why-unavailable)
                      {:kind :onnx-unavailable :memory-check chk})))
    (let [model-path (or (:model-path s) (find-model-file (:dir s)))
          threads (or (:threads s) DEFAULT-THREADS)
          graph-spec (assoc s :threads threads)]
      (case b
        :runner
        (let [handle ((current-runner) {:op :open-graph :spec graph-spec
                                        :model-path model-path :memory-check chk})]
          {:backend :runner :kind :graph :handle handle :spec graph-spec
           :model-path model-path :memory-check chk})

        :worker
        (let [bin (worker-bin)
              info (worker-request bin {:op "graph_info" :model_path model-path :threads threads})]
          {:backend :worker :kind :graph :handle bin :spec graph-spec
           :model-path model-path :memory-check chk :closed? (atom false)
           :info {:model-path model-path :inputs (get info "inputs") :outputs (get info "outputs")}})))))

(defn close-graph
  "Release native ORT graph resources immediately (reclaims RAM on 8 GiB VPSes)."
  [graph]
  (when (map? graph)
    (case (:backend graph)
      :runner (when-let [r (current-runner)] (r {:op :close-graph :handle (:handle graph)}))
      :worker (reset! (:closed? graph) true)
      :ok))
  :ok)

(defn graph-info
  "Inspect an open ONNX graph's input/output names and open status."
  [graph]
  (case (:backend graph)
    :runner ((current-runner) {:op :graph-info :handle (:handle graph)})
    :worker (assoc (:info graph) :open (not @(:closed? graph)))
    {:open false :model-path (:model-path graph)}))

(defn run-graph
  "Execute one forward pass on an open generic ONNX `graph`.

   `inputs` is a vector of maps:
     `{:name \"pixel_values\" :dtype :f32|:i64|:i32|:u8 :shape [1 3 224 224] :data <binary>}`

   Returns a vector of output maps:
     `[{:name \"logits\" :dtype :f32 :shape [...] :data <binary>} ...]`."
  [graph inputs]
  (let [ins (vec (or inputs []))]
    (case (:backend graph)
      :runner
      (vec ((current-runner) {:op :run-graph :handle (:handle graph)
                              :inputs ins :spec (:spec graph)}))

      :worker
      (do
        (when @(:closed? graph) (throw (ex-info "Closed graph" {:kind :onnx-invalid-graph})))
        (let [encode (fn [x] {:name (:name x) :dtype (name (or (:dtype x) :f32))
                              :shape (vec (:shape x)) :data (ec.io.crypto/b64-encode (:data x))})
              reply (worker-request (:handle graph)
                      {:op "run_graph" :model_path (:model-path graph)
                       :threads (:threads (:spec graph)) :inputs (mapv encode ins)})]
          (mapv (fn [x]
                  {:name (get x "name") :shape (vec (get x "shape"))
                   :dtype (get {"f32" :f32 "i64" :i64 "i32" :i32 "u8" :u8} (get x "dtype"))
                   :data (ec.io.crypto/b64-decode (get x "data"))})
                (get reply "outputs"))))

      (throw (ex-info "Invalid ONNX graph backend" {:kind :onnx-invalid-graph})))))

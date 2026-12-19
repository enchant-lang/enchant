(ns vc.internal.sha1
  "Pure-Enchant FIPS 180-4 SHA-1 for bit-exact Git object IDs (blobs, trees, commits).
   Uses 64-bit signed integers masked to 32-bit unsigned values (`0xFFFFFFFF`), so
   `(bit-shift-right x n)` is always an exact logical right shift.")

(def ^:private MASK32 4294967295)
(def ^:private HEX-CHARS "0123456789abcdef")

(defn- rotl32 [x n]
  (let [v (bit-and x MASK32)]
    (bit-and MASK32 (bit-or (bit-shift-left v n) (bit-shift-right v (- 32 n))))))

(defn- add32
  ([a b] (bit-and MASK32 (+ a b)))
  ([a b c] (bit-and MASK32 (+ a b c)))
  ([a b c d e] (bit-and MASK32 (+ a b c d e))))

(defn- u32->bytes [w]
  [(bit-and 255 (bit-shift-right w 24))
   (bit-and 255 (bit-shift-right w 16))
   (bit-and 255 (bit-shift-right w 8))
   (bit-and 255 w)])

(defn- u32->hex [w]
  (let [hex (fn [shift]
              (let [nib (bit-and 15 (bit-shift-right w shift))]
                (subs HEX-CHARS nib (inc nib))))]
    (str (hex 28) (hex 24) (hex 20) (hex 16)
         (hex 12) (hex 8)  (hex 4)  (hex 0))))

(defn- pad-message
  "Pad raw bytes to 64-byte SHA-1 blocks (0x80, zero pad, 64-bit big-endian bit length)."
  [data]
  (let [n (ec.data.bytes/size data)
        bit-len (* n 8)
        rem-mod (mod (+ n 1) 64)
        zero-count (if (<= rem-mod 56) (- 56 rem-mod) (- 120 rem-mod))
        tail (ec.data.bytes/from-iolist
               (concat [128]
                       (repeat zero-count 0)
                       (u32->bytes (bit-shift-right bit-len 32))
                       (u32->bytes bit-len)))]
    (ec.data.bytes/concat [data tail])))

(defn- compress-block
  "Compress one 64-byte chunk starting at byte offset `off` into `[h0 h1 h2 h3 h4]`."
  [buf off h0 h1 h2 h3 h4]
  (let [w (loop [i 0 acc []]
            (if (< i 16)
              (let [p (+ off (* i 4))
                    b0 (ec.data.bytes/at buf p)
                    b1 (ec.data.bytes/at buf (+ p 1))
                    b2 (ec.data.bytes/at buf (+ p 2))
                    b3 (ec.data.bytes/at buf (+ p 3))
                    word (bit-or (bit-shift-left b0 24)
                                 (bit-shift-left b1 16)
                                 (bit-shift-left b2 8)
                                 b3)]
                (recur (inc i) (conj acc word)))
              (loop [j 16 ws acc]
                (if (< j 80)
                  (let [x (bit-xor (nth ws (- j 3))
                                   (nth ws (- j 8))
                                   (nth ws (- j 14))
                                   (nth ws (- j 16)))]
                    (recur (inc j) (conj ws (rotl32 x 1))))
                  ws))))]
    (loop [i 0 a h0 b h1 c h2 d h3 e h4]
      (if (< i 80)
        (let [f (cond
                  (< i 20) (bit-or (bit-and b c) (bit-and (bit-xor b MASK32) d))
                  (< i 40) (bit-xor b c d)
                  (< i 60) (bit-or (bit-and b c) (bit-and b d) (bit-and c d))
                  :else    (bit-xor b c d))
              k (cond
                  (< i 20) 1518500249
                  (< i 40) 1859775393
                  (< i 60) 2400959708
                  :else    3395469782)
              temp (add32 (rotl32 a 5) f e k (nth w i))]
          (recur (inc i) temp a (rotl32 b 30) c d))
        [(add32 h0 a) (add32 h1 b) (add32 h2 c) (add32 h3 d) (add32 h4 e)]))))

(defn digest-words
  "Compute the 5 32-bit SHA-1 state words for string or binary `data`."
  [data]
  (let [padded (pad-message data)
        total (ec.data.bytes/size padded)]
    (loop [off 0 h0 1732584193 h1 4023233417 h2 2562383102 h3 271733878 h4 3285377520]
      (if (< off total)
        (let [[nh0 nh1 nh2 nh3 nh4] (compress-block padded off h0 h1 h2 h3 h4)]
          (recur (+ off 64) nh0 nh1 nh2 nh3 nh4))
        [h0 h1 h2 h3 h4]))))

(defn sha1-hex
  "Return lowercase 40-char SHA-1 hex string for `data`."
  [data]
  (let [[h0 h1 h2 h3 h4] (digest-words data)]
    (str (u32->hex h0) (u32->hex h1) (u32->hex h2) (u32->hex h3) (u32->hex h4))))

(defn sha1-bytes
  "Return 20-byte binary SHA-1 digest for `data`."
  [data]
  (let [[h0 h1 h2 h3 h4] (digest-words data)]
    (ec.data.bytes/from-iolist
      (concat (u32->bytes h0) (u32->bytes h1) (u32->bytes h2)
              (u32->bytes h3) (u32->bytes h4)))))

(defn git-oid
  "Compute exact Git object SHA-1 hex ID for `(type-str payload-bytes)`."
  [type-str payload]
  (let [header (str type-str " " (ec.data.bytes/size payload) "\u0000")]
    (sha1-hex (ec.data.bytes/concat [header payload]))))

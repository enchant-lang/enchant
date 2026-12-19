(ns remarkable.rm-format
  "Pure-Enchant Xochitl Library & `.rm` (v3 / v5 / v6) Binary Stroke Reader,
   plus Calibre PDF/EPUB Library Bridge.

   Zero C++, zero Python dependencies:
     - Scans xochitl's `/home/root/.local/share/remarkable/xochitl/` (or any
       mirrored backup folder) reading `.metadata` & `.content` JSON directly.
     - Parses `.rm` binary stroke pages (v3, v5, and v6 tagged scene blocks)
       using `ec.data.bytes/at` + IEEE-754 little-endian float decoding into
       standard Enchant Paper stroke maps ready for `remarkable.eink` or Datom!
     - Bridges directly to `calibre.formats.pdf` for generating real PDF 1.4
       reading briefs and inspecting tablet PDFs."
  (:require [clojure.string :as str]
            [calibre.formats.pdf :as cpdf]
            [calibre.formats.oeb :as oeb]))

;; ── Little-Endian Binary & IEEE-754 Float32 Decoders (Pure Enchant) ──────

(defn- u8 [b off] (ec.data.bytes/at b off))

(defn- u32-le [b off]
  (+ (u8 b off)
     (* (u8 b (+ off 1)) 256)
     (* (u8 b (+ off 2)) 65536)
     (* (u8 b (+ off 3)) 16777216)))

(defn- f32-le
  "Decode an IEEE-754 little-endian binary32 float from byte buffer `b` at `off`."
  [b off]
  (let [bits (u32-le b off)
        sign (if (>= bits 2147483648) -1.0 1.0)
        mag  (mod bits 2147483648)
        exp  (quot mag 8388608)
        frac (mod mag 8388608)]
    (cond
      (and (zero? exp) (zero? frac)) 0.0
      (= exp 255) 0.0
      (zero? exp) (* sign (ec.math/pow 2.0 -126) (/ (double frac) 8388608.0))
      :else (* sign (ec.math/pow 2.0 (- exp 127)) (+ 1.0 (/ (double frac) 8388608.0))))))

(defn- read-varuint
  "Read an unsigned LEB128 varint (used by `.rm` v6 tagged blocks). Returns [val next-off]."
  [b off end]
  (loop [p off shift 0 acc 0]
    (if (>= p end)
      [acc p]
      (let [byte (u8 b p)
            val (+ acc (bit-shift-left (bit-and byte 127) shift))]
        (if (zero? (bit-and byte 128))
          [val (inc p)]
          (recur (inc p) (+ shift 7) val))))))

(defn- rm-pen-color [color-id]
  (case color-id
    0 0xFF1A1918 ; black
    1 0xFF6E6A63 ; grey
    2 0xFFFFFFFF ; white
    3 0xFFE8C252 ; yellow highlight
    4 0xFF396649 ; green
    5 0xFFC25E75 ; pink
    6 0xFF283A6B ; blue / indigo
    7 0xFFA6521B ; red / terracotta
    0xFF1A1918))

(defn- rm-pen-kind [brush-id]
  (case brush-id
    (4 17) :fineliner
    (2 15) :fountain
    (5 18) :highlighter
    (6 8)  :eraser
    :fineliner))

;; ── `.rm` v3 / v5 Parser ─────────────────────────────────────────────────

(defn- parse-rm-v3-v5 [b version header-end]
  (let [sz (ec.data.bytes/size b)
        seg-bytes (if (= version 3) 20 24)]
    (if (< (- sz header-end) 4)
      {:version version :layers [] :strokes []}
      (let [n-layers (u32-le b header-end)]
        (loop [li 0 pos (+ header-end 4) strokes []]
          (if (or (>= li n-layers) (> (+ pos 4) sz))
            {:version version :layer-count n-layers :strokes strokes}
            (let [n-lines (u32-le b pos)
                  [next-pos layer-strokes]
                  (loop [si 0 p (+ pos 4) out []]
                    (if (or (>= si n-lines) (> (+ p 24) sz))
                      [p out]
                      (let [brush (u32-le b p)
                            color (u32-le b (+ p 4))
                            width (f32-le b (+ p 12))
                            n-pts (u32-le b (+ p (if (= version 3) 16 20)))
                            pts-start (+ p (if (= version 3) 20 24))
                            pts (loop [pi 0 q pts-start acc []]
                                  (if (or (>= pi n-pts) (> (+ q seg-bytes) sz))
                                    acc
                                    (let [x (f32-le b q)
                                          y (f32-le b (+ q 4))
                                          pressure (f32-le b (+ q (if (= version 3) 16 20)))]
                                      (recur (inc pi) (+ q seg-bytes)
                                             (conj acc [(int (+ 0.5 x)) (int (+ 0.5 y))
                                                        (max 0.2 (min 1.3 pressure))])))))]
                        (recur (inc si)
                               (+ pts-start (* n-pts seg-bytes))
                               (if (seq pts)
                                 (conj out {:pen (rm-pen-kind brush)
                                            :color (rm-pen-color color)
                                            :width (max 1.2 (min 20.0 width))
                                            :points pts})
                                 out)))))]
              (recur (inc li) next-pos (into strokes layer-strokes)))))))))

;; ── `.rm` v6 Tagged Scene-Block Parser ───────────────────────────────────

(defn- parse-rm-v6-line-item [b start end]
  ;; Minimal tagged line decoder: reads brush/color/thickness and packed points (tag 6)
  (loop [p start brush 17 color 0 width 2.2 pts []]
    (if (>= p end)
      (when (seq pts)
        {:pen (rm-pen-kind brush)
         :color (rm-pen-color color)
         :width (max 1.2 (min 20.0 width))
         :points pts})
      (let [[tag p1] (read-varuint b p end)
            idx (bit-shift-right tag 4)
            ttype (bit-and tag 15)]
        (cond
          (= ttype 4) ; 4-byte scalar
          (if (<= (+ p1 4) end)
            (let [v-u32 (u32-le b p1)
                  v-f32 (f32-le b p1)]
              (recur (+ p1 4)
                     (if (= idx 1) v-u32 brush)
                     (if (= idx 2) v-u32 color)
                     (if (= idx 3) v-f32 width)
                     pts))
            (recur end brush color width pts))

          (= ttype 8) ; 8-byte scalar
          (recur (min end (+ p1 8)) brush color width pts)

          (= ttype 1) ; 1-byte scalar
          (recur (min end (+ p1 1)) brush color width pts)

          (= ttype 12) ; length-delimited subblock (idx=6 carries 14-byte stroke points!)
          (if (<= (+ p1 4) end)
            (let [sub-len (u32-le b p1)
                  sub-start (+ p1 4)
                  sub-end (min end (+ sub-start sub-len))]
              (if (and (= idx 6) (>= sub-len 14))
                (let [decoded
                      (loop [q sub-start acc pts]
                        (if (> (+ q 14) sub-end)
                          acc
                          (let [x (+ 702.0 (f32-le b q))
                                y (f32-le b (+ q 4))
                                p-raw (u8 b (+ q 13))
                                press (max 0.2 (min 1.3 (/ (double p-raw) 255.0)))]
                            (recur (+ q 14) (conj acc [(int (+ 0.5 x)) (int (+ 0.5 y)) press])))))]
                  (recur sub-end brush color width decoded))
                (recur sub-end brush color width pts)))
            (recur end brush color width pts))

          :else
          (recur end brush color width pts))))))

(defn- parse-rm-v6 [b header-end]
  (let [sz (ec.data.bytes/size b)]
    (loop [pos header-end blocks 0 strokes []]
      (if (> (+ pos 8) sz)
        {:version 6 :block-count blocks :strokes strokes}
        (let [blen (u32-le b pos)
              _min-v (u8 b (+ pos 5))
              _cur-v (u8 b (+ pos 6))
              btype (u8 b (+ pos 7))
              body-start (+ pos 8)
              body-end (min sz (+ body-start blen))
              ;; Block type 0x05 = SceneLineItemBlock
              st (when (= btype 5)
                   (parse-rm-v6-line-item b body-start body-end))]
          (recur body-end (inc blocks) (if st (conj strokes st) strokes)))))))

(defn parse-rm-bytes
  "Parse raw bytes of a reMarkable `.rm` stroke file (v3, v5, or v6)."
  [b]
  (let [sz (ec.data.bytes/size b)]
    (if (< sz 43)
      {:version 0 :strokes [] :error "too-short"}
      (let [hdr (or (ec.data.bytes/utf8 (ec.data.bytes/part b 0 43)) "")]
        (cond
          (str/includes? hdr "version=3") (parse-rm-v3-v5 b 3 43)
          (str/includes? hdr "version=5") (parse-rm-v3-v5 b 5 43)
          (str/includes? hdr "version=6") (parse-rm-v6 b 43)
          :else {:version 0 :strokes [] :error "unknown-header"})))))

(defn parse-rm-file [path]
  (when (ec.io.files/file? path)
    (parse-rm-bytes (ec.io.files/read path))))

;; ── Xochitl Library Directory Scanner ────────────────────────────────────

(defn scan-xochitl-library
  "Scan a xochitl directory (e.g. `/home/root/.local/share/remarkable/xochitl`)
   and return sorted document entries for all non-deleted notebooks, PDFs, and EPUBs."
  [dir]
  (if-not (and dir (ec.io.files/dir? dir))
    []
    (let [entries (map str (ec.io.files/ls dir))
          meta-files (filter #(str/ends-with? % ".metadata") entries)]
      (->> meta-files
           (keep (fn [mf]
                   (let [uuid (subs mf 0 (- (count mf) (count ".metadata")))
                         mp (str dir "/" mf)
                         cp (str dir "/" uuid ".content")]
                     (try
                       (let [m (ec.data.json/decode (ec.io.files/read mp))
                             deleted? (or (true? (get m "deleted"))
                                          (= "trash" (get m "parent")))]
                         (when (and (not deleted?)
                                    (= "DocumentType" (get m "type")))
                           (let [c (when (ec.io.files/file? cp)
                                     (try (ec.data.json/decode (ec.io.files/read cp)) (catch _ {})))
                                 ft (keyword (or (get c "fileType") "notebook"))
                                 pages (or (get c "pageCount")
                                           (count (or (get c "pages") []))
                                           1)
                                 rm-dir (str dir "/" uuid)]
                             {:id uuid
                              :title (or (get m "visibleName") uuid)
                              :source :xochitl
                              :format (case ft :pdf :pdf :epub :epub :rm)
                              :pages pages
                              :pinned? (boolean (get m "pinned"))
                              :modified (try (parse-long (str (get m "lastModified"))) (catch _ 0))
                              :path (cond
                                      (and (= ft :pdf) (ec.io.files/file? (str dir "/" uuid ".pdf")))
                                      (str dir "/" uuid ".pdf")
                                      (and (= ft :epub) (ec.io.files/file? (str dir "/" uuid ".epub")))
                                      (str dir "/" uuid ".epub")
                                      :else rm-dir)})))
                       (catch _ nil)))))
           (sort-by (fn [d] [(if (:pinned? d) 0 1) (- (or (:modified d) 0)) (:title d)]))
           vec))))

;; ── Calibre PDF 1.4 Generator (Replaces Raw Hand-Crafted PDF Strings) ────

(defn generate-brief-pdf!
  "Generate a clean, valid PDF 1.4 reading brief using Enchant Calibre's native
   `calibre.formats.pdf/oeb->pdf-bytes` and write it to `dest-path`."
  [title body-text dest-path]
  (let [book (oeb/make-oeb
               {:meta {:title (or title "Enchant Paper Brief")
                       :authors ["Enchant Paper"]}
                :chapters [{:title (or title "Brief")
                            :text (or body-text "")}]})
        pdf-bytes (cpdf/oeb->pdf-bytes book {:font-size 12 :leading 17 :chars-per-line 70})]
    (ec.io.files/write dest-path pdf-bytes)
    {:ok true :path dest-path :bytes (ec.str/byte-size pdf-bytes)}))

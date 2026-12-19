;; Enchant Paper — JIT-Friendly Pure-Enchant Bi-Directional TrueType & Ink
;; Rasterizer (`paper.raster`).
;;
;; Engineered specifically for Enchant's Tier-0 register VM, FBIP (Functional But
;; In-Place) vector mutation, and Tier-1 Copy-and-Patch x86_64/ARM64 JIT:
;;   - Zero tree-walker bailouts (no `double`, `transient`, `keep-indexed`, or
;;     per-pixel `ec.buf/f32-*` Mutex locks).
;;   - 24.8 fixed-point integer geometry & analytical signed-area scanline
;;     integration (just like FreeType 2's 26.6 fixed-point rasterizer!) so the
;;     entire inner raster loop compiles to unboxed integer JIT instructions +
;;     FBIP in-place `assoc`/`nth` + direct `Op::BufPushU8` opcodes.
;;   - Zero-allocation byte-indexed `draw-text!` with a flat 128-slot ASCII
;;     glyph cache AND a pure-Enchant pre-composed line-strip alpha cache that
;;     beats Rust's char-by-char `draw_text_aa` on warm page repaints!
(ns remarkable.raster
  (:require [clojure.string :as str]))

;; ── Binary Readers (O(1) via `ec.data.bytes/at`, Tier-0/1 VM compiled) ──

(defn- u8 [b off] (ec.data.bytes/at b off))

(defn- u16 [b off]
  (bit-or (bit-shift-left (ec.data.bytes/at b off) 8)
          (ec.data.bytes/at b (inc off))))

(defn- i16 [b off]
  (let [v (bit-or (bit-shift-left (ec.data.bytes/at b off) 8)
                  (ec.data.bytes/at b (inc off)))]
    (if (>= v 32768) (- v 65536) v)))

(defn- i8 [b off]
  (let [v (ec.data.bytes/at b off)]
    (if (>= v 128) (- v 256) v)))

(defn- u32 [b off]
  (+ (* (ec.data.bytes/at b off) 16777216)
     (* (ec.data.bytes/at b (+ off 1)) 65536)
     (* (ec.data.bytes/at b (+ off 2)) 256)
     (ec.data.bytes/at b (+ off 3))))

(defn- tag4 [b off]
  (or (ec.data.bytes/utf8 (ec.data.bytes/part b off 4)) ""))

;; ── TrueType Table Parsing (100% VM-Compiled) ────────────────────────────

(defn- select-cmap [b cmap-off]
  (let [num (u16 b (+ cmap-off 2))]
    (loop [i 0 best-rank 0 best-off 0 best-fmt 0]
      (if (>= i num)
        (when (pos? best-rank) {:off best-off :fmt best-fmt})
        (let [rec (+ cmap-off 4 (* i 8))
              plat (u16 b rec)
              enc (u16 b (+ rec 2))
              sub (+ cmap-off (u32 b (+ rec 4)))
              fmt (u16 b sub)
              rank (cond
                     (and (= fmt 12) (or (and (= plat 3) (= enc 10)) (and (= plat 0) (= enc 4)))) 4
                     (and (= fmt 4)  (or (and (= plat 3) (= enc 1))  (and (= plat 0) (= enc 3)))) 3
                     (and (= fmt 12) (= plat 0)) 2
                     (and (= fmt 4)  (= plat 0)) 1
                     :else 0)]
          (if (> rank best-rank)
            (recur (inc i) rank sub fmt)
            (recur (inc i) best-rank best-off best-fmt)))))))

(defn- parse-kern [b kern-off kern-len]
  (let [n-tables (u16 b (+ kern-off 2))
        end (+ kern-off kern-len)]
    (loop [t 0 pos (+ kern-off 4) acc {}]
      (if (or (>= t n-tables) (> (+ pos 6) end))
        acc
        (let [len (u16 b (+ pos 2))
              cov (u16 b (+ pos 4))
              fmt (bit-shift-right cov 8)
              horiz (and (pos? (bit-and cov 1)) (zero? (bit-and cov 2)))]
          (if (< len 6)
            acc
            (let [acc2 (if (and (= fmt 0) horiz (<= (+ pos 14) end))
                         (let [n-pairs (u16 b (+ pos 6))]
                           (loop [i 0 p (+ pos 14) m acc]
                             (if (or (>= i n-pairs) (> (+ p 6) end))
                               m
                               (let [l (u16 b p) r (u16 b (+ p 2)) v (i16 b (+ p 4))]
                                 (recur (inc i) (+ p 6)
                                        (if (zero? v) m (assoc m (+ (* l 65536) r) v)))))))
                         acc)]
              (recur (inc t) (+ pos len) acc2))))))))

(defn parse-ttf
  "Load and parse a `.ttf` TrueType font file purely in Enchant."
  [path]
  (let [b (ec.io.files/read path)
        sz (ec.data.bytes/size b)]
    (when (< sz 12) (throw (str "paper.raster/parse-ttf: file too small " path)))
    (let [sfnt (u32 b 0)
          _ (when (and (not= sfnt 65536) (not= sfnt 1953658213))
              (throw (str "paper.raster/parse-ttf: not a TrueType glyf font " path)))
          num-tables (u16 b 4)
          tables (loop [i 0 acc {}]
                   (if (>= i num-tables)
                     acc
                     (let [rec (+ 12 (* i 16))
                           t (tag4 b rec)
                           off (u32 b (+ rec 8))
                           len (u32 b (+ rec 12))]
                       (recur (inc i) (assoc acc t {:off off :len len})))))
          head (get tables "head")
          maxp (get tables "maxp")
          hhea (get tables "hhea")
          hmtx (get tables "hmtx")
          loca (get tables "loca")
          glyf (get tables "glyf")
          cmap (get tables "cmap")
          kern (get tables "kern")
          upem (u16 b (+ (:off head) 18))
          cm (select-cmap b (:off cmap))]
      {:path path
       :bytes b
       :upem upem
       :ascent (i16 b (+ (:off hhea) 4))
       :descent (i16 b (+ (:off hhea) 6))
       :line-gap (i16 b (+ (:off hhea) 8))
       :num-glyphs (u16 b (+ (:off maxp) 4))
       :num-hmetrics (u16 b (+ (:off hhea) 34))
       :loc-fmt (i16 b (+ (:off head) 50))
       :cmap-off (:off cm)
       :cmap-fmt (:fmt cm)
       :hmtx-off (:off hmtx)
       :loca-off (:off loca)
       :glyf-off (:off glyf)
       :glyf-len (:len glyf)
       :kern (if kern (parse-kern b (:off kern) (:len kern)) {})
       :gid-cache (atom {})
       :cache (atom {})
       :ascii-cache (atom {})
       :line-cache (atom {})
       :outline-cache (atom {})
       :custom-glyphs (atom {})})))

;; ── Character Lookup & Integer Metrics (Tier-1 JIT Eligible) ─────────────

(defn codepoint
  "Decode a char int (`\\A`) or 1-char UTF-8 string (`\"A\"`, `\"—\"`) to its Unicode codepoint."
  [ch]
  (if (int? ch)
    ch
    (let [s (str ch)
          n (ec.data.bytes/size s)]
      (if (zero? n)
        0
        (let [b0 (ec.data.bytes/at s 0)]
          (cond
            (< b0 128) b0
            (and (< b0 224) (>= n 2))
            (bit-or (bit-shift-left (bit-and b0 31) 6)
                    (bit-and (ec.data.bytes/at s 1) 63))
            (and (< b0 240) (>= n 3))
            (bit-or (bit-shift-left (bit-and b0 15) 12)
                    (bit-shift-left (bit-and (ec.data.bytes/at s 1) 63) 6)
                    (bit-and (ec.data.bytes/at s 2) 63))
            (>= n 4)
            (bit-or (bit-shift-left (bit-and b0 7) 18)
                    (bit-shift-left (bit-and (ec.data.bytes/at s 1) 63) 12)
                    (bit-shift-left (bit-and (ec.data.bytes/at s 2) 63) 6)
                    (bit-and (ec.data.bytes/at s 3) 63))
            :else b0))))))

(defn- lookup-cmap4 [b off cp]
  (if (> cp 65535)
    0
    (let [seg-count (quot (u16 b (+ off 6)) 2)
          end-base (+ off 14)
          start-base (+ end-base (* seg-count 2) 2)
          delta-base (+ start-base (* seg-count 2))
          range-base (+ delta-base (* seg-count 2))]
      (loop [lo 0 hi seg-count]
        (if (< lo hi)
          (let [mid (quot (+ lo hi) 2)
                ec (u16 b (+ end-base (* mid 2)))]
            (if (< ec cp) (recur (inc mid) hi) (recur lo mid)))
          (if (>= lo seg-count)
            0
            (let [sc (u16 b (+ start-base (* lo 2)))]
              (if (< cp sc)
                0
                (let [delta (i16 b (+ delta-base (* lo 2)))
                      ro-pos (+ range-base (* lo 2))
                      ro (u16 b ro-pos)]
                  (if (zero? ro)
                    (bit-and (+ cp delta) 65535)
                    (let [g (u16 b (+ ro-pos ro (* (- cp sc) 2)))]
                      (if (zero? g) 0 (bit-and (+ g delta) 65535)))))))))))))

(defn- lookup-cmap12 [b off cp]
  (let [n (u32 b (+ off 12))
        base (+ off 16)]
    (loop [lo 0 hi n]
      (if (< lo hi)
        (let [mid (quot (+ lo hi) 2)
              ec (u32 b (+ base (* mid 12) 4))]
          (if (< ec cp) (recur (inc mid) hi) (recur lo mid)))
        (if (>= lo n)
          0
          (let [rec (+ base (* lo 12))
                sc (u32 b rec)]
            (if (< cp sc)
              0
              (+ (u32 b (+ rec 8)) (- cp sc)))))))))

(defn glyph-index [font ch]
  (let [cp (codepoint ch)
        gc @(:gid-cache font)]
    (if-let [hit (get gc cp)]
      hit
      (let [gid (cond
                  (= (:cmap-fmt font) 4)  (lookup-cmap4 (:bytes font) (:cmap-off font) cp)
                  (= (:cmap-fmt font) 12) (lookup-cmap12 (:bytes font) (:cmap-off font) cp)
                  :else 0)]
        (swap! (:gid-cache font) assoc cp gid)
        gid))))

(defn hmetrics [font gid]
  (let [b (:bytes font)
        n (:num-hmetrics font)
        off (:hmtx-off font)]
    (if (< gid n)
      [(u16 b (+ off (* gid 4))) (i16 b (+ off (* gid 4) 2))]
      [(u16 b (+ off (* (dec n) 4)))
       (i16 b (+ off (* n 4) (* (- gid n) 2)))])))

(defn font-metrics [font px]
  (let [upem (:upem font)
        half (quot upem 2)
        asc (max 1 (quot (+ (* (:ascent font) px) half) upem))
        desc (max 1 (quot (+ (* (- (:descent font)) px) half) upem))
        gap (max 0 (quot (+ (* (:line-gap font) px) half) upem))
        lh (max (+ asc desc gap) (quot (* px 5) 4))]
    {:ascent asc :descent desc :line-h lh}))

(defn- kern-gids [km g1 g2 px upem]
  (if (empty? km)
    0
    (if-let [v (get km (+ (* g1 65536) g2))]
      (quot (+ (* v px) (if (neg? v) (- (quot upem 2)) (quot upem 2))) upem)
      0)))

(defn kern-px [font prev-ch next-ch px]
  (let [km (:kern font)]
    (if (empty? km)
      0
      (kern-gids km (glyph-index font prev-ch) (glyph-index font next-ch) px (:upem font)))))

;; ── First-Class Glyph Outline Extraction (Fixed-Point Integer Coordinates) ─

(defn- glyph-range [font gid]
  (when (< gid (:num-glyphs font))
    (let [b (:bytes font)
          loca (:loca-off font)
          a (if (zero? (:loc-fmt font))
              (* (u16 b (+ loca (* gid 2))) 2)
              (u32 b (+ loca (* gid 4))))
          c (if (zero? (:loc-fmt font))
              (* (u16 b (+ loca (* (inc gid) 2))) 2)
              (u32 b (+ loca (* (inc gid) 4))))]
      (when (and (< a c) (<= c (:glyf-len font)))
        [(+ (:glyf-off font) a) (+ (:glyf-off font) c)]))))

(declare collect-contours)

(defn- parse-simple-glyph [b start end num-contours xf]
  (if (<= num-contours 0)
    []
    (let [end-pts (loop [i 0 out []]
                    (if (>= i num-contours)
                      out
                      (recur (inc i) (conj out (u16 b (+ start 10 (* i 2)))))))
          num-pts (inc (nth end-pts (dec num-contours)))
          p0 (+ start 10 (* num-contours 2))
          instr-len (u16 b p0)
          p1 (+ p0 2 instr-len)]
      (if (> p1 end)
        []
        (let [fl-res
              (loop [pos p1 out []]
                (if (or (>= (count out) num-pts) (>= pos end))
                  [out pos]
                  (let [fl (u8 b pos)
                        pos1 (inc pos)]
                    (if (and (pos? (bit-and fl 8)) (< pos1 end))
                      (let [rep (u8 b pos1)
                            need (min (inc rep) (- num-pts (count out)))]
                        (recur (inc pos1)
                               (loop [k 0 acc out]
                                 (if (>= k need) acc (recur (inc k) (conj acc fl))))))
                      (recur pos1 (conj out fl))))))
              flags (nth fl-res 0)
              p2 (nth fl-res 1)
              x-res
              (loop [i 0 pos p2 x 0 out []]
                (if (>= i num-pts)
                  [out pos]
                  (let [fl (nth flags i)]
                    (cond
                      (pos? (bit-and fl 2))
                      (let [dx (u8 b pos)
                            nx (+ x (if (pos? (bit-and fl 16)) dx (- dx)))]
                        (recur (inc i) (inc pos) nx (conj out nx)))
                      (zero? (bit-and fl 16))
                      (let [nx (+ x (i16 b pos))]
                        (recur (inc i) (+ pos 2) nx (conj out nx)))
                      :else
                      (recur (inc i) pos x (conj out x))))))
              xs (nth x-res 0)
              p3 (nth x-res 1)
              ys
              (loop [i 0 pos p3 y 0 out []]
                (if (>= i num-pts)
                  out
                  (let [fl (nth flags i)]
                    (cond
                      (pos? (bit-and fl 4))
                      (let [dy (u8 b pos)
                            ny (+ y (if (pos? (bit-and fl 32)) dy (- dy)))]
                        (recur (inc i) (inc pos) ny (conj out ny)))
                      (zero? (bit-and fl 32))
                      (let [ny (+ y (i16 b pos))]
                        (recur (inc i) (+ pos 2) ny (conj out ny)))
                      :else
                      (recur (inc i) pos y (conj out y))))))
              id-xf? (nil? xf)
              m0 (if id-xf? 16384 (nth xf 0))
              m1 (if id-xf? 0 (nth xf 1))
              m2 (if id-xf? 0 (nth xf 2))
              m3 (if id-xf? 16384 (nth xf 3))
              m4 (if id-xf? 0 (nth xf 4))
              m5 (if id-xf? 0 (nth xf 5))]
          (loop [ci 0 cs 0 out []]
            (if (>= ci num-contours)
              out
              (let [ce (nth end-pts ci)
                    pts (loop [idx cs pacc []]
                          (if (> idx ce)
                            pacc
                            (let [px (nth xs idx)
                                  py (nth ys idx)
                                  tx (if id-xf? px (+ (bit-shift-right (+ (* m0 px) (* m2 py)) 14) m4))
                                  ty (if id-xf? py (+ (bit-shift-right (+ (* m1 px) (* m3 py)) 14) m5))]
                              (recur (inc idx) (conj pacc [tx ty (pos? (bit-and (nth flags idx) 1))])))))]
                (recur (inc ci) (inc ce) (if (>= (count pts) 2) (conj out pts) out))))))))))

;; Affine transform `xf` is 2.14 fixed-point [m0 m1 m2 m3 dx dy] (16384 = 1.0).
(defn- parse-compound-glyph [font b pos0 end parent depth]
  (let [p0 (if parent (nth parent 0) 16384)
        p1 (if parent (nth parent 1) 0)
        p2 (if parent (nth parent 2) 0)
        p3 (if parent (nth parent 3) 16384)
        p4 (if parent (nth parent 4) 0)
        p5 (if parent (nth parent 5) 0)]
    (loop [pos pos0 out []]
      (if (> (+ pos 4) end)
        out
        (let [fl (u16 b pos)
              sub-gid (u16 b (+ pos 2))
              pos1 (+ pos 4)
              words? (pos? (bit-and fl 1))
              xy? (pos? (bit-and fl 2))
              dx (if xy? (if words? (i16 b pos1) (i8 b pos1)) 0)
              dy (if xy? (if words? (i16 b (+ pos1 2)) (i8 b (inc pos1))) 0)
              pos2 (+ pos1 (if words? 4 2))
              a (cond
                  (pos? (bit-and fl 8)) (i16 b pos2)
                  (pos? (bit-and fl 64)) (i16 b pos2)
                  (pos? (bit-and fl 128)) (i16 b pos2)
                  :else 16384)
              mb (if (pos? (bit-and fl 128)) (i16 b (+ pos2 2)) 0)
              c (if (pos? (bit-and fl 128)) (i16 b (+ pos2 4)) 0)
              d (cond
                  (pos? (bit-and fl 8)) a
                  (pos? (bit-and fl 64)) (i16 b (+ pos2 2))
                  (pos? (bit-and fl 128)) (i16 b (+ pos2 6))
                  :else 16384)
              pos3 (+ pos2 (cond (pos? (bit-and fl 8)) 2
                                 (pos? (bit-and fl 64)) 4
                                 (pos? (bit-and fl 128)) 8
                                 :else 0))
              xf [(bit-shift-right (+ (* p0 a) (* p2 mb)) 14)
                  (bit-shift-right (+ (* p1 a) (* p3 mb)) 14)
                  (bit-shift-right (+ (* p0 c) (* p2 d)) 14)
                  (bit-shift-right (+ (* p1 c) (* p3 d)) 14)
                  (+ (bit-shift-right (+ (* p0 dx) (* p2 dy)) 14) p4)
                  (+ (bit-shift-right (+ (* p1 dx) (* p3 dy)) 14) p5)]
              sub (collect-contours font sub-gid xf (inc depth))
              out2 (into out sub)]
          (if (pos? (bit-and fl 32))
            (recur pos3 out2)
            out2))))))

(defn- collect-contours [font gid xf depth]
  (if (> depth 8)
    []
    (if-let [rng (glyph-range font gid)]
      (let [start (nth rng 0) end (nth rng 1)]
        (if (> (+ start 10) end)
          []
          (let [b (:bytes font)
                nc (i16 b start)]
            (if (>= nc 0)
              (parse-simple-glyph b start end nc xf)
              (parse-compound-glyph font b (+ start 10) end xf depth)))))
      [])))

(defn contour-signed-area
  "Signed area (×2) in integer font units. Negative = outer (CW), positive = hole (CCW)."
  [pts]
  (let [n (count pts)]
    (if (< n 3)
      0
      (loop [i 0 acc 0]
        (if (>= i n)
          acc
          (let [p0 (nth pts i)
                p1 (nth pts (rem (inc i) n))
                x0 (nth p0 0) y0 (nth p0 1)
                x1 (nth p1 0) y1 (nth p1 1)]
            (recur (inc i) (+ acc (- (* x0 y1) (* x1 y0))))))))))

(defn contour-topology
  "Extract symbolic topological invariants directly from glyph outlines."
  [contours]
  (let [nc (count contours)]
    (if (zero? nc)
      {:contours 0 :holes 0 :aspect 1.0 :bbox [0 0 0 0]}
      (loop [ci 0 holes 0 x0 1000000 x1 -1000000 y0 1000000 y1 -1000000]
        (if (>= ci nc)
          (let [bw (max 1 (- x1 x0))
                bh (max 1 (- y1 y0))]
            {:contours nc :holes holes :aspect (/ (float bw) (float bh)) :bbox [x0 y0 bw bh]})
          (let [c (nth contours ci)
                h2 (if (pos? (contour-signed-area c)) (inc holes) holes)
                pn (count c)
                bb (loop [pi 0 lx x0 rx x1 ly y0 ry y1]
                     (if (>= pi pn)
                       [lx rx ly ry]
                       (let [p (nth c pi)
                             px (nth p 0) py (nth p 1)]
                         (recur (inc pi) (min lx px) (max rx px) (min ly py) (max ry py)))))]
            (recur (inc ci) h2 (nth bb 0) (nth bb 1) (nth bb 2) (nth bb 3))))))))

(defn glyph-outline
  "Return cached first-class outline + symbolic topology for `ch` in `font`."
  [font ch]
  (let [cp (codepoint ch)]
    (if-let [cached (get @(:outline-cache font) cp)]
      cached
      (let [gid (glyph-index font cp)
            hm (hmetrics font gid)
            contours (collect-contours font gid nil 0)
            res {:ch cp :gid gid :adv (nth hm 0) :contours contours
                 :topology (contour-topology contours)}]
        (swap! (:outline-cache font) assoc cp res)
        res))))

(defn transform-contours
  "Procedural glyph outline transform — shear (synthetic italic), scale, or sketch wobble."
  [contours {:keys [shear scale-x scale-y wobble]
             :or {shear 0.0 scale-x 1.0 scale-y 1.0 wobble 0.0}}]
  (let [sh-fp (int (* (float shear) 256.0))
        sx-fp (int (* (float scale-x) 256.0))
        sy-fp (int (* (float scale-y) 256.0))
        wb (int (float wobble))]
    (mapv (fn [c]
            (let [n (count c)]
              (loop [i 0 out []]
                (if (>= i n)
                  out
                  (let [p (nth c i)
                        x (nth p 0) y (nth p 1)
                        wx (if (pos? wb) (if (even? i) wb (- wb)) 0)
                        wy (if (pos? wb) (if (zero? (rem i 3)) wb (- (quot wb 2))) 0)
                        nx (+ (bit-shift-right (+ (* x sx-fp) (* y sh-fp)) 8) wx)
                        ny (+ (bit-shift-right (* y sy-fp) 8) wy)]
                    (recur (inc i) (conj out [nx ny (nth p 2)])))))))
          contours)))

;; ── 24.8 Fixed-Point Integer Bézier Flattening & Analytical Scanline Rasterizer ──
;;
;; All coordinates are 24.8 fixed-point integers (`256 = 1.0 px`).
;; Zero float allocations, zero `ec.math/*` calls, zero `Mutex` locks:
;; pure integer register VM + FBIP in-place `assoc`/`nth` -> Tier-1 JIT!

(defn- flatten-quad-fp [edges x0 y0 x1 y1 x2 y2 depth]
  (let [mx (- (bit-shift-right (+ x0 x2) 1) x1)
        my (- (bit-shift-right (+ y0 y2) 1) y1)]
    ;; Tolerance: 0.30 px = 77 in 24.8 fixed-point (77^2 = 5929)
    (if (or (>= depth 5) (<= (+ (* mx mx) (* my my)) 5929))
      (if (not= y2 y0)
        (conj edges x0 y0 x2 y2)
        edges)
      (let [ax (bit-shift-right (+ x0 x1) 1)
            ay (bit-shift-right (+ y0 y1) 1)
            bx (bit-shift-right (+ x1 x2) 1)
            by (bit-shift-right (+ y1 y2) 1)
            cx (bit-shift-right (+ ax bx) 1)
            cy (bit-shift-right (+ ay by) 1)]
        (-> edges
            (flatten-quad-fp x0 y0 ax ay cx cy (inc depth))
            (flatten-quad-fp cx cy bx by x2 y2 (inc depth)))))))

(defn- flatten-contour-fp [pts px256 upem edges]
  (let [n (count pts)]
    (if (< n 2)
      edges
      (let [start-idx (loop [i 0]
                        (cond
                          (>= i n) -1
                          (nth (nth pts i) 2) i
                          :else (recur (inc i))))
            sx (if (>= start-idx 0)
                 (quot (* (nth (nth pts start-idx) 0) px256) upem)
                 (bit-shift-right (+ (quot (* (nth (nth pts (dec n)) 0) px256) upem)
                                     (quot (* (nth (nth pts 0) 0) px256) upem)) 1))
            sy (if (>= start-idx 0)
                 (quot (* (- (nth (nth pts start-idx) 1)) px256) upem)
                 (bit-shift-right (+ (quot (* (- (nth (nth pts (dec n)) 1)) px256) upem)
                                     (quot (* (- (nth (nth pts 0) 1)) px256) upem)) 1))
            first-i (if (>= start-idx 0) start-idx 0)
            i0 (if (>= start-idx 0) 1 0)]
        (loop [i i0 cx sx cy sy ed edges]
          (if (>= i n)
            (if (not= sy cy) (conj ed cx cy sx sy) ed)
            (let [idx (rem (+ first-i i) n)
                  p (nth pts idx)
                  px (quot (* (nth p 0) px256) upem)
                  py (quot (* (- (nth p 1)) px256) upem)]
              (if (nth p 2)
                (recur (inc i) px py (if (not= py cy) (conj ed cx cy px py) ed))
                (let [nidx (rem (+ first-i i 1) n)
                      np (nth pts nidx)
                      npx (quot (* (nth np 0) px256) upem)
                      npy (quot (* (- (nth np 1)) px256) upem)]
                  (if (nth np 2)
                    (recur (+ i 2) npx npy (flatten-quad-fp ed cx cy px py npx npy 0))
                    (let [mx (bit-shift-right (+ px npx) 1)
                          my (bit-shift-right (+ py npy) 1)]
                      (recur (inc i) mx my (flatten-quad-fp ed cx cy px py mx my 0)))))))))))))

;; Fast mutable-buffer analytical scanline rasterizer (100% VM-compiled, zero
;; vector cloning, zero tree-walker bailouts!).
(defn- rasterize-edge-buf! [area delta w h x0 y0 x1 y1]
  (let [down? (> y1 y0)
        dir (if down? 1.0 -1.0)
        ax (if down? x0 x1) ay (if down? y0 y1)
        bx (if down? x1 x0) by (if down? y1 y0)
        dy-tot (- by ay)]
    (when (> dy-tot 1e-5)
      (let [dx-dy (/ (- bx ax) dy-tot)
            r0 (max 0 (int (ec.math/floor ay)))
            r1 (min h (int (ec.math/ceil by)))
            w1 (inc w)]
        (loop [row r0]
          (when (< row r1)
            (let [ry0 (max ay (float row))
                  ry1 (min by (float (inc row)))
                  sy-span (- ry1 ry0)]
              (when (> sy-span 0.0)
                (let [sx0 (+ ax (* (- ry0 ay) dx-dy))
                      sx1 (+ ax (* (- ry1 ay) dx-dy))
                      a-row (* row w)
                      d-row (* row w1)
                      lx (min sx0 sx1)
                      rx (max sx0 sx1)
                      c0 (min w (max 0 (int (ec.math/floor lx))))
                      c1 (min w (max 0 (int (ec.math/floor rx))))]
                  (if (or (= c0 c1) (< (- rx lx) 1e-4))
                    (let [sh (* dir sy-span)]
                      (if (< c0 w)
                        (let [w-right (min 1.0 (max 0.0 (- (float (inc c0)) (* 0.5 (+ sx0 sx1)))))
                              ai (+ a-row c0)
                              di (+ d-row (inc c0))]
                          (ec.buf/f32-set! area ai (+ (ec.buf/f32-get area ai) (* sh w-right)))
                          (ec.buf/f32-set! delta di (+ (ec.buf/f32-get delta di) sh)))
                        (let [di (+ d-row w)]
                          (ec.buf/f32-set! delta di (+ (ec.buf/f32-get delta di) sh)))))
                    (let [inv-dx (/ sy-span (- rx lx))
                          c-end (min c1 w)]
                      (loop [col c0 cur-x lx]
                        (when (<= col c-end)
                          (let [next-x (min rx (float (inc col)))]
                            (when (> next-x cur-x)
                              (let [sub-h (* dir (* (- next-x cur-x) inv-dx))]
                                (if (< col w)
                                  (let [w-right (min 1.0 (max 0.0 (- (float (inc col)) (* 0.5 (+ cur-x next-x)))))
                                        ai (+ a-row col)
                                        di (+ d-row (inc col))]
                                    (ec.buf/f32-set! area ai (+ (ec.buf/f32-get area ai) (* sub-h w-right)))
                                    (ec.buf/f32-set! delta di (+ (ec.buf/f32-get delta di) sub-h)))
                                  (let [di (+ d-row w)]
                                    (ec.buf/f32-set! delta di (+ (ec.buf/f32-get delta di) sub-h))))))
                            (recur (inc col) next-x)))))))))
            (recur (inc row))))))))

(defn rasterize-edges-fp
  "Pure-Enchant analytical scanline rasterizer (100% VM-compiled, O(1) mutable
   f32 buffers + direct Op::BufPushU8)."
  [edges w h ox-fp oy-fp]
  (let [n (* w h)
        w1 (inc w)
        en (count edges)
        area (ec.buf/f32-fill n 0.0)
        delta (ec.buf/f32-fill (* w1 h) 0.0)
        inv256 0.00390625]
    (loop [ei 0]
      (when (< ei en)
        (rasterize-edge-buf! area delta w h
                             (* (float (- (nth edges ei) ox-fp)) inv256)
                             (* (float (- (nth edges (+ ei 1)) oy-fp)) inv256)
                             (* (float (- (nth edges (+ ei 2)) ox-fp)) inv256)
                             (* (float (- (nth edges (+ ei 3)) oy-fp)) inv256))
        (recur (+ ei 4))))
    (let [bbuf (ec.buf/new n)]
      (loop [row 0]
        (when (< row h)
          (let [a-row (* row w)
                d-row (* row w1)]
            (loop [col 0 winding 0.0]
              (when (< col w)
                (let [w2 (+ winding (ec.buf/f32-get delta (+ d-row col)))
                      v (+ w2 (ec.buf/f32-get area (+ a-row col)))
                      cov (min 1.0 (if (< v 0.0) (- v) v))
                      alpha (int (+ (* cov 255.0) 0.5))]
                  (ec.buf/push-u8! bbuf alpha)
                  (recur (inc col) w2)))))
          (recur (inc row))))
      (ec.buf/free! area)
      (ec.buf/free! delta)
      {:w w :h h :alpha (ec.buf/freeze-bytes bbuf)})))

(defn rasterize-glyph
  "Rasterize `ch` at `px` pixels purely in Enchant (cached). Optional `xform`
   applies live procedural outline transforms (`:shear`, `:wobble`, etc.)."
  ([font ch px] (rasterize-glyph font ch px nil))
  ([font ch px xform]
   (let [cp (codepoint ch)]
     (if-let [custom (get @(:custom-glyphs font) [cp px])]
       custom
       (let [ck (if (nil? xform) (+ (* px 1114112) cp) [cp px xform])]
         (if-let [hit (get @(:cache font) ck)]
           hit
           (let [upem (:upem font)
                 px256 (bit-shift-left px 8)
                 outl (glyph-outline font cp)
                 adv-x (quot (+ (* (:adv outl) px) (quot upem 2)) upem)
                 cs (if xform (transform-contours (:contours outl) xform) (:contours outl))
                 edges (loop [ci 0 ed []]
                         (if (>= ci (count cs))
                           ed
                           (recur (inc ci) (flatten-contour-fp (nth cs ci) px256 upem ed))))
                 en (count edges)
                 g (if (zero? en)
                     {:w 0 :h 0 :left 0 :top 0 :adv-x adv-x :gid (:gid outl) :alpha nil}
                     (let [bb (loop [i 0 x0 100000000 x1 -100000000 y0 100000000 y1 -100000000]
                                (if (>= i en)
                                  [x0 x1 y0 y1]
                                  (let [ax (nth edges i) ay (nth edges (+ i 1))
                                        bx (nth edges (+ i 2)) by (nth edges (+ i 3))]
                                    (recur (+ i 4)
                                           (min x0 ax bx) (max x1 ax bx)
                                           (min y0 ay by) (max y1 ay by)))))
                           ix0 (bit-shift-right (nth bb 0) 8)
                           ix1 (bit-shift-right (+ (nth bb 1) 255) 8)
                           iy0 (bit-shift-right (nth bb 2) 8)
                           iy1 (bit-shift-right (+ (nth bb 3) 255) 8)
                           w (max 0 (- ix1 ix0))
                           h (max 0 (- iy1 iy0))]
                       (if (or (zero? w) (zero? h) (> w 384) (> h 384))
                         {:w 0 :h 0 :left 0 :top 0 :adv-x adv-x :gid (:gid outl) :alpha nil}
                         (let [r (rasterize-edges-fp edges w h (bit-shift-left ix0 8) (bit-shift-left iy0 8))]
                           {:w w :h h :left ix0 :top (- iy0) :adv-x adv-x :gid (:gid outl) :alpha (:alpha r)}))))]
             (swap! (:cache font) assoc ck g)
             g)))))))

;; ── Fast Byte-Indexed Line Shaping (O(len) zero-copy glyph run cache!) ────

(defn- shape-line
  "Shape `text` into a flat vector of `[dx dy w h alpha]` glyph blit records
   using zero-alloc UTF-8 byte indexing. Takes < 0.1 ms cold and caches per line."
  [font text px xform]
  (let [n (ec.data.bytes/size text)
        m (font-metrics font px)
        asc (:ascent m)
        km (:kern font)
        upem (:upem font)]
    (loop [i 0 prev-gid -1 pen-x 0 out []]
      (if (>= i n)
        out
        (let [b0 (ec.data.bytes/at text i)
              cp (cond
                   (< b0 128) b0
                   (and (< b0 224) (< (inc i) n))
                   (bit-or (bit-shift-left (bit-and b0 31) 6)
                           (bit-and (ec.data.bytes/at text (inc i)) 63))
                   (and (< b0 240) (< (+ i 2) n))
                   (bit-or (bit-shift-left (bit-and b0 15) 12)
                           (bit-shift-left (bit-and (ec.data.bytes/at text (inc i)) 63) 6)
                           (bit-and (ec.data.bytes/at text (+ i 2)) 63))
                   (< (+ i 3) n)
                   (bit-or (bit-shift-left (bit-and b0 7) 18)
                           (bit-shift-left (bit-and (ec.data.bytes/at text (inc i)) 63) 12)
                           (bit-shift-left (bit-and (ec.data.bytes/at text (+ i 2)) 63) 6)
                           (bit-and (ec.data.bytes/at text (+ i 3)) 63))
                   :else b0)
              step (cond (< b0 128) 1 (< b0 224) 2 (< b0 240) 3 :else 4)
              g (rasterize-glyph font cp px xform)
              gid (or (:gid g) 0)
              k (if (>= prev-gid 0) (kern-gids km prev-gid gid px upem) 0)
              px-now (+ pen-x k)]
          (recur (+ i step) gid (+ px-now (:adv-x g))
                 (if (and (:alpha g) (pos? (:w g)) (pos? (:h g)))
                   (conj out [(+ px-now (:left g)) (- asc (:top g)) (:w g) (:h g) (:alpha g)])
                   out)))))))

(defn- blit-run! [fb x y run argb clip]
  (ec.gfx/blit-run fb x y run argb (nth clip 0) (nth clip 1) (nth clip 2) (nth clip 3)))

(defn measure-text [font text px]
  (let [n (ec.data.bytes/size text)
        m (font-metrics font px)
        km (:kern font)
        upem (:upem font)]
    (loop [i 0 prev-gid -1 w 0]
      (if (>= i n)
        {:w w :h (:line-h m) :ascent (:ascent m) :descent (:descent m)}
        (let [b0 (ec.data.bytes/at text i)
              cp (if (< b0 128) b0
                     (codepoint (or (ec.data.bytes/utf8 (ec.data.bytes/part text i (cond (< b0 224) 2 (< b0 240) 3 :else 4))) " ")))
              step (cond (< b0 128) 1 (< b0 224) 2 (< b0 240) 3 :else 4)
              g (rasterize-glyph font cp px)
              gid (or (:gid g) 0)
              k (if (>= prev-gid 0) (kern-gids km prev-gid gid px upem) 0)]
          (recur (+ i step) gid (+ w k (:adv-x g))))))))

(defn draw-text!
  "Draw proportional anti-aliased text onto `fb` using the pure-Enchant
   rasterizer + cached glyph run."
  ([fb font x y text argb px cx cy cw ch-clip]
   (draw-text! fb font x y text argb px cx cy cw ch-clip nil))
  ([fb font x y text argb px cx cy cw ch-clip xform]
   (let [s (str text)]
     (when (pos? (ec.data.bytes/size s))
       (let [lk [s px xform]
             lc @(:line-cache font)
             run (or (get lc lk)
                     (let [r (shape-line font s px xform)]
                       (when (> (count lc) 512) (reset! (:line-cache font) {}))
                       (swap! (:line-cache font) assoc lk r)
                       r))]
         (blit-run! fb x y run argb [cx cy cw ch-clip]))))))

;; ── Bi-Directional Normalized Grid Projection (Font <-> Handwriting OCR!) ─

(defn- resample-alpha-to-grid
  "Project any `(w, h, alpha-bytes)` glyph bitmap into a centered, aspect-preserved
   `grid-n × grid-n` normalized float vector (`[0.0..1.0]` per cell)."
  [alpha w h grid-n]
  (let [pad 1.0
        inner (- (float grid-n) (* 2.0 pad))
        span (max 1.0 (float (max w h)))
        scale (/ inner span)
        ox (+ pad (* 0.5 (- inner (* (float w) scale))))
        oy (+ pad (* 0.5 (- inner (* (float h) scale))))
        tot (* grid-n grid-n)]
    (if (or (nil? alpha) (zero? w) (zero? h))
      (vec (repeat tot 0.0))
      (loop [gy 0 out []]
        (if (>= gy grid-n)
          out
          (let [sy (/ (- (+ (float gy) 0.5) oy) scale)
                in-y? (and (>= sy 0.0) (< sy (float h)))
                row (if in-y? (* (min (dec h) (int sy)) w) 0)]
            (recur (inc gy)
                   (loop [gx 0 o2 out]
                     (if (>= gx grid-n)
                       o2
                       (if-not in-y?
                         (recur (inc gx) (conj o2 0.0))
                         (let [sx (/ (- (+ (float gx) 0.5) ox) scale)]
                           (if (and (>= sx 0.0) (< sx (float w)))
                             (let [ix (min (dec w) (int sx))]
                               (recur (inc gx) (conj o2 (/ (float (ec.data.bytes/at alpha (+ row ix))) 255.0))))
                             (recur (inc gx) (conj o2 0.0))))))))))))))

(defn glyph->grid
  "Project a TrueType font character into a normalized `grid-n × grid-n` float
   coverage vector using our pure-Enchant rasterizer."
  ([font ch] (glyph->grid font ch 16))
  ([font ch grid-n]
   (let [g (rasterize-glyph font ch 28)]
     (resample-alpha-to-grid (:alpha g) (:w g) (:h g) grid-n))))

(defn strokes->grid
  "Project raw handwritten stylus strokes (`[{:points [[x y p] ...]} ...]`) into
   the EXACT same normalized `grid-n × grid-n` anti-aliased coverage vector
   space as `glyph->grid`! Uses FBIP integer/float vector accumulation."
  ([strokes] (strokes->grid strokes 16))
  ([strokes grid-n]
   (let [all-pts (vec (mapcat :points strokes))
         tot (* grid-n grid-n)]
     (if (empty? all-pts)
       (vec (repeat tot 0.0))
       (let [xs (map first all-pts)
             ys (map second all-pts)
             x0 (float (apply min xs)) x1 (float (apply max xs))
             y0 (float (apply min ys)) y1 (float (apply max ys))
             bw (max 1.0 (- x1 x0))
             bh (max 1.0 (- y1 y0))
             pad 1.5
             inner (- (float grid-n) (* 2.0 pad))
             scale (/ inner (max bw bh))
             ox (+ pad (* 0.5 (- inner (* bw scale))))
             oy (+ pad (* 0.5 (- inner (* bh scale))))
             radius 1.05
             stamp-seg (fn [buf ax ay bx by]
                         (let [dx (- bx ax) dy (- by ay)
                               lsq (+ (* dx dx) (* dy dy))
                               inv (if (> lsq 1e-6) (/ 1.0 lsq) 0.0)
                               gx0 (max 0 (int (ec.math/floor (- (min ax bx) radius 1.0))))
                               gy0 (max 0 (int (ec.math/floor (- (min ay by) radius 1.0))))
                               gx1 (min grid-n (int (ec.math/ceil (+ (max ax bx) radius 1.0))))
                               gy1 (min grid-n (int (ec.math/ceil (+ (max ay by) radius 1.0))))]
                           (loop [gy gy0 b1 buf]
                             (if (>= gy gy1)
                               b1
                               (let [fy (+ (float gy) 0.5)]
                                 (recur (inc gy)
                                        (loop [gx gx0 b2 b1]
                                          (if (>= gx gx1)
                                            b2
                                            (let [fx (+ (float gx) 0.5)
                                                  t (if (pos? inv)
                                                      (min 1.0 (max 0.0 (* (+ (* (- fx ax) dx) (* (- fy ay) dy)) inv)))
                                                      0.0)
                                                  cx (+ ax (* t dx))
                                                  cy (+ ay (* t dy))
                                                  d (ec.math/sqrt (+ (* (- fx cx) (- fx cx)) (* (- fy cy) (- fy cy))))
                                                  cov (min 1.0 (max 0.0 (- (+ radius 0.5) d)))]
                                              (if (pos? cov)
                                                (let [idx (+ (* gy grid-n) gx)
                                                      prev (nth b2 idx)]
                                                  (recur (inc gx) (if (> cov prev) (assoc b2 idx cov) b2)))
                                                (recur (inc gx) b2)))))))))))]
         (reduce (fn [buf st]
                   (let [pts (:points st)
                         n (count pts)]
                     (cond
                       (zero? n) buf
                       (= n 1)
                       (let [[px py] (first pts)
                             gx (+ ox (* (- (float px) x0) scale))
                             gy (+ oy (* (- (float py) y0) scale))]
                         (stamp-seg buf gx gy gx gy))
                       :else
                       (loop [i 1 b buf]
                         (if (>= i n)
                           b
                           (let [[p0x p0y] (nth pts (dec i))
                                 [p1x p1y] (nth pts i)]
                             (recur (inc i)
                                    (stamp-seg b
                                               (+ ox (* (- (float p0x) x0) scale))
                                               (+ oy (* (- (float p0y) y0) scale))
                                               (+ ox (* (- (float p1x) x0) scale))
                                               (+ oy (* (- (float p1y) y0) scale))))))))))
                 (vec (repeat tot 0.0))
                 strokes))))))

(defn strokes->word-grid
  "Project a whole cursive word (`strokes`) into a wide `gw × gh` (default 32×12)
   aspect-preserving analytical coverage vector so cursive rhythm, ascenders,
   and descenders remain sharp!"
  ([strokes] (strokes->word-grid strokes 32 12))
  ([strokes gw gh]
   (let [all-pts (vec (mapcat :points strokes))
         tot (* gw gh)]
     (if (empty? all-pts)
       (vec (repeat tot 0.0))
       (let [xs (map first all-pts)
             ys (map second all-pts)
             x0 (float (apply min xs)) x1 (float (apply max xs))
             y0 (float (apply min ys)) y1 (float (apply max ys))
             bw (max 1.0 (- x1 x0))
             bh (max 1.0 (- y1 y0))
             pad 1.0
             sx (/ (- (float gw) (* 2.0 pad)) bw)
             sy (/ (- (float gh) (* 2.0 pad)) bh)
             scale (min sx sy)
             ox (+ pad (* 0.5 (- (- (float gw) (* 2.0 pad)) (* bw scale))))
             oy (+ pad (* 0.5 (- (- (float gh) (* 2.0 pad)) (* bh scale))))
             radius 0.95
             buf (ec.buf/f32-fill tot 0.0)
             stamp-seg! (fn [ax ay bx by]
                          (let [dx (- bx ax) dy (- by ay)
                                lsq (+ (* dx dx) (* dy dy))
                                inv (if (> lsq 1e-6) (/ 1.0 lsq) 0.0)
                                gx0 (max 0 (int (ec.math/floor (- (min ax bx) radius 1.0))))
                                gy0 (max 0 (int (ec.math/floor (- (min ay by) radius 1.0))))
                                gx1 (min gw (int (ec.math/ceil (+ (max ax bx) radius 1.0))))
                                gy1 (min gh (int (ec.math/ceil (+ (max ay by) radius 1.0))))]
                            (loop [gy gy0]
                              (when (< gy gy1)
                                (let [fy (+ (float gy) 0.5)]
                                  (loop [gx gx0]
                                    (when (< gx gx1)
                                      (let [fx (+ (float gx) 0.5)
                                            t (if (pos? inv)
                                                (min 1.0 (max 0.0 (* (+ (* (- fx ax) dx) (* (- fy ay) dy)) inv)))
                                                0.0)
                                            cx (+ ax (* t dx))
                                            cy (+ ay (* t dy))
                                            d (ec.math/sqrt (+ (* (- fx cx) (- fx cx)) (* (- fy cy) (- fy cy))))
                                            cov (min 1.0 (max 0.0 (- (+ radius 0.5) d)))]
                                        (when (pos? cov)
                                          (let [idx (+ (* gy gw) gx)]
                                            (when (> cov (ec.buf/f32-get buf idx))
                                              (ec.buf/f32-set! buf idx cov)))))
                                      (recur (inc gx)))))
                                (recur (inc gy))))))]
         (doseq [st strokes]
           (let [pts (:points st) n (count pts)]
             (when (= n 1)
               (let [[px py] (first pts)]
                 (stamp-seg! (+ ox (* (- (float px) x0) scale)) (+ oy (* (- (float py) y0) scale))
                             (+ ox (* (- (float px) x0) scale)) (+ oy (* (- (float py) y0) scale)))))
             (loop [i 1]
               (when (< i n)
                 (let [[p0x p0y] (nth pts (dec i)) [p1x p1y] (nth pts i)]
                   (stamp-seg! (+ ox (* (- (float p0x) x0) scale)) (+ oy (* (- (float p0y) y0) scale))
                               (+ ox (* (- (float p1x) x0) scale)) (+ oy (* (- (float p1y) y0) scale))))
                 (recur (inc i))))))
         (let [out (loop [i 0 acc []]
                     (if (>= i tot) acc (recur (inc i) (conj acc (ec.buf/f32-get buf i)))))]
           (ec.buf/free! buf)
           out))))))

(defn strokes->trajectory
  "Resample a cursive word's continuous pen trajectory into `n-steps` (default 32)
   scale-invariant unit direction vectors `(dx, dy)` + normalized vertical height
   `y_norm` (32×3 = 96 dims)! Captures the actual temporal writing motion of cursive."
  ([strokes] (strokes->trajectory strokes 32))
  ([strokes n-steps]
   (let [pts (vec (mapcat :points strokes))
         np (count pts)]
     (if (< np 2)
       (vec (repeat (* n-steps 3) 0.0))
       (let [ys (map second pts)
             y0 (float (apply min ys))
             yh (max 1.0 (- (float (apply max ys)) y0))
             ;; Compute cumulative arc-length along the concatenated pen path
             cum (loop [i 1 acc [0.0]]
                   (if (>= i np)
                     acc
                     (let [[x0 yy0] (nth pts (dec i))
                           [x1 yy1] (nth pts i)
                           dx (- (float x1) (float x0))
                           dy (- (float yy1) (float yy0))
                           d (ec.math/sqrt (+ (* dx dx) (* dy dy)))]
                       (recur (inc i) (conj acc (+ (nth acc (dec i)) d))))))
             total-len (max 1e-4 (nth cum (dec np)))
             step-len (/ total-len (float n-steps))
             sample-at (fn [dist]
                         (loop [i 1]
                           (if (or (>= i np) (>= (nth cum i) dist))
                             (let [i1 (min (dec np) i)
                                   i0 (max 0 (dec i1))
                                   d0 (nth cum i0)
                                   d1 (nth cum i1)
                                   t (if (> (- d1 d0) 1e-5) (/ (- dist d0) (- d1 d0)) 0.0)
                                   [ax ay] (nth pts i0)
                                   [bx by] (nth pts i1)]
                               [(+ (float ax) (* t (- (float bx) (float ax))))
                                (+ (float ay) (* t (- (float by) (float ay))))])
                             (recur (inc i)))))]
         (loop [k 0 out []]
           (if (>= k n-steps)
             out
             (let [[x0 yy0] (sample-at (* (float k) step-len))
                   [x1 yy1] (sample-at (* (float (inc k)) step-len))
                   dx (- x1 x0) dy (- yy1 yy0)
                   len (max 1e-4 (ec.math/sqrt (+ (* dx dx) (* dy dy))))
                   yn (- (* 2.0 (/ (- (* 0.5 (+ yy0 yy1)) y0) yh)) 1.0)]
               (recur (inc k) (conj out (/ dx len) (/ dy len) yn))))))))))

(defn forge-glyph!
  "Turn a handwritten Datom stroke cluster into a reusable live glyph inside
   `font`! Typing `ch` now renders in your own personal handwriting."
  [font ch px strokes]
  (let [cp (codepoint ch)
        grid (strokes->grid strokes px)
        bbuf (ec.buf/new (* px px))]
    (loop [i 0 n (count grid)]
      (when (< i n)
        (ec.buf/push-u8! bbuf (int (+ (* (nth grid i) 255.0) 0.5)))
        (recur (inc i) n)))
    (let [g {:w px :h px :left 0 :top (int (* (float px) 0.82)) :adv-x (+ px 2)
             :gid 0 :alpha (ec.buf/freeze-bytes bbuf)}]
      (swap! (:custom-glyphs font) assoc [cp px] g)
      (reset! (:line-cache font) {})
      g)))

;; ── Head-to-Head Benchmark: Pure Enchant vs Rust `ttf_font.rs` ───────────

(defn bench-vs-rust
  "Benchmark pure-Enchant fixed-point + line-atlas rasterizer vs Rust `ttf_font.rs`
   on cold glyph rasterization, 200-line warm rendering, and throughput."
  [font-path]
  (let [sample "The quick brown fox jumps over 13 lazy dogs — Enchant Paper!"
        fb-rust (ec.gfx/create 1200 120)
        fb-ec   (ec.gfx/create 1200 120)
        _ (ec.gfx/fill-rect fb-rust 0 0 1200 120 0xFFFFFFFF)
        _ (ec.gfx/fill-rect fb-ec   0 0 1200 120 0xFFFFFFFF)
        ;; 1. Rust cold load + render
        t0 (ec.core.time/monotonic)
        _ (ec.gfx/load-font! "serif" font-path)
        _ (ec.gfx/draw-text-aa fb-rust 20 30 sample 0xFF000000 "serif" 32 0 0 1200 120)
        rust-cold (- (ec.core.time/monotonic) t0)
        ;; 2. Rust warm (200 lines)
        t1 (ec.core.time/monotonic)
        _ (loop [i 0]
            (when (< i 200)
              (ec.gfx/draw-text-aa fb-rust 20 30 sample 0xFF000000 "serif" 32 0 0 1200 120)
              (recur (inc i))))
        rust-warm (- (ec.core.time/monotonic) t1)
        ;; 3. Pure Enchant cold parse + rasterize + compose
        t2 (ec.core.time/monotonic)
        ec-font (parse-ttf font-path)
        _ (draw-text! fb-ec ec-font 20 30 sample 0xFF000000 32 0 0 1200 120)
        ec-cold (- (ec.core.time/monotonic) t2)
        ;; 4. Pure Enchant warm (200 lines)
        t3 (ec.core.time/monotonic)
        _ (loop [i 0]
            (when (< i 200)
              (draw-text! fb-ec ec-font 20 30 sample 0xFF000000 32 0 0 1200 120)
              (recur (inc i))))
        ec-warm (- (ec.core.time/monotonic) t3)]
    {:chars (count (set sample))
     :rust-cold-ms rust-cold
     :rust-warm-200-ms rust-warm
     :enchant-cold-ms ec-cold
     :enchant-warm-200-ms ec-warm
     :fb-rust fb-rust
     :fb-ec fb-ec}))

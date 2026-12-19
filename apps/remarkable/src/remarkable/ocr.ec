(ns remarkable.ocr
  "Bi-Directional Handwriting OCR & Relational Proofreader Gesture Engine
   (`remarkable.ocr`) using Enchant's `logic` (miniKanren) and SIMD `ec.buf/f32-dot`.

   Bullet Journal Proofreader Gestures (drawn directly on any bullet row!):
     - `:gesture/check`   (✓) -> Mark bullet × Done
     - `:gesture/strike`  (—) -> Mark bullet ~ Irrelevant
     - `:gesture/migrate` (>) -> Migrate bullet > to next horizon
     - `:gesture/circle`  (○) -> Promote bullet to * Top 3 Priority"
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.db :as ddb]
            [logic :as mk]
            [remarkable.raster :as raster]))

(def ocr-schema
  [{:db/ident :ocr/uid     :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :ocr/label   :db/valueType :db.type/string}
   {:db/ident :ocr/source  :db/valueType :db.type/keyword}
   {:db/ident :ocr/aspect  :db/valueType :db.type/term}
   {:db/ident :ocr/vec     :db/valueType :db.type/term}])

(defn- normalize-vec [xs]
  (let [sq (reduce (fn [acc x] (+ acc (* x x))) 0.0 xs)
        n (ec.math/sqrt sq)]
    (if (> n 1e-6)
      (mapv #(/ % n) xs)
      (vec xs))))

(defn- search-index [query-vec entries k]
  (if (empty? entries)
    []
    (let [qbuf (ec.buf/f32-from-vec (normalize-vec query-vec))
          scored (mapv (fn [e] [(:eid e) (ec.buf/f32-dot qbuf (:fbuf e))]) entries)]
      (ec.buf/free! qbuf)
      (vec (take k (sort-by (fn [[_ sc]] (- sc)) scored))))))

(defn cursive-embedding [strokes]
  (let [wg (normalize-vec (raster/strokes->word-grid strokes 32 12))
        tj (mapv #(* 1.4 %) (normalize-vec (raster/strokes->trajectory strokes 32)))]
    (normalize-vec (into wg tj))))

;; ── Symbolic Stroke Geometry & Proofreader Gesture Classifier ────────────

(defn stroke-features
  "Extract geometric invariants for Bullet Journal proofreader gestures."
  [strokes]
  (let [pts (vec (mapcat :points strokes))]
    (if (empty? pts)
      {:strokes 0 :aspect 1.0 :closed? false :v-dip? false :flat? false :chevron-right? false :bbox [0 0 0 0]}
      (let [xs (map first pts)
            ys (map second pts)
            x0 (double (apply min xs)) x1 (double (apply max xs))
            y0 (double (apply min ys)) y1 (double (apply max ys))
            bw (max 1.0 (- x1 x0))
            bh (max 1.0 (- y1 y0))
            diag (ec.math/sqrt (+ (* bw bw) (* bh bh)))
            aspect (/ bw bh)
            st0 (first strokes)
            spts (:points st0)
            sn (count spts)
            closed?
            (boolean
              (some (fn [st]
                      (let [sp (:points st)]
                        (when (>= (count sp) 5)
                          (let [[ax ay] (first sp) [bx by] (last sp)
                                end-d (ec.math/sqrt (+ (* (- bx ax) (- bx ax))
                                                       (* (- by ay) (- by ay))))]
                            (< end-d (* 0.38 diag))))))
                    strokes))
            ;; V-dip (checkmark ✓): starts mid-left, drops down to bottom vertex, rises higher right
            v-dip?
            (boolean
              (and (= (count strokes) 1) (>= sn 3) (> bw 12.0) (> bh 12.0)
                   (let [[ax ay] (first spts)
                         [bx by] (last spts)
                         [mi my] (reduce (fn [[bi by-max] i]
                                           (let [yy (double (second (nth spts i)))]
                                             (if (> yy by-max) [i yy] [bi by-max])))
                                         [0 -1e9] (range sn))
                         mx (double (first (nth spts mi)))]
                     (and (> mi 0) (< mi (dec sn))
                          (> (- my ay) (* 0.25 bh))
                          (> (- my by) (* 0.50 bh))
                          (> bx mx) (> mx ax)
                          (< by ay)))))
            ;; Right chevron (>): starts top-left, peaks at rightmost middle vertex, ends bottom-left
            chevron-right?
            (boolean
              (and (= (count strokes) 1) (>= sn 3) (> bw 12.0) (> bh 14.0) (not closed?)
                   (let [[ax ay] (first spts)
                         [bx by] (last spts)
                         [mi mx] (reduce (fn [[bi bx-max] i]
                                           (let [xx (double (first (nth spts i)))]
                                             (if (> xx bx-max) [i xx] [bi bx-max])))
                                         [0 -1e9] (range sn))
                         my (double (second (nth spts mi)))]
                     (and (> mi 0) (< mi (dec sn))
                          (> (- mx ax) (* 0.45 bw))
                          (> (- mx bx) (* 0.45 bw))
                          (> my ay) (< my by)
                          (> (- by ay) (* 0.50 bh))))))
            ;; Path length ratio distinguishes straight strike (—) from cursive
            path-len (if (>= sn 2)
                       (loop [i 1 acc 0.0]
                         (if (>= i sn)
                           acc
                           (let [[px0 py0] (nth spts (dec i))
                                 [px1 py1] (nth spts i)
                                 dx (- (double px1) (double px0))
                                 dy (- (double py1) (double py0))]
                             (recur (inc i) (+ acc (ec.math/sqrt (+ (* dx dx) (* dy dy))))))))
                       0.0)
            path-ratio (/ path-len (max 1.0 bw))
            flat? (and (= (count strokes) 1) (>= sn 2) (> bw 38.0) (> aspect 3.0)
                       (< bh 42.0) (< path-ratio 1.38))]
        {:strokes (count strokes) :aspect aspect :closed? closed?
         :v-dip? v-dip? :flat? flat? :chevron-right? chevron-right?
         :bbox [x0 y0 bw bh]}))))

(defn recognize-gesture
  "Use Enchant's relational `logic` (miniKanren) to classify handwritten Bullet
   Journal proofreader gestures: ✓ `:gesture/check`, — `:gesture/strike`,
   `>` `:gesture/migrate`, ○ `:gesture/circle`."
  [strokes]
  (let [{:keys [strokes aspect closed? v-dip? flat? chevron-right?]} (stroke-features strokes)
        shape-class (cond
                      v-dip?         :v-dip
                      chevron-right? :chevron-right
                      flat?          :flat-bar
                      (and (= strokes 1) closed? (> aspect 0.45) (< aspect 2.4)) :closed-loop
                      :else          :other)
        matches (mk/run 1 q
                  (mk/conde
                    [(mk/=== shape-class :v-dip)         (mk/=== q :gesture/check)]
                    [(mk/=== shape-class :chevron-right) (mk/=== q :gesture/migrate)]
                    [(mk/=== shape-class :flat-bar)      (mk/=== q :gesture/strike)]
                    [(mk/=== shape-class :closed-loop)   (mk/=== q :gesture/circle)]))]
    (first matches)))

;; ── Lightweight Self-Learning OCR Store (Font Prototypes + 1-Shot Teach) ─

(def default-alphabet
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+-=()/?!")

(defn- decode-entries [db]
  (->> (ddb/datoms db :aevt :ocr/uid)
       (mapv (fn [dt]
               (let [eid (nth dt 0)
                     m (reduce (fn [acc d2] (assoc acc (nth d2 1) (nth d2 2)))
                               {:db/id eid}
                               (ddb/datoms db :eavt eid))]
                 {:eid eid :uid (:ocr/uid m) :label (:ocr/label m)
                  :source (:ocr/source m) :aspect (:ocr/aspect m) :vec (:ocr/vec m)})))))

(defn- rebuild-index [conn]
  (let [entries (decode-entries (d/db conn))
        with-buf (mapv (fn [e] (assoc e :fbuf (ec.buf/f32-from-vec (normalize-vec (:vec e))))) entries)
        by-id (into {} (map (juxt :eid identity) with-buf))]
    {:by-id by-id
     :char-entries (filterv #(not= (:source %) :cursive) with-buf)
     :cursive-entries (filterv #(= (:source %) :cursive) with-buf)}))

(defn open-ocr-store
  "Build an in-memory OCR prototype index from the bundled serif/sans TTF font."
  [font]
  (let [conn (d/connect ocr-schema)
        tx (when font
             (vec (keep-indexed
                    (fn [i ch]
                      (let [s (str ch)
                            grid (raster/glyph->grid font s 16)]
                        (when (and grid (some pos? grid))
                          {:db/id (- -1 i)
                           :ocr/uid (str "font:" s)
                           :ocr/label s
                           :ocr/source :font
                           :ocr/aspect 0.8
                           :ocr/vec (normalize-vec grid)})))
                    default-alphabet)))]
    (when (seq tx) (d/transact! conn tx))
    {:conn conn :index (atom (rebuild-index conn)) :vocab (atom #{})}))

(defn seed-vocab! [store text]
  (let [words (remove #(< (count %) 2)
                      (str/split (or text "") #"[^A-Za-z0-9']+"))]
    (swap! (:vocab store) into words)))

(defn teach! [store strokes label]
  (let [lbl (str/trim (str label))
        cursive? (> (count lbl) 1)
        vec-emb (if cursive?
                  (cursive-embedding strokes)
                  (normalize-vec (raster/strokes->grid strokes 16)))
        uid (str (if cursive? "cursive:" "learned:") lbl ":" (ec.core.time/unix-now :millisecond))]
    (d/transact! (:conn store)
                 [{:db/id -1 :ocr/uid uid :ocr/label lbl
                   :ocr/source (if cursive? :cursive :learned)
                   :ocr/aspect (:aspect (stroke-features strokes))
                   :ocr/vec vec-emb}])
    (reset! (:index store) (rebuild-index (:conn store)))
    {:ok true :label lbl :mode (if cursive? :cursive :char)}))

(defn cluster-strokes [strokes]
  (if (empty? strokes)
    []
    (let [sorted (sort-by #(first (or (:bbox %) [0 0 0 0])) strokes)]
      (reduce
        (fn [clusters st]
          (let [[x y w h] (or (:bbox st) [0 0 1 1])
                x1 (+ x w) y1 (+ y h)
                last-c (peek clusters)]
            (if (and last-c
                     (<= x (+ (:x1 last-c) (max 14 (* 0.35 (- (:y1 last-c) (:y0 last-c))))))
                     (<= y (+ (:y1 last-c) 30))
                     (>= y1 (- (:y0 last-c) 30)))
              (conj (pop clusters)
                    {:strokes (conj (:strokes last-c) st)
                     :x0 (min (:x0 last-c) x) :x1 (max (:x1 last-c) x1)
                     :y0 (min (:y0 last-c) y) :y1 (max (:y1 last-c) y1)})
              (conj clusters {:strokes [st] :x0 x :x1 x1 :y0 y :y1 y1}))))
        []
        sorted))))

(defn recognize-strokes [store strokes]
  (if (empty? strokes)
    {:text "" :gesture nil :chars [] :mode :empty}
    (let [g (when (= (count strokes) 1) (recognize-gesture strokes))]
      (if g
        {:text "" :gesture g :chars [] :mode :gesture}
        (let [{:keys [by-id char-entries cursive-entries]} @(:index store)
              curs-hit (when (seq cursive-entries)
                         (let [hits (search-index (cursive-embedding strokes) cursive-entries 1)
                               [eid sc] (first hits)]
                           (when (and eid (>= sc 0.72))
                             {:label (:label (get by-id eid)) :score sc})))]
          (if curs-hit
            {:text (:label curs-hit) :score (:score curs-hit) :mode :cursive-learned :gesture nil :chars [curs-hit]}
            (let [clusters (cluster-strokes strokes)
                  chars (mapv (fn [cl]
                                (let [grid (raster/strokes->grid (:strokes cl) 16)
                                      hits (search-index grid char-entries 1)
                                      [eid sc] (first hits)
                                      e (when eid (get by-id eid))]
                                  {:label (or (:label e) "?") :score (or sc 0.0)}))
                              clusters)
                  avg-h (max 24.0 (/ (double (reduce + (map #(- (:y1 %) (:y0 %)) clusters)))
                                     (double (max 1 (count clusters)))))
                  txt (loop [i 0 out ""]
                        (if (>= i (count chars))
                          out
                          (let [gap (if (pos? i) (- (:x0 (nth clusters i)) (:x1 (nth clusters (dec i)))) 0)
                                sep (if (and (pos? i) (> gap (* 0.65 avg-h))) " " "")]
                            (recur (inc i) (str out sep (:label (nth chars i)))))))]
              {:text txt :mode :printed :gesture nil :chars chars})))))))

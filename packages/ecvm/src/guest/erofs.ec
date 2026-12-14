;; ecvm/guest/erofs.ec — build an EROFS image (uncompressed) from host files.
;;
;; The guest mounts it read-only; Linux pages in only what a sandbox touches,
;; and every VM can share one image file. Format: fs/erofs/erofs_fs.h.
;;
;;   (erofs/build! "/tmp/x.erofs"
;;     [[:tree "/nix/store/...-bash" "nix/store/...-bash"]   ; host dir/file -> image path
;;      [:file "init" {:data "#!/bin/sh..." :mode 0x1ed}]])  ; literal file
(ns ecvm.guest.erofs
  (:require [clojure.string :as str]))

(def BLK 4096)
(def MAGIC 0xE0F5E1E2)
(def META-BLK 1)

(def FT {:regular 1 :directory 2 :symlink 7})
(def IFMT {:regular 0x8000 :directory 0x4000 :symlink 0xa000})

(defn blocks-for [n] (quot (+ n (dec BLK)) BLK))

(defn parent-of [p]
  (let [i (str/last-index-of p "/")]
    (if (nil? i) "" (subs p 0 i))))

(defn base-of [p]
  (let [i (str/last-index-of p "/")]
    (if (nil? i) p (subs p (inc i)))))

;; ── Collect ─────────────────────────────────────────────────────────────

(defn add-node [nodes path node]
  (let [nodes (loop [nodes nodes p (parent-of path)]
                (if (or (= p "") (contains? nodes p))
                  nodes
                  (recur (assoc nodes p {:type :directory :mode 0x1ed}) (parent-of p))))]
    (assoc nodes path node)))

(defn stat-node [host st]
  (case (:type st)
    :directory {:type :directory :mode (bit-and (:mode st) 0xfff)}
    :symlink (let [[ok target] (ec.io.files/read-link host)]
               {:type :symlink :mode 0x1ff :data target})
    :regular {:type :regular :mode (bit-and (:mode st) 0xfff) :src host :size (:size st)}
    nil))

(defn walk [nodes host img]
  (let [[ok st] (ec.io.files/lstat host)
        node (stat-node host st)]
    (if (nil? node)
      nodes
      (let [nodes (add-node nodes img node)]
        (if (= :directory (:type node))
          (let [[ok entries] (ec.io.files/ls-stat host)]
            (reduce (fn [nodes e]
                      (let [h (str host "/" (:name e))
                            i (str img "/" (:name e))
                            n (stat-node h e)]
                        (cond
                          (nil? n) nodes
                          (= :directory (:type n)) (walk nodes h i)
                          :else (add-node nodes i n))))
                    nodes entries))
          nodes)))))

(defn collect [specs]
  (reduce (fn [nodes [kind a b]]
            (case kind
              :tree (walk nodes a b)
              :file (add-node nodes a {:type :regular :mode (:mode b 0x1a4) :data (:data b)
                                       :size (ec.data.bytes/size (ec.data.bytes/pack [:bytes (:data b)]))})
              :dir (add-node nodes a {:type :directory :mode 0x1ed})
              :symlink (add-node nodes a {:type :symlink :mode 0x1ff :data b})))
          {"" {:type :directory :mode 0x1ed}}
          specs))

;; ── Layout ──────────────────────────────────────────────────────────────

(defn children-index [nodes]
  (reduce (fn [m p] (if (= p "") m (update m (parent-of p) (fnil conj []) p)))
          {} (keys nodes)))

;; Breadth-first order from the root: root gets nid 0.
(defn bfs-order [kids]
  (loop [queue [""] out []]
    (if (empty? queue)
      out
      (let [p (first queue)]
        (recur (into (vec (rest queue)) (sort (get kids p []))) (conj out p))))))

;; Directory blocks: dirents {nid u64, nameoff u16, type u8, 0} then names.
(defn dir-blocks [entries]
  (loop [es entries blocks []]
    (if (empty? es)
      blocks
      (let [take-n (loop [k 0 used 0]
                     (if (>= k (count es))
                       k
                       (let [need (+ 12 (ec.str/byte-size (first (nth es k))))]
                         (if (> (+ used need) BLK) k (recur (inc k) (+ used need))))))
            chunk (take take-n es)
            names (map first chunk)
            offs (reductions + (* 12 take-n) (map ec.str/byte-size names))
            dirents (map (fn [[nm nid ft] off] (ec.data.bytes/pack [:u64 nid :u16 off :u8 ft :u8 0])) chunk offs)
            block (ec.data.bytes/pack [:bytes (ec.data.bytes/from-iolist (concat dirents (map (fn [n] (ec.data.bytes/pack [:bytes n])) names)))
                                  :pad-to BLK])]
        (recur (drop take-n es) (conj blocks block))))))

(defn layout [nodes]
  (let [kids (children-index nodes)
        order (bfs-order kids)
        nid (into {} (map-indexed (fn [i p] [p i]) order))
        meta-blocks (blocks-for (* 32 (count order)))
        data-start (+ META-BLK meta-blocks)]
    (loop [ps order blk data-start out []]
      (if (empty? ps)
        {:order out :blocks blk :nid nid}
        (let [p (first ps)
              n (get nodes p)
              n (assoc n :path p :nid (get nid p))
              n (if (= :directory (:type n))
                  (let [ents (sort-by first
                                      (concat [["." (get nid p) 2] [".." (get nid (if (= p "") "" (parent-of p))) 2]]
                                              (map (fn [c] [(base-of c) (get nid c) (FT (:type (get nodes c)))])
                                                   (get kids p []))))
                        bl (dir-blocks ents)]
                    (assoc n :dir bl :size (* BLK (count bl))))
                  n)
              n (if (= :symlink (:type n)) (assoc n :size (ec.str/byte-size (:data n))) n)
              nb (blocks-for (or (:size n) 0))]
          (recur (rest ps) (+ blk nb) (conj out (assoc n :blk blk))))))))

;; ── Write ───────────────────────────────────────────────────────────────

(defn inode-bytes [n]
  ;; compact inode, datalayout FLAT_PLAIN (0): i_format = 0
  (ec.data.bytes/pack [:u16 0 :u16 0
                  :u16 (bit-or (IFMT (:type n)) (:mode n))
                  :u16 (if (= :directory (:type n)) 2 1)
                  :u32 (or (:size n) 0)
                  :u32 0
                  :u32 (:blk n)
                  :u32 (inc (:nid n))
                  :u16 0 :u16 0 :u32 0]))

(defn superblock [root-nid inos blocks]
  (ec.data.bytes/pack [:u32 MAGIC :u32 0 :u32 0
                  :u8 12 :u8 0 :u16 root-nid
                  :u64 inos :u64 0 :u32 0
                  :u32 blocks :u32 META-BLK :u32 0
                  :bytes "ecvm-erofs-0001" :u8 0   ; uuid (16)
                  :bytes "ecvm" :zero 12           ; volume name (16)
                  :u32 0 :u16 0 :u16 0 :u16 0 :u8 0 :u8 0 :u32 0 :u64 0
                  :pad-to 128]))

(defn write-image! [path {:keys [order blocks]}]
  (let [fd (ec.kvm/open path :create)]
    (when (< fd 0) (throw (ex-info (str "erofs: cannot create " path) {})))
    (ec.kvm/ftruncate fd (* blocks BLK))
    (ec.kvm/pwrite fd 1024 (superblock 0 (count order) blocks))
    (ec.kvm/pwrite fd (* META-BLK BLK) (ec.data.bytes/from-iolist (map inode-bytes order)))
    (doseq [n order]
      (let [off (* (:blk n) BLK)]
        (cond
          (:dir n) (ec.kvm/pwrite fd off (ec.data.bytes/from-iolist (:dir n)))
          (= :symlink (:type n)) (ec.kvm/pwrite fd off (ec.data.bytes/pack [:bytes (:data n)]))
          (:src n) (let [in (ec.kvm/open (:src n))]
                     (when (pos? (:size n)) (ec.kvm/copy-range in 0 fd off (:size n)))
                     (ec.kvm/close in))
          (:data n) (ec.kvm/pwrite fd off (ec.data.bytes/pack [:bytes (:data n)])))))
    (ec.kvm/close fd)
    {:path path :inodes (count order) :bytes (* blocks BLK)}))

(defn build! [path specs]
  (write-image! path (layout (collect specs))))

;; Store paths of a Nix closure, via nix-store.
(defn closure [paths]
  (let [[out code] (ec.sys/cmd "nix-store" (into ["-qR"] paths))]
    (when-not (= code 0) (throw (ex-info "nix-store -qR failed" {:out out})))
    (vec (remove str/blank? (str/split-lines out)))))

(defn closure-specs [paths]
  (map (fn [p] [:tree p (subs p 1)]) (closure paths)))

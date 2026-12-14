;; ecvm/guest/cpio.ec — write a Linux initramfs (cpio "newc") from Enchant data.
;;
;; (cpio/archive [{:path "init" :mode (cpio/reg 0x1ed) :data bytes-or-string}
;;                {:path "dev" :mode (cpio/dir 0x1ed)}
;;                {:path "bin/sh" :mode (cpio/lnk 0x1ff) :data "busybox"}])
(ns ecvm.guest.cpio)

(def S-IFDIR 0x4000)
(def S-IFREG 0x8000)
(def S-IFLNK 0xa000)
(def S-IFCHR 0x2000)

(defn dir [perm] (bit-or S-IFDIR perm))
(defn reg [perm] (bit-or S-IFREG perm))
(defn lnk [perm] (bit-or S-IFLNK perm))

(defn pad4 [n] (mod (- 4 (mod n 4)) 4))

(defn to-bytes [x]
  (cond (nil? x) (ec.data.bytes/pack [])
        (string? x) (ec.data.bytes/pack [:bytes x])
        :else x))

(defn entry [ino {:keys [path mode data uid gid rdev-major rdev-minor]}]
  (let [body (to-bytes data)
        name (ec.data.bytes/pack [:bytes path :u8 0])
        header (format "070701%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x"
                       ino mode (or uid 0) (or gid 0) 1 0 (ec.data.bytes/size body)
                       0 0 (or rdev-major 0) (or rdev-minor 0) (ec.data.bytes/size name) 0)]
    [(ec.data.bytes/pack [:bytes header])
     name
     (ec.data.bytes/pack [:zero (pad4 (+ 110 (ec.data.bytes/size name)))])
     body
     (ec.data.bytes/pack [:zero (pad4 (ec.data.bytes/size body))])]))

(defn archive [entries]
  (ec.data.bytes/from-iolist
   (concat (mapcat (fn [i e] (entry (inc i) e)) (range) entries)
           (entry 0 {:path "TRAILER!!!" :mode 0}))))

(defn file-bytes [path]
  (let [fd (ec.kvm/open path)]
    (when (< fd 0) (throw (ex-info (str "cannot open " path) {:errno (- fd)})))
    (let [b (ec.kvm/pread fd 0 (ec.kvm/fsize fd))]
      (ec.kvm/close fd)
      b)))

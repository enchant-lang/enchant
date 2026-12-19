(ns remarkable.rm-format-test
  (:require [clojure.string :as str]
            [clojure.test :refer [deftest is testing]]
            [remarkable.rm-format :as rmf]))

(defn- u32-le-bytes [n]
  [(bit-and n 255)
   (bit-and (bit-shift-right n 8) 255)
   (bit-and (bit-shift-right n 16) 255)
   (bit-and (bit-shift-right n 24) 255)])

(deftest parse-rm-v5-binary-strokes-test
  (testing "Pure-Enchant IEEE-754 little-endian decoder parses .rm v5 stroke files"
    (let [hdr-str "reMarkable .lines file, version=5          "
          ;; 1 layer, 1 line (brush=17 fineliner, color=0 black, width=2.0f=0x40000000, 2 points)
          ;; Point 0: x=100.0f (0x42c80000), y=200.0f (0x43480000), speed=0, dir=0, width=0, pressure=0.5f (0x3f000000)
          ;; Point 1: x=150.0f (0x43160000), y=250.0f (0x437a0000), ... pressure=1.0f (0x3f800000)
          payload (vec (concat
                         (map int hdr-str)
                         (u32-le-bytes 1)          ; n_layers
                         (u32-le-bytes 1)          ; n_lines
                         (u32-le-bytes 17)         ; brush (fineliner)
                         (u32-le-bytes 0)          ; color (black)
                         (u32-le-bytes 0)          ; unk
                         (u32-le-bytes 0x40000000) ; width 2.0f
                         (u32-le-bytes 0)          ; unk2 (v5)
                         (u32-le-bytes 2)          ; n_pts
                         ;; pt 0 (24 bytes)
                         (u32-le-bytes 0x42c80000) ; x=100.0
                         (u32-le-bytes 0x43480000) ; y=200.0
                         (u32-le-bytes 0) (u32-le-bytes 0) (u32-le-bytes 0)
                         (u32-le-bytes 0x3f000000) ; p=0.5
                         ;; pt 1 (24 bytes)
                         (u32-le-bytes 0x43160000) ; x=150.0
                         (u32-le-bytes 0x437a0000) ; y=250.0
                         (u32-le-bytes 0) (u32-le-bytes 0) (u32-le-bytes 0)
                         (u32-le-bytes 0x3f800000))) ; p=1.0
          raw (ec.data.bytes/from-iolist (apply list payload))
          parsed (rmf/parse-rm-bytes raw)]
      (is (= 5 (:version parsed)))
      (is (= 1 (count (:strokes parsed))))
      (let [st (first (:strokes parsed))]
        (is (= :fineliner (:pen st)))
        (is (= 2 (count (:points st))))
        (is (= [100 200 0.5] (first (:points st))))
        (is (= [150 250 1.0] (second (:points st))))))))

(deftest scan-xochitl-directory-test
  (let [tmp (str "/tmp/ec-rm-xochitl-test-" (ec.core.time/unix-now :millisecond))]
    (ec.io.files/mkdir-p tmp)
    (try
      (ec.io.files/write (str tmp "/doc-1.metadata")
                      "{\"visibleName\":\"Morning Journal\",\"type\":\"DocumentType\",\"parent\":\"\",\"pinned\":true,\"lastModified\":\"1700000000000\"}")
      (ec.io.files/write (str tmp "/doc-1.content")
                      "{\"fileType\":\"notebook\",\"pageCount\":4}")
      (ec.io.files/write (str tmp "/doc-2.metadata")
                      "{\"visibleName\":\"Deleted Draft\",\"type\":\"DocumentType\",\"deleted\":true,\"parent\":\"trash\"}")
      (let [docs (rmf/scan-xochitl-library tmp)]
        (is (= 1 (count docs)))
        (is (= "Morning Journal" (:title (first docs))))
        (is (= :rm (:format (first docs))))
        (is (= 4 (:pages (first docs))))
        (is (true? (:pinned? (first docs)))))
      (finally
        (ec.io.files/rm-rf tmp)))))

(deftest calibre-pdf-brief-generation-test
  (let [tmp (str "/tmp/ec-rm-pdf-test-" (ec.core.time/unix-now :millisecond) ".pdf")]
    (try
      (let [res (rmf/generate-brief-pdf! "Xochitl Dual-Waveform Architecture"
                                         "Per-rectangle DU ink paired with flashless GL16 typography on reMarkable 2."
                                         tmp)
            raw (ec.io.files/read tmp)]
        (is (true? (:ok res)))
        (is (pos? (:bytes res)))
        (is (str/starts-with? raw "%PDF-1.4"))
        (is (str/includes? raw "%%EOF")))
      (finally
        (try (ec.io.files/rm tmp) (catch _ nil))))))

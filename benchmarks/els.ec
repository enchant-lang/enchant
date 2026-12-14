;; benchmarks/els.ec — Pure-Enchant `ls` with full GNU `ls -la` / `-laS` column parity.
;; Build shaken image:
;;   enchant-native image benchmarks/els.ec -o /tmp/els.ecimg --shake --root=els/main
;; Build standalone executable:
;;   enchant-native image benchmarks/els.ec -o /tmp/els-standalone --shake --standalone --root=els/main
(ns els)

(defn parse-args [argv]
  (loop [i 0 n (count argv) long? false all? false by-size? false dir "."]
    (if (>= i n)
      {:long? long? :all? all? :by-size? by-size? :dir dir}
      (let [a (nth argv i)]
        (if (ec.str/starts-with? a "-")
          (recur (inc i) n
                 (or long? (ec.str/contains? a "l"))
                 (or all? (ec.str/contains? a "a"))
                 (or by-size? (ec.str/contains? a "S"))
                 dir)
          (recur (inc i) n long? all? by-size? a))))))

(defn fmt-mode [ftype mode]
  (let [tc (cond (= ftype :directory) "d"
                 (= ftype :symlink) "l"
                 :else "-")
        r1 (if (not= 0 (bit-and mode 256)) "r" "-")
        w1 (if (not= 0 (bit-and mode 128)) "w" "-")
        x1 (if (not= 0 (bit-and mode 64))  "x" "-")
        r2 (if (not= 0 (bit-and mode 32))  "r" "-")
        w2 (if (not= 0 (bit-and mode 16))  "w" "-")
        x2 (if (not= 0 (bit-and mode 8))   "x" "-")
        r3 (if (not= 0 (bit-and mode 4))   "r" "-")
        w3 (if (not= 0 (bit-and mode 2))   "w" "-")
        x3 (if (not= 0 (bit-and mode 1))   "x" "-")]
    (str tc r1 w1 x1 r2 w2 x2 r3 w3 x3)))

(defn pad-left [s width]
  (let [len (count s)]
    (if (>= len width)
      s
      (loop [i len acc s]
        (if (>= i width) acc (recur (inc i) (str " " acc)))))))

(defn fmt-long-line [e]
  (let [m (fmt-mode (:type e) (:mode e))
        nl (pad-left (str (:nlink e)) 2)
        usr (:user e)
        grp (:group e)
        sz (pad-left (str (:size e)) 8)
        ts (ec.core.time/strftime (nth (ec.core.time/from-unix (:mtime e)) 1) "%b %e %H:%M")
        nm (:name e)
        lt (:link-target e)]
    (if lt
      [m " " nl " " usr " " grp " " sz " " ts " " nm " -> " lt "\n"]
      [m " " nl " " usr " " grp " " sz " " ts " " nm "\n"])))

(defn sum-blocks-1k [entries]
  (loop [i 0 n (count entries) acc 0]
    (if (>= i n)
      (quot acc 2)
      (recur (inc i) n (+ acc (:blocks (nth entries i)))))))

(defn run-plain [dir all?]
  (let [names (ec.io.files/ls dir)
        filtered (if all?
                   names
                   (loop [i 0 n (count names) acc []]
                     (if (>= i n)
                       acc
                       (let [nm (nth names i)]
                         (recur (inc i) n (if (ec.str/starts-with? nm ".") acc (conj acc nm)))))))]
    (when (> (count filtered) 0)
      (ec.sys/write-iolist [(ec.str/join "\n" filtered) "\n"]))))

(defn main []
  (let [opts (parse-args (ec.sys/argv))
        dir (:dir opts)
        all? (:all? opts)]
    (if (:long? opts)
      (let [res (ec.io.files/ls-stat dir {:all all? :include-dots all? :read-links true :resolve-names true})
            entries (nth res 1)
            ordered (if (:by-size? opts) (sort-by :size > entries) entries)
            total-line ["total " (str (sum-blocks-1k ordered)) "\n"]
            lines (mapv fmt-long-line ordered)]
        (ec.sys/write-iolist [total-line lines]))
      (run-plain dir all?))))

(ns logic.kernel.decimal)

;; A bounded accelerator for canonical natural literals. No host conversion
;; of the whole number. A missing result leaves the ordinary equations live.
(def ^:private digits 256)
(def ^:private base 1000000)

(defn- bounded [s] (when (<= (count s) digits) s))

(defn less? [x y]
  (let [a (str x) b (str y)]
    (if (= (count a) (count b)) (neg? (compare a b)) (< (count a) (count b)))))

(defn- pad6 [n]
  (let [s (str n) k (count s)]
    (case k 6 s 5 (str "0" s) 4 (str "00" s) 3 (str "000" s) 2 (str "0000" s) (str "00000" s))))

(defn- to-limbs [s]
  ;; Little-endian base-10^6 limbs; each limb is 0..999999 so limb*limb < 10^12 << 2^62.
  (loop [end (count s) out []]
    (if (<= end 0) out
      (let [start (max 0 (- end 6))]
        (recur start (conj out (parse-long (subs s start end))))))))

(defn- trim-limbs [xs]
  (loop [n (count xs)]
    (if (and (> n 1) (zero? (nth xs (dec n))))
      (recur (dec n))
      (subvec xs 0 n))))

(defn- from-limbs [xs]
  (let [xs (trim-limbs xs) top (dec (count xs))]
    (loop [i (dec top) acc (str (nth xs top))]
      (if (neg? i) acc
        (recur (dec i) (str acc (pad6 (nth xs i))))))))

(defn- add-limbs [a b]
  (let [na (count a) nb (count b) m (max na nb)]
    (loop [i 0 carry 0 out []]
      (if (= i m)
        (if (zero? carry) out (conj out carry))
        (let [s (+ carry (if (< i na) (nth a i) 0) (if (< i nb) (nth b i) 0))]
          (if (>= s base)
            (recur (inc i) 1 (conj out (- s base)))
            (recur (inc i) 0 (conj out s))))))))

(defn- sub-limbs [a b]
  (let [na (count a) nb (count b)]
    (loop [i 0 borrow 0 out []]
      (if (= i na)
        (trim-limbs out)
        (let [d (- (nth a i) borrow (if (< i nb) (nth b i) 0))]
          (if (neg? d)
            (recur (inc i) 1 (conj out (+ d base)))
            (recur (inc i) 0 (conj out d))))))))

(defn- mul-limbs [a b]
  (let [na (count a) nb (count b) total (+ na nb)]
    (loop [i 0 acc (vec (repeat total 0))]
      (if (= i na)
        (trim-limbs acc)
        (let [ai (nth a i)]
          (if (zero? ai)
            (recur (inc i) acc)
            (recur (inc i)
                   (loop [j 0 carry 0 res acc]
                     (if (= j nb)
                       (if (zero? carry) res (assoc res (+ i j) (+ (nth res (+ i j)) carry)))
                       (let [k (+ i j)
                             v (+ (nth res k) (* ai (nth b j)) carry)]
                         (recur (inc j) (quot v base) (assoc res k (rem v base)))))))))))))

(defn- multiply [a b]
  (cond
    (or (= a "0") (= b "0")) "0"
    (> (+ (count a) (count b)) (inc digits)) nil
    :else (bounded (from-limbs (mul-limbs (to-limbs a) (to-limbs b))))))

(defn- power [base-s exponent]
  (when (and (<= (count exponent) 4) (<= (parse-long exponent) 1024))
    (loop [x base-s n (parse-long exponent) acc "1"]
      (cond
        (zero? n) acc
        (= 1 n) (multiply acc x)
        :else (when-let [square (multiply x x)]
                (when-let [next-acc (if (even? n) acc (multiply acc x))]
                  (recur square (quot n 2) next-acc)))))))

(defn- canonical [s]
  (loop [i 0]
    (if (and (< (inc i) (count s)) (= "0" (subs s i (inc i))))
      (recur (inc i)) (subs s i))))

(defn- divide [a b]
  (when-not (= "0" b)
    (let [bl (to-limbs b)]
      ;; Before each shift r < b. The next quotient digit is at most 9.
      (loop [i 0 q "" r "0"]
        (if (= i (count a)) [(canonical q) r]
          (let [next-r (canonical (str r (subs a i (inc i))))
                [d tail] (loop [v next-r d 0]
                           (if (less? v b) [d v]
                             (recur (from-limbs (sub-limbs (to-limbs v) bl)) (inc d))))]
            (recur (inc i) (str q d) tail)))))))

(defn- natural? [s]
  (and (seq s) (or (= s "0") (not= "0" (subs s 0 1)))
       (every? #(<= 48 % 57) (String/to_charlist s))))

(defn calculate [op x y]
  (let [a (bounded (str x)) b (bounded (str y))]
    (when (and a b (natural? a) (natural? b))
      (case op
        "add" (bounded (from-limbs (add-limbs (to-limbs a) (to-limbs b))))
        "sub" (if (less? a b) "0" (from-limbs (sub-limbs (to-limbs a) (to-limbs b))))
        "mul" (multiply a b)
        "pow" (power a b)
        "div" (first (divide a b))
        "mod" (second (divide a b))
        nil))))

(ns logic.kernel.decimal)

;; A bounded accelerator for canonical natural literals. No host conversion
;; of the whole number. A missing result leaves the ordinary equations live.
(def ^:private digits 256)

(defn- bounded [s] (when (<= (count s) digits) s))

(defn less? [x y]
  (let [a (str x) b (str y)]
    (if (= (count a) (count b)) (neg? (compare a b)) (< (count a) (count b)))))

(defn- digit [s i]
  (if (neg? i) 0 (parse-long (subs s i (inc i)))))

(defn- canonical [s]
  (loop [i 0]
    (if (and (< (inc i) (count s)) (= "0" (subs s i (inc i))))
      (recur (inc i)) (subs s i))))

;; a + factor * b. Subtraction requires a >= b. A single decimal
;; carry suffices for every factor in [-1,9].
(defn- accumulate [a b factor]
  (loop [i (dec (count a)) j (dec (count b)) carry 0 result ""]
    (if (and (neg? i) (neg? j))
      (canonical (if (zero? carry) result (str carry result)))
      (let [n (+ carry (digit a i) (* factor (digit b j)))]
        (recur (dec i) (dec j) (if (neg? n) -1 (quot n 10))
               (str (mod n 10) result))))))

(defn- multiply [a b]
  (cond
    (or (= a "0") (= b "0")) "0"
    (> (+ (count a) (count b)) (inc digits)) nil
    (< (count a) (count b)) (multiply b a)
    :else (bounded (reduce (fn [acc i] (accumulate (str acc "0") a (digit b i)))
                           "0" (range (count b))))))

(defn- power [base exponent]
  (when (and (<= (count exponent) 4) (<= (parse-long exponent) 1024))
    (loop [x base n (parse-long exponent) acc "1"]
      (cond
        (zero? n) acc
        (= 1 n) (multiply acc x)
        :else (when-let [square (multiply x x)]
                (when-let [next-acc (if (even? n) acc (multiply acc x))]
                  (recur square (quot n 2) next-acc)))))))

(defn- divide [a b]
  (when-not (= "0" b)
    ;; Before each shift r < b. The next quotient digit is at most 9.
    (loop [i 0 q "" r "0"]
      (if (= i (count a)) [(canonical q) r]
        (let [[d tail] (loop [v (canonical (str r (digit a i))) d 0]
                         (if (less? v b) [d v]
                           (recur (accumulate v b -1) (inc d))))]
          (recur (inc i) (str q d) tail))))))

(defn- natural? [s]
  (and (seq s) (or (= s "0") (not= "0" (subs s 0 1)))
       (every? #(<= 48 % 57) (String/to_charlist s))))

(defn calculate [op x y]
  (let [a (bounded (str x)) b (bounded (str y))]
    (when (and a b (natural? a) (natural? b))
      (case op
        "add" (bounded (accumulate a b 1))
        "sub" (if (less? a b) "0" (accumulate a b -1))
        "mul" (multiply a b)
        "pow" (power a b)
        "div" (first (divide a b))
        "mod" (second (divide a b))
        nil))))

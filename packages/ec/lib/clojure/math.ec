;; Pure-Enchant `clojure.math` implementation over IEEE-754 bit ops (`ec.float/*`)
;; and thin elementary transcendental intrinsics (`ec.math/*`).
(ns ^:native clojure.math)

(def E 2.718281828459045)
(def PI 3.141592653589793)

(defn ^:private check-long-exact [n]
  (if (or (> n Long/MAX_VALUE) (< n Long/MIN_VALUE))
    (throw (ex-info "ArithmeticException: long overflow" {:type :arithmetic-exception :value n}))
    n))

(defn sin [a] (ec.math/sin a))
(defn cos [a] (ec.math/cos a))
(defn tan [a] (ec.math/tan a))
(defn asin [a] (ec.math/asin a))
(defn acos [a] (ec.math/acos a))
(defn atan [a] (ec.math/atan a))
(defn atan2 [y x] (ec.math/atan2 y x))
(defn sinh [x] (ec.math/sinh x))
(defn cosh [x] (ec.math/cosh x))
(defn tanh [x] (ec.math/tanh x))

(defn to-radians [deg]
  (* (double deg) (/ PI 180.0)))

(defn to-degrees [rad]
  (* (double rad) (/ 180.0 PI)))

(defn exp [a] (ec.math/exp a))
(defn expm1 [x] (ec.math/expm1 x))
(defn log [a] (ec.math/log a))
(defn log10 [a] (ec.math/log10 a))
(defn log1p [x] (ec.math/log1p x))
(defn sqrt [a] (ec.math/sqrt a))
(defn cbrt [a] (ec.math/cbrt a))
(defn hypot [x y] (ec.math/hypot x y))
(defn ceil [a] (ec.math/ceil a))
(defn floor [a] (ec.math/floor a))
(defn rint [a] (ec.math/rint a))
(defn IEEE-remainder [dividend divisor] (ec.math/ieee-remainder dividend divisor))

(defn pow [a b]
  (let [fa (double a)
        fb (double b)]
    (cond
      (or (NaN? fa) (NaN? fb)) ##NaN
      ;; Java Math.pow(±1.0, ±Inf) is NaN (differs from IEEE-754-2008 pow)
      (and (or (== fa 1.0) (== fa -1.0)) (infinite? fb)) ##NaN
      :else (ec.math/pow fa fb))))

(defn round [a]
  (let [fa (double a)]
    (cond
      (NaN? fa) 0
      (<= fa (double Long/MIN_VALUE)) Long/MIN_VALUE
      (>= fa (double Long/MAX_VALUE)) Long/MAX_VALUE
      :else (long (ec.math/floor (+ fa 0.5))))))

(defn random []
  (rand/uniform))

(defn add-exact [x y]
  (check-long-exact (+ (long x) (long y))))

(defn subtract-exact [x y]
  (check-long-exact (- (long x) (long y))))

(defn multiply-exact [x y]
  (check-long-exact (* (long x) (long y))))

(defn increment-exact [a]
  (check-long-exact (+ (long a) 1)))

(defn decrement-exact [a]
  (check-long-exact (- (long a) 1)))

(defn negate-exact [a]
  (check-long-exact (- (long a))))

(defn floor-div [x y]
  (let [lx (long x)
        ly (long y)]
    (if (and (= lx Long/MIN_VALUE) (= ly -1))
      Long/MIN_VALUE
      (let [q (quot lx ly)
            r (rem lx ly)]
        (if (and (not (= r 0)) (not (= (< lx 0) (< ly 0))))
          (- q 1)
          q)))))

(defn floor-mod [x y]
  (let [lx (long x)
        ly (long y)
        r (rem lx ly)]
    (if (and (not (= r 0)) (not (= (< lx 0) (< ly 0))))
      (+ r ly)
      r)))

(defn get-exponent [d]
  (let [bits (ec.float/to-bits (double d))
        biased (bit-and (bit-shift-right bits 52) 0x7FF)]
    (- biased 1023)))

(defn ulp [d]
  (let [fa (double d)]
    (cond
      (NaN? fa) ##NaN
      (infinite? fa) ##Inf
      (zero? fa) Double/MIN_VALUE
      :else
      (let [exp (get-exponent fa)]
        (cond
          (<= exp -1022) Double/MIN_VALUE
          (>= (- exp 52) -1022)
          (ec.float/from-bits (bit-shift-left (+ (- exp 52) 1023) 52))
          :else
          (ec.float/from-bits (bit-shift-left 1 (+ exp 1022))))))))

(defn signum [d]
  (let [fa (double d)]
    (cond
      (NaN? fa) ##NaN
      (zero? fa) fa
      (> fa 0.0) 1.0
      :else -1.0)))

(defn copy-sign [magnitude sign]
  (let [mbits (bit-and (ec.float/to-bits (double magnitude)) Long/MAX_VALUE)
        sbit (bit-and (ec.float/to-bits (double sign)) Long/MIN_VALUE)]
    (ec.float/from-bits (bit-or mbits sbit))))

(defn next-up [d]
  (let [fa (double d)]
    (cond
      (NaN? fa) ##NaN
      (= fa ##Inf) ##Inf
      (zero? fa) Double/MIN_VALUE
      (> fa 0.0) (ec.float/from-bits (+ (ec.float/to-bits fa) 1))
      :else (ec.float/from-bits (- (ec.float/to-bits fa) 1)))))

(defn next-down [d]
  (let [fa (double d)]
    (cond
      (NaN? fa) ##NaN
      (= fa ##-Inf) ##-Inf
      (zero? fa) (- Double/MIN_VALUE)
      (> fa 0.0) (ec.float/from-bits (- (ec.float/to-bits fa) 1))
      :else (ec.float/from-bits (+ (ec.float/to-bits fa) 1)))))

(defn next-after [start direction]
  (let [fs (double start)
        fd (double direction)]
    (cond
      (or (NaN? fs) (NaN? fd)) ##NaN
      (== fs fd) fd
      (< fs fd) (next-up fs)
      :else (next-down fs))))

(defn scalb [d scale-factor]
  (let [fa (double d)
        sf (long scale-factor)]
    (cond
      (or (NaN? fa) (infinite? fa) (zero? fa) (= sf 0)) fa
      :else
      (let [p512 (ec.float/from-bits (bit-shift-left (+ 512 1023) 52))
            m512 (ec.float/from-bits (bit-shift-left (+ -512 1023) 52))]
        (loop [acc fa s sf]
          (cond
            (> s 512) (recur (* acc p512) (- s 512))
            (< s -512) (recur (* acc m512) (+ s 512))
            :else (* acc (ec.float/from-bits (bit-shift-left (+ s 1023) 52)))))))))

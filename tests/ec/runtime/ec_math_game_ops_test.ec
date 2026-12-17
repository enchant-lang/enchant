(ns runtime.ec-math-game-ops-test
  "Regression test for native `ec.math/{log2,clamp,lerp,smoothstep}` builtins.")

(assert (< (abs (- (ec.math/log2 8.0) 3.0)) 1.0e-12))
(assert (< (abs (- (ec.math/log2 1.0) 0.0)) 1.0e-12))
(assert (= 0.0 (ec.math/clamp -5.0 0.0 1.0)))
(assert (= 1.0 (ec.math/clamp 4.2 0.0 1.0)))
(assert (= 0.5 (ec.math/clamp 0.5 0.0 1.0)))
(assert (= 15.0 (ec.math/lerp 10.0 20.0 0.5)))
(assert (= 0.0 (ec.math/smoothstep 0.0 1.0 -0.2)))
(assert (= 0.5 (ec.math/smoothstep 0.0 1.0 0.5)))
(assert (= 1.0 (ec.math/smoothstep 0.0 1.0 1.5)))
:ok

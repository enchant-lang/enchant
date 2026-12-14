;; benchmarks/master_vision_bench.ec — Reproducible benchmark suite for the Master Vision PR.
;; Measures: ByteBuf vs str concat, ec.str/join, ec.io.files/ls-stat, native sort-by, and Loom render-tui.
(ns bench.master-vision
  (:require [clojure.string :as str]
            [ui.render.engine.surface.targets :as tui]
            [dev.cli :as cli]
            [dev.build.tasks :as tasks]))

(defn now-ms [] (ec.core.time/monotonic :millisecond))

(defn bench [label f]
  (let [t0 (now-ms)
        res (f)
        dt (- (now-ms) t0)]
    {:label label :ms dt :result res}))

(defn fill-bytebuf-jit! [b n]
  (loop [i 0]
    (if (>= i n)
      b
      (do
        (ec.buf/push! b "item-")
        (ec.buf/push! b i)
        (ec.buf/push-u8! b 10)
        (recur (inc i))))))

(defn bench-bytebuf [n]
  ;; Warm up fill-bytebuf-jit! into Tier-1 x86-64 Value JIT (60-call threshold)
  (dotimes [_ 65]
    (let [wb (ec.buf/new 16)]
      (fill-bytebuf-jit! wb 1)
      (ec.buf/freeze wb)))
  (let [b (ec.buf/new (* n 8))]
    (fill-bytebuf-jit! b n)
    (count (ec.buf/freeze b))))

(defn bench-str-join [n]
  (let [xs (mapv #(str "item-" %) (range n))]
    (count (ec.str/join "\n" xs))))

(defn bench-sort-by [n]
  (let [xs (mapv (fn [i] {:id i :score (rem (* i 7919) n) :name (str "fn-" i)}) (range n))]
    (count (sort-by :score xs))))

(defn bench-ls-stat []
  (count (tasks/scan-tree-stat "runtime/library/ec")))

(defn bench-loom-cli [iters]
  (loop [i 0 acc 0]
    (if (>= i iters)
      acc
      (recur (inc i) (+ acc (count (cli/render-root-help "ec" {:color? true :palette :workstation :truecolor? true})))))))

(defn main []
  (let [rows [(bench "ec.buf/* linear ByteBuf (5,000 chunks)" #(bench-bytebuf 5000))
              (bench "ec.str/join zero-alloc (5,000 strings)" #(bench-str-join 5000))
              (bench "sort-by :score keyword fast path (5,000 maps)" #(bench-sort-by 5000))
              (bench "ec.io.files/ls-stat parallel tree scan (runtime/library/ec)" #(bench-ls-stat))
              (bench "Loom render-tui truecolor root help (20x)" #(bench-loom-cli 20))]]
    (println
      (tui/render-tui
        [:div {:look [:stack]}
         [:div {:look {:type :title :tone :accent}} "✦ Enchant Master Vision Benchmarks"]
         ""
         [:div {:look [:stack :pad [:none :tight]]}
          (for [r rows]
            [:row {:look [:row :gap :tight]}
             [:span {:look {:type :mono :tone :info} :width 48} (:label r)]
             [:span {:look {:type :heading :tone :success} :width 10 :align :right} (str (:ms r) " ms")]
             [:span {:look {:ink :muted}} (str "(out=" (:result r) ")")]])]]
        {:palette :workstation}))))

(main)

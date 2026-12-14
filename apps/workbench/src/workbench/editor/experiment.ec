;; Closed, bounded arithmetic on reader data. Shared with the browser node.
(ns workbench.editor.experiment)
(defn expand-step [v step last?]
  (let [call (if (vector? step) step [step])]
    (if last? (conj call v) (into [(first call) v] (rest call)))))

(defn compute [fns locals x budget trace]
  (when (< (swap! budget dec) 0) (throw "Step limit"))
  (cond
    (number? x) x
    (string? x) (or (get locals x) (throw "Unknown name"))
    :else
    (let [h (first x)]
      (if (or (= h "->") (= h "->>"))
        (compute fns locals (reduce #(expand-step %1 %2 (= h "->>")) (second x) (subvec x 2)) budget trace)
        (let [args (mapv #(compute fns locals % budget trace) (rest x)) n (count args) f (get fns h)
              value (cond
                      (and (= h "inc") (= n 1)) (inc (first args))
                      (and (= h "dec") (= n 1)) (dec (first args))
                      (and (= h "*") (= n 2)) (* (first args) (second args))
                      (and (= h "+") (= n 2)) (+ (first args) (second args))
                      (and (= h "-") (= n 2)) (- (first args) (second args))
                      (and (vector? f) (= n (count (get f 2))))
                      (compute fns (zipmap (get f 2) args) (get f 3) budget trace)
                      :else (throw "Unsupported expression"))]
          (when-not (<= -100000000 value 100000000) (throw "Outside witness range"))
          (swap! trace conj {:call h :inputs args :value value})
          value)))))

(defn observe [fns id want expression]
  (try
    (let [budget (atom 128) trace (atom [])
          expected (compute fns {} want budget (atom []))
          actual (compute fns {} expression budget trace)]
      {:id id :steps @trace :expected expected :actual actual
       :verdict (if (= expected actual) :proven :refuted)})
    (catch _ {:id id :verdict :unknown})))

(defn run [program]
  (mapv (fn [[id want expression]] (observe (:fns program) id want expression)) (:checks program)))

(defn probe [program n]
  (let [[id want expr] (first (:checks program))]
    (when (and (vector? expr) (= 2 (count expr)) (number? (second expr)))
      (observe (:fns program) id want [(first expr) n]))))

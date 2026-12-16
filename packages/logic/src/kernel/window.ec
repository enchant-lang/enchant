(ns logic.kernel.window (:require [logic.lean :as lean]))

;; A batch contains only opaque theorems. Every member must be
;; independent of earlier members in both its type and its proof.
;; A malformed reference is left for the sequential checker to report.
(defn- needs-prior? [graph data names]
  (when (seq names)
    (try
      (let [uses (lean/term-reader graph
                   (fn [_ node children _]
                     (or (and (contains? #{:const :project} (first node)) (contains? names (second node)))
                         (some true? children))))]
        (or (uses (get data "type")) (uses (get data "value"))))
      (catch Exception _ true))))

;; Send only a completion signal. Read the judgment from the cell
;; created for that job. A missing result aborts the entire audit.
(defn- launch [check state item]
  (let [slot (atom nil)
        task (Task/async (fn [] (reset! slot (check state item)) true))]
    [task slot]))

(defn- finish [[task slot]]
  (Task/await task :infinity)
  (or @slot (throw (ex-info "Missing local judgment" {:reason :worker}))))

(defn- flush-group [step check publish state pending]
  (case (count pending)
    0 state
    1 (let [[g row] (first pending)] (step state g row))
    (let [jobs (atom [])]
      (try
        (doseq [item (pop pending)]
          (swap! jobs conj (launch check state item)))
        (let [last-result (check state (peek pending))
              results (mapv finish @jobs)]
          (reset! jobs [])
          (publish (reduce publish state results) last-result))
        (finally
          (doseq [[task _] @jobs] (Task/shutdown task)))))))

(defn fold [path width initial step check publish eligible?]
  (let [flush #(flush-group step check publish %1 %2)
        collect (fn [[state pending names] graph row]
                  (let [[tag data] (first row)
                        name (when (= "thm" tag) (lean/name-at graph (get data "name")))]
                    (if (and name (eligible? name))
                      (let [item [graph row name]]
                        (if (or (= width (count pending)) (needs-prior? graph data names))
                          [(flush state pending) [item] (conj #{} name)]
                          [state (conj pending item) (conj names name)]))
                      [(step (flush state pending) graph row) [] #{}])))
        [g [state pending]] (lean/fold-file path collect [initial [] #{}])]
    [g (flush state pending)]))

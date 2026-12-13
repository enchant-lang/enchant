(ns ^:native ec.dev.check.test)

(def *examples* (atom []))

(defn clear-examples! []
  (reset! *examples* []))

(defn register-example! [name f expected]
  (swap! *examples* (fn [xs]
                      (let [next (conj xs {:name name :fn f :expected expected})]
                        (if (> (count next) 512)
                          (subvec next 1)
                          next))))
  name)

(defmacro defexample [name expr expected]
  `(ec.dev.check.test/register-example! ~(str name) (fn [] ~expr) ~expected))

(defn run-examples! []
  (let [exs @*examples*
        results (mapv (fn [ex]
                        (let [actual ((:fn ex))
                              ok (= actual (:expected ex))]
                          {:name (:name ex)
                           :ok ok
                           :actual actual
                           :expected (:expected ex)}))
                      exs)
        failed (vec (filter (fn [r] (not (:ok r))) results))]
    (when (> (count failed) 0)
      (throw (str "ec.dev.check.test/run-examples! failed: " failed)))
    {:ok true
     :passed (count results)
     :failed 0
     :results results}))

(defn assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "assert-eq! failed [" label "]: expected=" expected " actual=" actual)))
  true)

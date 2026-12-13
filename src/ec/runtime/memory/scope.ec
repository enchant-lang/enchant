(ns ec.runtime.memory.scope)

(defn with-cell
  "Borrow a native atom for f. The handle and closures using it must stay inside f."
  [initial f]
  (let [cell (atom initial)]
    (try (f cell)
         (finally (ec.atom/dispose! cell)))))

(defmacro turn-loop
  "Expand a daemon loop once so each turn executes the same expanded forms."
  [& body]
  (ec.env/macroexpand-all (list* 'loop [] body)))

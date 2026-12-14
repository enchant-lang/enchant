;; Pure-Enchant `clojure.stacktrace` implementation.

(ns clojure.stacktrace)

(defn root-cause
  "Returns the last 'cause' Throwable in a chain of Throwables."
  [tr]
  (loop [t tr]
    (let [c (when (map? t) (:cause t))]
      (if c (recur c) t))))

(defn print-trace-element
  "Prints a Clojure-oriented view of one element in a stack trace."
  [e]
  (println (str "    at " (if (map? e)
                            (str (or (:fn e) (:class e) "<unknown>")
                                 " (" (or (:file e) "NO_SOURCE_FILE")
                                 ":" (or (:line e) -1) ")")
                            (str e)))))

(defn print-throwable
  "Prints the class and message of a Throwable."
  [tr]
  (let [msg (cond
              (map? tr) (or (:message tr) (pr-str tr))
              :else (str tr))]
    (println (str "Exception: " msg))))

(defn print-stack-trace
  "Prints a Clojure-oriented stack trace of tr, a Throwable.
   Prints a maximum of n stack frames (default: unlimited)."
  ([tr] (print-stack-trace tr nil))
  ([tr n]
   (print-throwable tr)
   (let [st (when (map? tr) (:trace tr))
         frames (if (and n (seq st)) (take n st) st)]
     (doseq [el frames]
       (print-trace-element el)))))

(defn print-cause-trace
  "Like print-stack-trace but prints chained exceptions (causes)."
  ([tr] (print-cause-trace tr nil))
  ([tr n]
   (print-stack-trace tr n)
   (when-let [cause (when (map? tr) (:cause tr))]
     (print "Caused by: ")
     (recur cause n))))

(defn e
  "REPL utility. Prints a brief stack trace for the root cause of the most recent exception."
  []
  (println "No recent exception."))

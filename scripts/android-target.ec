(require '[compiler.targets.android :as android])
(println (:triple (android/target (first (ec.sys/argv)))))

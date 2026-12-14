(ns test.ec.compiler.smell-test
  (:require [dev.migrate :as smell]
            [dev.test :as test]))

(test/assert-eq! "fix conditional without changing adjacent comments"
  (smell/fix-source "(if (not ok?) a b) ; remains") "(if-not ok? a b) ; remains")
(test/assert-eq! "custom rule engine still works"
  (:source (smell/fix-forms-source (smell/all-rules) "(if (not p) a b)"))
  "(if-not p a b)")
(let [before "ec.fs/read\n#+begin_src enchant\n(ns demo (:require [ec.fs :as fs]))\n(fs/read \"ec.fs\")\n#+end_src\n"
      after "ec.fs/read\n#+begin_src enchant\n(ns demo (:require [ec.io.files :as fs]))\n(fs/read \"ec.fs\")\n#+end_src\n"]
  (test/assert-eq! "migrate only code in Org" (smell/migrate "a.ec.org" before) after)
  (test/assert-eq! "second migration is a no-op" (smell/migrate "a.ec.org" after) after))

(test/assert-eq! "tuple index remains one-based"
  (ec.core.collections.tuple/element-at-1 2 (ec.core.collections.tuple/from-list (list 4 7))) 7)
(test/assert-eq! "replace tuple slot"
  (ec.core.collections.tuple/replace-at-1 2 (tuple 1 2) 3) (tuple 1 3))
(test/assert-eq! "lookup keeps key first" (ec.core.collections.map/lookup :x {:x 42}) 42)
(test/assert-eq! "numeric equivalence" (ec.core.compare/equivalent? 1 1.0) true)
(test/assert-eq! "exact comparison" (ec.core.compare/= 1 1.0) false)
(test/assert-eq! "read real closure arity"
  (ec.core.functions/function-info (fn [x y] x) :arity) (tuple :arity 2))
(test/assert-eq! "dynamic invocation"
  (ec.core.functions/apply (fn [x] (+ x 1)) [41]) 42)
(test/assert-eq! "calling process is alive"
  (ec.system.process/alive? (ec.system.process/self)) true)
(test/assert-eq! "native word size is measured"
  (some? (some #{4 8} [(ec.system/info :wordsize)])) true)

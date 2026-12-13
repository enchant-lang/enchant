(ns test.ec.compiler.smell-test
  (:require [ec.dev.source.smell :as smell]
            [ec.dev.check.test :as test]))

(test/assert-eq! "fix conditional without changing adjacent comments"
  (smell/fix-source "(if (not ok?) a b) ; remains") "(if-not ok? a b) ; remains")
(test/assert-eq! "custom rule engine still works"
  (:source (smell/fix-forms-source (smell/all-rules) "(if (not p) a b)"))
  "(if-not p a b)")
(let [before "ec.fs/read\n#+begin_src enchant\n(ns demo (:require [ec.fs :as fs]))\n(fs/read \"ec.fs\")\n#+end_src\n"
      after "ec.fs/read\n#+begin_src enchant\n(ns demo (:require [ec.io.fs :as fs]))\n(fs/read \"ec.fs\")\n#+end_src\n"]
  (test/assert-eq! "migrate only code in Org" (smell/migrate "a.ec.org" before) after)
  (test/assert-eq! "second migration is a no-op" (smell/migrate "a.ec.org" after) after))

(test/assert-eq! "tuple index remains one-based"
  (ec.lang.collections.tuple/element-at-1 2 (ec.lang.collections.tuple/from-list (list 4 7))) 7)
(test/assert-eq! "replace tuple slot"
  (ec.lang.collections.tuple/replace-at-1 2 (tuple 1 2) 3) (tuple 1 3))
(test/assert-eq! "lookup keeps key first" (ec.lang.collections.map/lookup :x {:x 42}) 42)
(test/assert-eq! "numeric equivalence" (ec.lang.compare/equivalent? 1 1.0) true)
(test/assert-eq! "exact comparison" (ec.lang.compare/= 1 1.0) false)
(test/assert-eq! "read real closure arity"
  (ec.lang.functions/function-info (fn [x y] x) :arity) (tuple :arity 2))
(test/assert-eq! "dynamic invocation"
  (ec.lang.functions/apply (fn [x] (+ x 1)) [41]) 42)
(test/assert-eq! "calling process is alive"
  (ec.runtime.process/alive? (ec.runtime.process/self)) true)
(test/assert-eq! "native word size is measured"
  (some? (some #{4 8} [(ec.runtime.system/info :wordsize)])) true)

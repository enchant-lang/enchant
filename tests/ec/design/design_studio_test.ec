;; tests/ec/design/design_studio_test.ec — CI test runner for Enchant Design
;; (delegates directly to apps/design/test/design_test.ec so `ec test all`
;; exercises Enchant Design's UX metrics, Datom deftx ledger, hardened server,
;; scenario worlds, and logic proofs on every push and PR).
(ec.sys/load-file "apps/design/test/design_test.ec")

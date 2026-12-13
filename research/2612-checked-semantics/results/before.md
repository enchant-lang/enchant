# Checked semantics — /nix/store/cm0jrnvnhr7bq01d9q6fhvbxqyq5lsd3-enchant-native-0.60.41-main-fef9213f2/bin/enchant-native
## Table keys and order, native
- table-key: refuted (2400 cases) — {:a 1} vs {:a 2}; #{} vs #{0}; ^{:m 1} [1] vs ^{:m 1} [2]; :a vs a; 1 vs 1.0
- agrees-with=: checked (2400 cases)
- antisymmetry: checked (2400 cases)
- transitive: checked (2400 cases)
## Table keys, canonical (lab.key)
- table-key: checked (2400 cases)
## Tier rules (lab.rules), checked in /nix/store/cm0jrnvnhr7bq01d9q6fhvbxqyq5lsd3-enchant-native-0.60.41-main-fef9213f2/bin/enchant-native
- split-on-literal: refuted (2028 cases)
    - [:inline ?s] {?s "\"a b\"", ?sep "#\"\\s+\""}: [:ok "[\"a\" \"b\"]"] then [:ok "[\"a b\"]"]
    - [:params] {?s "\"a b\"", ?sep "#\"\\s+\""}: [:ok "[\"a\" \"b\"]"] then [:ok "[\"a b\"]"]
- starts-with: refuted (2704 cases)
    - [:shadowed] {?s "\"a b\"", ?prefix "\"a b\""}: [:ok ":mine"] then [:ok "true"]
- slice-from: refuted (2028 cases)
    - [:inline ?s] {?i "-1", ?s "\"a b\""}: [:ok "\"a b\""] then [:ok "\"b\""]
    - [:params] {?i "-1", ?s "\"a b\""}: [:ok "\"a b\""] then [:ok "\"b\""]
- max-of-two: refuted (2704 cases)
    - [:shadowed] {?b "\"a b\"", ?a "\"a b\""}: [:ok ":mine"] then [:threw]
- min-of-two: refuted (2704 cases)
    - [:shadowed] {?b "\"a b\"", ?a "\"a b\""}: [:ok ":mine"] then [:threw]
- conj-one: refuted (2704 cases)
    - [:params] {?c "\"a b\"", ?x "\"a b\""}: [:ok "(\"a b\" \"a\" \" \" \"b\")"] then [:ok "[\"a b\"]"]
    - [:inline ?c] {?c "\"a b\"", ?x "\"a b\""}: [:ok "(\"a b\" nil \" \" \"b\")"] then [:ok "[\"a b\"]"]
    - [:shadowed] {?c "\"a b\"", ?x "\"a b\""}: [:ok ":mine"] then [:ok "[\"a b\"]"]
- count-of: refuted (78 cases)
    - [:shadowed] {?x "\"a b\""}: [:ok ":mine"] then [:ok "3"]
- get-key: refuted (2704 cases)
    - [:shadowed] {?k "\"a b\"", ?m "\"a b\""}: [:ok ":mine"] then [:ok "nil"]
- contains: refuted (2704 cases)
    - [:shadowed] {?k "\"a b\"", ?m "\"a b\""}: [:ok ":mine"] then [:ok "false"]
    - [:params] {?k "0", ?m "\"a b\""}: [:ok "true"] then [:ok "false"]
    - [:inline ?m] {?k "0", ?m "\"a b\""}: [:ok "true"] then [:ok "false"]
- negate: refuted (78 cases)
    - [:shadowed] {?x "\"a b\""}: [:ok ":mine"] then [:ok "false"]
- keyword-of: refuted (78 cases)
    - [:shadowed] {?x "\"a b\""}: [:ok ":mine"] then [:ok ":a b"]
    - [:params] {?x "#\"\\s+\""}: [:ok ":#\"\\s+\""] then [:ok "nil"]
    - [:inline ?x] {?x "#\"\\s+\""}: [:ok ":#\"\\s+\""] then [:ok "nil"]
- first-of: refuted (78 cases)
    - [:shadowed] {?x "\"a b\""}: [:ok ":mine"] then [:ok "nil"]
    - [:inline ?x] {?x "\"a b\""}: [:ok "\"a\""] then [:ok "nil"]
    - [:params] {?x "\"a b\""}: [:ok "\"a\""] then [:ok "nil"]
## Shadowing survey over 85 lowering arms
- 57 of 64 shadowable operators rewrite a local: * + - < <= = > >= and assoc bit-and bit-or bit-shift-left bit-shift-right bit-xor boolean cond conj contains? count dec dissoc empty? first get identical? inc index-of int? integer? keyword keyword? map? max min name nil? not not-empty not= or pos? quot reduced rem reset! second seq some? starts-with? str string? subvec symbol? vec vector? when

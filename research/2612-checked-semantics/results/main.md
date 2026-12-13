# Checked semantics — /nix/store/4ysdkv6n5fxdap3vcdf1dacrxrv3dwxp-enchant-0.60.91/bin/enchant-native
## Table keys and order, native
- table-key: refuted (2400 cases) — ^{:m 1} [1] vs ^{:m 1} [2]; :a vs a; 1 vs 1.0; nil vs :nil; {true ^{:tag :y} ["b" -0.0]} vs {true ^{:tag :y} ["b" 2]}
- agrees-with=: checked (2400 cases)
- antisymmetry: checked (2400 cases)
- transitive: checked (2400 cases)
## Table keys, canonical (lab.key)
- table-key: checked (2400 cases)
## Tier rules (lab.rules), checked in /nix/store/4ysdkv6n5fxdap3vcdf1dacrxrv3dwxp-enchant-0.60.91/bin/enchant-native
- split-on-literal: checked (2028 cases)
- starts-with: checked (2704 cases)
- slice-from: refuted (2028 cases)
    - [:inline ?s] {?s "\"a b\"", ?i "-1"}: [:ok "\"a b\""] then [:ok "\"b\""]
    - [:params] {?s "\"a b\"", ?i "-1"}: [:ok "\"a b\""] then [:ok "\"b\""]
- max-of-two: checked (2704 cases)
- min-of-two: checked (2704 cases)
- conj-one: checked (2704 cases)
- count-of: checked (78 cases)
- get-key: checked (2704 cases)
- contains: checked (2704 cases)
- negate: checked (78 cases)
- keyword-of: refuted (78 cases)
    - [:params] {?x "#\"\\s+\""}: [:ok ":#\"\\s+\""] then [:ok "nil"]
    - [:inline ?x] {?x "#\"\\s+\""}: [:ok ":#\"\\s+\""] then [:ok "nil"]
- first-of: checked (78 cases)
## Shadowing survey over 85 lowering arms
- 4 of 64 shadowable operators rewrite a local: and cond or when

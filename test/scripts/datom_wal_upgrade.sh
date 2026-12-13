#!/usr/bin/env bash
# Use two installed prefixes so each process boots its own embedded library.
set -e
prev=$(realpath "${1:?pre-cutover installation}")
current=$(realpath "${2:?new installation}")
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
cd "$d"
unset ENCHANT_CORE_BL ENCHANT_NATIVE_BIN ENCHANT_COMPAT_EC
export HOME="$d"
echo '{:paths ["src"]}' >env.ec
mkdir src
cat >src/write.ec <<'EOF'
(ns before (:require [ec.datom :as d]))
(def conn (d/open "history"))
(d/transact! conn [[:db/add :item :price 10]])
(d/checkpoint! conn)
(d/transact! conn [[:db/retract :item :price 10] [:db/add :item :price 15]] {:valid-from 100 :valid-to 200})
(d/close conn)
EOF
"$prev/bin/ec" run src/write.ec
cat >src/read.ec <<'EOF'
(ns after (:require [ec.datom :as d]))
(def conn (d/open "history"))
(defn price [t day] (:price (d/entity (d/valid-at (d/as-of (d/db conn) t) day) :item)))
(assert (= 10 (price 1 150)))
(assert (= 15 (price 2 150)))
(assert (= 10 (price 2 250)))
(when (ec.sys/env "EC_TEST_APPEND") (assert (= 3 (:t (d/transact! conn [[:db/add :next :value 42]])))))
(d/close conn)
EOF
"$prev/bin/ec" run src/read.ec
"$current/bin/ec" migrate --apply
"$current/bin/ec" migrate --check
grep -q 'datom.wal' src/read.ec
EC_TEST_APPEND=1 "$current/bin/ec" run src/read.ec
echo 'WAL upgrade passed'

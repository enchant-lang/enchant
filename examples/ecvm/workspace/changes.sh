#!/bin/sh
set -eu
base=/run/work/ro/w
paths() {
    (cd "$1" && find . -name .ecvm -prune -o -type f -print0)
}
{ paths "$base"; paths /work; } | sort -zu |
while IFS= read -r -d '' name; do
    name=${name#./}
    a=$base/$name b=/work/$name left=a/$name right=b/$name
    if [ ! -f "$a" ] || [ -L "$a" ]; then a=/dev/null left=/dev/null; fi
    if [ ! -f "$b" ] || [ -L "$b" ]; then b=/dev/null right=/dev/null; fi
    if [ "$(stat -c %s "$a")" -gt 1000000 ] || [ "$(stat -c %s "$b")" -gt 1000000 ]; then
        echo "Skipped large file $name" >&2
        continue
    fi
    /store/profile/bin/diff -u --label "$left" --label "$right" "$a" "$b" || test $? = 1
done

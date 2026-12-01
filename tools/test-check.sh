#!/usr/bin/env bash
#
# test-check.sh: run tools/check.sh on the fixture trees in tools/fixtures and
# compare the failures it reports with tools/fixtures/expected/<tree>.txt
# ("FAIL <check#> <file>:<line>" lines, sorted). The "good" trees must pass and
# every problem planted in the "bad" trees must be found, no more, no less.
#
# Usage: tools/test-check.sh [--update]     (--update rewrites the expected files)
# The Enterprise trees need ENTERPRISE_LICENSE (see README); without it they
# are skipped, and the script says so.

set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
UPDATE=0; [ "${1:-}" = "--update" ] && UPDATE=1
EXP=tools/fixtures/expected
T=$(mktemp -d) || exit 1; trap 'rm -rf "$T"' EXIT
fails=0

# run NAME ARGS...: check.sh --offline on the fixture paths, compare.
run() {
    local name=$1; shift
    tools/check.sh --offline "$@" 2>/dev/null | sed -n 's/^\(FAIL [0-9]* [^ ]*\) .*/\1/p' | sort > "$T/$name.txt"
    if [ $UPDATE -eq 1 ]; then cp "$T/$name.txt" "$EXP/$name.txt"; echo "updated $EXP/$name.txt"; return; fi
    if diff -u "$EXP/$name.txt" "$T/$name.txt" > "$T/$name.diff"; then
        echo "ok   $name ($(wc -l < "$T/$name.txt" | tr -d ' ') expected failure(s))"
    else
        echo "FAIL $name: check.sh output differs from $EXP/$name.txt"; sed 's/^/     /' "$T/$name.diff"; fails=$((fails + 1))
    fi
}

run good tools/fixtures/good
run bad tools/fixtures/bad
run shared tools/fixtures/shared/a tools/fixtures/shared/b
if [ -n "${ENTERPRISE_LICENSE:-}" ]; then
    run enterprise-good tools/fixtures/enterprise-good
    run enterprise-bad tools/fixtures/enterprise-bad
else
    echo "skip enterprise-good, enterprise-bad: ENTERPRISE_LICENSE is not set"
fi

[ $fails -eq 0 ] && exit 0
echo "$fails fixture tree(s) differ"; exit 1

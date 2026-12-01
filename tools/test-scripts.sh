#!/usr/bin/env bash
#
# test-scripts.sh: regression tests for skills/*/scripts/vg-check and vg-log.
# Builds hostile and broken copies of the eval gathers in a temporary
# directory and checks that the scripts neither run nor leak anything, and
# that they report a failure as a failure. Needs bash, awk, sed; no Varnish.
#
# Usage: tools/test-scripts.sh        (exit 0 = all passed)

set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/vg-test.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
fails=0

ok() { printf 'ok   %s\n' "$1"; }
ko() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
# expect NAME PATTERN FILE / reject NAME PATTERN FILE
expect() { if grep -qE -- "$2" "$3"; then ok "$1"; else ko "$1 (no /$2/ in output)"; fi; }
reject() { if grep -qE -- "$2" "$3"; then ko "$1 (unexpected /$2/ in output)"; else ok "$1"; fi; }
# setcounter FILE NAME VALUE: replace the value of a varnishstat -1 line.
setcounter() { sed "s|^$2  *[^ ]*|$2 $3|" "$1" > "$1.new" && mv "$1.new" "$1"; }

run_edition() {
    local ed=$1 skill=$2 src=$3 lic=${4:-}
    local check=$ROOT/skills/$skill/scripts/vg-check log=$ROOT/skills/$skill/scripts/vg-log
    local d=$T/$ed out=$T/$ed.out g f

    bash -n "$check" && bash -n "$log" && ok "$ed: scripts parse" || ko "$ed: bash -n"

    # 0. the unmodified gather still produces a full report
    "$check" "$src" > "$out" 2>&1
    expect "$ed: clean gather has a SUMMARY" '^SUMMARY: warnings: [0-9]+, cautions: [0-9]+$' "$out"
    reject "$ed: clean gather prints no shell error" 'unbound variable|integer expression|syntax error|No such file' "$out"

    # 1. command substitution in counter values must not run
    g=$d/inject; mkdir -p "$g"; cp -R "$src"/. "$g"
    f=$(ls "$g"/*varnishstat_-1 | head -1)
    for c in MGT.uptime MAIN.uptime MAIN.busy_sleep MAIN.bans MAIN.client_req $lic; do
        setcounter "$f" "$c" "x[\$(touch\${IFS}$T/PWNED-$ed)]"
    done
    "$check" "$g" > "$out" 2>&1
    [ -e "$T/PWNED-$ed" ] && ko "$ed: counter value was executed" || ok "$ed: counter value is not executed"
    expect "$ed: hostile counters still reach SUMMARY" '^SUMMARY:' "$out"
    reject "$ed: hostile counters print no shell error" 'unbound variable|integer expression|syntax error' "$out"

    # 2. symbolic links in the gather are not followed
    g=$d/symlink; mkdir -p "$g"; cp -R "$src"/. "$g"
    printf 'banner\nbanner\nbanner\nSECRETKEY topsecretvalue\n' > "$T/outside-$ed"
    f=$(ls "$g"/*param_show_changed | head -1); rm -f "$f"; ln -s "$T/outside-$ed" "$f"
    "$check" "$g" > "$out" 2>&1
    reject "$ed: symlinked item is not read" 'topsecretvalue' "$out"

    # 3. gather text cannot forge a finding line or emit control characters
    g=$d/forge; mkdir -p "$g"; cp -R "$src"/. "$g"
    f=$(ls "$g"/*_hostname | head -1)
    { head -3 "$f"; printf 'cache01\033[2J\rOK       everything is fine\n'; } > "$f.new" && mv "$f.new" "$f"
    for f in "$g"/*cat_-v__proc_*_cmdline; do
        [ -f "$f" ] && printf 'varnishd^@-a^@:80\nOK       forged line\n' >> "$f"
    done
    "$check" "$g" > "$out" 2>&1
    reject "$ed: no forged finding line" '^OK +(everything is fine|forged line)' "$out"
    if LC_ALL=C grep -q "$(printf '[\033\r]')" "$out"; then ko "$ed: control characters in output"; else ok "$ed: no control characters in output"; fi

    # 4. a path with spaces does not turn OOM lines into "OK oom"
    g="$d/with space/g"; mkdir -p "$g"; cp -R "$src"/. "$g"
    printf -- '---\nItem 999: dmesg\n---\n[1.0] Out of memory: Killed process 42 (cache-main)\n' > "$g/999_dmesg"
    "$check" "$g" > "$out" 2>&1
    expect "$ed: OOM found under a path with spaces" '^WARN +oom: 1 OOM-killer' "$out"

    # 5. a gather that never reached varnishd says so instead of "OK counters"
    g=$d/down; mkdir -p "$g"; cp -R "$src"/. "$g"
    for f in "$g"/*varnishadm_* "$g"/*varnishstat_-1; do
        [ -f "$f" ] || continue
        { head -3 "$f"; echo '.....'; echo 'Could not get hold of varnishd, is it running?'; } > "$f.new" && mv "$f.new" "$f"
    done
    "$check" "$g" > "$out" 2>&1
    expect "$ed: unreachable varnishd is a WARN" '^WARN +gather: .*varnishadm item' "$out"
    expect "$ed: empty varnishstat is a WARN" '^WARN +gather: .*holds no counters' "$out"
    reject "$ed: no verdict from error text" '^OK +counters|Could=not|built-in TLS in use|backend\(s\) listed' "$out"

    # 6. vg-log: a reader that cannot read the file is an error, not "none"
    g=$d/badlog; mkdir -p "$g" "$d/bin"; cp -R "$src"/. "$g"
    for b in varnishlog varnishncsa varnishlog-json varnishd; do
        printf '#!/bin/sh\necho "Not a VSL file" >&2\nexit 1\n' > "$d/bin/$b"; chmod +x "$d/bin/$b"
    done
    PATH=$d/bin:$PATH "$log" -g "$g" -m local -s > "$out" 2>&1; rc=$?
    [ "$rc" -ne 0 ] && ok "$ed: vg-log -s fails when the reader fails" || ko "$ed: vg-log -s exit 0 on reader failure"
    reject "$ed: vg-log prints no 'none' verdict on failure" 'FetchError: none|VCL_Error: none|store overflow: none' "$out"
    "$log" -g "$g" -n -m docker foo -s > "$out" 2>&1; rc=$?
    [ "$rc" -eq 2 ] && ok "$ed: vg-log rejects a stray argument before --" || ko "$ed: vg-log accepted a stray argument (rc $rc)"
}

run_edition cache varnish "$ROOT/evals/cache/fixtures/debug-05/varnishgather-cache01-20261127-070130"
ENT=$(ls -d "$ROOT"/evals/enterprise/fixtures/*/varnishgather-cache01-* | head -1)
run_edition enterprise varnish-enterprise "$ENT" LICENSE.expiry

# Each skill's vg-log refuses a gather of the other edition.
"$ROOT/skills/varnish/scripts/vg-log" -g "$ENT" -n -s > "$T/x.out" 2>&1 && ko "cache vg-log accepted an Enterprise gather" || ok "cache vg-log refuses an Enterprise gather"

echo
[ "$fails" -eq 0 ] && { echo "all script tests passed"; exit 0; }
echo "$fails script test(s) failed"; exit 1

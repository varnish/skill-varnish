#!/usr/bin/env bash
# Regenerate tools/names/{cache,enterprise}-{counters,params}.txt for check 13/14.
# Usage: tools/gen-names.sh
# Cache: a scratch local varnishd (malloc + file storage, one backend).
# Enterprise: $ENTERPRISE_IMAGE (tools/enterprise-image, built if missing), run
# three times: -s malloc (SMA.*), memory-only MSE4 (-s mse4) and a small
# persisted MSE4 book/store, so MSE4_* counters exist. Needs a license that
# covers MSE4: set ENTERPRISE_LICENSE to the license file (mounted read-only;
# a value that is not a file on this host is taken as a path inside the image).
# Each run is sampled as soon as it is up, so a short-lived license is enough.
# Counters the image only emits when a feature runs come from the hand-kept
# tools/names/<edition>-counters-extra.txt (comments and blank lines ignored).
# Dynamic parts (VBE.<vcl>.<backend>.x, SMA.<name>.x, MSE4_STORE.<book>.<store>.x, ...)
# are written as '*'. Output: one name per line, sorted, unique.
# Needs bash, awk, varnishd, varnishstat, varnishadm, docker.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/tools/names"
. "$ROOT/tools/enterprise-image/ensure.sh"
[ -n "${ENTERPRISE_LICENSE:-}" ] || { echo "gen-names: set ENTERPRISE_LICENSE to a license file that covers MSE4" >&2; exit 2; }
if [ -f "$ENTERPRISE_LICENSE" ]; then
    ENT_LIC=(-v "$(cd "$(dirname "$ENTERPRISE_LICENSE")" && pwd)/$(basename "$ENTERPRISE_LICENSE"):/etc/varnish/varnish-enterprise.lic:ro")
else
    ENT_LIC=(-e "VARNISH_LICENSE=$ENTERPRISE_LICENSE")
fi
TMP="$(mktemp -d)"
PIDS=(); CONTAINERS=()
cleanup() {
    for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
    for c in "${CONTAINERS[@]}"; do docker rm -f "$c" >/dev/null 2>&1 || true; done
    rm -rf "$TMP"
}
trap cleanup EXIT
mkdir -p "$OUT"

# varnishstat -1 lines -> counter names with dynamic parts replaced by '*'
normalize_counters() {
    awk '{ n = split($1, p, ".")
           if (n >= 3 && p[1] ~ /^(VBE|SMA|SMF|SMU|WAITER|MSE4_LRU|MSE4_BOOK|MSE4_STORE|MSE4_BANJRN)$/) {
               s = p[1]; for (i = 2; i < n; i++) s = s ".*"; print s "." p[n]
           } else print $1 }'
}
extras() { [ -f "$OUT/$1-counters-extra.txt" ] && grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$OUT/$1-counters-extra.txt" || true; }
# param.show text output: one parameter per line, name in column 1
params_of() { awk '/^[a-z_][a-z0-9_]*([ \t]|$)/ {print $1}'; }
wait_for() { # wait_for <cmd...>: retry until it succeeds (max ~30s)
    local i
    for i in $(seq 60); do "$@" >/dev/null 2>&1 && return 0; sleep 0.5; done
    echo "gen-names: timed out waiting for: $*" >&2; return 1
}

# ---- Cache (local varnishd)
varnishd -n "$TMP/c" -a 127.0.0.1:0 -b 127.0.0.1:9 \
    -s malloc,16m -s file,"$TMP/c.bin",16m -F > "$TMP/c.log" 2>&1 &
PIDS+=($!)
wait_for varnishadm -n "$TMP/c" ping
wait_for sh -c "varnishstat -n '$TMP/c' -1 | grep -q '^VBE\.'"
# Lists are written to $TMP and moved into place at the end, so a failed run
# leaves the committed lists untouched.
{ varnishstat -n "$TMP/c" -1 | normalize_counters; extras cache; } | sort -u > "$TMP/cache-counters.txt"
varnishadm -n "$TMP/c" param.show | params_of | sort -u > "$TMP/cache-params.txt"

# ---- Enterprise (image)
ensure_enterprise_image
ent_run() { # ent_run <name> <stat regex to wait for> <shell script run as the container command>
    local c
    c=$(docker run -d "${ENT_LIC[@]}" --entrypoint sh "$ENTERPRISE_IMAGE" -c "$3")
    CONTAINERS+=("$c")
    wait_for docker exec "$c" varnishadm ping
    wait_for sh -c "docker exec '$c' varnishstat -1 | grep -q '$2'"
    docker exec "$c" varnishstat -1 > "$TMP/$1.stat"
    docker exec "$c" varnishadm param.show > "$TMP/$1.params"
    docker rm -f "$c" >/dev/null
}
ent_run malloc '^SMA[.]' 'exec varnishd -F -a :6081 -b 127.0.0.1:9 -s malloc,16m'
ent_run mem '^MSE4' 'exec varnishd -F -a :6081 -b 127.0.0.1:9 -s mse4'
ent_run disk '^MSE4_STORE' 'mkdir -p /tmp/mse && cat > /tmp/mse4.conf <<EOF
env: { books = ( { id = "book"; filename = "/tmp/mse/book"; size = "64M";
    stores = ( { id = "store"; filename = "/tmp/mse/store"; size = "256M"; } ); } ); };
EOF
mkfs.mse4 -c /tmp/mse4.conf configure >/dev/null && exec varnishd -F -a :6081 -b 127.0.0.1:9 -s mse4,/tmp/mse4.conf'
{ cat "$TMP/malloc.stat" "$TMP/mem.stat" "$TMP/disk.stat" | normalize_counters; extras enterprise; } \
    | sort -u > "$TMP/enterprise-counters.txt"
params_of < "$TMP/mem.params" | sort -u > "$TMP/enterprise-params.txt"
for f in cache-counters cache-params enterprise-counters enterprise-params; do
    [ -s "$TMP/$f.txt" ] || { echo "gen-names: $f.txt came out empty; nothing written" >&2; exit 1; }
done
for f in cache-counters cache-params enterprise-counters enterprise-params; do mv "$TMP/$f.txt" "$OUT/$f.txt"; done

wc -l "$OUT"/cache-counters.txt "$OUT"/cache-params.txt \
      "$OUT"/enterprise-counters.txt "$OUT"/enterprise-params.txt

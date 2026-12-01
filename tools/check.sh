#!/usr/bin/env bash
# Checker for the varnish skills.
# Usage: tools/check.sh [--offline] [--skip-licensed] [--edition cache|enterprise] [PATH...]
# Prints "FAIL <check#> <file>:<line> <reason>", then a one-line summary of what
# ran on stderr; exit 0 iff no failures.
# Edition per file: --edition if given, else "enterprise" when the path contains
# skills/varnish-enterprise/ or fixtures/enterprise-, else "cache".
# Cache VCL/VTC run with the local varnishd/varnishtest; Enterprise ones run in
# $ENTERPRISE_IMAGE, built from tools/enterprise-image/Dockerfile when missing.
# Enterprise VCL imports licensed VMODs, so compiling it needs a license that
# covers them: set ENTERPRISE_LICENSE to the license file (it is mounted
# read-only in the container; a value that is not a file on this host is taken
# as a path inside the image). Without one, --skip-licensed skips the
# Enterprise VCL compile checks and says how many it skipped.
# Needs bash 4+, awk, sed, curl, GNU timeout and xargs, varnishd and varnishtest
# 9.x (Cache files), docker (Enterprise files and docker-test blocks).

OFFLINE=0
SKIP_LICENSED=0
EDITION=
ARGS=()
while [ $# -gt 0 ]; do
    case $1 in
        --offline) OFFLINE=1 ;;
        --skip-licensed) SKIP_LICENSED=1 ;;
        --edition)
            [ $# -ge 2 ] || { echo "check.sh: --edition needs a value (cache|enterprise)" >&2; exit 2; }
            EDITION=$2; shift ;;
        --edition=*) EDITION=${1#--edition=} ;;
        *) ARGS+=("$1") ;;
    esac
    shift
done
case $EDITION in ""|cache|enterprise) ;;
    *) echo "check.sh: --edition must be cache or enterprise" >&2; exit 2;; esac
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMES="$ROOT/tools/names"
DEFAULT_RUN=0
if [ ${#ARGS[@]} -eq 0 ]; then
    DEFAULT_RUN=1
    for p in "$ROOT/skills/varnish" "$ROOT/skills/varnish-enterprise"; do
        [ -d "$p" ] && ARGS+=("$p")
    done
fi
. "$ROOT/tools/enterprise-image/ensure.sh"
# docker arguments that give the container the license (empty: none)
ENT_LIC=()
if [ -n "${ENTERPRISE_LICENSE:-}" ]; then
    if [ -f "$ENTERPRISE_LICENSE" ]; then
        ENT_LIC=(-v "$(cd "$(dirname "$ENTERPRISE_LICENSE")" && pwd)/$(basename "$ENTERPRISE_LICENSE"):/etc/varnish/varnish-enterprise.lic:ro")
    else
        ENT_LIC=(-e "VARNISH_LICENSE=$ENTERPRISE_LICENSE")
    fi
fi
SKIPPED_LICENSED=0

# github.com/varnish/<repo> repos that are private: never link them.
PRIVATE_REPOS="docs slides dev-portal open-source all-packager"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
chmod 755 "$TMP"   # mounted in the Enterprise container
umask 022
FAILS=0
N_FILES=0; N_VCL=0; N_VTC=0; N_DOCKER=0; N_DOCKER_SKIPPED=0; N_URL=0; N_SHARED=0
fail() { echo "FAIL $1 $2:$3 $4"; FAILS=$((FAILS+1)); }

edition_of() {
    if [ -n "$EDITION" ]; then echo "$EDITION"; return; fi
    case $1 in
        *skills/varnish-enterprise/*|*fixtures/enterprise-*) echo enterprise ;;
        *) echo cache ;;
    esac
}

# ent <seconds> <tool> <args...>: run an Enterprise tool in the image; files must be under $TMP.
# The timeout runs inside the container, so the container exits (and --rm removes it) on expiry.
ent() {
    local t=$1 tool=$2; shift 2
    docker run --rm -u "$(id -u):$(id -g)" ${ENT_LIC[@]+"${ENT_LIC[@]}"} \
        -v "$TMP:$TMP:ro" --entrypoint timeout "$ENTERPRISE_IMAGE" "$t" "$tool" "$@"
}

# ---- 1: SKILL.md frontmatter and length
# name: must equal the directory for skills/<dir>/; fixtures accept either skill name.
check_skill_md() {
    local f=$1 n names shown
    n=$(wc -l < "$f")
    [ "$n" -gt 150 ] && fail 1 "$f" 1 "SKILL.md has $n lines (max 150)"
    if [[ $f =~ (^|/)skills/([^/]+)/SKILL\.md$ ]]; then
        names=${BASH_REMATCH[2]}; shown=$names
    else
        names="varnish varnish-enterprise"
        shown=varnish; [ "$(edition_of "$f")" = enterprise ] && shown=varnish-enterprise
    fi
    awk -v names="$names" '
         BEGIN {split(names, a, " "); for (i in a) ok[a[i]]=1}
         NR==1 && $0!="---" {exit 1}
         NR>1 && $0=="---" {closed=1; exit !(n && d)}
         NR>1 && /^name:/ {v=$0; sub(/^name:[ \t]*/,"",v); sub(/[ \t]+$/,"",v); if (v in ok) n=1}
         NR>1 && /^description:[ \t]*[^ \t]/ {d=1}
         END {if (!closed) exit 1}' "$f" \
        || fail 1 "$f" 1 "frontmatter missing, unclosed, or lacks 'name: $shown' / 'description:'"
}

# ---- 2: reference shape
check_reference() {
    local f=$1 n first
    n=$(wc -l < "$f")
    [ "$n" -gt 400 ] && fail 2 "$f" 1 "reference has $n lines (max 400)"
    head -n1 "$f" | grep -q '^# ' || fail 2 "$f" 1 "line 1 must start with '# '"
    grep -q '^## Contents' "$f" || fail 2 "$f" 1 "missing '## Contents'"
    first=$(awk '/^[ \t]*(```|~~~)/ {inf=!inf; next} !inf && /^## / {print; exit}' "$f")
    first=$(echo "$first" | sed 's/[ \t]*$//')
    if grep -q '^## Contents' "$f" && [ "$first" != "## Contents" ]; then
        fail 2 "$f" 1 "'## Contents' must be the first '##' heading (found: $first)"
    fi
}

# ---- 3: banned word; 12: no license file other than the user's own
# Public text may say that the image and varnishtest carry a limited license.
# It must not name such a file or say where it is: a *license*.dat file name,
# or the package's share directory other than its vcl/ subdirectory.
license_leaks() {
    grep -Iv '^$' "$1" >/dev/null 2>&1 || return 0   # binary or empty
    awk 'BEGIN { dir = "/usr/share/" "varnish-plus" }   # split: this file is checked too
         { s = $0
           if (s ~ /licen[sc]e[A-Za-z0-9_.-]*\.dat/) { print NR; next }
           while ((i = index(s, dir)) > 0) {
               s = substr(s, i + length(dir))
               if (s !~ /^\/vcl([^A-Za-z0-9_-]|$)/) { print NR; next }
           } }' "$1"
}
check_word() {
    local f=$1 ln
    {
        grep -Iin 'vinyl' "$f" | while IFS=: read -r ln _; do
            echo "FAIL 3 $f:$ln forbidden word 'vinyl'"
        done
        check_leak "$f"
    } > "$TMP/c3"
    if [ -s "$TMP/c3" ]; then cat "$TMP/c3"; FAILS=$((FAILS+$(wc -l < "$TMP/c3"))); fi
}
check_leak() {
    local ln
    license_leaks "$1" | while read -r ln; do
        echo "FAIL 12 $1:$ln names a bundled license file or its directory"
    done
}

# ---- 4: relative links (ignores fenced code)
check_links() {
    local f=$1 dir ln target
    dir=$(dirname "$f")
    awk '/^[ \t]*(```|~~~)/ {inf=!inf; next} !inf {
            s=$0
            while (match(s, /\]\([^)]+\)/)) {
                print NR "\t" substr(s, RSTART+2, RLENGTH-3)
                s=substr(s, RSTART+RLENGTH)
            }}' "$f" > "$TMP/links"
    while IFS=$'\t' read -r ln target; do
        case "$target" in http://*|https://*|mailto:*|\#*) continue;; esac
        target=${target%%#*}; target=${target%% *}
        [ -z "$target" ] && continue
        [ -e "$dir/$target" ] || fail 4 "$f" "$ln" "broken relative link: $target"
    done < "$TMP/links"
}

# ---- 10: #anchor links must match a heading slug in the target file
slugs_of() {
    awk '/^[ \t]*(```|~~~)/ {inf=!inf; next} !inf && /^#+[ \t]/ {
            s=$0; sub(/^#+[ \t]+/,"",s); sub(/[ \t#]+$/,"",s)
            print s }' "$1" | tr 'A-Z' 'a-z' | tr -d '`' \
        | sed -E 's/[^a-z0-9 _-]//g; s/ /-/g' | awk '{
            n=seen[$0]++; print (n ? $0 "-" n : $0) }'
}
check_anchors() {
    local f=$1 dir ln target path anchor
    dir=$(dirname "$f")
    awk '/^[ \t]*(```|~~~)/ {inf=!inf; next} !inf {
            s=$0
            while (match(s, /\]\([^)]+\)/)) {
                print NR "\t" substr(s, RSTART+2, RLENGTH-3)
                s=substr(s, RSTART+RLENGTH)
            }}' "$f" > "$TMP/alinks"
    while IFS=$'\t' read -r ln target; do
        case "$target" in *\#*) ;; *) continue;; esac
        case "$target" in http://*|https://*|mailto:*) continue;; esac
        target=${target%% *}
        path=${target%%#*}; anchor=${target#*#}
        [ -z "$anchor" ] && continue
        if [ -z "$path" ]; then path=$f; else path=$dir/$path; fi
        [ -f "$path" ] || continue   # missing file is reported by check 4
        case $path in *.md) ;; *) continue;; esac
        slugs_of "$path" | grep -Fxq -- "$anchor" \
            || fail 10 "$f" "$ln" "anchor #$anchor not found in ${path#$dir/}"
    done < "$TMP/alinks"
}

# ---- block extraction: writes $TMP/blocks/<id>.<kind> and <id>.line
extract_blocks() {
    local f=$1
    rm -rf "$TMP/blocks"; mkdir -p "$TMP/blocks"
    awk -v out="$TMP/blocks" '
        /^[ \t]*(```|~~~)/ {
            if (!inb) {
                info=$0; sub(/^[ \t]*(```+|~~~+)[ \t]*/,"",info); sub(/[ \t]+$/,"",info)
                low=tolower(info); kind=""; bad=""
                split(low, w, /[ \t]+/)
                if (info=="vcl") kind="vcl"
                else if (info=="vtc") kind="vtc"
                else if (info=="sh docker-test") kind="sh"
                else if (w[1]=="vcl" || w[1]=="vtc")
                    bad="fence tag \"" info "\" looks like a typo of \"" w[1] "\""
                else if (low ~ /docker-test/)
                    bad="fence tag \"" info "\" looks like a typo of \"sh docker-test\""
                if (bad!="") { id++; printf "%d\t%s\n", NR, bad > (out "/" id ".bad"); close(out "/" id ".bad") }
                if (kind!="") { inb=1; id++; file=out "/" id "." kind
                    printf "%d\n", NR > (out "/" id ".line"); printf "" > file }
                else inb=2
            } else { if (inb==1) close(file); inb=0 }
            next }
        inb==1 { print > file }' "$f"
}

# ---- 5/6/7: compile / run blocks of one markdown file
check_blocks() {
    local f=$1 b id kind start
    extract_blocks "$f"
    for b in "$TMP"/blocks/*.bad; do
        [ -e "$b" ] || continue
        IFS=$'\t' read -r start id < "$b"
        fail 5 "$f" "$start" "$id"
    done
    for b in "$TMP"/blocks/*.vcl "$TMP"/blocks/*.vtc "$TMP"/blocks/*.sh; do
        [ -e "$b" ] || continue
        id=$(basename "$b"); kind=${id##*.}; id=${id%.*}
        start=$(cat "$TMP/blocks/$id.line")
        case $kind in
            vcl) compile_vcl "$b" "$f" "$start" 5 ;;
            vtc) run_vtc "$b" "$f" "$start" ;;
            sh)  if [ $OFFLINE -eq 1 ]; then N_DOCKER_SKIPPED=$((N_DOCKER_SKIPPED+1))
                 else N_DOCKER=$((N_DOCKER+1)); run_docker_test "$b" "$f" "$start"; fi ;;
        esac
    done
}

# compile_vcl <vclfile> <reportfile> <fence-line> <check#>
compile_vcl() {
    local b=$1 f=$2 start=$3 chk=$4 h=0 w="$TMP/work.vcl" out ln
    if [ "$(edition_of "$f")" = enterprise ] && [ ${#ENT_LIC[@]} -eq 0 ]; then
        SKIPPED_LICENSED=$((SKIPPED_LICENSED+1)); return 0
    fi
    N_VCL=$((N_VCL+1))
    if grep -Eq '^[[:space:]]*vcl[[:space:]]+4\.[0-9]+;' "$b"; then
        cp "$b" "$w"
    else
        { echo "vcl 4.1;"; cat "$b"; } > "$w"; h=1
    fi
    grep -Eq '^[[:space:]]*backend[[:space:]]' "$b" || echo "backend default none;" >> "$w"
    # 6.0 prints the C source on stderr too, but only failures are parsed below
    if [ "$(edition_of "$f")" = enterprise ]; then
        out=$(ent 120 varnishd -C -f "$w" -n /tmp/vc 2>&1 >/dev/null)
    else
        out=$(varnishd -C -f "$w" 2>&1 >/dev/null)
    fi
    if [ $? -ne 0 ]; then
        ln=$(echo "$out" | sed -n "s/.*Line \([0-9][0-9]*\) Pos.*/\1/p" | head -n1)
        if [ -n "$ln" ] && [ "$start" != "-" ]; then
            ln=$((start + ln - h))
            [ "$ln" -le "$start" ] && ln=$start
        else ln=${start}; fi
        [ "$start" = "-" ] && ln=$(echo "$out" | sed -n "s/.*Line \([0-9][0-9]*\) Pos.*/\1/p" | head -n1)
        fail "$chk" "$f" "${ln:-1}" "VCL does not compile: $(echo "$out" | sed -n '2p')"
    fi
}

run_vtc() {
    local b=$1 f=$2 start=$3 out
    [ "$start" = "-" ] && start=1
    N_VTC=$((N_VTC+1))
    if [ "$(edition_of "$f")" = enterprise ]; then
        cp "$b" "$TMP/work.vtc"
        out=$(ent 180 varnishtest -q "$TMP/work.vtc" 2>&1)
    else
        out=$(timeout 120 varnishtest -q "$b" 2>&1)
    fi || \
        fail 6 "$f" "$start" "varnishtest failed: $(echo "$out" | grep -m1 -E 'FAIL|failed|Assert|error' )"
}

run_docker_test() {
    local b=$1 f=$2 start=$3 out
    out=$(timeout 300 bash "$b" 2>&1) || \
        fail 7 "$f" "$start" "docker-test failed: $(echo "$out" | tail -n1)"
}

# ---- 8: URLs
check_urls() {
    local f=$1 ln infence url code repo title
    awk '/^[ \t]*(```|~~~)/ {inf=!inf; next}
         {t=$0; while (match(t, /https?:\/\/[^] )>"`<]+/)) {
              print NR "\t" inf+0 "\t" substr(t, RSTART, RLENGTH); t=substr(t, RSTART+RLENGTH) }}' "$f" > "$TMP/urls"
    while IFS=$'\t' read -r ln infence url; do
        url=$(echo "$url" | sed 's/[.,;:]*$//')
        for repo in $PRIVATE_REPOS; do
            if echo "$url" | grep -Eiq "github\.com/varnish/$repo([/#?]|\.git|$)"; then
                fail 8 "$f" "$ln" "private repo URL must not be linked: $url"
            fi
        done
        [ $OFFLINE -eq 1 ] && continue
        [ "$infence" = 1 ] && continue
        echo "$url" | grep -Eq 'localhost|127\.0\.0\.|example\.(com|org)|[$<{]' && continue
        N_URL=$((N_URL+1))
        code=$(url_status "$url")
        case $code in 2*|3*) ;; *) fail 8 "$f" "$ln" "URL returned $code: $url"; continue;; esac
        # varnish.org answers 200 for missing pages: inspect the <title>
        if echo "$url" | grep -Eq '^https?://(www\.)?varnish\.org(/|$)'; then
            title=$(curl -sL --max-time 20 "$url" 2>/dev/null | tr '\n' ' ' \
                | sed -n 's/.*<[tT][iI][tT][lL][eE][^>]*>\([^<]*\)<.*/\1/p' | head -n1)
            if echo "$title" | grep -Eiq '404|page not found'; then
                fail 8 "$f" "$ln" "soft 404 (title: $title): $url"
            fi
        fi
    done < "$TMP/urls"
}
url_status() {
    local c
    c=$(curl -sIL -o /dev/null -w '%{http_code}' --max-time 20 "$1" 2>/dev/null)
    case $c in 2*|3*) echo "$c"; return;; esac
    curl -sL -o /dev/null -r 0-0 -w '%{http_code}' --max-time 20 "$1" 2>/dev/null
}

# ---- 9: required cross-links (whole skill dir only)
CROSSLINKS_CACHE="getting-started:docker docker:getting-started logging:docker
    vcl-reference:docker vcl-cookbook:docker testing:docker varnishgather:docker"
CROSSLINKS_ENTERPRISE="$CROSSLINKS_CACHE troubleshooting:mse4 troubleshooting:cluster
    getting-started:mse4 vmod-catalog:vmod-recipes vmod-recipes:testing metrics:otel
    vmod-recipes-2:testing vmod-catalog:vmod-recipes-2"
check_crosslinks() {
    local d=$1/references pair from to pairs=$CROSSLINKS_CACHE
    [ "$(edition_of "$1/")" = enterprise ] && pairs=$CROSSLINKS_ENTERPRISE
    for pair in $pairs; do
        from=${pair%%:*}; to=${pair##*:}
        if [ ! -f "$d/$from.md" ]; then
            fail 9 "$d/$from.md" 1 "required file missing"
        elif ! grep -q "$to\.md" "$d/$from.md"; then
            fail 9 "$d/$from.md" 1 "must link to $to.md"
        fi
    done
}

# ---- 11: <!-- shared:<id> --> ... <!-- /shared:<id> --> blocks must be identical
# in both skills. Markers count outside fenced code only.
# shared_index <dir> <outdir>: writes <outdir>/body/<id> and <outdir>/index
# (id<TAB>file<TAB>line); prints marker errors as file<TAB>line<TAB>reason.
shared_index() {
    mkdir -p "$2/body"
    find "$1" -type f -name '*.md' | sort | xargs -r awk -v out="$2" '
        function err(f, l, m) { print f "\t" l "\t" m }
        FNR==1 { if (open) err(ofile, oline, "unclosed shared block " oid); open=0; inf=0 }
        !inf && /^[ \t]*<!-- \/shared:[A-Za-z0-9_.-]+ -->[ \t]*$/ {
            id=$0; sub(/^[ \t]*<!-- \/shared:/,"",id); sub(/ -->[ \t]*$/,"",id)
            if (!open || id!=oid) err(FILENAME, FNR, "closing marker for shared block " id " without opening marker")
            else { close(body); open=0 }
            next }
        !inf && /^[ \t]*<!-- shared:[A-Za-z0-9_.-]+ -->[ \t]*$/ {
            if (open) { err(ofile, oline, "unclosed shared block " oid); close(body) }
            id=$0; sub(/^[ \t]*<!-- shared:/,"",id); sub(/ -->[ \t]*$/,"",id)
            if (id in seen) err(FILENAME, FNR, "duplicate shared block " id " (also " seen[id] ")")
            seen[id]=FILENAME ":" FNR
            open=1; oid=id; ofile=FILENAME; oline=FNR; body=out "/body/" id
            printf "" > body
            print id "\t" FILENAME "\t" FNR > (out "/index")
            next }
        open { print > body }
        /^[ \t]*(```|~~~)/ { inf=!inf }
        END { if (open) err(ofile, oline, "unclosed shared block " oid) }'
    touch "$2/index"
}
check_shared() {
    local a=$1 b=$2 d od side other id f ln m of ol
    rm -rf "$TMP/shared"
    for side in a b; do
        [ $side = a ] && d=$a || d=$b
        shared_index "$d" "$TMP/shared/$side" | while IFS=$'\t' read -r f ln m; do
            echo "FAIL 11 $f:$ln $m"; done > "$TMP/c11"
        if [ -s "$TMP/c11" ]; then cat "$TMP/c11"; FAILS=$((FAILS+$(wc -l < "$TMP/c11"))); fi
    done
    for side in a b; do
        if [ $side = a ]; then other=b; od=$b; else other=a; od=$a; fi
        while IFS=$'\t' read -r id f ln; do
            if IFS=$'\t' read -r _ of ol < <(awk -F'\t' -v id="$id" '$1==id {print; exit}' "$TMP/shared/$other/index") \
                && [ -n "$of" ]; then
                [ $side = a ] || continue   # report each differing pair once
                cmp -s "$TMP/shared/a/body/$id" "$TMP/shared/b/body/$id" \
                    || fail 11 "$f" "$ln" "shared block $id differs from $of"
            else
                fail 11 "$f" "$ln" "shared block $id missing from $od"
            fi
        done < "$TMP/shared/$side/index"
    done
}

# ---- 13/14: counter and parameter names must exist in the edition's lists
# name_tokens <file>: prints line<TAB>kind<TAB>name, kind = counter|param.
# Counters: in .md outside fences and inside sh/vcl/vtc fences; whole file otherwise.
# Params: -p <name>=, param.set <name>, param.show <name>; first backticked
# column of table rows in parameters.md.
# Prefixes: every counter group in the names lists, plus groups that exist in
# neither edition's list and must therefore be flagged when written.
COUNTER_PREFIXES=$( { cat "$NAMES"/*-counters*.txt | grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' | cut -d. -f1
                      printf '%s\n' SMU VHA VHA6; } | sort -u | awk '{ print length($0) "\t" $0 }' | sort -rn | cut -f2 | paste -sd'|' -)
name_tokens() {
    awk -v pfx="^(${COUNTER_PREFIXES})[.][A-Za-z0-9_.*]+" -v md="$(case $1 in *.md) echo 1;; *) echo 0;; esac)" \
        -v ptab="$(case $1 in */parameters.md|parameters.md) echo 1;; *) echo 0;; esac)" '
        md && /^[ \t]*(```|~~~)/ {
            if (!inf) { info=$0; sub(/^[ \t]*(```+|~~~+)[ \t]*/,"",info); split(info, w, /[ \t]+/)
                        inf=1; scan=(w[1]=="sh" || w[1]=="vcl" || w[1]=="vtc") }
            else inf=0
            next }
        {
            if (!md || !inf || scan) {
                s=$0; pre=""
                # candidate = an upper-case word followed by a dot; then test the prefix
                while (match(s, /[A-Z][A-Z0-9_]*[.][A-Za-z0-9_.*]+/)) {
                    t=substr(s, RSTART, RLENGTH)
                    c=(RSTART>1) ? substr(s, RSTART-1, 1) : substr(pre, length(pre), 1)
                    pre=pre substr(s, 1, RSTART+RLENGTH-1); s=substr(s, RSTART+RLENGTH)
                    if (c ~ /[A-Za-z0-9_]/ || t !~ pfx) continue
                    sub(/\.+$/, "", t)
                    print NR "\tcounter\t" t
                }
            }
            s=$0
            while (match(s, /(^|[^A-Za-z0-9_-])-p[ \t]+["\047]?[a-z_][a-z0-9_]*=/)) {
                t=substr(s, RSTART, RLENGTH); s=substr(s, RSTART+RLENGTH)
                sub(/^.*-p[ \t]+["\047]?/, "", t); sub(/=$/, "", t)
                if (t != "name") print NR "\tparam\t" t     # "-p name=value" placeholder
            }
            s=$0
            while (match(s, /param\.(set|show)[ \t]+[a-z_][a-z0-9_]*/)) {
                t=substr(s, RSTART, RLENGTH); s=substr(s, RSTART+RLENGTH)
                if (substr(s, 1, 1) ~ /[A-Za-z0-9_.-]/) continue
                sub(/^param\.(set|show)[ \t]+/, "", t)
                if (t != "changed" && t != "name") print NR "\tparam\t" t   # mode / placeholder
            }
            if (ptab && !inf && match($0, /^[ \t]*\|[ \t]*`[a-z_][a-z0-9_]*`[ \t]*\|/)) {
                t=substr($0, RSTART, RLENGTH); sub(/^[^`]*`/, "", t); sub(/`.*$/, "", t)
                print NR "\tparam\t" t
            }
        }' "$1"
}
check_names() {
    local f=$1 ed
    ed=$(edition_of "$f")
    name_tokens "$f" > "$TMP/names"
    [ -s "$TMP/names" ] || return 0
    # Lists hold globs ('*' = any text). A counter passes if it can name the same
    # counter as a listed glob (the token may itself hold '*'), or if it is a
    # group prefix of one (e.g. SMA.s0, VBE.boot.default).
    awk -F'\t' -v ed="$ed" -v f="$f" '
        function meet(a, b, i, j,   k, r) {   # do globs a[i..] and b[j..] intersect?
            k = i SUBSEP j
            if (k in memo) return memo[k]
            if (i > length(a) && j > length(b)) r = 1
            else if (substr(a, i, 1) == "*") r = meet(a, b, i+1, j) || (j <= length(b) && meet(a, b, i, j+1))
            else if (substr(b, j, 1) == "*") r = meet(a, b, i, j+1) || (i <= length(a) && meet(a, b, i+1, j))
            else r = (i <= length(a) && j <= length(b) && substr(a, i, 1) == substr(b, j, 1) && meet(a, b, i+1, j+1))
            return memo[k] = r
        }
        # Group prefix (SMA.s0, VBE.boot.default): a token with k < n segments
        # passes if it meets the first k segments of an n-segment glob.
        function known(t,   i, k, n, g, gs, j) {
            k = split(t, x, ".")
            for (i = 1; i <= cn; i++) {
                delete memo; if (meet(t, cg[i], 1, 1)) return 1
                n = split(cg[i], gs, ".")
                if (k < n) {
                    g = gs[1]; for (j = 2; j <= k; j++) g = g "." gs[j]
                    delete memo; if (meet(t, g, 1, 1)) return 1
                }
            }
            return 0
        }
        FILENAME ~ /-counters\.txt$/ { cg[++cn]=$0; next }
        FILENAME ~ /-params\.txt$/ { pk[$0]=1; next }
        $2=="param" { if (!($3 in pk)) print "FAIL 14 " f ":" $1 " unknown parameter for " ed ": " $3; next }
        $2=="counter" && !known($3) { print "FAIL 13 " f ":" $1 " unknown counter for " ed ": " $3 }
        ' "$NAMES/$ed-counters.txt" "$NAMES/$ed-params.txt" "$TMP/names" > "$TMP/c13"
    if [ -s "$TMP/c13" ]; then cat "$TMP/c13"; FAILS=$((FAILS+$(wc -l < "$TMP/c13"))); fi
}

# ---- dispatch
check_file() {
    local f=$1
    N_FILES=$((N_FILES+1))
    case $f in
        */SKILL.md|SKILL.md) check_skill_md "$f" ;;
    esac
    case $f in
        */scripts/*) head -n1 "$f" | grep -q 'bash' && { bash -n "$f" 2>/dev/null || fail 15 "$f" 1 "bash -n: syntax error"; } ;;
    esac
    case $f in
        */references/*.md) check_reference "$f" ;;
    esac
    case $f in
        *.md) check_links "$f"; check_anchors "$f"; check_blocks "$f" ;;
        *.vtc) run_vtc "$f" "$f" 1 ;;
        *.vcl) compile_vcl "$f" "$f" - 5 ;;
    esac
    check_names "$f"
    case $f in *.md) check_urls "$f" ;; esac
}

# Cache VCL/VTC run with the local tools: they must be Varnish Cache 9.x
need_cache=0
for p in "${ARGS[@]}"; do
    [ "$EDITION" = enterprise ] && break
    case $p in *skills/varnish-enterprise*|*fixtures/enterprise-*) ;; *) need_cache=1 ;; esac
done
if [ $need_cache -eq 1 ] && ! varnishd -V 2>&1 | grep -q '(varnish-9\.'; then
    echo "check.sh: the Cache skill needs varnishd and varnishtest 9.x in PATH (found: $(varnishd -V 2>&1 | head -n1))" >&2
    exit 2
fi

# Build the Enterprise image up front if any input is Enterprise edition
for p in "${ARGS[@]}"; do
    if [ "$EDITION" = enterprise ] || [ "$(edition_of "$p/")" = enterprise ] \
        || { [ -z "$EDITION" ] && [ -d "$p" ] && [ -n "$(find "$p" \( -path '*skills/varnish-enterprise/*' \
                -o -path '*fixtures/enterprise-*' \) -print -quit)" ]; }; then
        if [ ${#ENT_LIC[@]} -eq 0 ] && [ $SKIP_LICENSED -eq 0 ]; then
            echo "check.sh: Enterprise VCL needs a license to compile: set ENTERPRISE_LICENSE to a license" >&2
            echo "          file that covers the VMODs used, or pass --skip-licensed (or check only skills/varnish)" >&2
            exit 2
        fi
        ensure_enterprise_image; break
    fi
done

SHARED_A=; SHARED_B=; FIX_A=; FIX_B=
for p in "${ARGS[@]}"; do
    if [ -d "$p" ]; then
        q=${p%/}
        case $q in
            skills/varnish|*/skills/varnish) SHARED_A=$q ;;
            skills/varnish-enterprise|*/skills/varnish-enterprise) SHARED_B=$q ;;
            *fixtures/shared/a) FIX_A=$q ;;
            *fixtures/shared/b) FIX_B=$q ;;
        esac
        while IFS= read -r f; do check_word "$f"; done < <(find "$p" -type f -not -path '*/.git/*' | sort)
        while IFS= read -r f; do check_file "$f"; done < <(find "$p" -type f \
            \( -name '*.md' -o -name '*.vtc' -o -name '*.vcl' -o -name '*.sh' -o -path '*/scripts/*' \) | sort)
        if [ ! -f "$p/SKILL.md" ] && [ -d "$p/references" -o -d "$p/assets" ]; then
            fail 1 "$p/SKILL.md" 1 "SKILL.md missing"
        fi
        [ -f "$p/SKILL.md" ] && check_crosslinks "$p"
    elif [ -f "$p" ]; then
        check_word "$p"; check_file "$p"
    else
        fail 4 "$p" 0 "path not found"
    fi
done
[ -n "$SHARED_A" ] && [ -n "$SHARED_B" ] && { N_SHARED=1; check_shared "$SHARED_A" "$SHARED_B"; }
[ -n "$FIX_A" ] && [ -n "$FIX_B" ] && { N_SHARED=1; check_shared "$FIX_A" "$FIX_B"; }

# Whole-repository run: check 12 also covers everything else that is published.
if [ $DEFAULT_RUN -eq 1 ]; then
    while IFS= read -r f; do
        check_leak "$f" > "$TMP/c12"
        if [ -s "$TMP/c12" ]; then cat "$TMP/c12"; FAILS=$((FAILS+$(wc -l < "$TMP/c12"))); fi
    done < <(find "$ROOT/README.md" "$ROOT/evals" "$ROOT/tools" "$ROOT/.claude-plugin" -type f -not -path "$ROOT/tools/fixtures/*" | sort)
fi
# What ran, so that a check that did not run is visible.
{
    printf 'checked %d file(s): %d VCL compiled, %d VTC run, %d docker-test run, %d URL(s) fetched' \
        "$N_FILES" "$N_VCL" "$N_VTC" "$N_DOCKER" "$N_URL"
    [ $N_SHARED -eq 1 ] && printf ', shared blocks compared'
    printf '\n'
    [ $SKIPPED_LICENSED -gt 0 ] && echo "SKIPPED $SKIPPED_LICENSED Enterprise VCL compile check(s): no ENTERPRISE_LICENSE"
    [ $N_DOCKER_SKIPPED -gt 0 ] && echo "SKIPPED $N_DOCKER_SKIPPED docker-test block(s) and all URL fetches: --offline"
    [ $N_SHARED -eq 0 ] && echo "SKIPPED shared-block comparison: needs both skill directories"
} >&2

[ $FAILS -eq 0 ] || echo "$FAILS failure(s)" >&2
[ $FAILS -eq 0 ]

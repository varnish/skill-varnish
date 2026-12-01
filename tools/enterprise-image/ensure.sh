# Sourced by tools/check.sh and tools/gen-names.sh.
# The Enterprise test image: the 6.0 image plus varnish-plus-vmods-extra
# (kv, ratelimit, ...), built locally from this directory's Dockerfile.
ENTERPRISE_IMAGE=${ENTERPRISE_IMAGE:-varnish-enterprise-skill-test:6.0.18r8}

# ensure_enterprise_image: build $ENTERPRISE_IMAGE if missing; exit 2 on failure
ensure_enterprise_image() {
    docker image inspect "$ENTERPRISE_IMAGE" >/dev/null 2>&1 && return 0
    echo "building $ENTERPRISE_IMAGE from tools/enterprise-image/Dockerfile" >&2
    docker build -q -t "$ENTERPRISE_IMAGE" "$(dirname "${BASH_SOURCE[0]}")" >/dev/null || {
        echo "error: cannot build Enterprise test image $ENTERPRISE_IMAGE" >&2; exit 2; }
}

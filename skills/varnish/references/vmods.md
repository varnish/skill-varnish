# VMODs: import, packaged extras, which one to use

How VMODs (VCL modules) load, which ones ship with Varnish Cache 9.x, and the packaged extras that cover the usual gaps: tag purge, rate limiting, query strings, HTTPS and dynamic backends.
Read this when VCL needs something core does not offer, an `import` fails, or you choose between VMODs.

## Contents

- [How VMODs work](#how-vmods-work)
- [Installing packaged VMODs](#installing-packaged-vmods)
- [Built-in VMODs](#built-in-vmods)
- [Packaged VMODs](#packaged-vmods)
- [Which VMOD for which job](#which-vmod-for-which-job)
- [xkey: tag-based purge](#xkey-tag-based-purge)
- [vsthrottle: rate limiting](#vsthrottle-rate-limiting)
- [querystring: normalise query strings](#querystring-normalise-query-strings)
- [header: multi-line headers](#header-multi-line-headers)
- [reqwest: HTTPS and dynamic backends](#reqwest-https-and-dynamic-backends)
- [k8s_endpoint: Kubernetes endpoints](#k8s_endpoint-kubernetes-endpoints)
- [accept, var, bodyaccess](#accept-var-bodyaccess)
- [Writing your own](#writing-your-own)
- [Rarely needed](#rarely-needed)

## How VMODs work

- A VMOD is a shared library `libvmod_<name>.so`. `import <name>;` at the top of the VCL loads it from `vmod_path` (default: the build's vmod dir, `/usr/lib/varnish/vmods` on Debian/Ubuntu/Docker; ask `pkg-config --variable=vmoddir varnishapi`).
- `import name from "/path/libvmod_name.so";` loads a specific file. It is refused when `vcc_feature` has `-unsafe_path`.
- Import names use underscores: package `vmod-k8s-endpoint` → `import k8s_endpoint;`.
- Functions: `name.fn(args)`. Objects: `new obj = name.ctor(args);` in `vcl_init`, then `obj.method()` anywhere.
- Imports are resolved at compile time: a missing VMOD fails `vcl.load`, `varnishd -C`, and startup. Check before deploying: `varnishd -C -f /etc/varnish/default.vcl >/dev/null 2>&1 && echo OK` (`-C` writes the generated C and any error to stderr; to see the message rerun with `2>&1 | tail -8`).
- VMODs are built against one varnishd ABI. A VMOD from another Varnish version fails to load: upgrade VMOD packages together with `varnish`.
- VMODs run inside varnishd with its privileges. Install only packaged or reviewed ones ([security.md](security.md#inline-c-and-vmods)).

List what is loadable:

```sh
ls "$(pkg-config --variable=vmoddir varnishapi)"
docker run --rm varnish:9.1 ls /usr/lib/varnish/vmods
```

## Installing packaged VMODs

The varnish.org package repositories (set up in [getting-started.md](getting-started.md)) carry the curated VMODs below, built for Debian bookworm/trixie, Ubuntu noble/questing, RHEL 9/10 and Amazon Linux 2023.

```sh
sudo apt-get install varnish-modules vmod-querystring vmod-reqwest   # Debian/Ubuntu
sudo dnf install epel-release && sudo dnf install varnish-modules vmod-querystring   # RHEL: some need EPEL libs
```

- Version scheme: every package is `<varnish version>-<revision>` (e.g. `9.1.0-2`) and depends on exactly that `varnish` version. A new VMOD release bumps the revision of all packages. Pin and upgrade them as a set.
- `vmod-digest` is not built for RHEL 10 and Amazon Linux 2023 (no `libmhash`).
- The official Docker image `varnish:9.1` already contains every packaged VMOD except `vmod-oidc` ([docker.md](docker.md)).

Further reading: <https://www.varnish.org/docs/install-guide/install-debian-ubuntu/>, <https://www.varnish.org/docs/install-guide/install-rhel-compatible/>, packaging sources <https://github.com/varnish/pkg-varnish-cache>.

## Built-in VMODs

Shipped with `varnishd`, no package needed: `std`, `directors`, `purge`, `cookie`, `blob`, `h2`, `proxy`, `unix`, `math`, `tls`, plus `vtc` (tests only). Functions and examples: [vcl-reference.md](vcl-reference.md#bundled-vmods).

## Packaged VMODs

| VMOD (`import`) | Purpose | Package | Upstream |
|---|---|---|---|
| `xkey` | Surrogate keys: purge by tag | `varnish-modules` | <https://github.com/varnish/varnish-modules> |
| `vsthrottle` | Per-key rate limiting (per node) | `varnish-modules` | same |
| `header` | Multi-line headers (`Set-Cookie`), dynamic header names | `varnish-modules` | same |
| `var` | Task-local and global variables | `varnish-modules` | same |
| `accept` | Normalise `Accept*` headers | `varnish-modules` | same |
| `bodyaccess` | Match, hash, log the request body | `varnish-modules` | same |
| `saintmode` | Mark a backend sick for one object | `varnish-modules` | same |
| `str` | String helpers (`startswith`, `split`, ...) | `varnish-modules` | same |
| `tcp` | Congestion algorithm, pacing, `TCP_INFO` | `varnish-modules` | same |
| `querystring` | Sort/filter query parameters | `vmod-querystring` | <https://git.sr.ht/~dridi/vmod-querystring> |
| `reqwest` | HTTP client in VCL; HTTPS/HTTP2 dynamic backends | `vmod-reqwest` | <https://github.com/varnish-rs/vmod-reqwest> |
| `k8s_endpoint` | Director following a Kubernetes Service | `vmod-k8s-endpoint` | <https://github.com/varnish-rs/vmod-k8s_endpoint> |
| `fileserver` | Serve files from disk as a backend | `vmod-fileserver` | <https://github.com/varnish-rs/vmod-fileserver> |
| `rers` | Rust regex; body rewrite filter | `vmod-rers` | <https://github.com/varnish-rs/vmod-rers> |
| `digest` | HMAC, hashes, base64 | `vmod-digest` | <https://github.com/varnish/libvmod-digest> |
| `geoip2` | MaxMind `mmdb` lookups | `vmod-geoip2` | <https://github.com/varnishcache-friends/libvmod-geoip2> |
| `jq` | Parse JSON, query with jq filters | `vmod-jq` | <https://github.com/varnishcache-friends/libvmod-jq> |
| `redis` | Redis/Valkey client (sync) | `vmod-redis` | <https://github.com/carlosabalde/libvmod-redis> |
| `cfg` | Env vars, INI/JSON config files, Lua/JS scripts | `vmod-cfg` | <https://github.com/carlosabalde/libvmod-cfg> |
| `uuid` | Generate UUIDs | `vmod-uuid` | <https://github.com/otto-de/libvmod-uuid> |
| `oidc` | OpenID Connect login in front of the cache | `vmod-oidc` | <https://github.com/perbu/vmod_oidc> |

Versions in the 9.1.0 packages: varnish-modules 0.29.0, querystring 2.0.4, reqwest 0.1.1, k8s-endpoint 0.1.1, fileserver 0.1.1, rers 0.0.13, digest 1.1.1, cfg 9.1-22.1, redis 9.1-24.0; geoip2, jq and uuid are pinned git commits.

Not everywhere: `vmod-oidc` is in the repositories but not in the Docker image or the install guides; `vmod-k8s-endpoint` is in the image and repositories but has no varnish.org page. Anything not in this table (DNS directors, `dynamic`, `curl`, ...) is not packaged: build it yourself against the exact Varnish version, or prefer a packaged alternative.

Further reading: <https://www.varnish.org/docs/extra-features/>

## Which VMOD for which job

| Need | Use |
|---|---|
| Purge every page showing product 42 | `xkey` ([invalidation.md](invalidation.md#tag-based-invalidation-xkey)) |
| Rate limit clients or URLs | `vsthrottle` (counters are per Varnish node) |
| Strip `utm_*`, sort parameters | `querystring` (core `std.querysort()` only sorts) |
| Add/remove one of several `Set-Cookie` lines | `header` |
| Parse or filter `Cookie` | built-in `cookie` |
| Cut `Vary: Accept-Language` variants | `accept` |
| Origin over HTTPS with changing DNS, or HTTP/2 to origin | `reqwest` (core also does TLS to static backends: [backends.md](backends.md)) |
| Call an API from VCL (auth check, webhook) | `reqwest` |
| Backends from a Kubernetes Service | `k8s_endpoint` |
| Cache POST / match request body | `bodyaccess` (+ `std.cache_req_body`) |
| Sign/verify URLs (HMAC) | `digest` (+ built-in `blob`) |
| Country from client IP | `geoip2` |
| Request ID header | `uuid` |
| Runtime flags, values shared across requests | `var` (global), `cfg` (file/env) |
| Rewrite response bodies with a regex | `rers` |

## xkey: tag-based purge

The backend tags each response with an `xkey` header (keys separated by spaces or commas, or several `xkey` headers). `xkey.purge(keys)` removes every object carrying any of the keys and returns the count; `xkey.softpurge(keys)` sets their TTL to 0 but keeps grace/keep, so the next request gets stale content while a background fetch refreshes it. Strategy and alternatives: [invalidation.md](invalidation.md#tag-based-invalidation-xkey).

```vcl-snippet
import xkey;

backend default { .host = "192.0.2.10"; .port = "8080"; }

acl purgers { "localhost"; "192.0.2.0"/24; }

sub vcl_recv {
    if (req.method == "PURGE") {
        if (client.ip !~ purgers) {
            return (synth(403, "Forbidden"));
        }
        if (!req.http.xkey-purge) {
            return (synth(400, "Missing xkey-purge header"));
        }
        if (req.http.xkey-soft) {
            set req.http.n-gone = xkey.softpurge(req.http.xkey-purge);
        } else {
            set req.http.n-gone = xkey.purge(req.http.xkey-purge);
        }
        return (synth(200, "Invalidated " + req.http.n-gone + " objects"));
    }
}

sub vcl_backend_response {
    # Tag from VCL when the backend cannot: here by URL prefix
    if (bereq.url ~ "^/product/") {
        set beresp.http.xkey = beresp.http.xkey + " products";
    }
}

sub vcl_deliver {
    unset resp.http.xkey;              # internal; hide from clients
}
```

Purge: `curl -X PURGE -H 'xkey-purge: product-42 category-7' http://localhost:6081/`. Add `-H 'xkey-soft: 1'` for a soft purge.

- Tags must be in the object when it is inserted: set them in `vcl_backend_response`, not later.
- Counters: `varnishstat -f 'XKEY.*'` (`g_keys`, `g_bytes`).
- Upstream marks xkey as maintenance mode with known scalability limits: keep tags per object in the tens, not thousands.

Verified in the Docker image (purge by tag, then the next request is a miss):

```sh docker-test
set -eu
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
cat > "$d/xkey.vtc" <<'EOF'
varnishtest "xkey purge by tag"
server s1 {
	rxreq
	txresp -hdr "xkey: product-42 category-7" -body "v1"
	rxreq
	txresp -hdr "xkey: product-42" -body "v2"
} -start
varnish v1 -vcl+backend {
	import xkey;
	sub vcl_recv {
		if (req.method == "PURGE") {
			return (synth(200, "purged " + xkey.purge(req.http.xkey-purge)));
		}
	}
} -start
client c1 {
	txreq -url /p
	rxresp
	expect resp.body == "v1"
	txreq -req PURGE -url / -hdr "xkey-purge: category-7"
	rxresp
	expect resp.reason == "purged 1"
	txreq -url /p
	rxresp
	expect resp.body == "v2"
} -run
EOF
chmod -R a+rX "$d"
docker run --rm --name "skill-vmods-xkey-$$" -v "$d:/work:ro" varnish:9.1 varnishtest -q /work/xkey.vtc
echo "xkey.vtc: passed"
```

Further reading: <https://www.varnish.org/docs/extra-features/#vmod-xkey>

## vsthrottle: rate limiting

Token bucket per key, in memory, per Varnish node (N nodes allow N × the limit). `is_denied(key, limit, period, block)` consumes a token and returns true when the key is over `limit` requests per `period`; `block` keeps refusing for that long after a hit. Always call it with the same limit/period for a given key.

```vcl-snippet
import vsthrottle;

sub vcl_recv {
    # Behind a load balancer, set client.identity from a trusted X-Forwarded-For first
    if (req.url ~ "^/api/" &&
        vsthrottle.is_denied("api:" + client.identity, 100, 10s, 30s)) {
        return (synth(429, "Too Many Requests"));
    }
    if (req.url ~ "^/login" && req.method == "POST" &&
        vsthrottle.is_denied("login:" + client.identity, 5, 1m)) {
        return (synth(429, "Too Many Requests"));
    }
}
```

Also: `vsthrottle.remaining(key, limit, period)` (tokens left, for a `RateLimit-Remaining` header), `vsthrottle.blocked(...)` (time left in the block, for `Retry-After`).

## querystring: normalise query strings

Removes tracking parameters and sorts the rest so `?b=1&a=2&utm_source=x` and `?a=2&b=1` share one cache object.

```vcl-snippet
import querystring;

sub vcl_init {
    new tracking = querystring.filter(sort = true);
    tracking.add_glob("utm_*");
    tracking.add_string("gclid");
    tracking.add_string("fbclid");
    tracking.add_regex("^_ga");
}

sub vcl_recv {
    set req.url = tracking.apply(mode = drop);   # mode = keep turns the list into an allowlist
}
```

Functions without an object: `querystring.clean(url)` (drop empty parameters), `querystring.sort(url)`, `querystring.remove(url)` (drop the whole query string). The backend still sees the rewritten URL; if it needs the originals, copy `req.url` to a header first.

## header: multi-line headers

`set`/`unset` treat a header as one value. `header` works on individual lines of headers such as `Set-Cookie`.

```vcl-snippet
import header;

sub vcl_backend_response {
    header.remove(beresp.http.Set-Cookie, "^_tracking=");     # drop one cookie, keep the others
    header.append(beresp.http.Set-Cookie, "seen=1; Path=/");  # add a line, not overwrite
    # whole first Set-Cookie line matching the regex
    set beresp.http.X-Session-Cookie = header.get(beresp.http.Set-Cookie, "^session=");
}
```

Also `header.copy(src, dst)`, `header.regsub(beresp, regex, sub, all)` over all headers, `header.dyn(req, name)` for a header whose name is computed at runtime. Response caching with cookies: [caching-policy.md](caching-policy.md).

## reqwest: HTTPS and dynamic backends

A Rust VMOD wrapping an HTTP client. Its `.backend()` is a backend that re-resolves DNS, speaks HTTPS and HTTP/2, follows redirects and decompresses gzip/deflate/brotli. Use it when the origin is a cloud endpoint whose IPs change; for a fixed origin, a static backend (TLS included) is simpler ([backends.md](backends.md#dynamic-and-dns-backends)).

```vcl-snippet
import reqwest;

backend default none;

sub vcl_init {
    new origin = reqwest.client(
        base_url = "https://origin.example.com",   # path part is prefixed to bereq.url
        follow = 0,                                # do not follow redirects; pass them to clients
        timeout = 30s,
        connect_timeout = 3s);
}

sub vcl_recv {
    set req.backend_hint = origin.backend();
    set req.http.Host = "origin.example.com";
}
```

As an HTTP client (e.g. ask an auth service before serving):

```vcl-snippet
import reqwest;

sub vcl_init {
    new auth = reqwest.client(timeout = 2s);
}

sub vcl_recv {
    auth.init("check", "http://auth.internal:8080/verify", "GET");
    auth.set_header("check", "Authorization", req.http.Authorization);
    if (auth.status("check") != 200) {        # blocks until the response arrives
        return (synth(401, "Unauthorized"));
    }
}
```

Requests are named per task. `.send(name)` starts one in the background (fire-and-forget, or several in parallel read later with `.status()`); `.header()`, `.body_as_string()`, `.error()` read the result. Each call holds a worker thread while it waits: keep timeouts short.

Further reading: <https://www.varnish.org/docs/extra-features/#vmod-reqwest>

## k8s_endpoint: Kubernetes endpoints

Watches a Service's EndpointSlices through the Kubernetes API and exposes the pods as a random director. Pods come and go without a VCL reload. Varnish needs a service account allowed to list/watch EndpointSlices.

```vcl-snippet
import k8s_endpoint;

backend default none;

sub vcl_init {
    new app = k8s_endpoint.new(
        service_uri = "http://app",    # https:// enables TLS to the pods
        port_name = "http",            # named port in the EndpointSlice
        namespace = "production");     # default: the pod's own namespace
}

sub vcl_backend_fetch {
    set bereq.backend = app.backend(); # none (503) while no endpoint is ready
}
```

`app.dump()` returns the current endpoint list as JSON (handy in a `synth` debug page). Optional `wait_for_initial` controls whether `vcl_init` waits for the first endpoint list. Docs: <https://github.com/varnish-rs/vmod-k8s_endpoint>

## accept, var, bodyaccess

```vcl-snippet
import accept;
import var;
import std;
import bodyaccess;

sub vcl_init {
    new lang = accept.rule("en");     # fallback
    lang.add("en");
    lang.add("fr");
}

sub vcl_recv {
    # accept: one Accept-Language value per supported language → few Vary variants
    set req.http.Accept-Language = lang.filter(req.http.Accept-Language);

    # var: global values survive across requests (until VCL discard); task values do not
    if (req.url == "/admin/maintenance/on" && client.ip ~ localhost) {
        var.global_set("maintenance", "1");
        return (synth(200, "on"));
    }
    if (var.global_get("maintenance") == "1") {
        return (synth(503, "Maintenance"));
    }

    # bodyaccess: cache POST by body (usually a bad idea, see caching-policy.md)
    if (req.method == "POST" && req.url == "/search" && std.cache_req_body(64KB)) {
        set req.http.X-Method = req.method;
        return (hash);
    }
}

sub vcl_hash {
    if (req.http.X-Method == "POST") {
        bodyaccess.hash_req_body();
    }
}

sub vcl_backend_fetch {
    if (bereq.http.X-Method) {
        set bereq.method = bereq.http.X-Method;   # misses are fetched as GET otherwise
        unset bereq.http.X-Method;                # internal; do not leak to the backend
    }
}

acl localhost { "localhost"; }
```

`var` pitfall: VCL types an expression by its first operand. `"" + var.get_int("n") + "s"` works, `var.get_int("n") + "s"` does not.

## Writing your own

New VMODs are best written in Rust with the `varnish` crate (the packaged reqwest, rers, fileserver and k8s_endpoint are): [extending-rust.md](extending-rust.md). C VMODs need the `varnish-dev` headers and `vmodtool`. Testing a VMOD build with varnishtest: [testing.md](testing.md).

## Rarely needed

- `saintmode`: wrap backends (`new sm = saintmode.saintmode(b1, 10);` and add `sm.backend()` to a director), then call `saintmode.denylist(20s); return (retry);` in `vcl_backend_response` on a bad status. That backend is skipped for that object; past the threshold the whole backend is sick. Retries: [backends.md](backends.md#retries-and-vcl_backend_error).
- `digest`: `digest.hmac_sha256(key, msg)`, `digest.hash_sha256(s)`, `digest.base64url_nopad(s)` for signed URLs or cookies.
- `geoip2`: `new geo = geoip2.geoip2("/etc/varnish/GeoLite2-Country.mmdb");` then `geo.lookup("country/iso_code", client.ip)`. You supply the database (MaxMind account).
- `uuid`: `set req.http.X-Request-Id = uuid.uuid_v4();` when absent.
- `fileserver`: `new www = fileserver.root("/var/www");` then `set req.backend_hint = www.backend();`.
- `rers`: `new re = rers.init();`, `re.replace(s, regex, sub)`; body rewrite with `set beresp.filters = "rers";` plus `re.replace_resp_body(regex, sub)`.
- `cfg`: `new env = cfg.env();` then `env.get("ORIGIN_HOST")`; `cfg.file("/etc/varnish/flags.ini", period = 60)` re-reads a file periodically.
- `redis`: synchronous Redis/Valkey calls (`db.command("GET"); db.push(key); db.execute();`). Every call blocks a worker thread: low timeouts, local server.
- `jq`: `jq.parse(request)` after `std.cache_req_body()`, then `jq.get(".user.id", "")`.
- `str`: `str.split(s, n, sep)`, `str.startswith(a, b)`, `str.contains(a, b)`.
- `tcp`: `tcp.set_socket_pace(1000)` throttles one client connection to ~1000 KB/s; `tcp.congestion_algorithm("bbr")`.
- `oidc`: not in the Docker image; install `vmod-oidc` from the repositories and follow its README.

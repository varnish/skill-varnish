# Backends, probes, directors, retries

How Varnish Cache 9.x talks to origin servers: backend definitions, timeouts, health probes, load-balancing directors, retries and the CLI to inspect or force backend health.
Read this when you add or change an origin, see `503 Backend fetch failed`, need health checks or load balancing, or want to retry a failed fetch on another server.

## Contents

- [Backend definition](#backend-definition)
- [Timeouts and connection limits](#timeouts-and-connection-limits)
- [Health probes](#health-probes)
- [Directors: which one](#directors-which-one)
- [Director examples](#director-examples)
- [Retries and vcl_backend_error](#retries-and-vcl_backend_error)
- [CLI: inspect and force health](#cli-inspect-and-force-health)
- [Dynamic and DNS backends](#dynamic-and-dns-backends)
- [Diagnosing backend failures](#diagnosing-backend-failures)
- [Rarely needed](#rarely-needed)

## Backend definition

```vcl
vcl 4.1;

backend default {
    .host = "192.0.2.10";          # IPv4, "[2001:db8::1]", or a DNS name
    .port = "8080";                # default 80 (443 when .ssl = 1)
    .host_header = "www.example.com";  # Host for probes and requests lacking one
    .connect_timeout = 1s;
    .first_byte_timeout = 30s;
    .between_bytes_timeout = 10s;
    .max_connections = 200;
}
```

- Exactly one of `.host` or `.path` (Unix domain socket: `.path = "/run/app.sock";`, or `@name` for an abstract socket). Both → "Address redefinition". A missing socket at load is a warning, not an error.
- **DNS names are resolved once, at VCL load.** The name must resolve to at most one IPv4 and one IPv6 address, else the VCL fails to compile; an unresolvable name fails the load. Prefer IP addresses; reload the VCL to follow DNS changes, or see [Dynamic and DNS backends](#dynamic-and-dns-backends).
- The backend named `default` is used when VCL sets none; otherwise the first one defined.
- A defined but unreferenced backend is a compile error ("Unused backend"). Reference it (`req.backend_hint`, `bereq.backend`, a director) or declare `unused name;`.
- `backend default none;` defines an always-failing backend (fetch → 503). Use it when every real backend sits in a director or is created by a VMOD, so no real server becomes the implicit default.
- Select per request: `set req.backend_hint = name;` in `vcl_recv`, or `set bereq.backend = name;` in `vcl_backend_fetch`.

**TLS to the origin:** `.ssl = 1;`. Defaults: `.ssl_sni = 1`, `.ssl_verify_peer = 1`, **`.ssl_verify_host = 0`** (turn it on). `.ssl_ca_file` for a private CA. `.ssl` cannot be combined with `.path`. Without `.ssl = 1`, only `.ssl_ca_file` (or `ssl_*` next to an explicit `.ssl = 0`) is a compile error; `.ssl_verify_host = 1` or `.ssl_sni = 0` alone compiles and does nothing, so the backend stays plain HTTP. Full table and verified behaviour: [tls-http2.md#backend-tls](tls-http2.md#backend-tls).

```vcl
vcl 4.1;

backend api {
    .host = "192.0.2.20";
    .host_header = "api.example.com";   # SNI and certificate name
    .ssl = 1;
    .ssl_verify_host = 1;
}
```

All attributes (9.1.0): `host port path host_header connect_timeout first_byte_timeout between_bytes_timeout probe max_connections proxy_header preamble via authority wait_timeout wait_limit ssl ssl_sni ssl_verify_peer ssl_verify_host ssl_ca_file` (plus legacy inverted `ssl_nosni`, `ssl_noverify`). There is no `.certificate` attribute.

Further reading: <https://www.varnish.org/docs/reference/vcl-backend/>, <https://www.varnish.org/docs/users-guide/vcl-backends/>

## Timeouts and connection limits

| Setting | Parameter default | Meaning |
|---|---|---|
| `connect_timeout` | 3.5s | TCP (and TLS) connect |
| `first_byte_timeout` | 60s | wait for the first response byte after sending the request |
| `between_bytes_timeout` | 60s | max gap between body reads |
| `.max_connections` | unlimited | cap on concurrent connections to this backend |

- Precedence: `bereq.<timeout>` set in `vcl_backend_fetch` > backend attribute > global parameter. Prefer per-backend attributes over raising the global parameter ([parameters.md](parameters.md)).
- Lower `first_byte_timeout` for origins that should answer fast: a quick failure lets grace serve stale content ([caching-policy.md#grace-and-keep](caching-policy.md#grace-and-keep)). Raise it per backend (or per URL via `bereq.first_byte_timeout`) for slow reports/exports.
- First-byte and between-bytes timeouts do not apply to `pipe`.
- When `.max_connections` is reached, the fetch fails at once (503), counted in `VBE.*.busy` and `MAIN.backend_busy`. Queueing instead (`.wait_limit`, `.wait_timeout`) is experimental; see [Rarely needed](#rarely-needed).
- Connections are pooled and reused across VCLs for the same address. Idle pooled connections close after `backend_idle_timeout` (60s): keep it **below** the origin's keep-alive timeout, otherwise Varnish reuses connections the origin already closed. A failed reused connection is retried once on a fresh one (`bereq.retry_connect`, default true; set false for non-idempotent requests).

## Health probes

```vcl
vcl 4.1;

probe health {
    .url = "/healthz";
    .expected_response = 200;
    .interval = 5s;
    .timeout = 2s;
    .window = 8;
    .threshold = 3;
}

backend app1 { .host = "192.0.2.11"; .port = "8080"; .probe = health; }
backend app2 { .host = "192.0.2.12"; .port = "8080"; .probe = health; }

sub vcl_recv {
    if (req.url ~ "^/admin/") {
        set req.backend_hint = app2;
    } else {
        set req.backend_hint = app1;
    }
}
```

| Field | Default | Notes |
|---|---|---|
| `.url` | `"/"` | builds `GET <url> HTTP/1.1`, `Host: <.host_header or .host>`, `Connection: close` |
| `.request` | – | full raw request as adjacent strings (CRLF added); must contain `Connection: close`; replaces `.url` |
| `.expected_response` | 200 | exact status that counts as good |
| `.timeout` | 2s | per probe |
| `.interval` | 5s | between probes |
| `.window` | 8 (max 64) | how many recent probes are considered |
| `.threshold` | 3 (≤ window) | good probes in the window needed to be healthy |
| `.initial` | threshold − 1 | probes counted as good at VCL load |
| `.expect_close` | true | false: wait for `.timeout` instead of connection close |

- Healthy ⇔ at least `threshold` of the last `window` probes succeeded. With the defaults, a backend goes sick after 6 consecutive failures and recovers after 3 successes; reaction time ≈ count × `.interval`.
- Default `.initial` = threshold − 1, so a freshly loaded backend becomes healthy on its first good probe and serves 503 until then.
- Setting `.threshold` alone sets `window = threshold + 1`; `.window` without `.threshold` is a compile error.
- Three forms: inline `.probe = { ... }`, named `probe x { }` + `.probe = x;`, or `probe default { }`, which applies to every backend without `.probe`.
- Probes run for every **loaded** VCL (warm), identical probes are coalesced. Discard old VCLs to stop their probes.
- Point the probe at a cheap endpoint that checks what the app needs (DB, etc.), not at a cached page. Probes bypass the cache.
- A probe needing auth: `.request = "HEAD /healthz HTTP/1.1" "Host: app.example.com" "Authorization: Basic ..." "Connection: close";`.
- In VCL: `std.healthy(req.backend_hint)` (import std) tests a backend or director. It is always true for a backend without a probe: grace-on-outage needs one.

Further reading: <https://www.varnish.org/docs/reference/vcl-probe/>

## Directors: which one

Directors come from the built-in `directors` VMOD (`import directors;`). Create them in `vcl_init`; a director's `.backend()` is a BACKEND you assign to `req.backend_hint` or `bereq.backend`.

| Need | Director | Notes |
|---|---|---|
| Spread load evenly over equal servers | `round_robin()` | default choice for stateless app servers |
| Servers of different capacity | `random()` | `.add_backend(b, weight)`; weight is required |
| Active/passive, maintenance page, backup origin | `fallback(sticky=false)` | first healthy in insertion order; `sticky=true` stays on the current one when a higher-priority backend recovers |
| Same key → same server (cache-tier sharding, sticky sessions, origin caches) | `shard()` | consistent hashing: adding/removing a server remaps only its share of keys; rampup/warmup |
| Simple key hashing | `hash()` | `.backend(key)`; remaps most keys on any change. Prefer `shard()` |

- Directors skip sick backends. If no child is healthy, `.backend()` gives no usable backend and the fetch fails (503).
- Directors nest: a director is healthy if any child is. Layer `fallback` over `round_robin`s for primary/secondary pools.
- `.backend()` returns the director itself; the concrete backend is chosen when the backend connection is made (after `vcl_backend_fetch`). Use `.backend().resolve()` if VCL must know the real backend (e.g. to log it).
- Members can be added or removed at runtime from VCL (`.add_backend()` / `.remove_backend()`), e.g. driven by a VMOD.

Further reading: <https://www.varnish.org/docs/reference/vmod_directors/>

## Director examples

Round-robin pool with a fallback origin and a probe:

```vcl
vcl 4.1;

import directors;

probe health { .url = "/healthz"; .interval = 2s; .window = 5; .threshold = 3; }

backend default none;
backend web1   { .host = "192.0.2.11"; .port = "8080"; .probe = health; }
backend web2   { .host = "192.0.2.12"; .port = "8080"; .probe = health; }
backend backup { .host = "192.0.2.99"; .port = "8080"; .probe = health; }

sub vcl_init {
    new pool = directors.round_robin();
    pool.add_backend(web1);
    pool.add_backend(web2);

    new site = directors.fallback();
    site.add_backend(pool.backend());   # used while any pool member is healthy
    site.add_backend(backup);
}

sub vcl_recv {
    set req.backend_hint = site.backend();
}
```

Shard by URL (cache-friendly origins or a second Varnish tier); on retry, move to the next server on the ring:

```vcl
vcl 4.1;

import directors;

backend default none;
backend c1 { .host = "192.0.2.21"; }
backend c2 { .host = "192.0.2.22"; }
backend c3 { .host = "192.0.2.23"; }

sub vcl_init {
    new ring = directors.shard();
    ring.add_backend(c1);
    ring.add_backend(c2);
    ring.add_backend(c3);
    ring.reconfigure();
}

sub vcl_backend_fetch {
    set bereq.backend = ring.backend(by=URL, alt=bereq.retries);
}

sub vcl_backend_response {
    if (beresp.status >= 500 && bereq.retries < 1) {
        return (retry);
    }
}
```

- `shard.backend()` options: `by=HASH` (default; the `vcl_hash` digest in backend context, `req.url` in client context), `URL`, `KEY` (with `key=ring.key(req.http.X-Session)`), `BLOB`; `alt=N` picks the N-th alternative; `healthy=CHOSEN|IGNORE|ALL`; `.add_backend(b, rampup=30s)` eases a recovered server back in.
- Sticky sessions by cookie: `set req.backend_hint = ring.backend(by=KEY, key=ring.key(req.http.Cookie));` (or the `hash` director: `h.backend(req.http.Cookie)`).
- Weighted: `new w = directors.random(); w.add_backend(big, 3.0); w.add_backend(small, 1.0);` sends 75 % / 25 %.

## Retries and vcl_backend_error

A fetch fails into `vcl_backend_error` on connect failure, timeout, no healthy backend, `max_connections` reached, or `return (error(...))`. The built-in sub produces a 503 "Backend fetch failed" page with `Retry-After: 5`.

```vcl
vcl 4.1;

import std;

backend primary   { .host = "192.0.2.31"; }
backend secondary { .host = "192.0.2.32"; }

sub vcl_recv {
    set req.backend_hint = primary;
    if (req.method == "POST") {
        std.cache_req_body(1MB);     # needed to resend a body on retry
    }
}

sub vcl_backend_fetch {
    if (bereq.retries > 0) {
        set bereq.backend = secondary;
    }
}

sub vcl_backend_response {
    if (beresp.status >= 500 && bereq.retries < 1 && bereq.method == "GET") {
        return (retry);
    }
}

sub vcl_backend_error {
    if (bereq.retries < 1) {
        return (retry);
    }
    set beresp.uncacheable = true;   # do not cache the error page
    set beresp.ttl = 0s;
}
```

- `return (retry)` is legal in `vcl_backend_response`, `vcl_backend_error` and `vcl_backend_refresh`, not in `vcl_backend_fetch`. It re-enters `vcl_backend_fetch` with `bereq.retries` incremented.
- Cap: `max_retries` (default 4). Exceeding it from `vcl_backend_response` goes to `vcl_backend_error`; from `vcl_backend_error` the client gets a 503.
- An error page returned with `deliver` from `vcl_backend_error` **is cached** with the current `beresp.ttl` unless you mark it uncacheable.
- Only retry idempotent requests (GET/HEAD) unless the origin can handle duplicates. Request bodies need `std.cache_req_body()` to be resent.
- Rather than a 503, serve stale content: keep `beresp.grace` long and let directors/probes mark the backend sick ([caching-policy.md#grace-and-keep](caching-policy.md#grace-and-keep)). Subroutine flow: [vcl-fsm.md](vcl-fsm.md).

Further reading: <https://www.varnish.org/docs/reference/vcl-step/>

## CLI: inspect and force health

```sh
varnishadm backend.list                 # all backends of all VCLs: Admin, Probe (good/window), Health
varnishadm backend.list -p 'boot.web1'  # probe detail with the shift register
varnishadm backend.list -j              # JSON
varnishadm backend.set_health 'boot.web1' sick      # drain: take out of rotation
varnishadm backend.set_health 'boot.web1' healthy   # force in, ignore probes
varnishadm backend.set_health 'boot.web1' auto      # back to probe-driven
```

Names are `<vcl>.<backend>` (`boot` is the VCL loaded at startup); patterns are globs (`'*.web*'`). Directors are listed too, with `Probe` = healthy children / total.

```
Backend name   Admin   Probe   Health   Last change
boot.web1      probe   0/5     sick     Thu, 26 Nov 2026 16:13:44 GMT
 Current states  good:  0 threshold:  3 window:  5
  Average response time of good probes: 0.000000
  Oldest ================================================== Newest
  --------------------------------------------------------44444444 Good IPv4
  --------------------------------------------------------XXXXXXXX Good Xmit
  --------------------------------------------------------RRRRRRRR Good Recv
  ------------------------------------------------------HH-------- Happy
```

Read it right to left (newest last): `4`/`6` connected over IPv4/IPv6, `X` request sent, `R` response read, `H` = the probe counted as good (status matched `.expected_response`). Above: the server answers (`4XR`) but never `H`, so the status is wrong (here a 404 on the probe URL). No `4` at all → nothing listening / firewall. `HH` at the far left are the oldest entries (the `.initial` good probes).

`set_health` is runtime-only and per VCL: after loading a new VCL, set it again for the new VCL's backends.

Further reading: <https://www.varnish.org/docs/reference/varnish-cli/>

## Dynamic and DNS backends

Native backends are static: defined in VCL, address resolved at load. Varnish Cache ships **no DNS director**. Options:

| Need | Option |
|---|---|
| Few servers, rarely changing IPs | static backends + director; reload VCL on change (automate with config management) |
| Origin behind a changing DNS name, HTTPS, HTTP/2 | `vmod-reqwest`: `reqwest.client(base_url=...)` with `.backend()`, re-resolves the host |
| Kubernetes Service endpoints | `vmod-k8s-endpoint`: a director that follows the Service's endpoints |
| Serve files from disk, no origin | `vmod-fileserver` |
| Avoid one backend for one object after an error | `saintmode` (varnish-modules) |

All are packaged with Varnish (and present in the official Docker image). Usage and examples: [vmods.md](vmods.md). VMOD-created backends with probes should set `.initial` explicitly.

## Diagnosing backend failures

| Symptom | First checks |
|---|---|
| 503 "Backend fetch failed" | `varnishlog -g request -q 'RespStatus == 503'` → `FetchError` text; `backend.list` health |
| `FetchError backend <name>: unhealthy` | probe detail (`backend.list -p`), `VBE.*.happy`, `MAIN.backend_unhealthy` |
| `FetchError first byte timeout` | origin slow; raise `.first_byte_timeout` for that backend or fix the origin |
| `FetchError backend <name>: fail errno 111 (Connection refused)` or a connect timeout | `VBE.*.fail_econnrefused`, `VBE.*.fail_etimedout`, firewall, `.host`/`.port` |
| `MAIN.backend_busy` / `VBE.*.busy` rising | `.max_connections` reached |
| `VBE.*.fail_eaddrnotavail` | ephemeral ports exhausted (often with `.proxy_header`); widen `net.ipv4.ip_local_port_range` |
| Errors right after idle periods | origin keep-alive shorter than `backend_idle_timeout`; check `BackendOpen` `reuse` lines |

Useful commands:

```sh
varnishlog -g raw -i Backend_health             # probe transitions: "Went sick", "Went healthy"
varnishlog -g request -i FetchError,BackendOpen,BerespStatus
varnishstat -1 -f 'VBE.*.happy' -f 'MAIN.backend_*'
```

`VBE.<vcl>.<backend>.happy` is the probe shift register as a bitmap (0 = every recent probe failed). Full method: [troubleshooting.md](troubleshooting.md); counters: [metrics.md](metrics.md); log queries: [logging.md](logging.md).

## Rarely needed

- `.proxy_header = 1|2`: send a PROXY v1/v2 header to the origin with the client address. Each connection then carries a single request; watch for `EADDRNOTAVAIL`.
- `.via = other_backend;`: connect through a PROXY2-speaking proxy (e.g. haproxy doing TLS for Varnish); `.authority` sets the TLV authority sent to it. The via backend cannot be a director.
- `.preamble = :BASE64:;`: bytes sent at the start of each new connection.
- `.wait_limit` / `.wait_timeout` (params `backend_wait_limit` = 0, `backend_wait_timeout` = 0s): queue requests when `.max_connections` is reached instead of failing. Experimental; keep timeouts at a couple of seconds at most, queued requests hold worker threads.
- `backend_remote_error_holddown` (0.25s) / `backend_local_error_holddown` (10s): after connect errors, further attempts to that address are skipped for this long (`VBE.*.helddown`).
- `bereq.retry_connect = false;`: disable the automatic reconnect after a failed reused connection.
- `.host` with a service name port: `"example.com:http"`; IPv6: `"[2001:db8::1]"`.

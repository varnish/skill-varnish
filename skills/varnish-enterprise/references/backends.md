# Backends, probes, directors, dynamic backends

How Varnish Enterprise 6.0 talks to origin servers: backend definitions, backend TLS, timeouts, health probes, directors (`udo` first), DNS-driven backends with `udo` + `activedns` or `goto`, retries, and the CLI to inspect or force backend health (checked on 6.0.18r8).
Read this when you add or change an origin, see `503 Backend fetch failed`, need health checks, load balancing or TLS to the origin, or the origin's IP addresses change (cloud, Kubernetes, autoscaling).

## Contents

- [Backend definition](#backend-definition)
- [Backend TLS](#backend-tls)
- [Timeouts and connection limits](#timeouts-and-connection-limits)
- [Health probes](#health-probes)
- [Directors: which one](#directors-which-one)
- [Dynamic backends: udo + activedns](#dynamic-backends-udo--activedns)
- [goto: a simpler DNS director](#goto-a-simpler-dns-director)
- [Retries and vcl_backend_error](#retries-and-vcl_backend_error)
- [CLI: inspect and force health](#cli-inspect-and-force-health)
- [Diagnosing backend failures](#diagnosing-backend-failures)
- [Rarely needed](#rarely-needed)

## Backend definition

```vcl
vcl 4.1;

backend default {
    .host = "192.0.2.10";              # IPv4, "[2001:db8::1]", or a DNS name
    .port = "8080";                    # default 80 (443 when .tls is set)
    .host_header = "www.example.com";  # Host for probes and requests lacking one
    .connect_timeout = 1s;
    .first_byte_timeout = 30s;
    .between_bytes_timeout = 10s;
    .max_connections = 200;
}
```

- Exactly one of `.host` or `.path` (Unix domain socket). On 6.0 a `.path` that does not exist **fails the compile** (`Backend path: Cannot stat`).
- **DNS names are resolved once, when the VCL compiles.** An unresolvable name fails the load (`could not be resolved to an IP address`); a name with several A (or AAAA) records fails too (`resolves to too many addresses`). Use IPs, or a dynamic director ([udo + activedns](#dynamic-backends-udo--activedns)) when addresses change.
- The backend named `default` is used when VCL sets none; otherwise the first one defined. `backend default none;` defines an always-failing placeholder: use it when every real backend is created by a director, so no real server becomes the implicit default.
- An unused backend is only a warning on 6.0 (`vcc_err_unref` is off), not an error. There is no `unused` keyword.
- Select per request: `set req.backend_hint = name;` in `vcl_recv`, or `set bereq.backend = name;` in `vcl_backend_fetch`.
- Attributes on 6.0.18: `host port path host_header connect_timeout first_byte_timeout between_bytes_timeout last_byte_timeout probe max_connections proxy_header wait_limit wait_timeout dscp` and the TLS ones below. Not on 6.0: `.via`, `.authority`, `.preamble`, `.ssl_ca_file`.

Further reading: <https://docs.varnish-software.com/varnish-enterprise/features/>

## Backend TLS

Enterprise talks HTTPS to origins natively: no stunnel or haproxy in between.

```vcl
vcl 4.1;

backend api {
    .host = "192.0.2.20";
    .host_header = "api.example.com";   # SNI and the name checked in the certificate
    .tls = true;                        # port defaults to 443
    .tls_verify_host = true;            # off by default: turn it on
}
```

| Attribute (alias) | Default | Notes |
|---|---|---|
| `.tls` (`.ssl = 1`) | false | Enables TLS to the origin |
| `.tls_sni` (`.ssl_sni`) | true | SNI = `.host_header` if set, else `.host` |
| `.tls_verify_peer` (`.ssl_verify_peer`) | true | Chain checked against the system trust store |
| `.tls_verify_host` (`.ssl_verify_host`) | **false** | Certificate name checked against `.host_header` or `.host` |
| `.certificate` | none | ID of a client certificate for mTLS |

Verified behaviour:

- A certificate that fails verification (self-signed, unknown CA, wrong name with `.tls_verify_host`) gives `Error ssl:-1:SSL_ERROR_SSL` then `FetchError ... fail errno 71 (Protocol error)` and a 503. errno 71 is not only "the origin does not speak TLS".
- **`.tls_verify_host` does nothing when `.tls_verify_peer = false`**: a wrong name is accepted. Never disable peer verification outside tests.
- A private CA: there is no `.ssl_ca_file` on 6.0. Add the CA to the system store, or point `SSL_CERT_FILE` / `SSL_CERT_DIR` in varnishd's environment at it.
- A plain backend (no `.tls`) pointed at a TLS port fails with `FetchError HTC eof (-1)`.
- Client certificates (mTLS to the origin): load at startup with `varnishd -z id=/etc/varnish/client.pem`, or live with `varnishadm backend.cert.load id /path.pem` (`backend.cert.list`, `backend.cert.discard`). A `.certificate` ID that is not loaded does not fail `vcl.load`: fetches 503 until it is.
- TLS sessions to backends are reused (`MAIN.backend_tls_sess_new` vs `MAIN.backend_tls_sess_reuse`).

Client-side TLS and certificates: [tls-http2.md](tls-http2.md).

## Timeouts and connection limits

| Setting | Parameter default | Meaning |
|---|---|---|
| `connect_timeout` | 3.5s | TCP (and TLS) connect |
| `first_byte_timeout` | 60s | wait for the first response byte |
| `between_bytes_timeout` | 60s | max gap between body reads |
| `last_byte_timeout` | 0 (off) | Enterprise-only: cap on the whole response time |
| `.max_connections` | unlimited | concurrent connections to this backend |

- Precedence: `bereq.<timeout>` set in `vcl_backend_fetch` > backend attribute > parameter. Prefer per-backend values over changing the parameter ([parameters.md](parameters.md)).
- A short `first_byte_timeout` lets grace serve stale content quickly when the origin hangs ([caching-policy.md](caching-policy.md#grace-and-keep)); raise it per URL (`set bereq.first_byte_timeout = 300s;`) for slow exports.
- `last_byte_timeout` stops origins that trickle bytes forever; set it per backend (`.last_byte_timeout = 120s;`) or per fetch (`bereq.last_byte_timeout`).
- When `.max_connections` is reached the fetch fails at once (`FetchError backend X: busy`, `MAIN.backend_busy`, `VBE.*.*.busy`).
- Idle pooled connections close after `backend_idle_timeout` (60s): keep it **below** the origin's keep-alive timeout, otherwise Varnish reuses connections the origin already closed (`FetchError HTC eof (-1)` after idle periods).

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
| `.url` | `"/"` | `GET <url>` with `Host: <.host_header or .host>`, `Connection: close` |
| `.request` | none | Raw request lines (adjacent strings); replaces `.url`; must contain `Connection: close` |
| `.expected_response` | 200 | exact status that counts as good |
| `.timeout` / `.interval` | 2s / 5s | per probe / between probes |
| `.window` / `.threshold` | 8 / 3 | healthy = at least threshold good probes among the last window |
| `.initial` | threshold − 1 | probes counted good at load: the backend is healthy after one good probe |
| `.expect_close` | true | boolean: wait for the backend to close |
| `.tcponly` | 0 | `.tcponly = 1;` only tests that TCP connects (an integer: `true` does not compile) |

- `probe default { ... }` applies to every backend without `.probe`.
- Probes run for every warm VCL. Discard old VCLs (`vcl.discard`) to stop their probes.
- Point the probe at a cheap endpoint that checks what the app needs, not at a cached page.
- `std.healthy(req.backend_hint)` (import std) tests a backend or director. It is always true for a backend without a probe: grace-on-outage needs one.
- Health in monitoring: `VBE.<vcl>.<backend>.is_healthy` (Enterprise-only gauge, 1 = healthy) and `VBE.<vcl>.<backend>.happy` (probe bitmap). Transitions: `varnishlog -g raw -i Backend_health` (`Went sick`, `Back healthy`).

## Directors: which one

| Need | Use | Notes |
|---|---|---|
| Load balancing on Enterprise | **`udo.director(hash\|random\|fallback)`** | One director for static and DNS backends; weights, priorities, retries move to an untried backend. Licensed |
| Origin addresses from DNS (cloud, k8s, SRV) | `udo` + `activedns` | [next section](#dynamic-backends-udo--activedns) |
| Several Varnish nodes sharing one cache | `cluster.vcl` (uses `udo`) | [cluster.md](cluster.md) |
| No license for `udo`, or code shared with Varnish Cache | `directors` (round_robin, random, fallback, hash, shard) | Bundled, unlicensed, same API as Cache |

`udo` types: `hash` (default: the same object always goes to the same backend, like `shard`), `random` (with weights), `fallback` (first healthy). `.add_backend(be, weight = 2, priority = 1)`: lower priority numbers are used first (RFC 2782), so `priority = 2` is a backup tier.

```vcl
vcl 4.1;

import udo;

probe health { .url = "/healthz"; .interval = 2s; .window = 5; .threshold = 3; }

backend default none;
backend web1   { .host = "192.0.2.11"; .port = "8080"; .probe = health; }
backend web2   { .host = "192.0.2.12"; .port = "8080"; .probe = health; }
backend backup { .host = "192.0.2.99"; .port = "8080"; .probe = health; }

sub vcl_init {
    new site = udo.director(random);
    site.add_backend(web1, weight = 2);
    site.add_backend(web2);
    site.add_backend(backup, priority = 2);   # only when web1 and web2 are sick
}

sub vcl_backend_fetch {
    set bereq.backend = site.backend();
}

sub vcl_backend_error {
    if (bereq.retries < 2) {
        return (retry);                        # udo picks a backend not tried yet
    }
}
```

- Directors skip sick backends; with none healthy the fetch fails (`FetchError Director <name> returned no backend`, 503). `udo` directors nest: add `other.backend()` as a member.
- The same with `directors`: `new rr = directors.round_robin(); rr.add_backend(web1);`, `directors.fallback()`, `directors.shard()` + `.reconfigure()`. On 6.0 there is no `.resolve()` on a director backend.

Further reading: <https://docs.varnish-software.com/varnish-enterprise/vmods/udo/>

## Dynamic backends: udo + activedns

Static backends never follow DNS. `activedns` resolves a name in the background and `udo` creates and removes one backend per address. The tag string is the only link between them.

```vcl
vcl 4.1;

import activedns;
import udo;

backend default none;

probe app_probe {
    .url = "/healthz";
    .threshold = 3;
    .initial = 3;          # healthy at creation: skips the warm-up only
}

backend app_template {     # attributes copied to every created backend
    .host = "0.0.0.0";     # ignored, required by VCL syntax
    .connect_timeout = 2s;
    .first_byte_timeout = 20s;
}

sub vcl_init {
    new app_dns = activedns.dns_group("app.example.com:8080");
    app_dns.set_backend_template(app_template);
    app_dns.set_probe_template(app_probe);

    new app = udo.director(random);
    app.subscribe(app_dns.get_tag());
}

sub vcl_backend_fetch {
    set bereq.backend = app.backend();
}
```

- Created backends are named `udo.<director>.(sa4:IP:PORT)`; `VCL_Log` records start with `udo: Created backend`. They appear in `backend.list`.
- Resolution is asynchronous. **Until the first resolution completes the director has no backend: the first requests after a VCL load can 503.** `app_dns.refresh(host, true)` waits for an update; with `.initial = .threshold` new backends do not wait for probes. That only skips the warm-up: if the new address is down, the backend is used until its first probe fails (fetches get connection errors), then goes sick and the director again has no backend. On `503` after a DNS change, read `Backend_health` first ([troubleshooting.md](troubleshooting.md#backend-dns-changes-not-picked-up-udo--activedns)).
- Re-resolution follows the DNS record TTL by default (`set_ttl_rule(abide)`); `.set_ttl(30s)` + `.set_ttl_rule(force)` imposes your own interval (the custom TTL is also used when DNS returns TTL 0).
- HTTPS origins: `activedns.dns_group("https://app.example.com")`, or `.tls = true` in the template. `.subscribe(tag, host_header = "app.example.com")` sets Host and SNI independently of the resolved name.
- SRV records (Kubernetes headless services): `.set_mode_rule(srv)`; `.set_hash_rule(service)` keeps backend identity stable when pod IPs change.
- A DNS failure keeps the previous backends (default update rule `ignore_error`); NXDOMAIN empties the director unless `.set_update_rule(ignore_empty)`.
- Both VMODs are licensed: `VMOD activedns is not available with the loaded Varnish Enterprise license` at compile time means the license lacks them.

Tested recipe with a VTC: [vmod-recipes.md](vmod-recipes.md). DNS for cluster membership: [cluster.md](cluster.md#membership-from-dns).

Further reading: <https://docs.varnish-software.com/varnish-enterprise/vmods/activedns/>

## goto: a simpler DNS director

`goto` is the older DNS director, ungated ([vmod-catalog.md](vmod-catalog.md#loading-vmods-on-enterprise)): one call creates a self-refreshing pool. Prefer `udo` + `activedns` when licensed (shared resolver cache across VCLs, templates, `udo` failover).

```vcl
vcl 4.1;

import goto;

backend default none;

sub vcl_init {
    new api = goto.dns_director("api.example.com", port = "443", ssl = true,
        host_header = "api.example.com", ttl = 30s, ip_version = ipv4);
}

sub vcl_recv {
    set req.backend_hint = api.backend();
}
```

- `ip_version = ipv4` matters: a name with both A and AAAA records (even `localhost`) gets one backend per address, and requests alternate; if the origin does not listen on IPv6, every other fetch is a 503.
- Arguments mirror backend attributes (`connect_timeout`, `first_byte_timeout`, `probe`, `max_connections`, `ssl_verify_host`, `certificate`...).
- `goto.dns_backend(name)` returns a backend for one fetch (only in `vcl_backend_*` and `vcl_pipe`). Building it from `bereq.http.Host` turns Varnish into an open proxy: check the host against an allow-list first.
- Logs: `VCL_Log vmod-goto: created backend goto.00000000.(IP).(https://api.example.com:443)...`; counters `MAIN.goto_dns_lookups`, `MAIN.goto_dns_lookup_fails`.

Further reading: <https://docs.varnish-software.com/varnish-enterprise/vmods/goto/>

## Retries and vcl_backend_error

A fetch fails into `vcl_backend_error` on connect failure, timeout, no healthy backend, `max_connections` reached, or `return (error(...))`. The built-in delivers a 503 "Backend fetch failed" page.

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

- `return (retry)` is legal in `vcl_backend_response` and `vcl_backend_error` (no `vcl_backend_refresh` on 6.0). Cap: `max_retries` (4).
- An error page built in `vcl_backend_error` is cached only if `beresp.ttl` is above 0s when the sub returns. It starts at 0s, so that happens only when your VCL sets it.
- Retry only idempotent requests unless the origin handles duplicates.
- Better than any error page: serve stale content (grace, or the `stale` VMOD: [caching-policy.md](caching-policy.md#grace-and-keep)). Flow: [vcl-fsm.md](vcl-fsm.md#backend-side).

## CLI: inspect and force health

```sh
varnishadm backend.list                  # every backend of every VCL
varnishadm backend.list -p 'boot.web1'   # probe detail
varnishadm backend.list -j               # JSON
varnishadm backend.set_health 'boot.web1' sick      # drain
varnishadm backend.set_health 'boot.web1' healthy   # force in, ignore probes
varnishadm backend.set_health 'boot.web1' auto      # back to probe-driven
```

Names are `<vcl>.<backend>` (`boot` is the VCL loaded at startup); globs work (`'*.web*'`). 6.0 output:

```
Backend name                   Admin      Probe                Last updated
boot.web1                      probe      Sick 0/5
  Current states  good:  0 threshold:  3 window:  5
  Average response time of good probes: 0.000000
  Oldest ================================================== Newest
  -----------------------------------------------------HH--------- Happy
```

`Probe` is `Healthy`/`Sick` plus good probes / window. Read the bitmap right to left (newest last): `4`/`6` connected, `X` sent, `R` read, `H` good. Only `Happy` lines and no `4` → nothing listens (the `HH` on the left are the `.initial` probes); `4XR` without `H` → the status is not `.expected_response`. `set_health` is runtime-only and per VCL: set it again after loading a new VCL.

## Diagnosing backend failures

Start with the backend transaction's `FetchError` (the client side only shows the 503):

```sh
varnishlog -g request -q 'RespStatus >= 500' -i FetchError,Error,BackendOpen,Timestamp
varnishlog -g raw -i Backend_health
varnishstat -1 -f 'VBE.*.is_healthy' -f 'VBE.*.fail*' -f 'MAIN.backend_*'
```

| `FetchError` text | Meaning | Fix |
|---|---|---|
| `fail errno 111` (refused), `110` (timeout), `101` (unreachable) | Nothing listening, `connect_timeout`, routing/firewall | `.host`/`.port`, firewall; `VBE.*.*.fail_econnrefused`, `fail_etimedout` |
| `fail errno 71 (Protocol error)` | Backend TLS failed, including certificate verification | [Backend TLS](#backend-tls) |
| `fail errno 104` | Reset by peer; with TLS often a wrong SNI | `.host_header`, `.tls_sni` |
| `backend X: unhealthy` | Probe says sick, or `set_health sick` | `backend.list -p` |
| `backend X: busy` | `.max_connections` reached | Raise it or fix the slow origin |
| `HTC eof (-1)` | Origin closed a reused idle connection, or plain HTTP to a TLS port | `backend_idle_timeout` below origin keep-alive |
| `HTC idle (3)` | No response within `first_byte_timeout` | Origin slowness; per-backend timeout |
| `No backend` / `Director <name> returned no backend` | No `backend_hint`, or every member sick; dynamic director not resolved yet | Probes, DNS, [udo + activedns](#dynamic-backends-udo--activedns) |

`VBE.*.*.fail_eaddrnotavail` rising: ephemeral ports exhausted (often with `.proxy_header`). Full method: [troubleshooting.md](troubleshooting.md); counters: [metrics.md](metrics.md); log queries: [logging.md](logging.md).

## Rarely needed

- **`probe_proxy`**: send a backend's probe somewhere else, or route every probe through VCL (licensed). `probe_proxy.override(app1, health, checker);` in `vcl_init` probes `checker` on behalf of `app1`. `include "probe-proxy.vcl";` makes all probes enter `vcl_recv` (`probe_proxy.is_probe()` is true), so VCL can add auth headers or accept several statuses; with `probe_proxy_opts.set("per_host", "true")` one probe per director replaces one per dynamic backend. Docs: <https://docs.varnish-software.com/varnish-enterprise/vmods/probe_proxy/>
- `.proxy_header = 1|2`: send a PROXY header with the client address; one request per connection, watch `fail_eaddrnotavail`.
- `.wait_limit` / `.wait_timeout` (params `backend_wait_limit`, `backend_wait_timeout`, experimental): queue fetches when `.max_connections` is reached instead of failing.
- `backend_remote_error_holddown` / `backend_local_error_holddown`: after connect errors, skip that address for a while (`VBE.*.*.helddown`).
- `.dscp = 10;`: DSCP marking on backend connections.
- `udo` failover that retries the same backends: `.reset(exhausted, beresp.backend)` and `.avoid_backend()`; client pinning with `.set_hash()` + `crypto.hash`.
- `saintmode` (ungated): avoid one backend for one object after an error.

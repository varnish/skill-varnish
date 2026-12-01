# Caching policy: TTL, grace, keep, Vary, hashing

How Varnish Cache 9.x decides whether a response is cached, for how long, under which key, and how to raise the hit rate.
Read this when objects are not cached (or cached too long), when you need stale-while-revalidate, when cookies or `Vary` kill the hit rate, or before you write `vcl_backend_response` / `vcl_hash`.

## Contents

- [Decision order at a glance](#decision-order-at-a-glance)
- [How the TTL is computed](#how-the-ttl-is-computed)
- [Overriding the TTL in VCL](#overriding-the-ttl-in-vcl)
- [Grace and keep](#grace-and-keep)
- [Hit-for-miss vs hit-for-pass](#hit-for-miss-vs-hit-for-pass)
- [Cookies, Set-Cookie, Authorization](#cookies-set-cookie-authorization)
- [Vary](#vary)
- [Hashing (vcl_hash)](#hashing-vcl_hash)
- [Raising the hit rate: checklist](#raising-the-hit-rate-checklist)
- [Rarely needed](#rarely-needed)

## Decision order at a glance

| Step | Where | What happens |
|---|---|---|
| 1 | `vcl_recv` (built-in `vcl_req_*` hooks) | Non-GET/HEAD, `Authorization` or `Cookie` → `pass` (never cached). |
| 2 | `vcl_hash` | Key = URL + Host (or server IP). See [Hashing](#hashing-vcl_hash). |
| 3 | Core, before `vcl_backend_response` | `beresp.ttl`/`grace`/`keep` computed from status + headers (next section). |
| 4 | Your `vcl_backend_response` | You may override `beresp.ttl`, `grace`, `keep`, `uncacheable`. |
| 5 | Built-in `vcl_backend_response` (unless you `return`) | `ttl <= 0`, `Set-Cookie`, `Cache-Control: no-cache/no-store/private`, `Surrogate-Control: no-store`, `Vary: *` → hit-for-miss. |

Your VCL runs before the built-in subroutine of the same name; the built-in runs only if your code does not `return`. Details: [vcl-fsm.md#built-in-vcl](vcl-fsm.md#built-in-vcl), legal actions: [vcl-fsm.md#return-actions](vcl-fsm.md#return-actions).

## How the TTL is computed

Core sets defaults, then parses the backend response (the TTL log record is tagged `RFC`):

1. `ttl = default_ttl` (2m), `grace = default_grace` (10s), `keep = default_keep` (0s).
2. `Age` response header is subtracted: an object with `max-age=100` and `Age: 10` has 90 s left.
3. By status:

| Status | TTL source |
|---|---|
| 200, 203, 204, 300, 301, 304, 404, 410, 414 | `Cache-Control: s-maxage`, else `max-age`, else `Expires`, else `default_ttl` |
| 302, 307 | same, but **no** `default_ttl`: uncacheable (ttl -1) unless `Cache-Control`/`Expires` present |
| anything else (206, 401, 403, 500, 503, ...) | ttl -1 → built-in makes it hit-for-miss |

4. `Cache-Control: stale-while-revalidate=N` sets the initial grace to N (only if ttl ≥ 0).

Precision that bites:

- `s-maxage` beats `max-age`; both beat `Expires`.
- `Expires` in the past (relative to `Date`) → ttl 0. If `Date` is missing or within `clock_skew` of local time, `Expires` is compared to the local clock; otherwise `Expires - Date` is used.
- `Expires: Thu, 01 Jan 1970 00:00:00 GMT` (epoch) and unparsable values such as `Expires: 0` are treated as **absent** → `default_ttl` applies, the object is cached for 2 minutes. Send `Cache-Control: max-age=0` or `no-store` instead.
- `404` is cached for `default_ttl` when no headers say otherwise.
- `Cache-Control: no-cache`, `no-store`, `private` do **not** change the TTL in core; the built-in VCL acts on them (step 5 above). `Pragma` and `stale-if-error` are ignored.
- Request `Cache-Control` from clients is ignored. Use `req.max_age` / `req.grace` in VCL if you want that behaviour.

Inspect the result per transaction:

```
varnishlog -g request -q 'ReqURL eq "/some/path"' -i TTL,BereqURL
#  TTL  RFC 120 10 0 <now> <origin> <date> <expires> <max-age> cacheable
#  TTL  VCL 3600 10 0 <origin> cacheable        <- after your VCL changed it
```

Further reading: <https://www.varnish.org/docs/reference/vcl-var/> (`beresp.ttl`), <https://www.varnish.org/docs/users-guide/increasing-your-hitrate/>.

## Overriding the TTL in VCL

`set beresp.ttl = X` means "fresh for X from now" (Age is already accounted for). Typical policy:

```vcl
vcl 4.1;

backend default { .host = "127.0.0.1"; .port = "8080"; }

sub vcl_backend_response {
	# Static assets: long TTL, ignore whatever the app says.
	# Only 200: a 404 or a redirect on such a URL keeps the origin's TTL.
	if (beresp.status == 200 &&
	    bereq.url ~ "\.(css|js|png|jpe?g|gif|svg|woff2?)(\?.*)?$") {
		unset beresp.http.Set-Cookie;
		set beresp.ttl = 1d;
	}

	# Never cache server errors; never keep a failed background refresh.
	if (beresp.status >= 500) {
		if (bereq.is_bgfetch) {
			return (abandon);
		}
		set beresp.ttl = 0s;
	}

	# Short TTL, long grace: content is refreshed in the background.
	set beresp.grace = 1h;

	# Let the built-in VCL still apply its safety checks: no return here.
}
```

Rules:

- Prefer leaving the built-in checks active (no `return (deliver)`): a `Set-Cookie` that slips through then becomes hit-for-miss instead of a session leak.
- `return (deliver)` skips the built-in checks. Only do it when you have explicitly handled `Set-Cookie`, `private` and `Vary: *` yourself.
- A response marked `Cache-Control: private` stays uncacheable even with `set beresp.ttl = 1h` unless you unset/override the header or return.
- The client still sees the backend's `Cache-Control`. If you raise the Varnish TTL, consider rewriting `beresp.http.Cache-Control` for browsers, or make the backend send `s-maxage` (Varnish) plus `max-age` (browsers).
- After rewriting `beresp.status`, `Date`, `Age` or `Cache-Control`, call `std.rfc_ttl()` to recompute ttl/grace/keep the way core would.

## Grace and keep

An object lives `ttl + grace + keep`:

| Phase | Lookup result | Client waits for backend? | Backend request |
|---|---|---|---|
| fresh (`ttl` left) | `vcl_hit` | no | none |
| grace (ttl over, grace left) | `vcl_hit`, stale object delivered | **no** | one background fetch (`bereq.is_bgfetch`), conditional if ETag/Last-Modified |
| keep (ttl + grace over) | `vcl_miss` | yes | conditional (`If-None-Match`/`If-Modified-Since`); 304 reuses stored body |
| gone | `vcl_miss` | yes | plain fetch |

Worked timeline, object fetched at t=0 with `Cache-Control: max-age=60, stale-while-revalidate=30`, `ETag: "a"`, and `set beresp.keep = 5m` in VCL:

```
t=0      miss, fetch, store (ttl 60, grace 30, keep 300)
t=0-60   hits
t=75     hit on stale copy, delivered at once; bgfetch sent with If-None-Match: "a"
         -> 200: new object replaces old; 304: old body kept, timers renewed
         all clients arriving during the bgfetch also get the stale copy
t=95     (if no request came between 60 and 90) grace over -> vcl_miss,
         client waits for a conditional fetch; 304 -> stored body is reused
t>390    object gone, plain miss
```

`assets/grace.vtc` proves both halves (stale delivered without waiting; keep turns a miss into a 304 refresh). Run it: `varnishtest -v ../assets/grace.vtc` ([file](../assets/grace.vtc)).

Recommended setup: short TTL, long grace, grace capped while the backend is healthy:

```vcl
vcl 4.1;

import std;

backend default {
	.host = "127.0.0.1";
	.port = "8080";
	.probe = { .url = "/health"; .interval = 5s; }
}

sub vcl_recv {
	# Healthy backend: serve at most 10s of staleness.
	# Sick backend: the full object grace (24h) applies.
	if (std.healthy(req.backend_hint)) {
		set req.grace = 10s;
	}
}

sub vcl_backend_response {
	set beresp.grace = 24h;
	if (beresp.http.ETag || beresp.http.Last-Modified) {
		set beresp.keep = 1h;
	}
}
```

Notes:

- Grace only helps when there is a stale object; it does not protect a URL that was never cached.
- `std.healthy()` is always true for a backend without a probe, so the sick-backend grace above never triggers: add a `.probe` ([backends.md](backends.md#health-probes)).
- Set `beresp.keep` alongside grace so expired objects can be revalidated with a conditional request instead of a full fetch.
- `keep` is useless without `ETag` or `Last-Modified` on the stored object.
- Grace hits count in `MAIN.cache_hit` and `MAIN.cache_hit_grace`; background fetches in `MAIN.s_bgfetch`.
- Probes and health: [backends.md](backends.md).

Further reading: <https://www.varnish.org/docs/users-guide/vcl-grace/>.

## Hit-for-miss vs hit-for-pass

Both store a small marker object so later lookups skip request coalescing (no waiting list) for an uncacheable URL.

| | Hit-for-miss (HFM) | Hit-for-pass (HFP) |
|---|---|---|
| Created by | `set beresp.uncacheable = true` (built-in `vcl_beresp_hitmiss`, ttl = `uncacheable_ttl`, 2m) | `return (pass(DURATION))` in `vcl_backend_response` (never by built-in) |
| Next lookup runs | `vcl_miss` (`req.is_hitmiss`) | `vcl_pass` (`req.is_hitpass`) |
| Next response cacheable? | Yes: a cacheable response replaces the marker at once | No: passes until DURATION expires |
| Client `If-*` headers | Stripped (fetch like a miss) | Forwarded; backend may answer 304 |
| Counter / log | `MAIN.cache_hitmiss`, `HitMiss` | `MAIN.cache_hitpass`, `HitPass` |

Choose HFM (the default) when cacheability depends on the response and can change. Choose HFP only when you are sure the URL stays uncacheable, e.g. responses with a validator that the client can revalidate directly:

```vcl
sub vcl_backend_response {
	if (beresp.ttl <= 0s && (beresp.http.ETag || beresp.http.Last-Modified)) {
		return (pass(120s));
	}
}
```

- `beresp.uncacheable` cannot be reset to `false` once set.
- A `return (pass)` from `vcl_recv` is a plain pass: no marker, no coalescing.
- Uncacheable bodies go to Transient storage and are streamed; see `transit_buffer` in [parameters.md](parameters.md).
- To end an HFP early for one URL: purge it ([invalidation.md](invalidation.md)) or a request with `req.hash_always_miss`.

## Cookies, Set-Cookie, Authorization

Built-in behaviour:

| Header | Hook | Effect |
|---|---|---|
| request `Authorization` | `vcl_req_authorization` | pass |
| request `Cookie` | `vcl_req_cookie` | pass |
| response `Set-Cookie` | `vcl_beresp_cookie` | hit-for-miss for `uncacheable_ttl` |

On a typical site every request carries analytics cookies, so the hit rate is near 0 until you act. Options, safest first:

1. Strip cookies only where content is identical for everyone (static assets, public pages), and strip `Set-Cookie` on the same responses.
2. Keep only the cookies the backend reads (allow-list), drop the rest; then pass only if a relevant cookie remains.
3. Override just the hook. A user `vcl_req_cookie` that returns early stops the built-in `pass` but keeps every other built-in check:

```vcl
sub vcl_req_cookie {
	# Cookies are irrelevant for these paths: cache them anyway.
	if (req.url ~ "^/(static|assets)/") {
		unset req.http.Cookie;
		return;
	}
	# Otherwise fall through to the built-in: pass if a Cookie remains.
}

sub vcl_recv {
	# Allow-list: keep only "sessionid", drop analytics cookies.
	if (req.http.Cookie) {
		set req.http.Cookie = ";" + req.http.Cookie;
		set req.http.Cookie = regsuball(req.http.Cookie, "; +", ";");
		set req.http.Cookie = regsuball(req.http.Cookie, ";(sessionid)=", "; \1=");
		set req.http.Cookie = regsuball(req.http.Cookie, ";[^ ][^;]*", "");
		set req.http.Cookie = regsuball(req.http.Cookie, "^[; ]+|[; ]+$", "");
		if (req.http.Cookie == "") {
			unset req.http.Cookie;
		}
	}
}
```

Never cache a response that carries `Set-Cookie` with a session id: every client would receive the same session. If you cache personalised responses on a cookie, add the cookie to the hash (see below) and know that each user gets a private copy.

More cookie recipes: [vcl-cookbook.md](vcl-cookbook.md).

## Vary

Varnish stores one variant per distinct value of each request header listed in `Vary`, under the same hash. Matching is exact string comparison.

- `Accept-Encoding` is normalised by core (to `gzip` or removed) when `http_gzip_support` is on (default). Leave it alone.
- `Vary: *` → hit-for-miss (built-in).
- `Vary: User-Agent` or `Vary: Cookie` → one copy per distinct value: hit rate collapses and memory fills. Normalise the header in `vcl_recv` into a few buckets, or remove the `Vary` in `vcl_backend_response` if the content does not actually vary.
- A hard purge (`return (purge)`) removes all variants; see [invalidation.md](invalidation.md).

Normalise before lookup:

```vcl
sub vcl_recv {
	if (req.http.Accept-Language ~ "^fr") {
		set req.http.Accept-Language = "fr";
	} else {
		set req.http.Accept-Language = "en";
	}
}
```

Detect variant explosion: the `vary_notice` parameter (default 10) logs a notice when one hash has that many variants; also check `MAIN.n_object` growth versus distinct URLs.

## Hashing (vcl_hash)

The cache key is a SHA-256 over every `hash_data()` input. Built-in `vcl_hash`: `req.url`, then `req.http.host` (or `server.ip` if no Host).

- The built-in `vcl_req_host` lower-cases `Host`; URLs are case-sensitive and include the query string.
- Add inputs **without** returning, so the built-in URL + Host still get appended:

```vcl
sub vcl_hash {
	# One copy per currency; URL and Host still added by the built-in.
	if (req.http.X-Currency) {
		hash_data(req.http.X-Currency);
	}
}
```

- `return (lookup)` in your `vcl_hash` means **only your** inputs form the key. Forgetting `req.url` there makes every URL share one object.
- Normalise in `vcl_recv` instead of adding entropy: strip tracking query parameters (`utm_*`, `gclid`, `fbclid`), sort query strings (`std.querysort`), collapse `www.` hosts. Every distinct key is a separate miss.
- Prefer `Vary` (backend-declared) for content negotiation and `hash_data()` for VCL-decided variants; do not use both for the same header.

Further reading: <https://www.varnish.org/docs/users-guide/vcl-hashing/>.

## Raising the hit rate: checklist

Measure first ([metrics.md](metrics.md), [logging.md](logging.md)):

```
varnishstat -1 -f MAIN.cache_hit -f MAIN.cache_miss -f MAIN.cache_hitmiss \
    -f MAIN.cache_hitpass -f MAIN.s_pass -f MAIN.n_lru_nuked
# hit ratio = cache_hit / (cache_hit + cache_miss); passes are excluded, look at s_pass too
varnishtop -i BereqURL                          # what reaches the backend most
varnishtop -i ReqURL -q 'VCL_call eq "PASS"'    # most passed URLs
varnishtop -i ReqURL -q 'VCL_call eq "MISS"'    # most missed URLs
varnishlog -g request -q 'ReqURL ~ "^/foo"' -i VCL_call,TTL,HitMiss,HitPass,ReqHeader
```

Then work down the list:

1. **Passes dominated by `Cookie`/`Authorization`?** Strip or allow-list cookies (above).
2. **Many `HitMiss`?** Look at the TTL line: `Set-Cookie`, `Cache-Control: private/no-cache`, or status not in the cacheable list. Fix at the backend or override in `vcl_backend_response`.
3. **TTL 0 or tiny?** Backend sends `max-age=0`/past `Expires`. Set `beresp.ttl` for those paths.
4. **Same content under many keys?** Normalise Host, strip tracking parameters, sort query strings.
5. **`Vary` on a high-cardinality header?** Normalise or remove it.
6. **`MAIN.n_lru_nuked` rising?** The cache is too small: objects are evicted before expiry. Raise storage size ([parameters.md](parameters.md), [architecture.md](architecture.md)).
7. **Misses after every expiry?** Add grace so refreshes happen in the background.
8. **Invalidation too broad?** Purging whole sections on every edit destroys the hit rate; purge narrowly or use tags ([invalidation.md](invalidation.md)).

Watch the trend over time with [otel.md](otel.md) rather than one-off snapshots.

## Rarely needed

- `req.max_age` (`req.ttl` is the older variable with the same role and still works): upper bound on object age for a hit. In 9.1, `req.max_age = 0s` forces a miss while keeping request coalescing.
- `req.hash_always_miss = true`: force a fetch and replace the object only on success (refresh pattern, see [invalidation.md](invalidation.md)).
- `req.hash_ignore_busy`: do not wait on an in-progress fetch; only for multi-tier/peer setups that would otherwise deadlock.
- `req.hash_ignore_vary`: return the first variant regardless of `Vary`.
- `shortlived` (10s): objects with `ttl + grace + keep` below this go to Transient storage.
- Client conditionals: Varnish answers `If-None-Match`/`If-Modified-Since` with 304 itself on hits, misses and passes. Remove the client `If-*` headers in `vcl_miss`/`vcl_pass` to suppress.
- Range and HEAD: on a cacheable fetch (miss) Varnish fetches the full object with GET and serves the range or HEAD from the cached copy; on pass both are forwarded to the backend as-is. In 9.1 the built-in strips `Range` from non-GET requests.
- Caching POST: requires saving `req.method`, restoring `bereq.method` in `vcl_backend_fetch`, and hashing the request body (needs a VMOD such as bodyaccess from varnish-modules, see [vmods.md](vmods.md)). Usually a bad idea.
- `Surrogate-Control`: only `no-store` is honoured (built-in); `max-age` in it is not parsed. When the header is present, the built-in ignores `Cache-Control: no-cache/no-store/private`.

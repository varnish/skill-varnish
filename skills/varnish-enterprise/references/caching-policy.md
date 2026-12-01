# Caching policy: TTL, grace, keep, Vary, hashing

How Varnish Enterprise 6.0 decides whether a response is cached, for how long, under which key, how to serve stale content when the origin fails, and how to raise the hit rate (checked on 6.0.18r8).
Read this when objects are not cached (or cached too long), when you need stale-while-revalidate or stale-if-error, when cookies or `Vary` kill the hit rate, or before you write `vcl_backend_response` / `vcl_hash`.

## Contents

- [Decision order at a glance](#decision-order-at-a-glance)
- [How the TTL is computed](#how-the-ttl-is-computed)
- [Overriding the TTL in VCL](#overriding-the-ttl-in-vcl)
- [Grace and keep](#grace-and-keep)
- [Stale if error: the stale VMOD](#stale-if-error-the-stale-vmod)
- [Hit-for-miss vs hit-for-pass](#hit-for-miss-vs-hit-for-pass)
- [Cookies, Set-Cookie, Authorization](#cookies-set-cookie-authorization)
- [Vary](#vary)
- [Hashing (vcl_hash)](#hashing-vcl_hash)
- [Raising the hit rate: checklist](#raising-the-hit-rate-checklist)
- [Rarely needed](#rarely-needed)

## Decision order at a glance

| Step | Where | What happens |
|---|---|---|
| 1 | Built-in `vcl_recv` | Unknown methods → `pipe`; other non-GET/HEAD, `Authorization` or `Cookie` → `pass` (never cached). |
| 2 | `vcl_hash` | Key = URL + Host (or server IP). See [Hashing](#hashing-vcl_hash). |
| 3 | Core, before `vcl_backend_response` | `beresp.ttl`/`grace`/`keep` computed from status + headers (next section). |
| 4 | Your `vcl_backend_response` | You may override `beresp.ttl`, `grace`, `keep`, `uncacheable`. |
| 5 | Built-in `vcl_backend_response` (unless you `return`) | `ttl <= 0`, `Set-Cookie`, `Cache-Control: no-cache/no-store/private`, `Surrogate-Control: no-store`, `Vary: *` → hit-for-miss. |

Your VCL runs before the built-in subroutine of the same name; the built-in runs only if your code does not `return`. 6.0 has **no hook subs** (`vcl_req_cookie`, `vcl_beresp_*`...): to change one built-in check you handle the case yourself before it, or copy the whole built-in sub. Details: [vcl-fsm.md](vcl-fsm.md#built-in-vcl), legal actions: [vcl-fsm.md](vcl-fsm.md#return-actions).

## How the TTL is computed

Core sets defaults, then parses the backend response (the log record is `TTL RFC ...`):

1. `ttl = default_ttl` (2m), `grace = default_grace` (10s), `keep = default_keep` (0s).
2. The `Age` response header is subtracted: `max-age=100` with `Age: 10` leaves 90 s.
3. By status:

| Status | TTL source |
|---|---|
| 200, 203, 204, 300, 301, 304, 404, 410, 414 | `Cache-Control: s-maxage`, else `max-age`, else `Expires`, else `default_ttl` |
| 302, 307 | same, but **no** `default_ttl`: uncacheable unless `Cache-Control`/`Expires` present |
| 206 | only for `slicer` sub-fetches; otherwise uncacheable |
| anything else (401, 403, 500, 503...) | ttl -1 → built-in makes it hit-for-miss |

4. `Cache-Control: stale-while-revalidate=N` sets the initial grace to N (only if ttl ≥ 0).

Precision that bites:

- `s-maxage` beats `max-age`; both beat `Expires`. `Expires` earlier than `Date` → ttl 0.
- `Expires: 0` and other unparsable values are treated as **absent**: `default_ttl` applies and the object is cached 2 minutes. Send `Cache-Control: max-age=0` or `no-store` instead.
- A `404` is cached for `default_ttl` when no header says otherwise.
- `no-cache`, `no-store`, `private` do **not** change the TTL in core; the built-in VCL acts on them (step 5). `stale-if-error` and `Pragma` are ignored by core (see [the stale VMOD](#stale-if-error-the-stale-vmod)).
- Client `Cache-Control` request headers are ignored. Cap object age per request with `req.ttl` ([Rarely needed](#rarely-needed)).

Inspect the result per transaction:

```
varnishlog -g request -q 'ReqURL eq "/some/path"' -i TTL,BereqURL
#  TTL  RFC 120 10 0 <now> <origin> <date> <expires> <max-age> cacheable
#  TTL  VCL 3600 10 0 <origin> cacheable        <- after your VCL changed it
#  TTL  HFM 120 0 0 <origin> uncacheable        <- built-in made a hit-for-miss
```

## Overriding the TTL in VCL

`set beresp.ttl = X` means "fresh for X from now" (Age already accounted for). Typical policy:

```vcl
vcl 4.1;

backend default { .host = "127.0.0.1"; .port = "8080"; }

sub vcl_backend_response {
	# Static assets: long TTL, ignore whatever the app says.
	if (bereq.url ~ "\.(css|js|png|jpe?g|gif|svg|woff2?)(\?.*)?$") {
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

- Prefer leaving the built-in checks active (no `return (deliver)`): a `Set-Cookie` that slips through becomes hit-for-miss instead of a session leak.
- `return (deliver)` skips the built-in checks. Only do it when you handled `Set-Cookie`, `private` and `Vary: *` yourself.
- `Cache-Control: private` keeps the object uncacheable even with `set beresp.ttl = 1h`, unless you unset the header or return.
- The client still sees the backend's `Cache-Control`. If you raise the Varnish TTL, rewrite `beresp.http.Cache-Control` for browsers, or have the backend send `s-maxage` (Varnish) plus `max-age` (browsers).
- There is no `std.rfc_ttl()` on 6.0: after rewriting `Cache-Control`, `Age` or the status, set `beresp.ttl`/`grace` yourself.

## Grace and keep

An object lives `ttl + grace + keep`:

| Phase | Lookup result | Client waits? | Backend request |
|---|---|---|---|
| fresh (`ttl` left) | `vcl_hit` | no | none |
| grace (ttl over, grace left) | `vcl_hit`, stale object delivered | **no** | one background fetch (`bereq.is_bgfetch`), conditional if ETag/Last-Modified |
| keep (ttl + grace over) | `vcl_miss` | yes | conditional (`If-None-Match`/`If-Modified-Since`); a 304 reuses the stored body |
| gone | `vcl_miss` | yes | plain fetch |

[`assets/grace.vtc`](../assets/grace.vtc) proves both halves on 6.0: a stale copy is delivered while the refresh is held back, and `keep` turns a miss into a 304 refresh. Run it: `varnishtest -v grace.vtc` ([testing.md](testing.md)).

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

- Grace only helps when a stale object exists; a URL never cached gets no protection.
- `std.healthy()` is always true for a backend without a probe ([backends.md](backends.md#health-probes)).
- `keep` is useless without `ETag` or `Last-Modified` on the stored object.
- Counters: grace hits count in `MAIN.cache_hit` and `MAIN.cache_hit_grace`; 304 revalidations in `MAIN.fetch_304`. There is no `s_bgfetch` counter on 6.0; a background fetch that found no thread is `MAIN.bgfetch_no_thread`. In the log (`varnishlog -g request -i Hit,ReqURL`), the `Hit` record's second field is the remaining TTL: negative on a grace hit.

## Stale if error: the stale VMOD

Grace serves stale content during the refresh, but if the refresh fails after grace has run out the client gets the error. The licensed `stale` VMOD revives the old object instead: no restart loop, no request serialisation.

```vcl
vcl 4.1;

import stale;

backend default { .host = "127.0.0.1"; .port = "8080"; }

sub stale_if_error {
	if (beresp.status >= 500 && stale.exists()) {
		stale.revive(20m, 1h);   # new ttl, grace for the old copy
		stale.deliver();
		return (abandon);
	}
}

sub vcl_backend_response {
	set beresp.keep = 7d;        # the stale-if-error window
	call stale_if_error;
}

sub vcl_backend_error {
	call stale_if_error;
}
```

- `keep` decides how long an expired object can still be revived; the revive TTL decides how often the origin is retried while it is down.
- Watch `MAIN.fetch_stale_deliver` (stale copies delivered) and `MAIN.fetch_stale_rearm` (objects revived).
- The API works only in `vcl_backend_*`. Docs: <https://docs.varnish-software.com/varnish-enterprise/vmods/stale/>

## Hit-for-miss vs hit-for-pass

Both store a small marker object so later lookups skip request coalescing for an uncacheable URL.

| | Hit-for-miss (HFM) | Hit-for-pass (HFP) |
|---|---|---|
| Created by | `set beresp.uncacheable = true` (built-in, ttl = `uncacheable_ttl`, 2m) | `return (pass(DURATION))` in `vcl_backend_response` |
| Next lookup runs | `vcl_miss` (`req.is_hitmiss`) | `vcl_pass` (`req.is_hitpass`) |
| Next response cacheable? | Yes: replaces the marker at once | No: passes until DURATION expires |
| Counter / log | `MAIN.cache_hitmiss`, `HitMiss` | `MAIN.cache_hitpass`, `HitPass` |

Keep HFM (the default) when cacheability depends on the response. Use HFP only for URLs that stay uncacheable:

```vcl
sub vcl_backend_response {
	if (beresp.ttl <= 0s && (beresp.http.ETag || beresp.http.Last-Modified)) {
		return (pass(120s));
	}
}
```

- `beresp.uncacheable` cannot be reset to `false` once set. `return (pass)` from `vcl_recv` is a plain pass: no marker.
- Pass bodies, markers and short-lived objects are memory-only objects inside MSE4 (there is no separate Transient storage to size): [mse4.md](mse4.md).
- To end an HFP early for one URL: purge it ([invalidation.md](invalidation.md)).

## Cookies, Set-Cookie, Authorization

Built-in behaviour: request `Authorization` or `Cookie` → pass; response `Set-Cookie` → hit-for-miss for `uncacheable_ttl`. On a typical site every request carries analytics cookies, so the hit rate is near 0 until you act. Options, safest first:

1. Strip cookies only where content is identical for everyone (static assets, public pages), and strip `Set-Cookie` on the same responses.
2. Keep only the cookies the backend reads (allow-list), drop the rest; the built-in then passes only if a relevant cookie remains.

```vcl
import cookie;

sub vcl_recv {
	if (req.url ~ "^/(static|assets)/") {
		unset req.http.Cookie;              # cookies never matter here
	} elsif (req.http.Cookie) {
		cookie.parse(req.http.Cookie);
		cookie.filter_except("sessionid");  # allow-list
		set req.http.Cookie = cookie.get_string();
		if (req.http.Cookie == "") {
			unset req.http.Cookie;          # an empty header still passes
		}
	}
	# No return: the built-in passes if a Cookie remains.
}
```

Never cache a response carrying `Set-Cookie` with a session id: every client would get the same session. To cache per user, add the cookie to the hash (below) and accept one copy per user. Tested recipe and the licensed `cookieplus` alternative: [vcl-cookbook.md](vcl-cookbook.md#cookies-allow-list-and-stripping), [vmod-recipes.md](vmod-recipes.md).

## Vary

Varnish stores one variant per distinct value of each request header listed in `Vary`, under the same hash. Matching is exact string comparison.

- `Accept-Encoding` is normalised by core when `http_gzip_support` is on (default). Leave it alone.
- `Vary: *` → hit-for-miss (built-in). A malformed `Vary` makes the object uncacheable: `Error Malformed Vary header` in the backend transaction.
- `Vary: User-Agent` or `Vary: Cookie` → one copy per distinct value: hit rate collapses and memory fills. Normalise the header in `vcl_recv` into a few buckets, or remove the `Vary` in `vcl_backend_response` if the content does not vary.
- A hard purge removes all variants ([invalidation.md](invalidation.md)).

```vcl
sub vcl_recv {
	if (req.http.Accept-Language ~ "^fr") {
		set req.http.Accept-Language = "fr";
	} else {
		set req.http.Accept-Language = "en";
	}
}
```

Detect variant explosion: `MAIN.n_object` growing far beyond the number of distinct URLs. There is no `vary_notice` parameter on 6.0.

## Hashing (vcl_hash)

The cache key is a hash over every `hash_data()` input. Built-in `vcl_hash`: `req.url`, then `req.http.host` (or `server.ip` if no Host).

- **6.0 does not lower-case `Host`**: `Example.com` and `example.com` are two objects. Normalise it yourself (`set req.http.Host = std.tolower(req.http.Host);`). URLs are case-sensitive and include the query string.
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
- Normalise in `vcl_recv` instead of adding entropy: strip tracking parameters, sort the query (`std.querysort`), collapse `www.` hosts ([vcl-cookbook.md](vcl-cookbook.md#url-and-query-normalisation)). Every distinct key is a separate miss.
- Use `Vary` (backend-declared) for content negotiation and `hash_data()` for VCL-decided variants; never both for one header.

## Raising the hit rate: checklist

Measure first ([metrics.md](metrics.md), [logging.md](logging.md)):

```
varnishstat -1 -f MAIN.cache_hit -f MAIN.cache_miss -f MAIN.cache_hitmiss \
    -f MAIN.cache_hitpass -f MAIN.s_pass -f MAIN.client_req -f MAIN.backend_req
# offload = 1 - backend_req / client_req: the number that matters
varnishtop -i BereqURL                          # what reaches the backend most
varnishtop -i ReqURL -q 'VCL_call eq "PASS"'    # most passed URLs
varnishtop -i ReqURL -q 'VCL_call eq "MISS"'    # most missed URLs
varnishlog -g request -q 'ReqURL ~ "^/foo"' -i VCL_call,TTL,HitMiss,HitPass,ReqHeader
```

Then work down the list:

1. **Passes dominated by `Cookie`/`Authorization`?** Strip or allow-list cookies (above).
2. **Many `HitMiss`?** Read the `TTL` line: `Set-Cookie`, `Cache-Control: private/no-cache`, or a status outside the cacheable list. Fix at the backend or override in `vcl_backend_response`.
3. **TTL 0 or tiny?** The backend sends `max-age=0` or a past `Expires`. Set `beresp.ttl` for those paths.
4. **Same content under many keys?** Lower-case Host, strip tracking parameters, sort query strings.
5. **`Vary` on a high-cardinality header?** Normalise or remove it.
6. **Objects evicted before expiry?** On MSE4 `MAIN.n_lru_nuked` stays 0: `MSE4_MEM.c_eviction` is the memory tier only (persisted objects stay on disk); objects leave the cache via `MSE4_STORE.*.*.c_segment_prune` and `MSE4.c_removed`. Size `memory_target`, add or grow persisted stores ([mse4.md](mse4.md#counters-to-watch)).
7. **Misses after every expiry?** Add grace so refreshes happen in the background.
8. **Invalidation too broad?** Tag objects and purge narrowly ([invalidation.md](invalidation.md)).
9. **Several nodes each fetching the same object?** Use `cluster.vcl` ([cluster.md](cluster.md)).

## Rarely needed

- **`req.ttl`** (6.0 name of 9.x `req.max_age`): a hit is used only if the object is younger than this. `set req.ttl = 0s;` means **no limit**, not "force a miss": to force a fetch use `req.hash_always_miss` ([invalidation.md](invalidation.md#refresh-one-url-reqhash_always_miss)). Proven below.
- `req.hash_ignore_busy`: do not wait on an in-progress fetch; only for multi-tier setups that would otherwise deadlock. `req.hash_ignore_vary`: return the first variant regardless of `Vary`.
- `shortlived` (10s): objects with `ttl + grace + keep` below this are memory-only (transient) objects.
- Client conditionals: Varnish answers `If-None-Match`/`If-Modified-Since` with 304 itself on hits.
- Range: on a miss Varnish fetches the full object and serves the range from it; the built-in drops `Range` from non-GET requests. Huge files: `slicer` ([vmod-catalog.md](vmod-catalog.md)).
- Caching POST: `std.cache_req_body()`, the bundled `bodyaccess` VMOD to hash the body, `set bereq.method = "POST";` in `vcl_backend_fetch`. Usually a bad idea.
- `Surrogate-Control`: only `no-store` is honoured (built-in); when present, the built-in ignores `Cache-Control: no-cache/no-store/private`.
- Read-only `param.default_ttl`, `param.uncacheable_ttl`... are readable in VCL.

```vtc
varnishtest "req.ttl caps object age; 0s means no limit"

server s1 {
	rxreq
	txresp -body "v1"
	rxreq
	txresp -body "v2"
} -start

varnish v1 -vcl+backend {
	import std;
	sub vcl_recv {
		if (req.http.Max-Age) {
			set req.ttl = std.duration(req.http.Max-Age, 0s);
		}
	}
	sub vcl_backend_response {
		set beresp.ttl = 1h;
	}
} -start

client c1 {
	txreq
	rxresp
	expect resp.body == "v1"
	delay 1.5
	# 0s is "no limit": still a hit
	txreq -hdr "Max-Age: 0s"
	rxresp
	expect resp.body == "v1"
	# 1s: the 1.5s old object is not used, a new one is fetched
	txreq -hdr "Max-Age: 1s"
	rxresp
	expect resp.body == "v2"
} -run
```

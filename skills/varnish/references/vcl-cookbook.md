# VCL cookbook: tested recipes for Varnish Cache 9.x

Ready-to-adapt VCL for the jobs admins ask for most: cookies, normalisation, bypass, headers, redirects, error pages, health checks, debug headers, device variants, WebSockets, ESI and compression. Every block compiles on 9.1.0; each recipe is problem, VCL, pitfalls.
Read this when writing or reviewing VCL for a real site. Syntax and variables: [vcl-reference.md](vcl-reference.md). Flow and legal `return()`s: [vcl-fsm.md](vcl-fsm.md#return-actions). TTL, grace, Vary: [caching-policy.md](caching-policy.md).

## Contents

- [Before you start](#before-you-start)
- [Bypass: logged-in users, Authorization, admin](#bypass-logged-in-users-authorization-admin)
- [Cookies: allow-list and stripping](#cookies-allow-list-and-stripping)
- [URL and query normalisation](#url-and-query-normalisation)
- [Static assets: long TTL](#static-assets-long-ttl)
- [Security headers, hide Server and X-Powered-By](#security-headers-hide-server-and-x-powered-by)
- [Redirects](#redirects)
- [Error pages and synthetic responses](#error-pages-and-synthetic-responses)
- [Health endpoint and maintenance mode](#health-endpoint-and-maintenance-mode)
- [X-Cache debug header](#x-cache-debug-header)
- [Device variation: hash or Vary](#device-variation-hash-or-vary)
- [WebSockets](#websockets)
- [ESI basics](#esi-basics)
- [Compression](#compression)
- [Rarely needed](#rarely-needed)

## Before you start

- Start from [`../assets/default.vcl`](../assets/default.vcl): a commented starter with health endpoint, PURGE, bypass paths, static TTL, error page and debug header. Drop-in includes: [`cookies.vcl`](../assets/cookies.vcl), [`normalize.vcl`](../assets/normalize.vcl), [`websockets.vcl`](../assets/websockets.vcl).
- Prefer **falling through** (no `return`) in `vcl_recv` and `vcl_backend_response`: the built-in VCL then keeps its safety checks. Override a single built-in hook (`vcl_req_cookie`, ...) instead of returning early; see [vcl-fsm.md](vcl-fsm.md#built-in-vcl).
- Same `vcl_*` sub in several files: bodies concatenate in include order; a `return` in an earlier include ends it for the rest. Write `include "./file.vcl";` (relative to the including file); a bare name is only searched in `vcl_path`.
- Validate every change: `varnishd -C -f /abs/path.vcl > /dev/null 2>&1 && echo OK`. No Varnish installed: use the image as a toolbox, [docker.md](docker.md#validate-vcl-varnishd--c). Prove behaviour with a VTC: [testing.md](testing.md); [`../assets/cookies.vtc`](../assets/cookies.vtc) is a worked example.
- Old tutorials: `synthetic()` and `return (fetch)` in `vcl_hit` no longer compile (use `resp.body`/`beresp.body`, `pass`); `ban()` still compiles but is deprecated (use `std.ban()`); prefer `req.max_age` to the older `req.ttl`; Enterprise VMODs (`urlplus`, `cookieplus`, `uri`, `udo`) do not exist in Varnish Cache.

## Bypass: logged-in users, Authorization, admin

Problem: account pages, carts and back-offices must never be served from cache.

```vcl
sub vcl_recv {
	# Paths that are always personal.
	if (req.url ~ "^/(admin|login|account|cart|checkout|wp-admin|wp-login\.php)(/|\?|$)") {
		return (pass);
	}
	# Logged-in users, recognised by their session cookie.
	if (req.http.Cookie ~ "(^|;\s*)(sessionid|wordpress_logged_in_[0-9a-f]+)=") {
		return (pass);
	}
	# No return otherwise: the built-in passes any request with
	# Authorization or a remaining Cookie, and non-GET/HEAD methods.
}
```

Pitfalls:
- Use `pass`, never `pipe`, for HTTP: pipe ties the connection to the backend and stops logging. Pipe is for WebSockets only.
- Do not `unset req.http.Authorization` to "improve the hit rate": it breaks auth and the cached reply leaks to others.
- Returning `pass` skips the built-in `vcl_recv` checks; acceptable for a bypass, not elsewhere.
- If the backend decides cacheability (`Cache-Control: private`), you need no VCL: the built-in makes it hit-for-miss. Explicit hit-for-pass: `return (pass(10m));` in `vcl_backend_response`; see [caching-policy.md](caching-policy.md#hit-for-miss-vs-hit-for-pass).

## Cookies: allow-list and stripping

Problem: analytics and consent cookies ride on every request, so the built-in `vcl_req_cookie` passes everything and the hit rate is near zero.

Use the bundled `cookie` VMOD to keep only the cookies the backend reads ([`../assets/cookies.vcl`](../assets/cookies.vcl), proven by [`../assets/cookies.vtc`](../assets/cookies.vtc)):

```vcl
import cookie;

sub vcl_recv {
	if (req.url ~ "(?i)^[^?]*\.(avif|css|gif|ico|jpe?g|js|png|svg|webp|woff2?)(\?.*)?$") {
		unset req.http.Cookie;                 # static: cookies never matter
	} elsif (req.url ~ "^/(admin|login|account|cart|checkout)(/|\?|$)") {
		# bypass paths keep every cookie; the built-in passes them
	} elsif (req.http.Cookie) {
		cookie.parse(req.http.Cookie);
		cookie.keep("sessionid,csrftoken");    # ALLOW-LIST
		set req.http.Cookie = cookie.get_string();
		if (req.http.Cookie == "") {
			unset req.http.Cookie;             # empty header still passes
		}
	}
	# Fall through: built-in passes only if an allowed cookie remains.
}

sub vcl_backend_response {
	if (bereq.url ~ "(?i)^[^?]*\.(avif|css|gif|ico|jpe?g|js|png|svg|webp|woff2?)(\?.*)?$") {
		unset beresp.http.Set-Cookie;          # else hit-for-miss
	}
}
```

Alternatives:
- Variable names: `cookie.keep_re("^(wordpress_logged_in_|wp-settings-)");`. Deny-list (`cookie.filter("_ga,_gid")`, `filter_re`) is weaker: new trackers appear all the time.
- Pure regex version without a VMOD: [caching-policy.md](caching-policy.md#cookies-set-cookie-authorization).
- Cache despite cookies on some paths while keeping every other built-in check: override the `vcl_req_cookie` hook and leave it with a bare `return;` ([vcl-fsm.md](vcl-fsm.md#built-in-vcl)). Bare `return;` is illegal in `vcl_*` subs.

Pitfalls:
- An empty-but-present `Cookie` header still triggers the built-in pass: always `unset` it when empty.
- Exempt your [bypass paths](#bypass-logged-in-users-authorization-admin) from the allow-list: included before them, it strips admin and login cookies that are not listed and silently breaks those pages.
- Caching a request that still carries a session cookie serves one user's page to everyone (the cookie is not in the hash). Either pass, or add the cookie to `vcl_hash` and accept one copy per user. Never strip `Set-Cookie` from pages: logins set their session there.

Further reading: <https://www.varnish.org/docs/reference/vmod_cookie/>

## URL and query normalisation

Problem: `/p?b=2&a=1`, `/p?a=1&b=2&utm_source=x` and `/p?a=1&b=2` are three cache objects for one page. Commented version: [`../assets/normalize.vcl`](../assets/normalize.vcl).

```vcl
import std;

sub vcl_recv {
	set req.http.Host = regsub(req.http.Host, ":[0-9]+$", "");
	set req.url = regsub(req.url, "\?", "?&");   # "&" prefix: adjacent params match
	set req.url = regsuball(req.url,
	    "&(utm_[a-z_]+|gclid|fbclid|msclkid|mc_cid|mc_eid)=[^&]*", "");
	set req.url = regsub(regsub(req.url, "\?&", "?"), "[?&]+$", "");
	set req.url = std.querysort(req.url);
}
```

Pitfalls:
- Run normalisation **before** any URL-based decision (bypass, static detection) so the rules see the clean URL; `req0.url` (9.1) still holds the original for logging.
- `std.querysort` breaks backends that depend on parameter order: drop it then. Do not strip all query strings from static files (`?v=123` is often the cache-buster).
- `www.` vs apex: [redirect](#redirects) rather than merge. Leave `Accept-Encoding` alone; `Accept-Language`: [caching-policy.md](caching-policy.md#vary). Parameter keep/filter lists: packaged `querystring` VMOD ([vmods.md](vmods.md#querystring-normalise-query-strings)).

## Static assets: long TTL

Problem: CSS, JS, images and fonts are fetched again every 2 minutes (`default_ttl`) or never cached because of cookies.

The base recipe (drop `Set-Cookie`, `set beresp.ttl = 1d;`) is in [caching-policy.md](caching-policy.md#overriding-the-ttl-in-vcl). For fingerprinted files (`app.3f9a1c2e.js`) also let browsers keep them:

```vcl
sub vcl_backend_response {
	if (bereq.url ~ "^/assets/.+\.[0-9a-f]{8,}\.(css|js|woff2)$" && beresp.status == 200) {
		unset beresp.http.Set-Cookie;
		set beresp.ttl = 30d;
		set beresp.http.Cache-Control = "public, max-age=31536000, immutable";
	}
}
```

Pitfalls:
- `immutable` and a year of `max-age` only for URLs that change when the content changes. Otherwise browsers keep stale files you cannot purge.
- Keep `status == 200`: otherwise a 404 is cached as long. Plan purges or bans for deploys ([invalidation.md](invalidation.md)).

## Security headers, hide Server and X-Powered-By

Problem: add security headers once, remove origin banners, and cover synthetic responses too (they skip `vcl_deliver`).

```vcl
import tls;

sub security_headers {
	unset resp.http.Server; unset resp.http.X-Powered-By; unset resp.http.Via;
	set resp.http.X-Content-Type-Options = "nosniff";
	set resp.http.Referrer-Policy = "strict-origin-when-cross-origin";
	if (!resp.http.X-Frame-Options) {
		set resp.http.X-Frame-Options = "SAMEORIGIN";   # keep the app's value
	}
	if (tls.is_tls()) {
		set resp.http.Strict-Transport-Security = "max-age=31536000";
	}
}

sub vcl_deliver { call security_headers; }
sub vcl_synth { call security_headers; }
```

Pitfalls:
- `vcl_synth` responses never pass through `vcl_deliver`: call the sub from both, or synth pages lack the headers (and carry `Server: Varnish`).
- `tls.is_tls()` is for native TLS ([tls-http2.md](tls-http2.md#tls-in-vcl-and-logs)). Behind a TLS terminator test `proxy.is_ssl()` (PROXY v2) or a header the terminator always overwrites.
- `X-Varnish` and `Age` reveal cache internals; hide them selectively: [security.md](security.md#hide-debug-and-origin-headers).

## Redirects

Problem: send `www.` to the apex and retire old paths without touching the backend. HTTP to HTTPS with native TLS: [tls-http2.md](tls-http2.md#tls-in-vcl-and-logs).

```vcl
sub vcl_recv {
	unset req.http.X-Redirect;                 # never trust a client value
	if (req.http.Host ~ "^www\.") {
		set req.http.X-Redirect = "https://" + regsub(req.http.Host, "^www\.", "") + req.url;
		return (synth(301));
	}
	if (req.url ~ "^/old-blog/") {
		set req.http.X-Redirect = "https://" + req.http.Host +
		    regsub(req.url, "^/old-blog/", "/blog/");
		return (synth(301));
	}
}

sub vcl_synth {
	if (resp.status == 301 && req.http.X-Redirect) {
		set resp.http.Location = req.http.X-Redirect;
		set resp.body = "";
		return (deliver);
	}
}
```

Pitfalls:
- `return (deliver)` in `vcl_synth` is required, otherwise the built-in replaces your body with the Guru Meditation page.
- Scheme redirects behind a TLS terminator loop unless you read the scheme the way the terminator reports it.
- Browsers cache 301/308: test with 302/307 first. Hundreds of redirects: let the backend answer and cache its 301s instead of a giant `if` chain.

## Error pages and synthetic responses

Problem: the built-in error page shows "Guru Meditation" and the XID. Brand both error paths: `vcl_synth` (client side) and `vcl_backend_error` (fetch failed); see [vcl-fsm.md](vcl-fsm.md#vcl_synth-vs-vcl_backend_error).

```vcl
import std;

sub vcl_synth {
	if (resp.status >= 400) {
		set resp.http.Content-Type = "text/html; charset=utf-8";
		set resp.body = regsuball(std.fileread("/etc/varnish/error.html"),
		    "@REASON@", resp.reason);
		return (deliver);
	}
}

sub vcl_backend_error {
	set beresp.http.Content-Type = "text/html; charset=utf-8";
	set beresp.body = {"<!DOCTYPE html><html><body><h1>Temporarily unavailable</h1>
<p>Please retry in a moment.</p></body></html>"};
	set beresp.uncacheable = true;      # never cache the error page
	return (deliver);
}
```

Pitfalls:
- `synthetic()` is gone in 9.1: assign `resp.body` / `beresp.body` (`+=` appends). `std.fileread()` caches the file on first use until the VCL is reloaded, and returns an empty body (no error) if the file is missing. Inline long strings `{"..."}` avoid both. Keep `return (deliver)`, or the built-in overwrites the body.
- Serving stale content when the backend fails is better than any error page: grace ([caching-policy.md](caching-policy.md#grace-and-keep)), retries ([backends.md](backends.md#retries-and-vcl_backend_error)). Tested pattern: [testing.md](testing.md#pattern-backend-down-custom-error-page).

## Health endpoint and maintenance mode

Problem: load balancers need a URL that tells whether this Varnish can serve, and ops want a maintenance switch.

```vcl
import std;

sub vcl_recv {
	if (req.url == "/varnish-health") {
		if (!std.healthy(req.backend_hint)) {
			return (synth(503, "Backend unhealthy"));
		}
		return (synth(200, "OK"));
	}
	if (std.file_exists("/etc/varnish/maintenance")) {
		return (synth(503, "Maintenance"));
	}
}
```

Pitfalls:
- Put it first in `vcl_recv`, before redirects and normalisation that could change the answer.
- `std.healthy()` is always true without a probe ([backends.md](backends.md#health-probes)). With grace, a Varnish whose origin is sick still serves stale content: for liveness only, return 200 unconditionally.
- `std.file_exists()` costs a `stat()` per request. Alternative: load a maintenance VCL and switch with `varnishadm vcl.use`.

## X-Cache debug header

Problem: tell from `curl -sI` whether a response was a hit, miss or pass. `if (obj.hits > 0)` alone mislabels passes and stale hits.

```vcl
acl debuggers { "localhost"; "192.0.2.0"/24; }

sub vcl_deliver {
	if (client.ip ~ debuggers) {
		if (req.is_hitpass) {
			set resp.http.X-Cache = "HITPASS";      # hit-for-pass object
		} elsif (req.is_hitmiss) {
			set resp.http.X-Cache = "HITMISS";      # hit-for-miss object
		} elsif (obj.uncacheable) {
			set resp.http.X-Cache = "PASS";         # pass, or first uncacheable fetch
		} elsif (obj.hits == 0) {
			set resp.http.X-Cache = "MISS";
		} elsif (obj.ttl > 0s) {
			set resp.http.X-Cache = "HIT";
		} else {
			set resp.http.X-Cache = "HIT-STALE";    # grace hit, bgfetch started
		}
		set resp.http.X-Cache-Hits = obj.hits;
	}
}
```

Pitfalls:
- Synthetic responses skip `vcl_deliver`: no `X-Cache`. Behind a load balancer the ACL needs `client.ip` from PROXY protocol ([security.md](security.md#proxy-protocol-and-clientip-trust)).
- Logs already have the answer: `varnishlog -g request -i VCL_call,VCL_return` ([vcl-fsm.md](vcl-fsm.md#seeing-the-path-in-varnishlog-and-vtc)). For aggregates, use counters, not headers ([metrics.md](metrics.md)).

## Device variation: hash or Vary

Problem: the backend renders different HTML for phones and desktops; caching one version for all is wrong, one per `User-Agent` kills the hit rate.

```vcl
include "devicedetect.vcl";    # shipped in /usr/share/varnish/vcl (vcl_path)

sub vcl_recv {
	call devicedetect;         # sets X-UA-Device: pc, mobile-iphone, tablet-ipad, bot...
	if (req.http.X-UA-Device ~ "^mobile") {
		set req.http.X-Device = "mobile";
	} else {
		set req.http.X-Device = "desktop";
	}
	unset req.http.X-UA-Device;
}

sub vcl_hash {
	hash_data(req.http.X-Device);   # no return: URL + Host still added
}
```

The backend reads `X-Device` (sent with every fetch). Tell downstream caches the page varies: in `vcl_deliver`, add `User-Agent` to `resp.http.Vary`. Alternative when the backend owns the decision: skip `vcl_hash`, have it reply `Vary: X-Device`, and in `vcl_deliver` rewrite that to `User-Agent`: `set resp.http.Vary = regsub(resp.http.Vary, "(?i)X-Device", "User-Agent");`.

Pitfalls:
- Keep 2-3 buckets: each is a full copy of every page. Always overwrite `X-Device`: a client-sent value must not pick the variant. `devicedetect` honours an `X-UA-Device-force=<type>` cookie (and strips it): handy for testing, and it still lands in one of your buckets.
- Use hash **or** `Vary` for one header, not both ([caching-policy.md](caching-policy.md#hashing-vcl_hash)).
- `devicedetect.vcl` is a regex list; update the package for new devices.

Further reading: <https://www.varnish.org/docs/users-guide/devicedetection/>

## WebSockets

Problem: WebSocket handshakes (`Upgrade: websocket`) fail or hang through Varnish. Commented version: [`../assets/websockets.vcl`](../assets/websockets.vcl).

```vcl
sub vcl_recv {
	if (req.http.Upgrade ~ "(?i)websocket") {
		return (pipe);
	}
}

sub vcl_pipe {
	if (req.http.Upgrade) {
		set bereq.http.Upgrade = req.http.Upgrade;
		set bereq.http.Connection = req.http.Connection;
	}
}
```

Pitfalls:
- Varnish forces `Connection: close` on piped requests; copying the client's `Connection: Upgrade` makes the handshake work. After `pipe`: no more VCL, no logging.
- Pipe works for HTTP/1.1 only; on HTTP/2 and ESI sub-requests it becomes `pass` ([vcl-fsm.md](vcl-fsm.md#client-side)). Varnish does not offer WebSockets over HTTP/2, so browsers use HTTP/1.1 for them.
- Idle sockets are closed after `pipe_timeout` (60s): raise it or have the app send pings. Cap total lifetime with `pipe_task_deadline` or `set bereq.task_deadline = 1h;` in `vcl_pipe`.

Further reading: <https://www.varnish.org/docs/users-guide/vcl-example-websockets/>

## ESI basics

Problem: a page is cacheable except a small fragment (basket counter, user menu). ESI caches the page and fetches the fragment separately with its own TTL.

Page: `<esi:include src="/fragments/basket"/>`. Enable parsing only where the backend asks for it:

```vcl
sub vcl_backend_fetch {
	set bereq.http.Surrogate-Capability = "varnish=ESI/1.0";
}

sub vcl_backend_response {
	if (beresp.http.Surrogate-Control ~ "ESI/1.0") {
		unset beresp.http.Surrogate-Control;
		set beresp.do_esi = true;
	}
}
```

The backend replies `Surrogate-Control: content="ESI/1.0"` on pages that contain includes.

Pitfalls:
- Only `<esi:include>`, `<esi:remove>`, `<!--esi ...-->`. The body must start with `<` unless `beresp.esi_disable_xml_check` (feature `esi_disable_xml_check`).
- Each fragment is a full sub-request through `vcl_recv` with `req.esi_level > 0`, starting from the parent's request headers **as received**: your cookie stripping runs again per fragment, so pass personal fragments on `req.url`, not on a cookie you already removed.
- A fragment must end with status 200 or 204 (synthetic fragments too: `synth(200)`/`error(200)`), or its delivery counts as failed. By default the parent carries on regardless; with `feature +esi_include_onerror` a failure aborts the parent (headers already sent, so the client gets a truncated page) unless the include has `onerror="continue"`.
- Nesting is limited by `max_esi_depth` (5). Gzip works with ESI (fragments are stored compressed separately).

Further reading: <https://www.varnish.org/docs/users-guide/esi/>

## Compression

Defaults are right for most sites (`http_gzip_support=on`): Varnish normalises `Accept-Encoding` to `gzip` or removes it, asks the backend for gzip, stores the gzip copy and gunzips on the fly for the rare client without gzip support. `Accept-Encoding` is ignored for Vary lookups, so it never creates variants. Compress text the origin sends uncompressed:

```vcl
sub vcl_backend_response {
	if (beresp.http.Content-Type ~ "^(text/|application/(json|javascript|xml)|image/svg)") {
		set beresp.do_gzip = true;
	}
}
```

Pitfalls:
- Never gzip already-compressed formats (JPEG, PNG, WebP, video, woff2): CPU for nothing.
- `do_gzip` on an already gzipped response is ignored. Gunzipping for a client weakens the `ETag` (`W/`). Pass and pipe keep the client's `Accept-Encoding`. No Brotli in core.

Further reading: <https://www.varnish.org/docs/users-guide/compression/>

## Rarely needed

- **Scheme in the cache key** when HTTP and HTTPS pages differ (absolute links, redirects): `hash_data(req.http.X-Forwarded-Proto);` in `vcl_hash` after setting that header from `tls.is_tls()` or `proxy.is_ssl()` in `vcl_recv` (always overwrite it).
- **Follow backend redirects inside Varnish** (cache only the final object): in `vcl_backend_response`, `if (beresp.status == 302 && bereq.retries < 2) { set bereq.url = beresp.http.Location; return (retry); }` (works for same-host relative paths only).
- **Cache POST** (search APIs): needs `std.cache_req_body()`, the packaged `bodyaccess` VMOD to hash the body, and `set bereq.method = "POST";` in `vcl_backend_fetch`; see [vmods.md](vmods.md#accept-var-bodyaccess).
- **Many sites in one instance**: one VCL per site and a router VCL with `return (vcl(label))`: [vcl-reference.md](vcl-reference.md#labels-several-vcls-in-one-instance).
- **Ignore Vary for bots**: `set req.hash_ignore_vary = true;` in `vcl_recv` serves any variant.

Further reading: <https://www.varnish.org/docs/users-guide/vcl-examples/>, <https://www.varnish-software.com/developers/tutorials/>

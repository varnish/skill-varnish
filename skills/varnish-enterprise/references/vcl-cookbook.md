# VCL cookbook: tested recipes for Varnish Enterprise 6.0

Ready-to-adapt VCL for the jobs admins ask for most: bypass, cookies, normalisation, headers, redirects, error pages, health checks, debug headers, device variants, WebSockets, ESI and compression. Every block compiles on 6.0.18r8 and uses only bundled, unlicensed VMODs unless noted; each recipe is problem, VCL, pitfalls.
Read this when writing or reviewing VCL for a real site. Syntax and variables: [vcl-reference.md](vcl-reference.md). Flow and legal `return()`s: [vcl-fsm.md](vcl-fsm.md#return-actions). TTL, grace, Vary: [caching-policy.md](caching-policy.md). Recipes built on Enterprise VMODs (`cookieplus`, `urlplus`, `headerplus`, `jwt`, `udo`, `ykey`...): [vmod-recipes.md](vmod-recipes.md).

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
- [Compression: gzip and Brotli](#compression-gzip-and-brotli)
- [Rarely needed](#rarely-needed)

## Before you start

- Start from [`../assets/default.vcl`](../assets/default.vcl). The image also ships `/etc/varnish/hit-miss.vcl` (an `x-cache` header) and `/etc/varnish/verbose_builtin.vcl` (the built-in VCL, commented).
- Prefer **falling through** (no `return`) in `vcl_recv` and `vcl_backend_response`: the built-in VCL then keeps its safety checks. 6.0 has no hook subs (`vcl_req_cookie`...): handle the case before the built-in runs, as the recipes below do ([vcl-fsm.md](vcl-fsm.md#built-in-vcl)).
- Same `vcl_*` sub in several files: bodies concatenate in include order; a `return` in an earlier include ends it for the rest. `import` must come before the first use.
- Validate every change: `varnishd -C -f /abs/path.vcl -n /tmp/vcc-check > /dev/null 2>&1 && echo OK`, **with the license loaded** if the VCL imports licensed VMODs. No Varnish installed: use the image as a toolbox, [docker.md](docker.md). Prove behaviour with a VTC: [testing.md](testing.md).
- Tutorials written for Varnish Cache 7+/9.x: `req.max_age`, `std.ban()`, `cookie.keep()`, `.lower()`, `unused`, `+=` on strings, hook subs and `vcl_backend_refresh` do not exist on 6.0. On 6.0 use `req.ttl`, `ban()`, `cookie.filter_except()`, `std.tolower()`, `set h = h + "x";`. `synthetic()` still works.

## Bypass: logged-in users, Authorization, admin

Problem: account pages, carts and back-offices must never be served from cache.

```vcl
sub vcl_recv {
	# Paths that are always personal.
	if (req.url ~ "^/(admin|wp-admin|wp-login\.php|account|cart|checkout)(/|\?|$)") {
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
- Use `pass`, never `pipe`, for HTTP: pipe ties the connection to the backend and stops logging. Pipe is for WebSockets only. On 6.0 the built-in **pipes unknown methods** (anything but GET HEAD PUT POST TRACE OPTIONS DELETE PATCH): `return (synth(405))` them yourself if they should not reach the origin.
- Do not `unset req.http.Authorization` to "improve the hit rate": it breaks auth and the cached reply leaks to others.

## Cookies: allow-list and stripping

Problem: analytics and consent cookies ride on every request, so the built-in passes everything and the hit rate is near zero. Keep only the cookies the backend reads with the bundled `cookie` VMOD; this VTC proves the recipe (trackers only → cached; allowed cookie → passed with only that cookie):

```vtc
varnishtest "cookie allow-list with vmod cookie"

server s1 {
	rxreq
	expect req.url == "/page"
	expect req.http.Cookie == <undef>
	txresp -body "public"
	rxreq
	expect req.url == "/page"
	expect req.http.Cookie == "sessionid=abc;"
	txresp -body "private"
} -start

varnish v1 -vcl+backend {
	import cookie;

	sub vcl_recv {
		if (req.url ~ "(?i)^[^?]*\.(avif|css|gif|ico|jpe?g|js|png|svg|webp|woff2?)(\?.*)?$") {
			unset req.http.Cookie;                     # static: cookies never matter
		} elsif (req.http.Cookie) {
			cookie.parse(req.http.Cookie);
			cookie.filter_except("sessionid,csrftoken");   # ALLOW-LIST
			set req.http.Cookie = cookie.get_string();
			if (req.http.Cookie == "") {
				unset req.http.Cookie;                 # an empty header still passes
			}
		}
		# Fall through: the built-in passes only if an allowed cookie remains.
	}
} -start

client c1 {
	txreq -url /page -hdr "Cookie: _ga=1; _gid=2"
	rxresp
	expect resp.body == "public"
	txreq -url /page -hdr "Cookie: _ga=3"
	rxresp
	expect resp.body == "public"
	expect resp.http.X-Varnish ~ "^[0-9]+ [0-9]+$"
	txreq -url /page -hdr "Cookie: _ga=1; sessionid=abc; theme=dark"
	rxresp
	expect resp.body == "private"
} -run
```

Pitfalls:
- `cookie.get_string()` ends with `;` (`sessionid=abc;`): match backend expectations accordingly. There is no `cookie.keep()`, `keep_re()` or `filter_re()` on 6.0; deny-lists (`cookie.filter("_ga,_gid")`) are weaker, new trackers appear all the time.
- Exempt your [bypass paths](#bypass-logged-in-users-authorization-admin) (run them first): an allow-list that strips admin cookies silently breaks those pages.
- Caching a request that still carries a session cookie serves one user's page to everyone. Either pass, or add the cookie to `vcl_hash` and accept one copy per user. Strip `Set-Cookie` only on responses that never log anyone in (static files).
- Licensed alternative with per-cookie control and `Set-Cookie` handling: `cookieplus` ([vmod-recipes.md](vmod-recipes.md)).

## URL and query normalisation

Problem: `/p?b=2&a=1`, `/p?a=1&b=2&utm_source=x` and `/p?a=1&b=2` are three cache objects for one page.

```vcl
import std;

sub vcl_recv {
	set req.http.X-Orig-Url = req.url;          # 6.0 has no req0.url
	set req.http.Host = std.tolower(regsub(req.http.Host, ":[0-9]+$", ""));
	set req.url = regsub(req.url, "\?", "?&");  # "&" prefix: adjacent params match
	set req.url = regsuball(req.url,
	    "&(utm_[a-z_]+|gclid|fbclid|msclkid|mc_cid|mc_eid)=[^&]*", "");
	set req.url = regsub(regsub(req.url, "\?&", "?"), "[?&]+$", "");
	set req.url = std.querysort(req.url);
}
```

Pitfalls:
- Run normalisation **before** any URL-based decision (bypass, static detection). The 6.0 built-in does not lower-case `Host`: the `std.tolower` above does.
- `std.querysort` breaks backends that depend on parameter order: drop it then. Do not strip all query strings from static files (`?v=123` is often the cache-buster).
- With `cluster.vcl` the request can pass `vcl_recv` on two nodes: normalisation must give the same result when applied twice (this one does).
- Without regex chains, with keep/delete lists: `urlplus` ([vmod-recipes.md](vmod-recipes.md)).

## Static assets: long TTL

Problem: CSS, JS, images and fonts are fetched again every 2 minutes (`default_ttl`) or never cached because of cookies. Base recipe: [caching-policy.md](caching-policy.md#overriding-the-ttl-in-vcl). For fingerprinted files (`app.3f9a1c2e.js`) let browsers keep them too:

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
- `immutable` and a year of `max-age` only for URLs that change when the content changes, or browsers keep stale files you cannot purge. Keep `status == 200`: otherwise a 404 is cached as long. Plan invalidation for deploys ([invalidation.md](invalidation.md)).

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
- `vcl_synth` responses never pass through `vcl_deliver`: call the sub from both.
- `tls.is_tls()` (licensed `tls` VMOD) is for in-process TLS ([tls-http2.md](tls-http2.md)). Behind a TLS terminator test `proxy.is_ssl()` (PROXY v2, unlicensed) or a header the terminator always overwrites.
- `X-Varnish` and `Age` reveal cache internals; hiding them: [security.md](security.md).

## Redirects

Problem: send `www.` to the apex and retire old paths without touching the backend.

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
- Browsers cache 301/308: test with 302/307 first. Hundreds of redirects: a lookup table (`kv`, from the `varnish-plus-vmods-extra` package, see [vmod-recipes.md](vmod-recipes.md)) or cached backend 301s, not a giant `if` chain.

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
- On 6.0 both `synthetic("...")` and `set resp.body`/`set beresp.body` work; use the variables (portable to newer versions). Keep `return (deliver)`, or the built-in overwrites the body. `std.fileread()` caches the file until the VCL is reloaded and returns an empty body (no error) if the file is missing.
- Serving stale content is better than any error page: grace and the `stale` VMOD ([caching-policy.md](caching-policy.md#grace-and-keep)), retries ([backends.md](backends.md#retries-and-vcl_backend_error)).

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
- Put it first in `vcl_recv`, before redirects and normalisation. `std.healthy()` is always true without a probe ([backends.md](backends.md#health-probes)). With grace, a Varnish whose origin is sick still serves stale content: for liveness only, return 200 unconditionally.
- `std.file_exists()` costs a `stat()` per request. Alternative: a maintenance VCL switched with `varnishadm vcl.use`. During shutdown, `shutdown_delay` lets the load balancer notice first ([parameters.md](parameters.md)).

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
- Synthetic responses skip `vcl_deliver`: no `X-Cache`. Behind a load balancer the ACL needs `client.ip` from PROXY protocol ([security.md](security.md)). With `cluster.vcl`, `X-Cluster-Trace` says which node fetched ([cluster.md](cluster.md)).
- Logs already have the answer: `varnishlog -g request -i VCL_call,VCL_return` ([vcl-fsm.md](vcl-fsm.md#seeing-the-path-in-varnishlog-and-vtc)). For aggregates use counters ([metrics.md](metrics.md)).

## Device variation: hash or Vary

Problem: the backend renders different HTML for phones and desktops; one copy for all is wrong, one per `User-Agent` kills the hit rate.

```vcl
include "devicedetect.vcl";    # shipped in /usr/share/varnish-plus/vcl (vcl_path)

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

The backend reads `X-Device` (sent with every fetch). Tell downstream caches the page varies: in `vcl_deliver`, add `User-Agent` to `resp.http.Vary`.

Pitfalls:
- Keep 2-3 buckets: each is a full copy of every page. Always overwrite `X-Device`: a client-sent value must not pick the variant. Use hash **or** `Vary` for one header, not both ([caching-policy.md](caching-policy.md#hashing-vcl_hash)). `devicedetect.vcl` is a regex list; upgrade the package for new devices.

## WebSockets

Problem: WebSocket handshakes (`Upgrade: websocket`) fail or hang through Varnish.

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
- Varnish forces `Connection: close` on piped requests; copying the client's `Connection: Upgrade` makes the handshake work. After `pipe`: no more VCL, no logging of the frames.
- Pipe works on HTTP/1.1 only; on HTTP/2 and ESI sub-requests it becomes `pass`. Idle sockets close after `pipe_timeout` (60s): raise it or have the app send pings. There is no pipe lifetime cap on 6.0 (`pipe_task_deadline`, `bereq.task_deadline` are 9.x).

## ESI basics

Problem: a page is cacheable except a small fragment (basket counter, user menu). ESI caches the page and fetches the fragment separately with its own TTL. Page: `<esi:include src="/fragments/basket"/>`; enable parsing only where the backend asks for it:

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

Pitfalls:
- Only `<esi:include>`, `<esi:remove>`, `<!--esi ...-->`. The body must start with `<` unless `feature +esi_disable_xml_check`.
- Each fragment runs `vcl_recv` again with `req.esi_level > 0` and the parent's request headers as received: pass personal fragments on `req.url`, not on a cookie you already removed. `req_top.url` is the page URL.
- A failed fragment leaves a hole by default; `feature +esi_include_onerror` aborts the parent unless the include has `onerror="continue"`. Nesting: `max_esi_depth` (5); fragments fetched in parallel: `esi_limit` (10).

## Compression: gzip and Brotli

Defaults are right for most sites (`http_gzip_support=on`): Varnish normalises `Accept-Encoding`, asks the backend for gzip, stores the gzip copy and gunzips for the rare client without gzip. Compress text the origin sends uncompressed:

```vcl
sub vcl_backend_response {
	if (beresp.http.Content-Type ~ "^(text/|application/(json|javascript|xml)|image/svg)") {
		set beresp.do_gzip = true;
	}
}
```

Brotli needs the licensed `brotli` VMOD (`http_brotli_support` is on by default but does nothing until it is used). The documented setup keeps gzip and transcodes for clients without Brotli:

```vcl
import brotli;

sub vcl_init {
	brotli.init(BOTH, transcode = true);
}
```

Pitfalls:
- Never compress already-compressed formats (JPEG, PNG, WebP, video, woff2). `do_gzip` on a gzipped response is ignored. The brotli docs say Brotli bodies are converted to gzip for ESI: <https://docs.varnish-software.com/varnish-enterprise/vmods/brotli/>

## Rarely needed

- **Scheme in the cache key** when HTTP and HTTPS pages differ: `hash_data(req.http.X-Forwarded-Proto);` in `vcl_hash`, after setting that header from `tls.is_tls()` or `proxy.is_ssl()` in `vcl_recv` (always overwrite it).
- **Follow backend redirects inside Varnish**: in `vcl_backend_response`, `if (beresp.status == 302 && bereq.retries < 2) { set bereq.url = beresp.http.Location; return (retry); }` (same-host relative paths only).
- **Cache POST**: `std.cache_req_body()`, the bundled `bodyaccess` VMOD to hash the body, `set bereq.method = "POST";` in `vcl_backend_fetch`.
- **Many sites in one instance**: one VCL per site and a router VCL with `return (vcl(label))`: [vcl-reference.md](vcl-reference.md#labels-several-vcls-in-one-instance).
- **Ignore Vary for bots**: `set req.hash_ignore_vary = true;` in `vcl_recv` serves any variant.

Further reading: <https://docs.varnish-software.com/varnish-enterprise/>, <https://docs.varnish-software.com/tutorials/>

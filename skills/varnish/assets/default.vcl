vcl 4.1;

# Starter VCL for Varnish Cache 9.x. Copy to /etc/varnish/default.vcl,
# change the backend, then delete what you do not need.
# Docs: ../references/vcl-cookbook.md (recipes), ../references/vcl-fsm.md
# (flow and legal return actions), ../references/vcl-reference.md (syntax).
#
# Validate before loading:
#     varnishd -C -f /etc/varnish/default.vcl > /dev/null 2>&1 && echo OK
#     (no install: see ../references/docker.md, "Toolbox")
# Load without restart:
#     varnishreload        # or: varnishadm vcl.load v2 <file>; vcl.use v2
#
# Golden rule: your vcl_* code runs first, then the built-in VCL
# (varnishd -x builtin). Fall through (no return) unless you mean to skip
# the built-in checks: Host/URL sanity, method filter, and pass on
# Cookie / Authorization.

import std;

# Optional building blocks from ../assets, copied next to this file.
# "./" = relative to this file; without it the name is searched in
# vcl_path (/etc/varnish:/usr/share/varnish/vcl) only.
# Included vcl_* bodies run before the ones below, in include order.
# include "./websockets.vcl";   # pipe WebSocket upgrades
# include "./normalize.vcl";    # strip tracking params, sort query string
# include "./cookies.vcl";      # cookie allow-list (skips bypass paths)

# ---------------------------------------------------------------- backend
# Health probes, directors, TLS to origin: ../references/backends.md
backend default {
	.host = "127.0.0.1";
	.port = "8080";
	.connect_timeout = 3.5s;
	.first_byte_timeout = 60s;
	.between_bytes_timeout = 60s;
	# Only enable once the origin really serves this URL with a 200,
	# or the backend goes sick and every miss gets a 503:
	# .probe = {
	# 	.url = "/healthz";
	# 	.interval = 5s;
	# 	.timeout = 2s;
	# 	.window = 5;
	# 	.threshold = 3;
	# }
}

# Who may PURGE and see debug headers. Unused ACLs are compile errors.
acl internal {
	"localhost";
	# "10.0.0.0"/8;
}

# ------------------------------------------------------------ client side
sub vcl_recv {
	# Liveness endpoint for load balancers: answered by Varnish itself.
	if (req.url == "/varnish-health") {
		return (synth(200, "OK"));
	}

	# Invalidation: ../references/invalidation.md (soft purge, bans).
	if (req.method == "PURGE") {
		if (client.ip !~ internal) {
			return (synth(405, "Not allowed"));
		}
		# Returning here skips the built-in Host lower-casing: redo it,
		# or the hash does not match the cached object.
		if (req.http.host) {
			set req.http.host = req.http.host.lower();
		}
		return (purge);
	}

	# Never cache these. Requests with Authorization or (remaining)
	# cookies are already passed by the built-in. Keep this list in
	# sync with BYPASS in cookies.vcl, which leaves their cookies alone.
	if (req.url ~ "^/(admin|login|account|cart|checkout|wp-admin|wp-login\.php)(/|\?|$)") {
		return (pass);
	}

	# Static files: cookies are irrelevant, drop them so they can be
	# cached (cookies.vcl does this plus an allow-list for pages).
	if (req.url ~ "(?i)^[^?]*\.(avif|css|gif|ico|jpe?g|js|png|svg|webp|woff2?)(\?.*)?$") {
		unset req.http.Cookie;
	}

	# No return: the built-in vcl_recv runs next and decides
	# (pass if Cookie/Authorization, else hash).
}

sub vcl_hash {
	# Built-in key: URL + Host. Add inputs only for VCL-decided
	# variants, and do not return, so URL + Host are still added.
	# hash_data(req.http.X-Device);
}

# ----------------------------------------------------------- backend side
sub vcl_backend_response {
	# Static files: long TTL, no Set-Cookie (it would make them
	# hit-for-miss). Only safe with versioned URLs (app.3f2a.css) or
	# purges on deploy.
	if (bereq.url ~ "(?i)^[^?]*\.(avif|css|gif|ico|jpe?g|js|png|svg|webp|woff2?)(\?.*)?$" &&
	    beresp.status == 200) {
		unset beresp.http.Set-Cookie;
		set beresp.ttl = 1d;
	}

	# Do not cache server errors (the built-in turns ttl 0s into a
	# hit-for-miss for uncacheable_ttl). A failed background refresh
	# is abandoned so the stale copy keeps being served.
	if (beresp.status >= 500) {
		if (bereq.is_bgfetch) {
			return (abandon);
		}
		set beresp.ttl = 0s;
	}

	# Serve stale for up to 1h while refreshing in the background.
	set beresp.grace = 1h;

	# Compress text the origin sent uncompressed (stored once, gunzipped
	# on the fly for the rare client without gzip support).
	if (beresp.http.Content-Type ~ "^(text/|application/(json|javascript|xml)|image/svg)") {
		set beresp.do_gzip = true;
	}

	# No return: the built-in still makes Set-Cookie, private/no-store
	# and Vary: * responses uncacheable (hit-for-miss).
}

sub vcl_backend_error {
	# Origin down or timed out: plain error page, never cached.
	set beresp.uncacheable = true;
	set beresp.ttl = 0s;
	set beresp.http.Content-Type = "text/html; charset=utf-8";
	set beresp.body = {"<!DOCTYPE html>
<html><head><title>Temporarily unavailable</title></head>
<body><h1>Temporarily unavailable</h1><p>Please retry in a moment.</p></body></html>
"};
	return (deliver);
}

# ----------------------------------------------------------- delivery
sub vcl_deliver {
	# Hide origin and Varnish internals from the public.
	unset resp.http.Server;
	unset resp.http.X-Powered-By;
	unset resp.http.Via;

	# Cache status for internal clients only (curl -sI from localhost).
	if (client.ip ~ internal) {
		if (obj.uncacheable) {
			set resp.http.X-Cache = "PASS";
		} elsif (obj.hits > 0) {
			set resp.http.X-Cache = "HIT";
		} else {
			set resp.http.X-Cache = "MISS";
		}
	} else {
		unset resp.http.X-Varnish;
	}
}

sub vcl_synth {
	# vcl_deliver is not called for synthetic responses.
	set resp.http.Content-Type = "text/plain; charset=utf-8";
	set resp.body = "Status " + resp.status + ": " + resp.reason + {"
"};
	return (deliver);
}

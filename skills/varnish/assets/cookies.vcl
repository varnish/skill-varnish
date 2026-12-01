vcl 4.1;

# Cookie policy for Varnish Cache 9.x: cache static files and anonymous
# pages despite analytics cookies, keep passing requests that carry a
# session cookie.
# Docs: ../references/vcl-cookbook.md#cookies-allow-list-and-stripping
# Test: ../assets/cookies.vtc
#
# Use: copy next to your main VCL and add, before your own vcl_recv:
#     include "./cookies.vcl";   # "./" = next to the including file
# Then edit BYPASS, ALLOW-LIST and the static extensions below.
#
# How it works: this vcl_recv never returns, so the built-in still runs.
# The built-in vcl_req_cookie passes (no caching) if a Cookie header is
# left, so only requests holding an allow-listed cookie bypass the cache.

import cookie;

sub vcl_recv {
	if (req.url ~ "(?i)^[^?]*\.(avif|css|gif|ico|jpe?g|js|map|mp4|png|svg|webp|woff2?)(\?.*)?$") {
		# Static files are the same for everyone: drop every cookie.
		unset req.http.Cookie;
	} elsif (req.url ~ "^/(admin|login|account|cart|checkout|wp-admin|wp-login\.php)(/|\?|$)") {
		# BYPASS: personal paths keep every cookie (the built-in then
		# passes them). Same list as your "return (pass)" paths, or
		# logins and back-offices lose the cookies they need.
	} elsif (req.http.Cookie) {
		cookie.parse(req.http.Cookie);
		# ALLOW-LIST: the cookies your backend reads. Everything else
		# (_ga, _gid, _fbp, consent banners...) is dropped before the
		# backend and the cache see it.
		# Prefix names (wordpress_logged_in_<hash>): use
		#     cookie.keep_re("^(wordpress_logged_in_|wp-settings-)");
		cookie.keep("sessionid,csrftoken");
		set req.http.Cookie = cookie.get_string();
		# An empty but present Cookie header still makes the built-in
		# pass: always remove it.
		if (req.http.Cookie == "") {
			unset req.http.Cookie;
		}
	}
}

sub vcl_backend_response {
	# A Set-Cookie on a static file would make it hit-for-miss
	# (built-in vcl_beresp_cookie). Keep this regex identical to the
	# one in vcl_recv.
	if (bereq.url ~ "(?i)^[^?]*\.(avif|css|gif|ico|jpe?g|js|map|mp4|png|svg|webp|woff2?)(\?.*)?$") {
		unset beresp.http.Set-Cookie;
	}
	# Never strip Set-Cookie from pages: the session cookie for a
	# login is set there, and such responses must stay uncacheable.
}

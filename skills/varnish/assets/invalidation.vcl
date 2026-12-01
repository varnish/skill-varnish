vcl 4.1;

# Cache invalidation endpoints for Varnish Cache 9.x.
# Docs: ../references/invalidation.md
#
#   curl -X PURGE   http://varnish/path              # hard purge, all variants
#   curl -X PURGE   -H 'Soft: 1' http://varnish/path # soft purge: stale, refresh in bg
#   curl -X REFRESH http://varnish/path              # fetch now, replace on success
#   curl -X BAN     -H 'Ban-Url: ^/products/' http://varnish/   # regex ban, this Host
#
# Every method is restricted to the "invalidators" ACL. Change the backend
# and the ACL, keep the rest.

import std;
import purge;

backend default {
	.host = "127.0.0.1";
	.port = "8080";
}

acl invalidators {
	"localhost";	# resolves to 127.0.0.1 and ::1
	# "10.0.0.0"/8;
}

sub vcl_recv {
	if (req.method == "PURGE" || req.method == "REFRESH" ||
	    req.method == "BAN") {
		if (client.ip !~ invalidators) {
			return (synth(405, "Not allowed"));
		}
		# We return before the built-in vcl_recv, so normalize Host the
		# same way it does, or the hash will not match cached objects.
		if (req.http.host) {
			set req.http.host = req.http.host.lower();
		}
	}

	if (req.method == "PURGE") {
		if (req.http.Soft) {
			# Soft purge: handled by purge.soft() in vcl_hit/vcl_miss.
			return (hash);
		}
		# Hard purge: evicts the object and all its Vary variants.
		return (purge);
	}

	if (req.method == "REFRESH") {
		# Always fetch; the old copy is replaced only if the fetch
		# succeeds. Unset cookies so the fetch is a normal cache fill.
		set req.method = "GET";
		set req.hash_always_miss = true;
		unset req.http.Cookie;
		unset req.http.Authorization;
		return (hash);
	}

	if (req.method == "BAN") {
		if (!req.http.Ban-Url) {
			return (synth(400, "Missing Ban-Url header"));
		}
		# Lurker-friendly: only obj.* fields (see vcl_backend_response).
		if (std.ban("obj.http.x-host == " + req.http.host +
		    " && obj.http.x-url ~ " + req.http.Ban-Url)) {
			return (synth(200, "Ban added"));
		}
		return (synth(400, std.ban_error()));
	}
}

sub soft_purge {
	set req.http.x-purged = purge.soft(ttl = 0s);
	if (req.http.x-purged == "0") {
		return (synth(404, "Not in cache"));
	}
	return (synth(200, "Soft purged"));
}

sub vcl_hit {
	if (req.method == "PURGE") {
		call soft_purge;
	}
}

sub vcl_miss {
	# Called too: other variants of the same hash may still be cached.
	if (req.method == "PURGE") {
		call soft_purge;
	}
}

sub vcl_backend_response {
	# Copy request data onto the object so bans can use obj.* only,
	# which lets the ban lurker evict matches in the background.
	set beresp.http.x-url = bereq.url;
	set beresp.http.x-host = bereq.http.host;
}

sub vcl_deliver {
	unset resp.http.x-url;
	unset resp.http.x-host;
}

sub vcl_synth {
	if (req.http.x-purged) {
		set resp.http.x-purged = req.http.x-purged;
	}
}

vcl 4.1;

import std;

backend app {
	.host = "10.20.0.50";
	.port = "8080";
}

sub vcl_recv {
	if (req.url == "/healthz") {
		return (synth(200, "OK"));
	}

	if (req.restarts == 0) {
		# Remember the portal and the original URL so restarts can undo rewrites.
		set req.http.X-Portal = std.tolower(req.http.host);
		set req.http.X-Forwarded-Host = req.http.X-Portal;
		set req.http.X-Url = regsub(req.url, "\?(utm_[^&]*&?)+$", "");
	}
	set req.url = req.http.X-Url;

	if (req.http.X-Forwarded-Proto == "https") {
		set req.http.X-Forwarded-Port = "443";
	}

	if (req.method != "GET" && req.method != "HEAD") {
		return (pass);
	}
	unset req.http.Cookie;
	return (hash);
}

sub vcl_backend_response {
	set beresp.ttl = 5m;
	set beresp.grace = 1h;
}

vcl 4.1;

# Request normalisation for Varnish Cache 9.x: fewer distinct cache keys
# for the same content, so a higher hit rate.
# Docs: ../references/vcl-cookbook.md#url-and-query-normalisation
#
# Use: copy next to your main VCL and add, before your own vcl_recv:
#     include "./normalize.vcl";   # "./" = next to the including file
# Every step is independent: delete the ones your application needs.
# No return() anywhere, so the built-in vcl_recv checks still run.
# req0.url (9.1) keeps the URL as received, for logs or debugging.

import std;

sub vcl_recv {
	# Host: the built-in lower-cases it; drop an explicit port so
	# "example.com:80" and "example.com" share objects.
	if (req.http.Host) {
		set req.http.Host = regsub(req.http.Host, ":[0-9]+$", "");
	}

	# Tracking parameters never change the page. Extend the list for
	# your marketing tools. Each parameter gets a leading "&" first, so
	# adjacent ones all match (a pattern eating the trailing "&" would
	# skip the next parameter). Then the helper "&" is removed again.
	if (req.url ~ "[?&](utm_[a-z_]+|gclid|fbclid|msclkid|mc_cid|mc_eid|_ga)=") {
		set req.url = regsub(req.url, "\?", "?&");
		set req.url = regsuball(req.url,
		    "&(utm_[a-z_]+|gclid|fbclid|msclkid|mc_cid|mc_eid|_ga)=[^&]*", "");
		set req.url = regsub(req.url, "\?&", "?");
	}

	# A leftover "?" or "&" at the end ("/page?" -> "/page").
	set req.url = regsub(req.url, "[?&]+$", "");

	# Same parameters in another order -> same object.
	# Skip if the backend depends on parameter order.
	set req.url = std.querysort(req.url);

	# Accept-Encoding: leave it alone. Varnish normalises it to "gzip"
	# or removes it when http_gzip_support is on (the default).

	# Accept-Language: if pages vary on it, collapse it into the
	# languages you serve (see caching-policy.md#vary), for example:
	# if (req.http.Accept-Language ~ "^fr") {
	# 	set req.http.Accept-Language = "fr";
	# } else {
	# 	set req.http.Accept-Language = "en";
	# }
}

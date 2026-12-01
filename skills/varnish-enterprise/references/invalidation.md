# Cache invalidation: ykey tags first, then purge, ban, refresh

How to remove or refresh cached content in Varnish Enterprise 6.0 before its TTL runs out. Tag-based invalidation with the `ykey` VMOD is the default; URL purge, bans and `req.hash_always_miss` cover the rest (checked on 6.0.18r8).
Read this when content changes at the origin and must disappear from the cache now, when you design a PURGE endpoint, when a purge by tag "does nothing", or when invalidating a cluster.

## Contents

- [Choose the right tool](#choose-the-right-tool)
- [Tag objects with ykey](#tag-objects-with-ykey)
- [PURGE endpoint behind an ACL](#purge-endpoint-behind-an-acl)
- [Soft vs hard purge](#soft-vs-hard-purge)
- [Prefixes and expressions](#prefixes-and-expressions)
- [Seeing it work](#seeing-it-work)
- [When a purge by tag does nothing](#when-a-purge-by-tag-does-nothing)
- [Several nodes: invalidate everywhere, twice](#several-nodes-invalidate-everywhere-twice)
- [Refresh one URL: req.hash_always_miss](#refresh-one-url-reqhash_always_miss)
- [URL purge and bans](#url-purge-and-bans)
- [Rarely needed](#rarely-needed)

## Choose the right tool

| Need | Tool | Effect |
|---|---|---|
| Everything about product 42 (pages, lists, API, all variants) | **`ykey` purge by tag** | Objects carrying the tag removed (or expired, soft) at once |
| Same, but keep serving the old copy while the origin re-renders | `ykey` soft purge | ttl → 0, grace and keep kept: next request gets stale + background refresh |
| A whole URL subtree (`/articles/fashion/`) | `ykey.add_tree_keys()` + purge one key | Prefix invalidation without bans |
| One URL (all `Vary` variants) | `return (purge)` | Object gone; next request is a miss |
| Replace one URL, keep the old copy if the origin fails | `req.hash_always_miss` | Synchronous fetch, swap on success |
| Regex over many URLs, no tags available | `ban()` | Matched lazily or by the ban lurker |
| Flush everything | `varnishadm ban obj.status != 0` | All current objects banned; never restart for this |

Defaults to recommend: have the origin send a tag header on every response and purge by tag; use soft purges when the origin is slow or fragile; keep bans for one-off cleanups. Invalidation only acts on the node that receives it: in a cluster see [below](#several-nodes-invalidate-everywhere-twice).

## Tag objects with ykey

Tags (keys) are attached in `vcl_backend_response` (or `vcl_backend_error`), usually from a response header the origin sends:

```vcl
vcl 4.1;

import ykey;

backend default { .host = "127.0.0.1"; .port = "8080"; }

sub vcl_backend_response {
	# "Ykey: product-42, category-7" -> two keys (split on comma and space)
	ykey.add_header(beresp.http.Ykey);
	# xkey-style origins send space-separated keys
	ykey.add_header(beresp.http.xkey, sep = " ");
	# keys decided in VCL
	if (bereq.url ~ "^/content/image/") {
		ykey.add_key("image");
	}
	unset beresp.http.Ykey;    # clients do not need to see the tags
}
```

- `add_header`, `add_keys`, `add_key`, `add_tree_keys` work **only** in `vcl_backend_response` and `vcl_backend_error`, and read `beresp.http.*`. Tagging from `req.http.*` or in `vcl_deliver` does not compile.
- Tags are stored with the object. Objects cached before the tagging VCL was loaded carry no tags: a purge by tag will not find them until they are refetched.
- Any header name works (`Ykey`, `Surrogate-Key`, `xkey`, `Cache-Tag`). Pick one and agree with the application team.
- Each object can carry many keys; with persisted MSE4 the keys are journaled in the book and survive a restart (no re-scan of the cache).
- `ykey` is licensed: `VMOD ykey is not available with the loaded Varnish Enterprise license` at compile time means the license lacks it ([vmod-catalog.md](vmod-catalog.md)).

## PURGE endpoint behind an ACL

One endpoint for tag purges (header `Ykey-Purge`) and plain URL purges (no header). The VTC proves each claim on 6.0.18r8: tags are stripped from the client response, a soft purge serves the old copy once and refreshes it, a hard purge on a shared tag removes two objects, and a URL purge removes one.

```vtc
varnishtest "ykey: tag from a backend header, soft and hard purge by key, URL purge"

server s1 {
	rxreq
	expect req.url == "/p1"
	txresp -hdr "Ykey: product-1, category-a" -body "p1"
	rxreq
	expect req.url == "/p2"
	txresp -hdr "Ykey: product-2, category-a" -body "p2"
	# background refresh triggered by the first request after the soft purge
	rxreq
	expect req.url == "/p1"
	txresp -hdr "Ykey: product-1, category-a" -body "p1-new"
	# refetch after the hard purge of category-a
	rxreq
	expect req.url == "/p2"
	txresp -hdr "Ykey: product-2, category-a" -body "p2-new"
	# refetch after the URL purge
	rxreq
	expect req.url == "/p2"
	txresp -body "p2-newer"
} -start

varnish v1 -vcl+backend {
	import ykey;

	acl purgers { "127.0.0.1"; "::1"; }

	sub vcl_recv {
		if (req.method == "PURGE") {
			if (client.ip !~ purgers) {
				return (synth(403, "Forbidden"));
			}
			if (!req.http.Ykey-Purge) {
				return (purge);    # no tag: purge this URL (all variants)
			}
			if (req.http.Ykey-Soft == "1") {
				set req.http.n = ykey.purge_header(req.http.Ykey-Purge, sep = ", ", soft = true);
			} else {
				set req.http.n = ykey.purge_header(req.http.Ykey-Purge, sep = ", ");
			}
			return (synth(200, "Invalidated " + req.http.n));
		}
	}

	sub vcl_backend_response {
		ykey.add_header(beresp.http.Ykey, sep = ", ");
		unset beresp.http.Ykey;    # clients do not need the tags
		set beresp.ttl = 1h;
		set beresp.grace = 1h;
	}
} -start

client c1 {
	txreq -url /p1
	rxresp
	expect resp.body == "p1"
	expect resp.http.Ykey == <undef>
	txreq -url /p2
	rxresp
	expect resp.body == "p2"

	# soft purge: p1 expires but stays usable for grace
	txreq -req PURGE -hdr "Ykey-Purge: product-1" -hdr "Ykey-Soft: 1"
	rxresp
	expect resp.reason == "Invalidated 1"
	txreq -url /p1
	rxresp
	expect resp.body == "p1"
	delay 0.5
	txreq -url /p1
	rxresp
	expect resp.body == "p1-new"

	# hard purge of the shared tag: both objects are gone
	txreq -req PURGE -hdr "Ykey-Purge: category-a"
	rxresp
	expect resp.reason == "Invalidated 2"
	txreq -url /p2
	rxresp
	expect resp.body == "p2-new"

	# plain URL purge
	txreq -req PURGE -url /p2
	rxresp
	expect resp.status == 200
	txreq -url /p2
	rxresp
	expect resp.body == "p2-newer"
} -run

varnish v1 -expect cache_hit_grace == 1
varnish v1 -expect MAIN.c_ykey_purges == 2
```

Usage from the origin or a CMS hook:

```
curl -X PURGE -H 'Ykey-Purge: product-42' http://varnish/                    # hard
curl -X PURGE -H 'Ykey-Purge: product-42' -H 'Ykey-Soft: 1' http://varnish/  # soft
curl -X PURGE http://varnish/products/42                                     # one URL
```

- The ACL is plain VCL: `client.ip` is the TCP peer, or the PROXY-protocol address when the listener uses PROXY ([security.md](security.md)). Behind a load balancer without PROXY, protect the endpoint with a token header as well.
- Purge calls work directly in `vcl_recv`: no lookup is needed, so the URL and Host of the PURGE request do not matter for a tag purge. A URL purge, on the contrary, must hash exactly like the cached request (same Host, URL, normalisation).
- The returned count is your first debugging tool: log it (`std.log`) or return it to the caller, as above.
- The same endpoint as a standalone recipe: [vmod-recipes.md](vmod-recipes.md).

## Soft vs hard purge

| | Hard (`soft = false`, default) | Soft (`soft = true`) |
|---|---|---|
| Effect | Objects removed now | ttl set to 0; grace and keep unchanged |
| Next request | Miss, waits for the origin | Gets the stale copy at once and triggers a background fetch (if grace > 0) |
| Origin down | Clients get errors | Clients keep the stale copy until grace ends |
| Revalidation | Plain fetch | Conditional fetch possible while `keep` lasts |

Soft purge is only as good as the object's grace: with `beresp.grace = 0s` it behaves like a hard purge for the next client. `ykey` is built for keys that span a large part of the cache, but a hard purge of such a key sends all those URLs to the origin at once; soft purge spreads that load over the following requests. For one URL, `purge.soft()` from the bundled `purge` VMOD does the same (call it in `vcl_hit` and `vcl_miss`).

## Prefixes and expressions

```vcl
vcl 4.1;

import ykey;

backend default { .host = "127.0.0.1"; .port = "8080"; }

sub vcl_recv {
	if (req.method == "PURGE" && req.http.Ykey-Expr) {
		# -1 = parse error or expression that cannot drive a purge
		return (synth(200, "Invalidated " + ykey.purge_expr(req.http.Ykey-Expr)));
	}
}

sub vcl_backend_response {
	# /articles/fashion/a.html -> tree:/  tree:/articles/  tree:/articles/fashion/
	#                             tree:/articles/fashion/a.html
	ykey.add_tree_keys(prefix = "tree:");
}
```

- Purge key `tree:/articles/fashion/` removes everything under that path: prefix invalidation without a ban. The query string is ignored when building the keys.
- `purge_expr("tree:/articles/ AND NOT archived")` combines keys with `AND`, `OR`, `NOT` and parentheses (operators are upper case). The expression must start from a positive key: `NOT archived` alone returns -1.
- Multi-tenant caches: `ykey.namespace("tenant-a")` in both the client and backend transactions keeps tenants' keys apart.

## Seeing it work

```sh
varnishstat -1 -f MAIN.c_ykey_purges -f 'MSE4.c_ykey_*'
varnishlog -g request -q 'ReqMethod eq "PURGE"' -i ReqHeader,RespReason
```

- `MAIN.c_ykey_purges`: purge operations (2 in the VTC above). `MSE4.c_ykey_purged`: objects invalidated through ykey on MSE4 (3 for the same VTC run with `-s mse4`). `MAIN.c_ykey_purges_expr_failed`: rejected expressions.
- Which keys does an object carry? `ykey.get_hashed_keys()` in `vcl_deliver` (behind a debug ACL) returns the hashes of its keys; compare with a test object tagged with a known key.

## When a purge by tag does nothing

The count comes back 0 (or the content stays) — check in this order:

1. **The object has no tag.** Tagging runs only in `vcl_backend_response`/`vcl_backend_error` from `beresp.http.*`; objects fetched before the tagging VCL, or from a code path that `return`s before the `ykey.add_*` call, carry none. Fetch a fresh copy and retry.
2. **Separator mismatch.** `Ykey: a b` with `sep = ", "` gives keys `a` and `b`; with `sep = ","` it gives one key `a b`. Use the same `sep` for tagging and purging.
3. **The purge reads the wrong header.** Purge functions read `req.http.*` of the PURGE request; tagging reads `beresp.http.*`.
4. **The request never reached the endpoint.** 403 from the ACL, or another `vcl_recv` rule (redirect, `return (pass)`) ran first: `varnishlog -g request -q 'ReqMethod eq "PURGE"'`.
5. **Another node served the content.** Every node must be purged ([next section](#several-nodes-invalidate-everywhere-twice)).
6. **A CDN or browser cache** in front still holds it: check `Age` and `X-Varnish` on the response.

## Several nodes: invalidate everywhere, twice

Every invalidation (ykey, URL purge, ban) acts only on the node that receives it. With `cluster.vcl`, send it to **every node, twice**: the second round, after the first has finished, removes copies that a node fetched from a peer while round one was running ([cluster.md](cluster.md#invalidation-do-it-twice)). Use the same endpoint VCL on every node. `varnish-broadcaster` (separate package) replays one HTTP request to every node of a list: [add-ons.md](add-ons.md).

## Refresh one URL: req.hash_always_miss

`req.hash_always_miss = true` forces a fetch and inserts the new object in place of the old one, without removing anything first. Make a failed refresh insert nothing (`abandon`), or the hit-for-miss marker built for the error response hides the old copy. Mark refreshes in `vcl_recv` and abandon only those: an unconditional `abandon` on 5xx would also turn the origin's error page on every ordinary miss into a synthetic 503. The marker header also reaches the origin (verified):

```vtc
varnishtest "REFRESH with req.hash_always_miss keeps the old copy when the origin fails"

server s1 {
	rxreq
	txresp -body "v1"
	rxreq
	txresp -body "v2"
	rxreq
	txresp -status 500 -body "broken"
	# abandon closed the backend connection
	accept
	rxreq
	txresp -status 502 -body "origin error page"
} -start

varnish v1 -vcl+backend {
	acl purgers { "127.0.0.1"; "::1"; }

	sub vcl_recv {
		unset req.http.X-Refresh;
		if (req.method == "REFRESH") {
			if (client.ip !~ purgers) {
				return (synth(403, "Forbidden"));
			}
			set req.method = "GET";
			set req.hash_always_miss = true;
			set req.http.X-Refresh = "1";
		}
	}

	sub vcl_backend_response {
		if (beresp.status >= 500 && bereq.http.X-Refresh) {
			return (abandon);    # failed refresh: the old copy stays
		}
		if (beresp.status < 500) {
			set beresp.ttl = 1h;
		}
	}
} -start

client c1 {
	txreq
	rxresp
	expect resp.body == "v1"
	# successful refresh replaces the object
	txreq -req REFRESH
	rxresp
	expect resp.body == "v2"
	txreq
	rxresp
	expect resp.body == "v2"
	# failed refresh: 503 to the caller, clients keep getting v2
	txreq -req REFRESH
	rxresp
	expect resp.status == 503
	txreq
	rxresp
	expect resp.body == "v2"
	# ordinary miss: the origin's own error page reaches the client
	txreq -url "/other"
	rxresp
	expect resp.status == 502
	expect resp.body == "origin error page"
} -run
```

`set req.ttl = 0s;` is **not** a forced refresh on 6.0 (0 means "no age limit"); the 9.x `req.max_age = 0s` idiom does not exist here.

## URL purge and bans

URL purge (`return (purge)` from `vcl_recv`, shown in the endpoint above) removes one hash with all its `Vary` variants; `vcl_purge` then answers `200 Purged`. Bans invalidate by expression over many objects: `ban("obj.http.x-url ~ ^/products/");` from VCL (a built-in statement, no import; `std.ban()` does not exist on 6.0, and the `feature` bit `vcl_ban`, on by default, must stay on, otherwise the request fails with `VCL_Error: ban(): Feature flag vcl_ban is off`), or `varnishadm ban obj.http.x-url '~' '^/products/'`. Copy the URL into `beresp.http.x-url` in `vcl_backend_response` (and unset it in `vcl_deliver`) so bans test only `obj.*` and the ban lurker can evict in the background; bans on `req.*` are tested at lookup time only and pile up in `ban.list`. With persisted MSE4 every ban is journaled per book: watch `MSE4_BANJRN.*.g_overflow_bans`, because objects whose ban history no longer fits are dropped at the next restart ([mse4.md](mse4.md)). Prefer tags to recurring bans.

## Rarely needed

- `xkey` (bundled, ungated, varnish-modules API: `xkey.purge()`, `xkey.softpurge()`): only to run VCL shared with Varnish Cache. `ykey` reads xkey-style headers with `ykey.add_header(beresp.http.xkey, sep = " ")`, so migrate rather than mix.
- `ykey.purge_keys("a, b")`, `ykey.purge("a")`, `ykey.purge_blob()`: the same purge from a string, one key, or a hash.
- `ykey.stat_int(key, count)`: how many objects carry a key (and their hits, ttl...), for reports without purging.
- `ban_lurker_age` (60s), `ban_lurker_sleep`, `ban_cutoff`: lurker tuning when `ban.list` keeps growing.
- Docs: <https://docs.varnish-software.com/varnish-enterprise/vmods/ykey/>, <https://docs.varnish-software.com/varnish-enterprise/vmods/purge/>

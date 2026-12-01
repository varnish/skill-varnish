# Cache invalidation: purge, soft purge, bans, refresh

How to remove or refresh cached content in Varnish Cache 9.x before its TTL runs out, and how to pick the right tool.
Read this when content changes at the origin and must disappear from the cache now, when you design a PURGE/BAN endpoint, or when the ban list grows and lookups slow down.

## Contents

- [Choose the right tool](#choose-the-right-tool)
- [Complete example](#complete-example)
- [Purge: return(purge)](#purge-returnpurge)
- [Soft and hard purge with vmod_purge](#soft-and-hard-purge-with-vmod_purge)
- [Refresh: req.hash_always_miss](#refresh-reqhash_always_miss)
- [Bans](#bans)
- [Lurker-friendly bans](#lurker-friendly-bans)
- [Managing the ban list](#managing-the-ban-list)
- [Tag-based invalidation (xkey)](#tag-based-invalidation-xkey)
- [Protecting invalidation endpoints](#protecting-invalidation-endpoints)
- [Rarely needed](#rarely-needed)

## Choose the right tool

| Need | Tool | Scope | Effect |
|---|---|---|---|
| Remove one URL (all `Vary` variants) now | `return (purge)` | one hash | object gone; next request is a miss |
| Mark one URL stale, keep serving it while refreshing | `purge.soft()` | one hash | object in grace; background refresh |
| Replace one URL, keep the old copy if the backend fails | `req.hash_always_miss` | one hash | synchronous fetch, swap on success |
| Remove by pattern (regex on URL, header, status) | ban (`std.ban()` / `varnishadm ban`) | any number of objects | matched lazily or by the ban lurker |
| Remove everything tagged "product-42" | `xkey` (varnish-modules) | objects carrying the tag | purge or soft purge by tag |
| Flush everything | `varnishadm ban obj.status != 0` | whole cache | all current objects banned |

Defaults to recommend:

- One URL changed → purge (soft purge if the origin is slow or fragile).
- Many URLs with a common pattern → lurker-friendly ban on `obj.http.*`.
- Many unrelated URLs depending on one entity (product, author) → xkey tags.
- Everything → ban, not restart: a restart loses the whole cache and the warm-up hammers the origin.

Purges and bans only act on the node that receives them: in a cluster, send the request to every Varnish instance.

## Complete example

[`assets/invalidation.vcl`](../assets/invalidation.vcl) is a working VCL with ACL-protected `PURGE` (hard, or soft with header `Soft: 1`), `REFRESH`, and `BAN` (regex on URL, lurker-friendly) endpoints. Usage:

```
curl -X PURGE   http://varnish/path
curl -X PURGE   -H 'Soft: 1' http://varnish/path
curl -X REFRESH http://varnish/path
curl -X BAN     -H 'Ban-Url: ^/products/' http://varnish/
```

The sections below explain each part.

## Purge: return(purge)

`return (purge)` from `vcl_recv` runs `vcl_hash`, looks up the hash, evicts the object **and all its Vary variants**, then calls `vcl_purge` (built-in: `synth(200, "Purged")`). There is no built-in PURGE method handling: you must write it, with an ACL.

```vcl
vcl 4.1;

backend default { .host = "127.0.0.1"; .port = "8080"; }

acl purgers {
	"localhost";
	"192.168.55.0"/24;
}

sub vcl_recv {
	if (req.method == "PURGE") {
		if (client.ip !~ purgers) {
			return (synth(405, "Not allowed"));
		}
		# Returning here skips the built-in Host lower-casing: redo it.
		set req.http.host = req.http.host.lower();
		return (purge);
	}
}
```

Rules:

- The purge request must hash exactly like the cached request: same URL (including query string) and same `Host`, plus anything your `vcl_hash` adds. Apply the same normalisation you use for GETs.
- No regex: one hash per request. For patterns use bans.
- A hard purge removes the copy even if the backend is down: the next client gets an error instead of stale content. Prefer soft purge when availability matters.
- To re-warm immediately, restart as a GET:

```vcl
sub vcl_purge {
	set req.method = "GET";
	return (restart);
}
```

Further reading: <https://www.varnish.org/docs/users-guide/purging/>.

## Soft and hard purge with vmod_purge

`vmod_purge` ships with Varnish Cache (`import purge;`). Both functions return the number of objects affected and are callable only from `vcl_hit` and `vcl_miss`. Send the request through `return (hash)` and call the function in **both** subs: a request can land in `vcl_miss` (its own variant is absent) while other variants of the same hash are cached.

| Function | Effect |
|---|---|
| `purge.hard()` | Same as `return (purge)`, but you control the response (e.g. 404 when nothing was purged). |
| `purge.soft(ttl = 0s, grace = -1s, keep = -1s)` | Lowers timers only: `ttl`, `grace` and `keep` are each lowered to the given value only if it is smaller than the current one; negative = unchanged. `purge.soft(0s, 0s, 0s)` equals a hard purge. |

After `purge.soft(0s)`, the object is in grace: the next request gets the stale copy immediately and triggers a background fetch. If the backend is down, clients keep getting the stale copy until grace ends.

```vcl
vcl 4.1;

import purge;

backend default { .host = "127.0.0.1"; .port = "8080"; }

acl purgers { "localhost"; }

sub vcl_recv {
	if (req.method == "PURGE") {
		if (client.ip !~ purgers) {
			return (synth(405));
		}
		return (hash);
	}
}

sub do_soft_purge {
	set req.http.purged = purge.soft(ttl = 0s);
	if (req.http.purged == "0") {
		return (synth(404));
	}
	return (synth(200));
}

sub vcl_hit {
	if (req.method == "PURGE") {
		call do_soft_purge;
	}
}

sub vcl_miss {
	if (req.method == "PURGE") {
		call do_soft_purge;
	}
}
```

Soft purge only shortens lifetimes: `purge.soft(ttl = 0s, grace = 1h)` does **not** extend a grace that is smaller than 1h. For stale copies to be there after a soft purge, set a generous `beresp.grace` at fetch time ([caching-policy.md#grace-and-keep](caching-policy.md#grace-and-keep)).

`ExpKill` log records show `EXP_Reduce` / `EXP_Unchanged` per soft-purged object.

Further reading: <https://www.varnish.org/docs/reference/vmod_purge/>.

## Refresh: req.hash_always_miss

```vcl
sub vcl_recv {
	if (req.method == "REFRESH") {
		# Add an ACL check here, see the complete example.
		set req.method = "GET";
		set req.hash_always_miss = true;
	}
}
```

The request always misses and fetches; the new object replaces the old one only if the fetch succeeds. Use it for "pre-warm after deploy" crawlers. It refreshes only the variant matching the request's `Vary` headers; other variants are left alone.

## Bans

A ban is a filter `<field> <operator> <arg> [&& ...]` stored in the ban list. Objects already in cache when the ban is added are tested against it; objects fetched later are not.

| Field type | Fields | Operators |
|---|---|---|
| string | `req.url`, `req.http.*`, `obj.status`, `obj.http.*` | `==` `!=` `~` `!~` |
| duration | `obj.ttl`, `obj.age`, `obj.grace`, `obj.keep`, `obj.last_hit` | `==` `!=` `>` `>=` `<` `<=` |
| bool (9.1) | `obj.uncacheable`, `obj.hfm`, `obj.hfp` | `==` `!=` |

Syntax rules:

- `&&` only. For OR, add several bans.
- The argument is not quoted in the expression; regexes are PCRE2; matching is case-sensitive. Use `\s` for whitespace.
- A missing header never matches `==`/`~` and always matches `!=`/`!~`.
- `obj.ttl`, `obj.age`, `obj.last_hit` are evaluated relative to the ban's creation time.

From VCL use `std.ban()` (returns `BOOL`; `std.ban_error()` explains a failure). The bare `ban()` function still compiles but is deprecated and reports no errors.

```vcl
vcl 4.1;

import std;

backend default { .host = "127.0.0.1"; .port = "8080"; }

acl banners { "localhost"; }

sub vcl_recv {
	if (req.method == "BAN") {
		if (client.ip !~ banners) {
			return (synth(405));
		}
		if (std.ban("obj.http.x-url ~ " + req.http.Ban-Url)) {
			return (synth(200, "Ban added"));
		}
		return (synth(400, std.ban_error()));
	}
}

sub vcl_backend_response {
	set beresp.http.x-url = bereq.url;
}

sub vcl_deliver {
	unset resp.http.x-url;
}
```

From the CLI, pass the whole expression as one single-quoted argument and double every backslash (the CLI parser consumes one level):

```
varnishadm ban 'obj.http.x-url ~ ^/products/'
varnishadm ban 'obj.http.x-host == shop.example.com && obj.http.x-url ~ \\.png$'
varnishadm ban 'obj.status != 0'            # everything
varnishadm ban 'obj.last_hit > 1d'          # objects idle for a day
```

How bans are applied:

- **At lookup**: a found object is checked against every ban newer than the object; if it matches it is evicted (`ExpBan` in the log) and the request becomes a miss.
- **By the ban lurker**: a background thread walks objects and evicts those matching bans that use only `obj.*` fields. Bans with `req.*` fields cannot be evaluated by the lurker (there is no request), so they stay in the list until every older object has been looked up or has expired.

Cost: every lookup tests the object against all newer bans, linearly. A long list of `req.*` bans slows every hit.

## Lurker-friendly bans

Copy the request data you want to ban on into the object at fetch time, then ban on `obj.http.*`:

```vcl
sub vcl_backend_response {
	set beresp.http.x-url = bereq.url;
	set beresp.http.x-host = bereq.http.host;
}

sub vcl_deliver {
	# Internal only: hide from clients.
	unset resp.http.x-url;
	unset resp.http.x-host;
}
```

Then `ban obj.http.x-host == example.com && obj.http.x-url ~ ^/blog/` instead of `ban req.http.host == example.com && req.url ~ ^/blog/`.

Lurker parameters ([parameters.md](parameters.md)):

| Parameter | Default | Meaning |
|---|---|---|
| `ban_lurker_age` | 60s | Lurker ignores bans younger than this (lookups handle the fresh ones). Lower it if bans must take effect on idle objects sooner. |
| `ban_lurker_sleep` | 0.010s | Pause between batches. `0` disables the lurker. |
| `ban_lurker_batch` | 1000 | Objects tested per batch. |
| `ban_dups` | on | Drop older identical bans. |
| `ban_cutoff` | 0 (off) | Experimental: if the list exceeds N bans, objects behind the N-th ban are evicted outright. Safety net against runaway lists. |

Further reading: <https://www.varnish.org/docs/users-guide/purging/>, <https://www.varnish.org/docs/reference/vmod_std/> (`std.ban`).

## Managing the ban list

```
varnishadm ban.list          # newest first
varnishadm ban.list -j       # JSON: time, refs, completed, spec
```

Sample output:

```
Present bans:
1795662491.341646     0 -  req.http.host == example.com && req.url ~ \.png$
1795662491.300644     0 -  obj.http.x-url ~ ^/products/
1795662491.121281     1 C
```

Columns: creation time, number of objects still pointing at the ban, `C` if completed (nothing left to test), spec. The empty-spec line is the start marker. Completed bans at the old end of the list are removed automatically.

Counters ([metrics.md](metrics.md)):

| Counter | Watch for |
|---|---|
| `MAIN.bans` | Current list length. Steadily growing = `req.*` bans or lurker disabled. |
| `MAIN.bans_req` | Number of non-lurkable bans in the list. Aim for 0. |
| `MAIN.bans_obj` | Lurkable bans. |
| `MAIN.bans_tested`, `MAIN.bans_tests_tested` | Lookup-time ban work: CPU on the hot path. |
| `MAIN.bans_lurker_obj_killed` | Objects evicted by the lurker. |
| `MAIN.bans_obj_killed` | Objects evicted at lookup. |
| `MAIN.bans_dups` | Duplicate bans removed. |

A long `req.*` ban stuck in the list can be flushed by issuing `ban obj.last_hit > X` with X slightly less than the age of that ban (`obj.last_hit` depends on storage support).

## Tag-based invalidation (xkey)

Varnish Cache core has no tag (surrogate key) index. Use `vmod_xkey` from the **varnish-modules** collection (packaged as `varnish-modules` in the varnish.org repositories, version-locked to Varnish): the backend sends tags in an `xkey` response header; VCL calls `xkey.purge()` or `xkey.softpurge()` with tag names and gets the count of objects affected. Installation, API and an example: [vmods.md](vmods.md).

Choose xkey over bans when one change affects many unrelated URLs (a product shown on listing pages, search results, the home page) and the backend can name those dependencies.

## Protecting invalidation endpoints

- Always gate PURGE/BAN/REFRESH with an `acl` on `client.ip`. Behind a load balancer or TLS terminator using PROXY protocol, `client.ip` is the real client; without PROXY it is the proxy's address, so the ACL must not include the proxy, or use a separate listener (`-a` with a name, test `local.socket`) reachable only from your admin network. See [security.md](security.md).
- Never take the ban regex from untrusted input: `.*` empties the cache, and catastrophic regexes cost CPU on every lookup.
- Return 405 (or 403) for refused requests and log them; do not let unknown methods fall through to the built-in VCL, which answers 501 for non-standard methods anyway.
- `varnishadm` access is equivalent to root on the cache: protect the `-T` port and secret file.

## Rarely needed

- `ban_any_variant` (default 0): how many non-matching `Vary` variants a lookup also tests against bans.
- Bans and the deprecated persistent storage: bans issued while a silo is offline are not applied to it; objects may reappear.
- `purge.hard()` vs `return (purge)`: identical eviction; `purge.hard()` lets you return a custom status and count.
- Purge on the cluster: fan out with a small script or a message bus; Varnish Cache has no built-in replication of purges or bans.
- Restart-based flush (`systemctl restart varnish`) also clears the cache but drops every object and connection at once. Avoid.

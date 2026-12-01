# VMOD recipes (5–8): maps, normalisation, rate limits, large files

Tested compositions of Enterprise VMODs, second part: a redirect map (`kv` + `urlplus`), URL and header normalisation without regex (`headerplus` + `urlplus`), rate limiting with an allowlist (`ratelimit` + `kv`), and segmented caching of large files (`slicer`). Each recipe gives the problem, the VCL, a VTC that proves the claim and fails without the key VMOD call, and the pitfalls (checked on 6.0.18r8). Recipes 1–4 and the notes on licenses and running the tests: [vmod-recipes.md](vmod-recipes.md).
Read this when you build a redirect map, clean URLs and headers before hashing, rate-limit an API, or cache large files on Enterprise.

## Contents

- [Packages and licenses](#packages-and-licenses)
- [5. Redirect map: kv + urlplus](#5-redirect-map-kv--urlplus)
- [6. Normalise without regex: headerplus + urlplus](#6-normalise-without-regex-headerplus--urlplus)
- [7. Rate limit with an allowlist: ratelimit + kv](#7-rate-limit-with-an-allowlist-ratelimit--kv)
- [8. Large files in segments: slicer](#8-large-files-in-segments-slicer)

## Packages and licenses

- **Recipes 5 and 7 need the package `varnish-plus-vmods-extra`** for `kv` and `ratelimit`, on top of `varnish-plus`; it is not in the official Docker image. Without it: `Could not load VMOD kv` ([vmod-catalog.md](vmod-catalog.md#loading-vmods-on-enterprise)).
- All VMODs here are license-gated (`kv`, `ratelimit` and the other extras all are; so are `urlplus`, `headerplus`, `slicer`). The only ungated alternative mentioned is `vsthrottle` (recipe 7).
- Run and adapt the VTCs as described in [vmod-recipes.md](vmod-recipes.md#before-you-copy-a-recipe) and [testing.md](testing.md).

## 5. Redirect map: kv + urlplus

**Problem.** Hundreds of old URLs must answer 301 to new ones, whatever the case of the path or the order of the query string, without a 300-branch `if` chain.

**How they interact.** `kv` holds the map, filled in `vcl_init`. `urlplus` builds the lookup key (lowercased path without the query) and returns the query string to append to the target, sorted by default (`?z=1&a=2` becomes `a=2&z=1`). They meet only through that key string.

```vcl
import kv;
import urlplus;

sub vcl_init {
	new redirects = kv.init();
	redirects.set("/old/a", "/new/a");
	redirects.set("/old/b", "/new/b");
}

sub vcl_recv {
	# lookup key: lowercased path, no query string
	urlplus.tolower(URL);
	set req.http.X-Target = redirects.get(urlplus.url_as_string(leading_slash = TRUE), "");
	if (req.http.X-Target != "") {
		set req.http.X-Query = urlplus.query_as_string();
		if (req.http.X-Query != "") {
			set req.http.X-Target = req.http.X-Target + "?" + req.http.X-Query;
		}
		return (synth(301, req.http.X-Target));
	}
}

sub vcl_synth {
	if (resp.status == 301) {
		set resp.http.Location = resp.reason;
		set resp.reason = "Moved Permanently";
		return (deliver);
	}
}
```

For a large map, generate a file with one `sub vcl_init { redirects.set(...); ... }` and `include` it after the `vcl_init` that creates `redirects`: subs with the same name run in order. Reload the VCL to apply a new map.

```vtc
varnishtest "kv + urlplus: redirect map loaded in vcl_init"

# only the unmapped URL reaches the origin, unchanged
server s1 {
	rxreq
	expect req.url == "/keep?x=1"
	txresp -body "origin"
} -start

varnish v1 -vcl+backend {
	import kv;
	import urlplus;

	sub vcl_init {
		new redirects = kv.init();
		redirects.set("/old/a", "/new/a");
		redirects.set("/old/b", "/new/b");
	}

	sub vcl_recv {
		urlplus.tolower(URL);
		set req.http.X-Target = redirects.get(urlplus.url_as_string(leading_slash = TRUE), "");
		if (req.http.X-Target != "") {
			set req.http.X-Query = urlplus.query_as_string();
			if (req.http.X-Query != "") {
				set req.http.X-Target = req.http.X-Target + "?" + req.http.X-Query;
			}
			return (synth(301, req.http.X-Target));
		}
	}

	sub vcl_synth {
		if (resp.status == 301) {
			set resp.http.Location = resp.reason;
			set resp.reason = "Moved Permanently";
			return (deliver);
		}
	}
} -start

client c1 {
	txreq -url "/OLD/a"
	rxresp
	expect resp.status == 301
	expect resp.http.Location == "/new/a"
	txreq -url "/old/b?z=1&a=2"
	rxresp
	expect resp.status == 301
	expect resp.http.Location == "/new/b?a=2&z=1"
	txreq -url "/keep?x=1"
	rxresp
	expect resp.status == 200
	expect resp.body == "origin"
} -run
```

Pitfalls:

- `kv` has no file loader: the map lives in VCL (`.set()` in `vcl_init`, or a generated include), or is shared between nodes through Redis (`.add_redis_server()`, *docs*).
- `urlplus` calls change nothing in `req.url` until `urlplus.write()`; here the URL is only read, so unmapped requests reach the origin untouched.
- Keys must be stored in the normalised form (lowercase, leading slash, no query), or they never match.
- **Sorting.** `query_as_string()`, `as_string()` and `write()` sort by default (`sort_query = true`), in byte order: uppercase first, so `/a?a=2&b&Z=1` gives `Z=1&a=2&b`. Pass `sort_query = false` to keep the received order, before any sorting call: a sort also reorders the parsed query for later calls in the same request.
- **See it.** `varnishlog -g request -i ReqURL,RespStatus,RespHeader -q 'RespStatus == 301'`.
- Docs: <https://docs.varnish-software.com/varnish-enterprise/vmods/kv/>, <https://docs.varnish-software.com/varnish-enterprise/vmods/urlplus/>.

## 6. Normalise without regex: headerplus + urlplus

**Problem.** `/Page?B=2&utm_source=x&A=1` and `/page?a=1&b=2` are two cache objects for one page, and tracking headers and duplicate `Accept-Language` lines reach the origin. The Cache way is a chain of `regsuball`.

**How they interact.** They do not: one rewrites the URL, the other the headers. They share a style (parse once, edit, write back once) that replaces regex chains with named operations. Pair them for readability, not for any coupling.

```vcl
import headerplus;
import urlplus;

sub vcl_recv {
	# URL: lowercase, drop trackers, sort the rest, write back once
	urlplus.tolower();
	urlplus.query_delete_regex("^utm_");
	urlplus.query_delete("fbclid");
	urlplus.write();

	# headers: drop families by regex, fold duplicates into one line
	headerplus.init_req();
	headerplus.delete_regex("^X-(Tracking|Debug)");
	headerplus.collapse("Accept-Language");
	headerplus.write();
}
```

```vtc
varnishtest "headerplus + urlplus: normalisation without regex"

server s1 {
	rxreq
	expect req.url == "/page?a=1&b=2"
	expect req.http.X-Tracking-Id == <undef>
	expect req.http.X-Debug == <undef>
	expect req.http.Accept-Language == "en, fr"
	txresp -body "page"
} -start

varnish v1 -vcl+backend {
	import headerplus;
	import urlplus;

	sub vcl_recv {
		urlplus.tolower();
		urlplus.query_delete_regex("^utm_");
		urlplus.query_delete("fbclid");
		urlplus.write();
		headerplus.init_req();
		headerplus.delete_regex("^X-(Tracking|Debug)");
		headerplus.collapse("Accept-Language");
		headerplus.write();
	}
} -start

client c1 {
	txreq -url "/Page?B=2&utm_source=x&A=1&fbclid=zz" -hdr "X-Tracking-Id: 9" -hdr "X-Debug: 1" -hdr "Accept-Language: en" -hdr "Accept-Language: fr"
	rxresp
	expect resp.body == "page"
	# same page spelled differently: a hit
	txreq -url "/page?a=1&utm_campaign=y&b=2"
	rxresp
	expect resp.body == "page"
	expect resp.http.X-Varnish ~ "^[0-9]+ [0-9]+$"
} -run
```

Pitfalls:

- `urlplus.tolower()` with no argument lowercases path and query. On an origin with case-sensitive paths or values, use `tolower(QUERY)` or drop it.
- Nothing changes until `.write()`: an early `return` before it leaves the request untouched.
- `cluster.vcl` uses `headerplus` too; keep `init_req()` … `write()` inside one block of your own and do not leave half-edited state for the next subroutine.
- Every `urlplus`/`headerplus` call allocates from `workspace_client`; on `MAIN.ws_client_overflow` look here first ([parameters.md](parameters.md)).
- Docs: <https://docs.varnish-software.com/varnish-enterprise/vmods/headerplus/>, <https://docs.varnish-software.com/varnish-enterprise/vmods/urlplus/>.

## 7. Rate limit with an allowlist: ratelimit + kv

**Problem.** An API must answer 429 to a client that exceeds its rate, except for partners on an allowlist.

**How they interact.** `kv` answers "is this key allowlisted?"; only when it is not does the request spend a token from its `ratelimit` account. Allowlisted keys never touch the limiter.

```vcl
import kv;
import ratelimit;

sub vcl_init {
	new allow = kv.init();
	allow.set("partner-1", "1");
	# default account per key: 10 requests/s; reservoir = rate x credit (10 x 5s)
	new rl = ratelimit.collection("api", 10, 5s);
}

sub vcl_recv {
	# test the source header, not the copy: on 6.0 copying an absent header
	# gives an empty one, which is "set"
	if (req.http.X-Api-Key) {
		set req.http.X-Id = req.http.X-Api-Key;
	} else {
		set req.http.X-Id = client.ip;
	}
	if (allow.get(req.http.X-Id, "") == "") {
		if (!rl.spend(req.http.X-Id)) {
			return (synth(429, "Too Many Requests"));
		}
	}
}
```

Proof: rate 1/s with 2 s of credit lets 3 immediate requests through and refuses the 4th; the allowlisted key makes 5 and none is refused; requests without a key get their own bucket, keyed on the client address.

```vtc
varnishtest "ratelimit + kv: limit per key, allowlist bypasses it"

server s1 {
	loop 12 {
		rxreq
		txresp
	}
} -start

varnish v1 -vcl+backend {
	import kv;
	import ratelimit;

	sub vcl_init {
		new allow = kv.init();
		allow.set("partner-1", "1");
		new rl = ratelimit.collection("api", 1, 2s);
	}

	sub vcl_recv {
		if (req.http.X-Api-Key) {
			set req.http.X-Id = req.http.X-Api-Key;
		} else {
			set req.http.X-Id = client.ip;
		}
		if (allow.get(req.http.X-Id, "") == "") {
			if (!rl.spend(req.http.X-Id)) {
				return (synth(429, "Too Many Requests"));
			}
		}
		return (pass);
	}
	sub vcl_deliver {
		set resp.http.X-Id = req.http.X-Id;
	}
} -start

client c1 {
	loop 3 {
		txreq -hdr "X-Api-Key: anon"
		rxresp
		expect resp.status == 200
	}
	txreq -hdr "X-Api-Key: anon"
	rxresp
	expect resp.status == 429
	loop 5 {
		txreq -hdr "X-Api-Key: partner-1"
		rxresp
		expect resp.status == 200
	}
	# no key: its own bucket, keyed on the client address
	loop 3 {
		txreq
		rxresp
		expect resp.status == 200
		expect resp.http.X-Id == "127.0.0.1"
	}
} -run
```

Pitfalls:

- **Credit and burst.** The third argument (`default_max_credit`, default 10s) is a duration: the reservoir holds rate × credit tokens, starts full, and refills at the rate. Measured burst from idle is rate × credit + 1: rate 1 with 2s allowed 3, rate 20 with 1s allowed 21. **The minimum is 1s**: `100ms` or `1ms` make the VCL fail to load (`Collection default maximum credit must be at least 1`), so the tightest burst is about one second of rate. Test your numbers in a VTC before promising a limit.
- Without NATS each node limits on its own, so N nodes allow N times the rate. `ratelimit.set_nats_server()` in `vcl_init` shares the accounts between nodes (*docs*).
- Per-key accounts (`.account()`, `.accounts_from_file()`) set a different rate for some keys instead of a full bypass (*docs*).
- **Absent header, empty copy.** On 6.0, `set req.http.X-Id = req.http.X-Api-Key;` with no `X-Api-Key` creates an empty `X-Id`, and `if (!req.http.X-Id)` is then false: every keyless client would share the bucket `""`. Test the source header, as above.
- Keying on `client.ip` behind a load balancer or CDN limits the proxy, not the user: key on the real client address (`X-Forwarded-For` from a trusted hop, or PROXY protocol).
- **No extras package, or only one node?** `vsthrottle` is base and ungated: `if (vsthrottle.is_denied("api:" + req.http.X-Id, 10, 1s, 30s)) { return (synth(429)); }` (10 per second, then blocked 30 s), state per node. The allowlist still needs an exact lookup: `kv`, or an ACL for IP-based allowlists; **never a regex over key values** (`~ "^(key1|key2)$"`), which grows with every key and breaks on a key with a regex metacharacter.
- **See it.** `varnishlog -g request -q 'RespStatus == 429' -i ReqHeader,RespStatus` lists who is refused.
- Docs: <https://docs.varnish-software.com/varnish-enterprise/vmods/ratelimit/>, <https://docs.varnish-software.com/varnish-enterprise/vmods/vsthrottle/>.

## 8. Large files in segments: slicer

**Problem.** Multi-gigabyte files (video, ISO images, packages) are fetched whole on the first request, and a client asking for a byte range waits until the whole file has been fetched.

**How it works.** On its own, no pairing. `slicer.enable()` turns one backend fetch into a small metadata request and a series of `Range` requests of a fixed size; each slice is cached as its own object and assembled on delivery. A Range request from a client needs only the slices it covers.

```vcl
import slicer;

sub vcl_backend_fetch {
	if (bereq.url ~ "\.(mp4|iso|zip)$" && !slicer.failed()) {
		slicer.enable(size = 5MB, method = GET);
	}
}

sub vcl_backend_error {
	# the origin could not be sliced: fetch the file whole
	if (slicer.failed()) {
		return (retry);
	}
}
```

Proof: the origin is a second Varnish (it answers Range from its own cache); a 40-byte object in 10-byte slices reaches it as one metadata fetch plus 4 slices.

```vtc
varnishtest "slicer: a large object fetched and cached in segments"

server s0 {
	rxreq
	txresp -hdr "ETag: \"v1\"" -body "0123456789abcdefghijklmnopqrstuvwxyzABCD"
} -start

varnish v2 -vcl+backend {
} -start

varnish v1 -vcl {
	import slicer;

	backend origin { .host = "${v2_addr}"; .port = "${v2_port}"; }

	sub vcl_backend_fetch {
		set bereq.backend = origin;
		if (bereq.url ~ "^/big/" && !slicer.failed()) {
			slicer.enable(size = 10B, method = GET);
		}
	}

	sub vcl_backend_error {
		if (slicer.failed()) {
			return (retry);
		}
	}
} -start

# warm the origin so it can answer Range requests
client c0 -connect ${v2_sock} {
	txreq -url /big/file
	rxresp
	expect resp.bodylen == 40
} -run

client c1 {
	txreq -url /big/file -hdr "Range: bytes=5-24"
	rxresp
	expect resp.status == 206
	expect resp.body == "56789abcdefghijklmno"
	expect resp.http.Content-Range == "bytes 5-24/40"
	txreq -url /big/file
	rxresp
	expect resp.status == 200
	expect resp.bodylen == 40
} -run

# 1 warm-up + 1 metadata fetch + 4 slices of 10 bytes reached the origin
varnish v2 -expect MAIN.client_req == 6
```

Pitfalls:

- **The origin must send `ETag` or `Last-Modified`.** Without them slicing fails (`Error` record `slicer: Unable to slice without an ETag or Last-Modified header`), the retry fetches the file whole, and everything still looks fine to clients. Check that slices happen.
- The origin must honour `Range` (206 with `Content-Range`).
- Slice size: the default 5 MB suits most video; tiny slices multiply backend requests and objects.
- In a cluster, slice sub-requests follow the top request's primary node ([cluster.md](cluster.md#rarely-needed)).
- **See it.** `varnishlog -b -i BereqHeader,BerespHeader -q 'BerespHeader ~ "^slicer-"'` shows the metadata fetch (`Range: bytes=0-0`, `slicer-meta: 1`) and each slice (`slicer-sub: 1`); `varnishlog -b -q 'Error ~ "^slicer"'` shows failures.
- Docs: <https://docs.varnish-software.com/varnish-enterprise/vmods/slicer/>.

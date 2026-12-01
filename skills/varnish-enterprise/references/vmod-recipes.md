# VMOD recipes (1–4): backends, cluster, tag purge, tokens

Tested compositions of Enterprise VMODs where VCL is the glue: DNS-discovered backends with health (`udo` + `activedns`), a self-routing cluster on MSE4, a tag purge endpoint (`ykey`), and a token that decides pass or hash (`jwt` + `cookieplus`). Each recipe gives the problem, the VCL, a VTC that proves the claim and fails without the key VMOD call, and the pitfalls (checked on 6.0.18r8). Recipes 5–8 (`kv`, `urlplus`, `headerplus`, `ratelimit`, `slicer`): [vmod-recipes-2.md](vmod-recipes-2.md).
Read this when you combine Enterprise VMODs in VCL, need one of these four setups, or want a working test to start from.

## Contents

- [Before you copy a recipe](#before-you-copy-a-recipe)
- [1. DNS-discovered backend pool: udo + activedns](#1-dns-discovered-backend-pool-udo--activedns)
- [2. Self-routing cluster on MSE4: cluster.vcl + mse4](#2-self-routing-cluster-on-mse4-clustervcl--mse4)
- [3. Tag purge endpoint: ykey behind an ACL](#3-tag-purge-endpoint-ykey-behind-an-acl)
- [4. Token from a cookie decides pass or hash: jwt + cookieplus](#4-token-from-a-cookie-decides-pass-or-hash-jwt--cookieplus)

## Before you copy a recipe

- **License and packages.** Every VMOD in these four recipes is license-gated (41 of the 60 base VMODs are) and in `varnish-plus`; recipes 5 and 7 also need `varnish-plus-vmods-extra`. A VCL importing one that your license lacks does not compile: `VMOD udo is not available with the loaded Varnish Enterprise license.` Check `varnishadm license.show` and compile with the production license loaded ([vmod-catalog.md](vmod-catalog.md#loading-vmods-on-enterprise)).
- **Run the VTCs** ([testing.md](testing.md#running-varnishtest)). `varnishtest` loads a bundled test license when `VARNISH_LICENSE` is unset: a pass proves the logic, not your license. Each VTC embeds the recipe's VCL with test addresses and fails when the key VMOD call is removed; change it along with your VCL.

## 1. DNS-discovered backend pool: udo + activedns

**Problem.** The origin is a DNS name whose addresses change (cloud load balancer, Kubernetes service, autoscaling group). Static `backend` blocks resolve once at compile time, and a probe should still take a bad address out of rotation.
**How they interact.** `activedns.dns_group()` resolves the name in the background and publishes the result under a tag. A `udo.director` that `.subscribe()`s to that tag creates one backend per address, and removes it when DNS drops it. A probe template set on the group is copied to every backend it creates.

```vcl
import activedns;
import udo;
backend default none;
probe origin_health { .url = "/health"; .interval = 5s; .window = 5; .threshold = 3; }
sub vcl_init {
	new origin_dns = activedns.dns_group();
	origin_dns.set_host("origin.example.com");
	origin_dns.set_port("80");
	origin_dns.set_probe_template(origin_health);
	new origin = udo.director(random);
	origin.subscribe(origin_dns.get_tag());
}

sub vcl_recv {
	set req.backend_hint = origin.backend();
}
```

Proof: `localhost` stands in for the DNS name (`activedns` also reads `/etc/hosts`); one pool answers its probe, the other fails it and is never used.

```vtc
varnishtest "udo + activedns: DNS-discovered pool, probed"

# answers probes and client traffic
server s1 -repeat 20 {
	rxreq
	txresp -body "from-s1"
} -start

# a host whose health endpoint fails
server s2 -repeat 20 {
	rxreq
	txresp -status 500
} -start

varnish v1 -vcl {
	import activedns;
	import udo;
	backend none_yet none;
	probe health { .url = "/health"; .interval = 1s; .window = 3; .threshold = 2; .initial = 2; }
	sub vcl_init {
		new web = activedns.dns_group();
		web.set_host("localhost");
		web.set_port("${s1_port}");
		web.set_probe_template(health);
		new pool = udo.director(random);
		pool.subscribe(web.get_tag());
		new bad = activedns.dns_group();
		bad.set_host("localhost");
		bad.set_port("${s2_port}");
		bad.set_probe_template(health);
		new badpool = udo.director(random);
		badpool.subscribe(bad.get_tag());
	}
	sub vcl_recv {
		if (req.url ~ "^/sick") {
			set req.backend_hint = badpool.backend();
		} else {
			set req.backend_hint = pool.backend();
		}
		return (pass);
	}
} -start

delay 3

client c1 {
	txreq
	rxresp
	expect resp.status == 200
	expect resp.body == "from-s1"
	# the only backend of this pool failed its probe: 503, not the 500
	txreq -url /sick
	rxresp
	expect resp.status == 503
} -run
```

Pitfalls:
- **Empty director at startup.** Resolution is asynchronous: until the first answer arrives the director has no backend and requests get 503. `origin_dns.refresh(wait = true)` forces a lookup and waits for it (*docs*).
- Re-resolution follows the DNS record's TTL by default; `.set_ttl()` with `.set_ttl_rule(force)` imposes your own interval (*docs*). `.subscribe()` works only in `vcl_init`, never mixed with `.add_backend()`.
- Created backends are named like `udo.origin.(sa4:192.0.2.10:80)` (one may carry an IPv4 and an IPv6 address); their `VBE.*` counters come and go with DNS. They use the resolved DNS name as their host header: it is the TLS SNI, and the `Host` sent when `bereq.http.Host` is unset. When the name you resolve differs from the origin's certificate name, pass the right one as the second argument: `origin.subscribe(origin_dns.get_tag(), "www.example.com")`.
- **See it.** `varnishlog -g raw -i ADNS,VCL_Log,Backend_health` shows each resolution (`libadns: Resolved ...`), `udo: Created backend ...` / removals, and probe results. `varnishadm backend.list` lists the created backends and their health. Docs: <https://docs.varnish-software.com/varnish-enterprise/vmods/activedns/>, <https://docs.varnish-software.com/varnish-enterprise/vmods/udo/>. Backends in general: [backends.md](backends.md).

## 2. Self-routing cluster on MSE4: cluster.vcl + mse4

**Problem.** Several Enterprise nodes in front of one origin each fetch the same object, and each persisted MSE4 disk holds the same copies.
**How they interact.** At the VCL level, only through storage sharding. `cluster.vcl` (setup, membership, tracing: [cluster.md](cluster.md)) gives each object a primary node; persisted MSE4 (books, stores, sizing: [mse4.md](mse4.md)) stores whatever a node fetches. Keeping only memory copies on non-primary nodes leaves one disk copy per object in the cluster. Add to your cluster VCL (the block of [cluster.md](cluster.md#storage-sharding-with-mse4), plus a debug header):

```vcl
import mse4;
include "cluster.vcl";
sub vcl_backend_response {
	# fetched from a peer and this node is not the primary: memory only
	if (bereq.backend == cluster.backend() && !cluster.self_is_next(1)) {
		mse4.set_storage(EPHEMERAL);
	}
}

sub vcl_deliver {
	# debug: "book.store" for a disk copy, empty for memory only
	set resp.http.X-Store = mse4.get_location(STORE);
}
```

Proof: two nodes with persisted MSE4, one origin that answers once. `n1` is the primary for `/obj`; the request enters at `n2`.

```vtc
varnishtest "cluster.vcl + MSE4: disk copy on the primary only"

# one rxreq: a second origin fetch would fail the test
server s1 {
	rxreq
	txresp -body "from origin"
} -start

# one persisted MSE4 per node
filewrite ${tmpdir}/n1.conf {env: { books = ( { id = "b1"; filename = "${tmpdir}/n1.book"; size = "16m";
  stores = ( { id = "s1"; filename = "${tmpdir}/n1.store"; size = "64m"; } ); } ); };}
filewrite ${tmpdir}/n2.conf {env: { books = ( { id = "b1"; filename = "${tmpdir}/n2.book"; size = "16m";
  stores = ( { id = "s1"; filename = "${tmpdir}/n2.store"; size = "64m"; } ); } ); };}
shell "mkfs.mse4 -c ${tmpdir}/n1.conf configure"
shell "mkfs.mse4 -c ${tmpdir}/n2.conf configure"

# placeholder VCL so both addresses exist before the cluster VCL names them
varnish v1 -arg "-i n1" -arg "-s mse4,${tmpdir}/n1.conf" -vcl { backend d none; } -start
varnish v2 -arg "-i n2" -arg "-s mse4,${tmpdir}/n2.conf" -vcl { backend d none; } -start

# the same VCL on both nodes
filewrite ${tmpdir}/node.vcl {vcl 4.1;
import mse4;
include "cluster.vcl";
backend origin { .host = "${s1_addr}"; .port = "${s1_port}"; }
backend n1 { .host = "${v1_addr}"; .port = "${v1_port}"; }
backend n2 { .host = "${v2_addr}"; .port = "${v2_port}"; }
sub vcl_init {
	cluster.add_backend(n1);
	cluster.add_backend(n2);
	cluster_opts.set("token", "s3cret");
	cluster_opts.set("trace", "true");
}
sub vcl_recv { set req.backend_hint = origin; }
sub vcl_backend_response {
	if (bereq.backend == cluster.backend() && !cluster.self_is_next(1)) {
		mse4.set_storage(EPHEMERAL);
	}
}
sub vcl_deliver { set resp.http.X-Store = mse4.get_location(STORE); }
}

varnish v1 -cliok "vcl.load cl ${tmpdir}/node.vcl"
varnish v1 -cliok "vcl.use cl"
varnish v2 -cliok "vcl.load cl ${tmpdir}/node.vcl"
varnish v2 -cliok "vcl.use cl"

# n2 asks the primary n1, n1 asks the origin; n2 keeps a memory-only copy
client c1 -connect ${v2_sock} {
	txreq -url "/obj"
	rxresp
	expect resp.body == "from origin"
	expect resp.http.X-Cluster-Trace == "n2->MISS, n1->MISS, origin"
	expect resp.http.X-Store == ""
} -run

# the primary holds the disk copy
client c2 -connect ${v1_sock} {
	txreq -url "/obj"
	rxresp
	expect resp.http.X-Cluster-Trace ~ "^n1->HIT"
	expect resp.http.X-Store == "b1.s1"
} -run
```

Pitfalls:
- Needs persisted MSE4 (`-s mse4,<config>` as the only `-s`). `import mse4` also loads on other storage, but its functions then do nothing and nothing is logged ([mse4.md](mse4.md#vcl-vmod-mse4)); with memory-only MSE4 there is nothing to shard.
- `!cluster.self_is_next(N)` with N > 1 keeps disk copies on N nodes: losing one node then does not send its share of the cache back to the origin.
- Invalidate on every node, twice ([cluster.md](cluster.md#invalidation-do-it-twice)). **See it:** `X-Cluster-Trace` for the route, `mse4.get_location(STORE)` for where the copy lives, `MSE4_BOOK.<book>.g_objects` for how many objects each node persisted ([mse4.md](mse4.md#counters-to-watch)).

## 3. Tag purge endpoint: ykey behind an ACL

**Problem.** One product update must invalidate every page that shows the product (product page, category lists, search results), and only trusted hosts may trigger it.
**How they interact.** The origin names the tags of each response in a header; `ykey.add_header()` attaches them to the object at fetch time. The purge endpoint reads tags from the purge request and `ykey.purge_header()` removes every object carrying one of them, returning the count. The ACL is plain VCL.

```vcl
import ykey;
backend default { .host = "192.0.2.10"; .port = "8080"; }
acl purgers { "127.0.0.1"; "192.0.2.0"/24; }
sub vcl_recv {
	if (req.method == "PURGEKEY") {
		if (client.ip !~ purgers) {
			return (synth(405, "Not allowed"));
		}
		# X-Purge-Key: space-separated tags; X-Purge-Soft: 1 keeps them for grace
		set req.http.X-Purged = ykey.purge_header(req.http.X-Purge-Key, sep = " ",
		    soft = (req.http.X-Purge-Soft == "1"));
		return (synth(200, "Purged " + req.http.X-Purged));
	}
}

sub vcl_backend_response {
	ykey.add_header(beresp.http.Surrogate-Key, sep = " ");
	# tags are internal: do not cache or send them to clients
	unset beresp.http.Surrogate-Key;
}
```

Proof: two objects share `category-a`; purging `product-1` removes only the first, and a client outside the ACL (source address set with the PROXY protocol) purges nothing.

```vtc
varnishtest "ykey: tag from a backend header, purge by key behind an ACL"

server s1 {
	rxreq
	txresp -hdr "Surrogate-Key: product-1 category-a" -body "p1"
	rxreq
	txresp -hdr "Surrogate-Key: product-2 category-a" -body "p2"
	rxreq
	txresp -hdr "Surrogate-Key: product-1 category-a" -body "p1-new"
} -start

# PROXY listener: each client below claims its own source address
varnish v1 -proto PROXY -vcl+backend {
	import ykey;
	acl purgers { "127.0.0.1"; }
	sub vcl_recv {
		if (req.method == "PURGEKEY") {
			if (client.ip !~ purgers) {
				return (synth(405, "Not allowed"));
			}
			set req.http.X-Purged = ykey.purge_header(req.http.X-Purge-Key, " ");
			return (synth(200, "Purged " + req.http.X-Purged));
		}
	}
	sub vcl_backend_response {
		ykey.add_header(beresp.http.Surrogate-Key, " ");
		unset beresp.http.Surrogate-Key;
	}
} -start

client c1 -proxy1 "127.0.0.1:1000 127.0.0.1:80" {
	txreq -url /p1
	rxresp
	expect resp.body == "p1"
	expect resp.http.Surrogate-Key == <undef>
	txreq -url /p2
	rxresp
	expect resp.body == "p2"
} -run

# outside the ACL: refused, nothing purged
client c2 -proxy1 "192.0.2.1:1000 127.0.0.1:80" {
	txreq -req PURGEKEY -hdr "X-Purge-Key: product-1"
	rxresp
	expect resp.status == 405
	txreq -url /p1
	rxresp
	expect resp.body == "p1"
} -run

client c3 -proxy1 "127.0.0.1:1000 127.0.0.1:80" {
	txreq -req PURGEKEY -hdr "X-Purge-Key: product-1"
	rxresp
	expect resp.status == 200
	expect resp.reason == "Purged 1"
	txreq -url /p2
	rxresp
	expect resp.body == "p2"
	expect resp.http.X-Varnish ~ "^[0-9]+ [0-9]+$"
	txreq -url /p1
	rxresp
	expect resp.body == "p1-new"
} -run
```

Pitfalls:
- **Tags are added at fetch time only** (`vcl_backend_response`, `vcl_backend_error`), from `beresp.http.*`. Objects cached before the tagging VCL was loaded carry no tags and are never purged by key.
- **"Purged 0"** means no object carries the tag: check the tagging side first (`YKEY` records below), then the separator, which must match what the origin and the purger send (`" "` here, default `", "`).
- Soft purge (`soft = true`) expires the objects but keeps them for grace and keep, so the next request is served stale while it refreshes.
- In a cluster, send the purge to every node, twice ([cluster.md](cluster.md#invalidation-do-it-twice)). `ykey.purge_expr()` purges on AND/OR combinations of tags; `ykey.namespace()` separates tenants (*docs*).
- **See it.** `varnishlog -g raw -i YKEY` shows `key: ADD product-1` at fetch and `key: PURGE product-1` at purge; `VCL_acl` records show `MATCH` / `NO_MATCH purgers`.
- Ungated alternative with the Cache API: `xkey`. More on invalidation (PURGE, bans, soft purge): [invalidation.md](invalidation.md). Docs: <https://docs.varnish-software.com/varnish-enterprise/vmods/ykey/>.

## 4. Token from a cookie decides pass or hash: jwt + cookieplus

**Problem.** Logged-in users carry a signed JWT in a cookie. Premium users get a personal page (pass); everybody else, anonymous or with a free-tier token, shares one cached copy. Forged or expired tokens get 401.
**How they interact.** Through one string: `cookieplus.get()` extracts the token from the `Cookie` header, the `jwt` reader verifies it and exposes its claims, and the claim decides the cache policy. On the pass branch `cookieplus` also trims the `Cookie` header to the one cookie the backend reads.

```vcl
import jwt;
import cookieplus;
sub vcl_init {
	new reader = jwt.reader();
}

sub vcl_recv {
	if (cookieplus.get("session", "") == "") {
		# anonymous: one shared cached copy
		unset req.http.Cookie;
	} elsif (!reader.parse(cookieplus.get("session", "")) ||
	    !reader.set_key("s3cret") ||
	    !reader.verify("HS256")) {
		# bad signature, expired, or not yet valid
		return (synth(401, "Bad token"));
	} elsif (reader.get_claim_string("tier", "") == "premium") {
		# personal page: pass, backend gets only the cookie it reads
		cookieplus.keep("theme");
		cookieplus.write();
		return (pass);
	} else {
		# any other valid token shares the anonymous copy
		unset req.http.Cookie;
	}
}
```

Proof: tokens signed HS256 with secret `s3cret`, payloads `{"sub":"u1","tier":"premium"}` and `{"sub":"u1","tier":"free"}`. In order: premium (passed, backend sees only `theme`), free (fetched once), anonymous (a hit on the free copy), premium with a broken signature (401).

```vtc
varnishtest "jwt + cookieplus: the token's claim decides pass or hash"

server s1 {
	rxreq
	expect req.http.Cookie == "theme=dark"
	txresp -body "private"
	rxreq
	expect req.http.Cookie == <undef>
	txresp -body "shared"
	rxreq
	txresp -body "forged token reached the backend"
} -start

varnish v1 -vcl+backend {
	import jwt;
	import cookieplus;
	sub vcl_init {
		new reader = jwt.reader();
	}
	sub vcl_recv {
		if (cookieplus.get("session", "") == "") {
			unset req.http.Cookie;
		} elsif (!reader.parse(cookieplus.get("session", "")) ||
		    !reader.set_key("s3cret") ||
		    !reader.verify("HS256")) {
			return (synth(401, "Bad token"));
		} elsif (reader.get_claim_string("tier", "") == "premium") {
			cookieplus.keep("theme");
			cookieplus.write();
			return (pass);
		} else {
			unset req.http.Cookie;
		}
	}
} -start

client c1 {
	txreq -hdr "Cookie: session=eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1MSIsInRpZXIiOiJwcmVtaXVtIn0.gQ9WpzL1JbQTXWJEl_FaJ5kk4FNlp6gFHrgTQa7g5WA; theme=dark; tracker=x"
	rxresp
	expect resp.body == "private"
	txreq -hdr "Cookie: session=eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1MSIsInRpZXIiOiJmcmVlIn0.Li2sWGSkls8qym2VR8LP8nKPbGkSSIW5UvLvuog976Q; other=1"
	rxresp
	expect resp.body == "shared"
	txreq
	rxresp
	expect resp.body == "shared"
	expect resp.http.X-Varnish ~ "^[0-9]+ [0-9]+$"
	txreq -hdr "Cookie: session=eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1MSIsInRpZXIiOiJwcmVtaXVtIn0.gQ9WpzL1JbQTXWJEl_FaJ5kk4FNlp6gFHrgTQa7g5WAx"
	rxresp
	expect resp.status == 401
} -run
```

Pitfalls:
- **Pin the algorithm.** Pass the expected algorithm to `.verify()` as a constant; never feed it from the token's own header (`get_alg()`), or a token claiming `none` skips the signature check. `exp` and `nbf` are checked only when the token has them: a token without `exp` never expires. Issue tokens with `exp`.
- **Strip `Set-Cookie` on the shared branch.** A backend `Set-Cookie` on a shared page makes the built-in VCL mark it uncacheable (hit-for-miss, every request goes to the origin), and forcing a TTL instead would serve one user's cookie to everyone. Add `sub vcl_backend_response { if (!bereq.uncacheable) { unset beresp.http.Set-Cookie; } }`: passed (premium) responses keep theirs (verified).
- The reader holds the token of the current request only: call `.parse()` before any claim getter. `cookieplus.keep()` changes nothing until `cookieplus.write()`. The secret sits in the VCL: keep the file readable by Varnish only, or use an asymmetric algorithm (`RS256`, `ES256`) with a public key or JWKs (`.set_jwk()`) so the VCL holds no secret.
- **See it.** Add `std.log("jwt: " + reader.get_claim_string("tier", "none"))` while debugging and watch `varnishlog -g request -i VCL_Log,ReqHeader -q 'RespStatus == 401'`; the reason in `RespReason` tells which branch refused the request. Docs: <https://docs.varnish-software.com/varnish-enterprise/vmods/jwt/>, <https://docs.varnish-software.com/varnish-enterprise/vmods/cookieplus/>.

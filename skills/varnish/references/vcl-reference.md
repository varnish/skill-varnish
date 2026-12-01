# VCL language reference

Syntax, types, the variables you touch most, the bundled VMODs, and how to validate and load VCL at 9.1.0.
Read this when writing or reviewing VCL and you need the exact syntax, a variable's scope, a VMOD function name, or the commands to compile, load and switch VCL. Flow and `return()` rules live in [vcl-fsm.md](vcl-fsm.md); ready-made recipes in [vcl-cookbook.md](vcl-cookbook.md).

## Contents

- [File skeleton](#file-skeleton)
- [Syntax essentials](#syntax-essentials)
- [Types and literals](#types-and-literals)
- [Strings and regular expressions](#strings-and-regular-expressions)
- [ACLs](#acls)
- [Subroutines, include, unused](#subroutines-include-unused)
- [Variables you use most](#variables-you-use-most)
- [Built-in functions](#built-in-functions)
- [Bundled VMODs](#bundled-vmods)
- [Validate VCL](#validate-vcl)
- [Load and switch VCL at runtime](#load-and-switch-vcl-at-runtime)
- [Labels: several VCLs in one instance](#labels-several-vcls-in-one-instance)
- [Rarely needed](#rarely-needed)

## File skeleton

```vcl
vcl 4.1;                       # mandatory first statement; use 4.1

import std;                    # VMODs before use

backend default {              # at least one backend, or "backend default none;"
    .host = "127.0.0.1";
    .port = "8080";
}

sub vcl_recv {
    # your code runs, then the built-in vcl_recv (unless you return)
}
```

- 9.1.0 accepts `vcl 4.0;` and `vcl 4.1;` only. Always write `4.1`: some variables (`local.socket`, `sess.xid`, `resp.do_esi`) exist only there, and the main file's version caps every include.
- Starter file with every common hook commented: [`../assets/default.vcl`](../assets/default.vcl). Backend and probe syntax: [backends.md](backends.md).

## Syntax essentials

- C-like: braces and `;` required. Comments: `#`, `//`, `/* */`.
- No loops, no user functions with arguments or return values. Branch with `if / else if / else` (`elsif`, `elif`, `elseif` also accepted).
- Operators: `=`, `==`, `!=`, `<`, `>`, `<=`, `>=`, `~`, `!~`, `!`, `&&`, `||`, `+ - * / %`, `+=` (appends to strings), `-=`, `*=`, `/=`. No ternary operator.
- `set X = expr;` / `unset X;` (headers and a few variables). Header names are case-insensitive: `req.http.cookie` = `req.http.Cookie`.
- Boolean context: an unset header is false, a present-but-empty one is true. `if (req.http.X)` tests existence; `req.http.X == ""` cannot tell unset from empty.
- Statuses may be 100-999 in HTTP; VCL also accepts up to 5 digits and sends only the last three, so `synth(10301)` is a private marker you can test with `resp.status == 10301` in `vcl_synth` (set a real status there).
- `Content-Length` and `Transfer-Encoding` are read-only in VCL.

## Types and literals

| Type | Literal / example | Notes |
|---|---|---|
| `STRING` | `"text"`, `{"long"}`, `"""long"""` | See next section |
| `BOOL` | `true`, `false` | |
| `INT` | `42`, `-1` | `/` is integer division |
| `REAL` | `1.5` | 3 decimals in string context |
| `DURATION` | `250ms`, `10s`, `5m`, `2h`, `1d`, `1w`, `1y`, `1.5s` | Prints as seconds (`"1.500"`) in strings |
| `BYTES` | `512B`, `10KB`, `1MB`, `2GB` | |
| `TIME` | `now`, `req.time`, `now + 1h` | RFC 1123 in strings; `now` is fixed within one `vcl_*` call |
| `IP` | `client.ip` | Compare with ACLs or `std.ip()` |
| `BACKEND` | `default`, `dir.backend()` | |
| `REGEX` | right operand of `~` | Must be a literal |
| `HEADER` | `req.http.foo` | |
| `BLOB` | `req.hash`, `:aGVsbG8=:` | Base64 blob literal |

No implicit string-to-number conversion: use `std.integer(s, fallback)`, `std.real()`, `std.duration()`, `std.bytes()`, `std.time()`, `std.ip()`. Always pass `fallback`: without it, bad input fails the request (503).

```vcl-snippet
set beresp.ttl = std.duration(beresp.http.X-TTL + "s", 120s);
set req.http.X-Page = std.integer(req.http.X-Page, 1) + 1;
```

## Strings and regular expressions

- `"..."`: no newlines; backslash is **not** an escape, so `"\.css"` reaches the regex engine intact.
- `{"..."}` and `"""..."""`: long strings, may hold `"` and newlines. Use them for HTML error bodies.
- Concatenate with `+`; INT/DURATION/TIME/IP are converted to strings implicitly. `.lower()` / `.upper()` work on any string expression: `req.http.host.lower()`.
- Regex: PCRE2. `~` matches, `!~` does not. Case-insensitive with `(?i)`. Compiled at load, so a bad regex fails `vcl.load`. The pattern cannot come from a variable (`req.url ~ req.http.X` does not compile).
- `regsub(str, re, sub)` replaces the first match, `regsuball()` every match; `\0` is the whole match, `\1`..`\9` groups.
- Matching limits: `pcre2_match_limit`, `pcre2_depth_limit` ([parameters.md](parameters.md)). Anchor patterns (`^/static/`) and keep them simple.

```vcl-snippet
if (req.url ~ "(?i)\.(png|jpe?g|gif|webp|svg)(\?.*)?$") { unset req.http.Cookie; }
set req.http.host = regsub(req.http.host, ":[0-9]+$", "");
```

## ACLs

```vcl
vcl 4.1;
backend default none;

acl purgers {
    "localhost";
    "192.0.2.0"/24;
    ! "192.0.2.23";          # exclusion
    ("cache.internal");      # parentheses: ignored if it does not resolve
}

sub vcl_recv {
    if (req.method == "PURGE" && client.ip !~ purgers) {
        return (synth(403));
    }
}
```

- Host names resolve **once, at load**. An unresolvable name fails the VCL load (`DNS lookup(...)`), unless it is written in parentheses, `("name")`, which makes it ignorable.
- Flags after the name: `acl x +log { }` logs `VCL_acl` matches; `+table` speeds up compiling very large ACLs; `-pedantic` allows host bits in the mask.
- 9.1: IPv4-mapped IPv6 clients (`::ffff:192.0.2.1`) are converted to IPv4, so write IPv4 entries.
- `client.ip` is the PROXY-protocol client when PROXY is used; `remote.ip` is the TCP peer. See [security.md](security.md#proxy-protocol-and-clientip-trust).

## Subroutines, include, unused

```vcl
vcl 4.1;
backend default none;

sub strip_tracking {
    if (req.url !~ "\?") {
        return;                          # bare return: leave this sub only
    }
    set req.url = regsuball(req.url, "([?&])(utm_[a-z]+|gclid|fbclid)=[^&]*", "\1");
}

sub vcl_recv {
    call strip_tracking;
}

sub old_helper { }
unused old_helper;                       # 9.0+: keep without "Unused sub" error
```

- `vcl_*` names are reserved. Defining the same `vcl_*` sub twice (e.g. across includes) concatenates the bodies in file order, before the built-in.
- `return;` (no action) is legal only in your own subs and the built-in hook subs (`vcl_req_*`, `vcl_beresp_*`, `vcl_refresh_*`); in `vcl_*` subs write `return (action);`. Overriding a hook: [vcl-fsm.md](vcl-fsm.md#built-in-vcl).
- Unused subs, ACLs, backends and probes are compile errors (`vcc_feature` `+err_unref`). Mark keepers with `unused name;`.
- `include "file.vcl";` paths: leading `/` absolute, leading `./` relative to the including file, otherwise searched in `vcl_path` (default `/etc/varnish:/usr/share/varnish/vcl`). `include +glob "./conf.d/*.vcl";` includes every match. Included files need no `vcl` line.
- Since 9.0, `vcl_init` and `vcl_fini` may `call` subs.

## Variables you use most

R = readable, W = writable (and unsettable for headers). Client subs = `vcl_recv` ... `vcl_synth`; backend subs = `vcl_backend_*`.

| Variable | Type | Where | Use |
|---|---|---|---|
| `req.url`, `req.method` | STRING | client, W | Normalise, route |
| `req.http.*` | HEADER | client, W | Cookies, Host, custom flags |
| `req.backend_hint` | BACKEND | client, W | Choose backend/director |
| `req.restarts`, `req.esi_level`, `req.xid` | INT | client, R | Loop guards, ESI depth |
| `req.grace`, `req.max_age` | DURATION | client, W | Cap usable grace / age (`req.ttl` is the older name; prefer `max_age`) |
| `req.hash_always_miss` | BOOL | client, W (set it in `vcl_recv`, before lookup) | Force refetch; see [invalidation.md](invalidation.md) |
| `req.is_hitmiss`, `req.is_hitpass` | BOOL | miss/pass/deliver/synth, R | Why it was not a hit |
| `req0.*` (9.1) | | client, R | Request as originally received, before your edits |
| `req_top.*` | | client, R | Top request of an ESI tree |
| `bereq.url`, `bereq.method`, `bereq.http.*` | | backend + `vcl_pipe`, W | Edit what goes to the origin |
| `bereq.backend` | BACKEND | backend + `vcl_pipe`, W | Override backend late |
| `bereq.retries`, `bereq.is_bgfetch`, `bereq.uncacheable` | | backend, R | Retry guard, grace refresh, pass fetch |
| `bereq.first_byte_timeout`, `bereq.between_bytes_timeout` | DURATION | backend, W | Per-request timeouts |
| `beresp.status`, `beresp.reason`, `beresp.http.*` | | `vcl_backend_response/error`, W | Fix origin headers |
| `beresp.ttl`, `beresp.grace`, `beresp.keep` | DURATION | `vcl_backend_response/error`, W | [caching-policy.md](caching-policy.md) |
| `beresp.uncacheable` | BOOL | backend, W | `true` makes hit-for-miss |
| `beresp.do_esi`, `beresp.do_gzip`, `beresp.do_gunzip`, `beresp.do_stream` | BOOL | `vcl_backend_response`, W | Processing |
| `beresp.storage` | STEVEDORE | `vcl_backend_response`, W | `storage.<name>` (`storage_hint` is gone in 9.0) |
| `beresp.body` | BODY | `vcl_backend_error`, W | Error page |
| `beresp.was_304`, `beresp.backend.name` | | backend, R | Revalidation, which origin answered |
| `obj.hits`, `obj.ttl`, `obj.grace`, `obj.age` | | `vcl_hit`, `vcl_deliver`, R | Debug headers, grace logic |
| `obj.http.*`, `obj.status` | | `vcl_hit`, R | Read-only |
| `obj.uncacheable` | BOOL | `vcl_deliver`, R | Was this a pass/hit-for-miss delivery |
| `resp.status`, `resp.reason`, `resp.http.*` | | `vcl_deliver`, `vcl_synth`, W | Final response |
| `resp.body` | BODY | `vcl_synth`, W | Synthetic body |
| `client.ip`, `client.identity` | | client + backend, R (identity W) | ACLs, sticky routing |
| `server.hostname`, `server.identity` | STRING | everywhere, R | Which node answered |
| `local.ip`, `local.socket`, `local.endpoint` | | client + backend, R | Which listener (`-a name=...`) |
| `remote.ip` | IP | client + backend, R | TCP peer (proxy when PROXY used) |
| `now` | TIME | everywhere, R | |

`req.*` is invisible on the backend side; copy what you need into `bereq.http.*`. Full matrix of every variable and sub: <https://www.varnish.org/docs/reference/vcl-var/>.

## Built-in functions

| Function | Where | Notes |
|---|---|---|
| `regsub(s, re, sub)` / `regsuball(...)` | anywhere | First / all matches |
| `hash_data(s)` | `vcl_hash` | Add to cache key; see [caching-policy.md](caching-policy.md#hashing-vcl_hash) |
| `std.ban(expr)` | anywhere | Replaces deprecated `ban()`; see [invalidation.md](invalidation.md#bans) |

`synthetic()` was removed in 9.1: assign `resp.body` (in `vcl_synth`) or `beresp.body` (in `vcl_backend_error`) instead; `+=` appends.

## Bundled VMODs

Shipped with `varnishd` (in `vmod_path`); `import name;` and go. Packaged extras (xkey, bodyaccess, querystring, ...): [vmods.md](vmods.md).

| VMOD | Purpose | Key functions |
|---|---|---|
| `std` | Standard library | `std.querysort(url)`, `std.healthy(be)`, `std.log(s)`, `std.integer/duration/...(s, fallback)`, `std.ban(expr)`, `std.fileread(path)`, `std.file_exists(path)`, `std.collect(hdr)`, `std.cache_req_body(size)` |
| `directors` | Load balancing | `directors.round_robin()`, `.fallback()`, `.random()`, `.hash()`, `.shard()`; objects created in `vcl_init`. See [backends.md](backends.md) |
| `purge` | Soft/hard purge | `purge.hard()`, `purge.soft(ttl, grace, keep)`; only in `vcl_hit`/`vcl_miss`. See [invalidation.md](invalidation.md) |
| `cookie` | Parse and filter `Cookie` | `cookie.parse(h)`, `cookie.keep("a,b")`, `cookie.filter("a,b")`, `cookie.get(name)`, `cookie.get_string()` |
| `blob` | Binary encodings | `blob.encode(BASE64, blob=...)`, `blob.decode(HEX, encoded=...)`, `blob.equal(a, b)` |
| `h2` | Per-session HTTP/2 controls | `h2.is()`, `h2.rapid_reset(threshold)`, `h2.rapid_reset_limit(n)` |
| `proxy` | PROXY v2 TLVs from a TLS terminator | `proxy.is_ssl()`, `proxy.authority()` (SNI), `proxy.alpn()`, `proxy.ssl_version()` |
| `unix` | Peer credentials on Unix sockets | `unix.uid()`, `unix.user()`, `unix.gid()` |
| `math` (9.0) | `math.h` wrappers | `math.floor(x)`, `math.pow(x, y)`, `math.strfromd("%.2f", x)` |
| `tls` (9.0) | Native TLS session info | `tls.is_tls()`, `tls.version()`, `tls.authority()`, `tls.ja3()`; see [tls-http2.md](tls-http2.md#tls-in-vcl-and-logs) |

`vmod_tls` has no page on varnish.org; its function list is in `vmod_tls.vcc` in the source tree, summarised in [tls-http2.md](tls-http2.md#tls-in-vcl-and-logs). `vtc` and `debug` are for tests only.

Further reading: <https://www.varnish.org/docs/reference/vmod_std/>, <https://www.varnish.org/docs/reference/vmod_cookie/>, <https://www.varnish.org/docs/reference/vmod_math/>

## Validate VCL

Compile without starting anything. Exit 0 = valid; on error the message shows file, line and position.

```sh
varnishd -C -f /etc/varnish/default.vcl > /dev/null 2>&1 && echo OK
varnishd -C -f /etc/varnish/default.vcl 2>&1 | tail -8     # on failure
```

- Use an absolute `-f` path: `varnishd` changes directory and does not find a relative one. Do not add `-n`: `-C` makes its own temporary working directory, and a given one is cleaned out and overwritten.
- `-C` loads VMODs, so they must be installed. Backend and ACL host names are resolved at compile time, so they must resolve on the machine you validate on. VCL using `return (vcl(label))` fails under `-C` because the label does not exist.
- No Varnish installed? Validate with the official container: [docker.md](docker.md).
- To test behaviour, not just syntax, write a VTC: [testing.md](testing.md).
- `varnishd -x builtin` prints the built-in VCL your code is prepended to.

## Load and switch VCL at runtime

Loading never drops cached objects or connections. The cache is shared by all loaded VCLs.

```sh
varnishadm vcl.load v20261126 /etc/varnish/default.vcl   # compile + load (fails safely)
varnishadm vcl.use v20261126                              # atomic switch for new requests
varnishadm vcl.list                                       # active / available / cold, busy counts
varnishadm vcl.discard v20261125                          # free an old one
varnishadm vcl.show -v v20261126                          # source incl. includes and built-in
```

- `varnishreload` wraps load + use + cleanup with timestamped names (packaged systemd units typically call it on `reload`): `varnishreload` (reloads the active VCL's file) or `varnishreload /etc/varnish/new.vcl`.
- Old VCLs stay warm (backends probed) until discarded or cooled (`vcl.state name cold`). Many loaded VCLs mean many probes and memory: keep few with `varnishreload -m 3`.
- `vcl.inline name "<vcl source>"` loads from a string (quote carefully).
- A failing `vcl.load` leaves the active VCL untouched: read the error and fix.

## Labels: several VCLs in one instance

A label is an alias pointing at a loaded VCL. The active VCL can hand a request to a labelled VCL from `vcl_recv` with `return (vcl(label))` (only when `req.restarts == 0`). Typical use: one VCL per site, a small router VCL on top.

```sh
varnishadm vcl.load site_a_1 /etc/varnish/site_a.vcl
varnishadm vcl.label site_a site_a_1       # create/update label
varnishadm vcl.load router_1 /etc/varnish/router.vcl
varnishadm vcl.use router_1
varnishreload -l site_a /etc/varnish/site_a.vcl   # later: reload one site
```

```vcl-snippet
sub vcl_recv {
    if (req.http.host ~ "(^|\.)site-a\.example$") {
        return (vcl(site_a));
    }
}
```

- The label must exist **before** loading the router (it is resolved at compile time).
- A labelled VCL's own backends, ACLs and probes are used; the router's are not.
- You cannot discard a VCL that a label points to, nor a label used by a loaded VCL.
- ESI sub-requests start in the router again, not in the labelled VCL.

Further reading: <https://www.varnish.org/docs/users-guide/vcl-separate/>, <https://www.varnish.org/docs/reference/varnish-cli/>

## Rarely needed

- **`vcc_feature`** parameter: `-err_unref` (allow unused symbols, warn only), `-unsafe_path` (forbid absolute include/import paths), `+allow_inline_c` (inline `C{ }C`; see [security.md](security.md#inline-c-and-vmods)).
- **`import x from "/path/libvmod_x.so";`** loads a VMOD outside `vmod_path`.
- **`req0.*`** (9.1): read-only copy of the request as received; handy for logging the original URL after normalisation.
- **`std.timed_call(sub)`** returns how long a sub took; `std.rfc_ttl()` recomputes `beresp.ttl`/`grace`/`keep` from headers after you edit them.
- **`sess.timeout_idle`**, `sess.send_timeout`: per-session overrides of the matching parameters.
- **`std.rollback(req)`** restores the request as received (the argument is ignored in 9.1).
- **Number formatting**: `math.strfromd("%.1f", x)`; REAL to INT with `std.integer(real=x)`.

Further reading: <https://www.varnish.org/docs/reference/vcl/>, <https://www.varnish.org/docs/users-guide/vcl-syntax/>

# VCL language reference (Varnish Enterprise 6.0)

Syntax, types, the variables you touch most, the VCL files Enterprise ships for `include`, and how to validate and load VCL on 6.0 (checked on 6.0.18r8).
Read this when writing or reviewing VCL for Enterprise and you need the exact 6.0 syntax, a variable's scope, a shipped include, or the commands to compile, load and switch VCL. Flow and `return()` rules live in [vcl-fsm.md](vcl-fsm.md); recipes in [vcl-cookbook.md](vcl-cookbook.md); Enterprise VMODs in [vmod-catalog.md](vmod-catalog.md).

## Contents

- [File skeleton](#file-skeleton)
- [Syntax essentials](#syntax-essentials)
- [Types and literals](#types-and-literals)
- [Strings and regular expressions](#strings-and-regular-expressions)
- [ACLs](#acls)
- [Subroutines and include](#subroutines-and-include)
- [VCL shipped with Enterprise](#vcl-shipped-with-enterprise)
- [Variables you use most](#variables-you-use-most)
- [Built-in functions and std](#built-in-functions-and-std)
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

- 6.0 accepts `vcl 4.0;` and `vcl 4.1;` only (`4.2` is "not supported"). The shipped `/etc/varnish/default.vcl` and the built-in VCL say `4.0`; write `4.1` in your files: `sess.xid`, `local.socket`, `local.endpoint` and `resp.do_esi` exist only there.
- Licensed VMODs (`udo`, `kvstore`, `headerplus`, `mse4`, `nodes`, `activedns`...) only compile when the loaded license includes them; see [Validate VCL](#validate-vcl).
- Starter file: [`../assets/default.vcl`](../assets/default.vcl). Backend, probe and TLS backend syntax: [backends.md](backends.md).

## Syntax essentials

- C-like: braces and `;` required. Comments: `#`, `//`, `/* */`.
- No loops, no user functions with arguments or return values. Branch with `if / else if / else` (`elsif`, `elif`, `elseif` also accepted).
- Operators: `=`, `==`, `!=`, `<`, `>`, `<=`, `>=`, `~`, `!~`, `!`, `&&`, `||`, `+ - * /`. No `%`, no ternary. `+=`, `-=`, `*=`, `/=` work on numbers and durations only (`set req.ttl += 1s;`); to append to a string write `set req.http.X = req.http.X + "more";`.
- `set X = expr;` / `unset X;` (headers and a few variables). Header names are case-insensitive: `req.http.cookie` = `req.http.Cookie`.
- Boolean context: an unset header is false, a present-but-empty one is true. `if (req.http.X)` tests existence; `req.http.X == ""` cannot tell unset from empty.
- Statuses: VCL accepts up to 5 digits and sends only the last three, so `synth(10301)` is a private marker you can test with `resp.status == 10301` in `vcl_synth` (set a real status there).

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
| `BLOB` | `req.hash` | No literal syntax on 6.0; only VMOD arguments (`blob.decode(HEX, encoded="abcd")`) |

No implicit string-to-number conversion: use `std.integer(s, fallback)`, `std.real()`, `std.duration()`, `std.bytes()`, `std.time()`, `std.ip()`. `fallback` is mandatory (`Argument 'fallback' missing`).

```vcl-snippet
set beresp.ttl = std.duration(beresp.http.X-TTL + "s", 120s);
set req.http.X-Page = std.integer(req.http.X-Page, 1) + 1;
```

## Strings and regular expressions

- `"..."`: no newlines; backslash is **not** an escape, so `"\.css"` reaches the regex engine intact.
- `{"..."}` and `"""..."""`: long strings, may hold `"` and newlines. Use them for HTML error bodies.
- Concatenate with `+`; INT/DURATION/TIME/IP are converted to strings implicitly. There is no `.lower()`/`.upper()` method on 6.0: use `std.tolower(req.http.host)` / `std.toupper()`.
- Regex: PCRE (version 1). `~` matches, `!~` does not. Case-insensitive with `(?i)`. Compiled at load, so a bad regex fails `vcl.load`. The pattern cannot come from a variable (`req.url ~ req.http.X` does not compile).
- `regsub(str, re, sub)` replaces the first match, `regsuball()` every match; `\0` is the whole match, `\1`..`\9` groups.
- Matching limits: parameters `pcre_match_limit` (10000) and `pcre_match_limit_recursion` (20) ([parameters.md](parameters.md)). Anchor patterns (`^/static/`) and keep them simple.

```vcl-snippet
if (req.url ~ "(?i)\.(png|jpe?g|gif|webp|svg)(\?.*)?$") { unset req.http.Cookie; }
set req.http.host = std.tolower(regsub(req.http.host, ":[0-9]+$", ""));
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

- Host names resolve **once, at compile time**. A bare name that does not resolve fails the compile (`DNS lookup(x): Name or service not known`); wrap it in parentheses to make it optional.
- No ACL flags on 6.0 (`acl x +log {` is a syntax error). `vmod_aclplus` covers dynamic ACLs: [vmod-catalog.md](vmod-catalog.md).
- `client.ip` is the PROXY-protocol client when PROXY is used; `remote.ip` is the TCP peer. See [security.md](security.md).

## Subroutines and include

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
```

- Names starting with `vcl` are reserved (`The names 'vcl*' are reserved for subroutines`). Defining the same `vcl_*` sub twice (across includes) concatenates the bodies in file order, before the built-in. That is how `cluster.vcl` and `otel.vcl` hook in.
- Unused subs, ACLs, backends and probes only raise a warning (`Unused acl x, defined: ... (That was just a warning)`; `vcc_err_unref` is off); there is no `unused` keyword. Make them errors with `-p vcc_err_unref=on` to catch dead code in CI.
- `include "file.vcl";` paths: leading `/` absolute, otherwise searched in `vcl_path` (default `/etc/varnish:/usr/share/varnish-plus/vcl`). No glob includes (`include +glob` is 9.x). Included files need no `vcl` line.
- `vcl_init` and `vcl_fini` may `call` your own subs.

## VCL shipped with Enterprise

Files in `/usr/share/varnish-plus/vcl/` (on `vcl_path`, so `include "name.vcl";` finds them). Include them **before** your own subs: their `vcl_recv`/`vcl_deliver` code must run first. Never edit them; they are replaced on upgrade.

| Include | What it does | Needs (license / package) |
|---|---|---|
| `cluster.vcl` | Self-routing cluster: each object fetched from origin once per cluster | `udo`, `kvstore`, `headerplus`, `accounting`; see [cluster.md](cluster.md) |
| `cluster_auto_dns.vcl` | `cluster.vcl` with peers from DNS via `VARNISH_CLUSTER_*` env variables | adds `activedns`; see [cluster.md](cluster.md) |
| `otel.vcl` | OpenTelemetry traces and `traceparent` propagation | vmod `otel`; see [otel.md](otel.md) |
| `devicedetect.vcl` | Sets `req.http.X-UA-Device` from User-Agent when you `call devicedetect;` | none |
| `probe-proxy.vcl` | Sends backend health probes through VCL first (routing, caching, collapsing) | `probe_proxy`, `udo`, `kvstore`; see [add-ons.md](add-ons.md) |
| `veribot.vcl`, `datadome_api.vcl` | Crawler verification by reverse DNS (vmod `resolver`); DataDome bot protection | see [add-ons.md](add-ons.md) |
| `aws/*.vcl`, `total-encryption/*.vcl` | AWS request signing / Secrets Manager; encryption of cached objects (vmod `crypto`) | see [add-ons.md](add-ons.md) |

```vcl
vcl 4.1;
include "devicedetect.vcl";

backend default none;

sub vcl_recv {
    call devicedetect;
}
```

The Docker image also puts examples in `/etc/varnish/`: `default.vcl` (template), `hit-miss.vcl` (adds an `x-cache` header) and `verbose_builtin.vcl` (commented built-in).

## Variables you use most

R = readable, W = writable (and unsettable for headers). Client subs = `vcl_recv` ... `vcl_synth`; backend subs = `vcl_backend_fetch/response/error`. Scopes checked by compiling every variable in every sub.

| Variable | Type | Where | Use |
|---|---|---|---|
| `req.url`, `req.method` | STRING | client, W | Normalise, route |
| `req.http.*` | HEADER | client, W | Cookies, Host, custom flags |
| `req.backend_hint` | BACKEND | client, W | Choose backend/director |
| `req.restarts`, `req.esi_level`, `req.xid` | INT | client, R | Loop guards, ESI depth |
| `req.ttl`, `req.grace` | DURATION | client, W | Cap usable age / grace for this lookup; `0s` means no limit |
| `req.hash_always_miss` | BOOL | client, W (set it in `vcl_recv`) | Force a refetch; see [invalidation.md](invalidation.md) |
| `req.is_hitmiss`, `req.is_hitpass` | BOOL | client, R | Why it was not a hit |
| `req_top.*` | | client, R | Top request of an ESI tree |
| `bereq.url`, `bereq.method`, `bereq.http.*` | | backend + `vcl_pipe`, W | Edit what goes to the origin |
| `bereq.backend` | BACKEND | backend + `vcl_pipe`, W | Override backend late |
| `bereq.retries`, `bereq.is_bgfetch`, `bereq.uncacheable` | | backend, R | Retry guard, grace refresh, pass fetch |
| `bereq.first_byte_timeout`, `bereq.between_bytes_timeout`, `bereq.last_byte_timeout` | DURATION | backend, W | Per-fetch timeouts (`last_byte` is Enterprise-only: whole response) |
| `beresp.status`, `beresp.reason`, `beresp.http.*` | | `vcl_backend_response/error`, W | Fix origin headers |
| `beresp.ttl`, `beresp.grace`, `beresp.keep` | DURATION | `vcl_backend_response/error`, W | [caching-policy.md](caching-policy.md) |
| `beresp.uncacheable` | BOOL | `vcl_backend_response/error`, W | `true` makes hit-for-miss |
| `beresp.do_esi`, `beresp.do_gzip`, `beresp.do_gunzip`, `beresp.do_stream` | BOOL | `vcl_backend_response/error`, W | Processing |
| `beresp.storage` | STEVEDORE | `vcl_backend_response/error`, W | Pick a store; with MSE4 prefer `mse4.set_storage()` ([mse4.md](mse4.md)) |
| `beresp.body` | BODY | `vcl_backend_error`, W | Error page |
| `beresp.was_304`, `beresp.backend.name` | | `vcl_backend_response/error`, R | Revalidation, which origin answered |
| `obj.hits`, `obj.ttl`, `obj.grace`, `obj.age` | | `vcl_hit`, `vcl_deliver`, R | Debug headers, grace logic |
| `obj.http.*`, `obj.status` | | `vcl_hit`, R | Read-only |
| `obj.uncacheable` | BOOL | `vcl_deliver`, R | Was this a pass/hit-for-miss delivery |
| `resp.status`, `resp.reason`, `resp.http.*` | | `vcl_deliver`, `vcl_synth`, W | Final response |
| `resp.body` | BODY | `vcl_synth`, W | Synthetic body |
| `client.ip`, `client.identity` | | everywhere, R (identity W in client subs) | ACLs, sticky routing |
| `server.hostname`, `server.identity` | STRING | everywhere, R | Which node answered |
| `local.ip`, `local.socket`, `local.endpoint` | | everywhere, R | Which listener (`-a name=...`; `socket`/`endpoint` need `vcl 4.1`) |
| `remote.ip` | IP | everywhere, R | TCP peer (proxy when PROXY used) |
| `now` | TIME | everywhere, R | |

`req.*` is invisible on the backend side; copy what you need into `bereq.http.*`. Not on 6.0 (9.x only): `req.max_age`, `req0.*`, `sess.send_timeout`. Full list: <https://docs.varnish-software.com/book/vcl/vcl-objects-and-variables/>, open-source 6.0 matrix: <https://varnish-cache.org/docs/6.0/reference/vcl_var.html> (Enterprise-only variables: [Rarely needed](#rarely-needed)).

## Built-in functions and std

| Function | Where | Notes |
|---|---|---|
| `regsub(s, re, sub)` / `regsuball(...)` | anywhere | First / all matches |
| `hash_data(s)` | `vcl_hash` | Add to cache key; see [caching-policy.md](caching-policy.md) |
| `ban(expr)` | anywhere | No import. Needs `feature` bit `vcl_ban` (on by default); with `-vcl_ban` the request fails (`VCL_Error: ban(): Feature flag vcl_ban is off`, 503). See [invalidation.md](invalidation.md) |
| `synthetic(s)` | `vcl_synth`, `vcl_backend_error` | Still accepted; prefer `set resp.body` / `set beresp.body` |

`std` on 6.0 (`import std;` first): `std.tolower/toupper`, `std.querysort(url)`, `std.healthy(be)`, `std.log(s)`, `std.syslog(prio, s)`, `std.integer/real/duration/bytes/time/ip(s, fallback)`, `std.fileread(path)`, `std.file_exists(path)`, `std.collect(hdr)`, `std.cache_req_body(size)`, `std.getenv(name)`, `std.rollback(req|bereq)`, `std.strstr`, `std.fnmatch`, `std.timestamp(label)`. Not on 6.0: `std.ban`, `std.timed_call`, `std.rfc_ttl`. Reference: <https://docs.varnish-software.com/varnish-enterprise/vmods/std/>.

Other VMODs ship in the package (`directors`, `cookie`, `purge`, `xkey`, `blob`, `proxy`, `h2`, `tls`, `unix` and about 50 Enterprise ones; `math` and `debug` do not exist). `cookie` on 6.0 has `filter_except()`, not `keep()`. Pick one with [vmod-catalog.md](vmod-catalog.md).

## Validate VCL

Compile without starting anything. Exit 0 = valid; on error the message shows file, line and position.

```sh
varnishd -C -f /etc/varnish/default.vcl -n /tmp/vcc-check > /dev/null 2>&1 && echo OK
varnishd -C -f /etc/varnish/default.vcl -n /tmp/vcc-check 2>&1 | tail -8   # on failure
```

- Use an absolute `-f` path: `varnishd` changes into the `-n` directory. A throwaway `-n` avoids clashing with a running instance.
- `-C` reads the license like a real start: `-L /path/to/license.lic` or `VARNISH_LICENSE`, by default `/etc/varnish/varnish-enterprise.lic`. A licensed VMOD missing from that license fails with `VMOD udo is not available with the loaded Varnish Enterprise license`; an unreadable explicit path fails with `Unable to process license file`. Validate on a host (or container) with the production license mounted; see [docker.md](docker.md).
- `-C` loads VMODs, so they must be installed (`kv` and `ratelimit` need the `varnish-plus-vmods-extra` package). Backend and ACL host names resolve at compile time, so they must resolve where you validate. VCL using `return (vcl(label))` fails under `-C` (`Not a VCL label`).
- `-C` on 6.0 also prints the generated C code on stderr: send stderr to a file and read the `Message from VCC-compiler` part.
- To test behaviour, not just syntax, write a VTC: [testing.md](testing.md). `varnishd -x builtin` prints the built-in VCL your code is prepended to.

## Load and switch VCL at runtime

Loading never drops cached objects or connections. The cache is shared by all loaded VCLs.

```sh
varnishadm vcl.load v20261126 /etc/varnish/default.vcl   # compile + load (fails safely)
varnishadm vcl.use v20261126                              # atomic switch for new requests
varnishadm vcl.list                                       # active / available / cold, busy counts
varnishadm vcl.discard v20261125                          # free an old one
varnishadm vcl.show -v v20261126                          # source incl. includes and built-in
```

- `varnishreload` wraps load + use + cleanup with timestamped names (`reload_<date>_<time>`): `varnishreload` (reloads the active VCL's file) or `varnishreload /etc/varnish/new.vcl`. Options: `-n` workdir, `-m N` keep at most N old VCLs, `-l label`, `-w secs` warm-up between load and use.
- Old VCLs stay warm (backends probed, VMOD objects alive) until discarded or cooled (`vcl.state name cold`). Keep few with `varnishreload -m 3`; `max_vcl` (100) caps the total.
- `vcl.inline name "<vcl source>"` loads from a string (quote carefully).
- A failing `vcl.load` leaves the active VCL untouched: read the error and fix. Licensed VMODs are checked at load too, so a license that lost a feature shows up here first.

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

- The label must exist **before** loading the router (it is resolved at compile time: `Not a VCL label: 'site_a'`).
- A labelled VCL's own backends, ACLs and probes are used; the router's are not.
- You cannot discard a VCL that a label points to.
- ESI sub-requests run in the labelled VCL their parent ended in; they do not pass through the router again.

Further reading: <https://varnish-cache.org/docs/6.0/users-guide/vcl-separate.html>, <https://varnish-cache.org/docs/6.0/reference/varnish-cli.html>

## Rarely needed

- **Enterprise-only variables**: `req.hash_ignore_busy` and `req.hash_ignore_vary` (W, client), `req.storage` (where a cached request body goes), `beresp.transit_buffer` (cap memory for uncacheable streams, `vcl_backend_response`), `obj.storage`, `obj.can_esi`, `bereq.is_hitmiss`/`bereq.is_hitpass`.
- **`param.<name>`**: read-only view of some parameters (`param.default_ttl`, `param.uncacheable_ttl`, `param.max_restarts`...); the built-in VCL uses `param.uncacheable_ttl`.
- **`import x from "/path/libvmod_x.so";`** loads a VMOD outside `vmod_path`; allowed because `vcc_unsafe_path` is on by default ([security.md](security.md) turns it off).
- **`vcc_allow_inline_c`** (off): inline `C{ }C`. Leave it off.
- **`sess.timeout_idle`** (client subs) and **`resp.send_timeout`** (`vcl_deliver`, `vcl_synth`): per-session / per-response overrides of `timeout_idle` and `send_timeout`.
- **`std.rollback(req)`** restores the request as received; `std.rollback(bereq)` in backend subs.
- **`beresp.storage_hint`** exists only under `vcl 4.0;`; use `beresp.storage`.
- **Blob encodings**: `blob.encode(BASE64, blob=blob.decode(HEX, encoded="abcd"))`; the second positional argument of `blob.decode` is a length, so name `encoded=`.

Further reading: <https://varnish-cache.org/docs/6.0/reference/vcl.html>, <https://docs.varnish-software.com/book/vcl/>

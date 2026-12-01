# VCL state machine: subroutines, return actions, built-in VCL

Which `vcl_*` subroutine runs when, which `return()` actions each accepts on Varnish Enterprise 6.0 (checked on 6.0.18r8), and what the built-in VCL does after your code.
Read this when writing or debugging VCL, when `varnishd` rejects a `return()`, or when a request takes an unexpected path (pass instead of hit, pipe instead of 501, 503 from nowhere).

## Contents

- [The one rule: your code runs first, then the built-in](#the-one-rule-your-code-runs-first-then-the-built-in)
- [Client side](#client-side)
- [Backend side](#backend-side)
- [Return actions](#return-actions)
- [What each action does](#what-each-action-does)
- [Built-in VCL](#built-in-vcl)
- [Restarts vs retries](#restarts-vs-retries)
- [vcl_synth vs vcl_backend_error](#vcl_synth-vs-vcl_backend_error)
- [Common mistakes](#common-mistakes)
- [Seeing the path in varnishlog and VTC](#seeing-the-path-in-varnishlog-and-vtc)
- [Rarely needed](#rarely-needed)

## The one rule: your code runs first, then the built-in

<!-- shared:fsm-one-rule -->

Every `vcl_*` subroutine you write is prepended to the built-in subroutine of the same name. If your code ends with `return(...)`, the built-in code for that step is skipped. If it falls off the end, the built-in code runs and decides.

```vcl
sub vcl_recv {
    if (req.url ~ "^/admin") {
        return (pass);          # built-in vcl_recv skipped for /admin
    }
    unset req.http.Cookie;      # no return: built-in vcl_recv still runs
}
```

<!-- /shared:fsm-one-rule -->

Consequence: `return (hash);` at the end of your `vcl_recv` disables every built-in safety check (Host required, URL sanity, unknown methods, Cookie/Authorization pass). 6.0 has no hook subs (`vcl_req_cookie` and friends are 9.x): the built-in `vcl_recv` is one block, so either change the request before falling through, or copy the whole built-in step (see [Built-in VCL](#built-in-vcl)).

## Client side

One client worker thread runs these steps per request. Boxes are VCL subroutines; lower-case words are `return()` actions.

```
                           request (or restart)
                                  |
                                  v
                            +-----------+   synth ----------------------> vcl_synth
                            | vcl_recv  |   restart (back to vcl_recv)
                            +-----------+   vcl(label) (other VCL's vcl_recv)
                 hash | pass | pipe | purge
                                  v
                            +-----------+   always runs, even for pass/pipe/purge
                            | vcl_hash  |   lookup
                            +-----------+
      pipe <-- recv said pipe    |   recv said pass --> vcl_pass   recv said purge --> vcl_purge
      vcl_pipe                   v                                  (synth | restart)
   (bytes shuffled,        cache lookup
    no more VCL)     .-----------+--------------+------------------+
                     |           |              |                  |
                 hit (fresh   miss, or       hit-for-pass      busy: wait on the
                 or in grace) hit-for-miss   object            waiting list, then
                     v           v              v              re-lookup
               +---------+ +----------+   +----------+
               | vcl_hit | | vcl_miss |   | vcl_pass | <-- pass from vcl_hit / vcl_miss
               +---------+ +----------+   +----------+
     deliver |  miss --^   fetch |           | fetch
             |  (grace object    `-----------+--> BACKEND SIDE (separate thread)
             |   only)                             |
             v                                     v
       +-------------+  <-------------------- object or stream
       | vcl_deliver |  deliver | restart | synth
       +-------------+
             |
             v
      response sent             vcl_synth: deliver | restart  (no vcl_deliver after it)
```

| Sub | Runs when | Typical job |
|---|---|---|
| `vcl_recv` | Request received (and after each restart) | Normalise request, pick backend, decide pass/pipe/purge/synth |
| `vcl_hash` | After every `vcl_recv` that does not fail | Add `hash_data()` inputs (default: URL + Host) |
| `vcl_purge` | After `return(purge)` and the purge itself | Usually nothing; built-in returns `synth(200, "Purged")` |
| `vcl_hit` | Lookup found a fresh object, or a stale one still within grace | `return(pass)` to bypass; `return(miss)` to refresh a grace object synchronously |
| `vcl_miss` | Nothing usable cached, a hit-for-miss object (`req.is_hitmiss`), only a keep-period object (conditional fetch), or `miss` from `vcl_hit` | Rarely needed |
| `vcl_pass` | `return(pass)` from recv/hit/miss, or a hit-for-pass object (`req.is_hitpass`) | Rarely needed |
| `vcl_pipe` | `return(pipe)` from `vcl_recv`, including the built-in's pipe of unknown methods | Set `bereq` headers; after this Varnish only copies bytes both ways |
| `vcl_deliver` | Before sending any response that came from cache or backend | Add/remove response headers |
| `vcl_synth` | `return(synth(...))` from any client sub, or a failure | Build an error page or redirect in `resp.body` |

Notes:

- Not drawn: every client sub except `vcl_hash` and `vcl_synth` can also `return(synth(...))`, most can `return(restart)`, and all can `return(fail)`. Exact list: [Return actions](#return-actions).
- `return(deliver)` in `vcl_hit` on a stale (grace) object serves it and starts a background fetch. `return(miss)` on the same object makes the client wait for a fresh fetch instead.
- Concurrent requests for an object being fetched wait on its waiting list, then get the result as a (streaming) hit. Hit-for-miss and hit-for-pass objects exist to stop that wait for uncacheable content; see [caching-policy.md](caching-policy.md).
- `return(pipe)` is turned into `pass` for HTTP/2 requests and ESI sub-requests (a `VCL_Error` is logged).

## Backend side

Runs in its own worker thread (a "busyobj"), started by `fetch` from `vcl_miss`/`vcl_pass` or by a background fetch from a grace hit. Only `bereq.*`/`beresp.*` are visible; `req.*` is not.

```
             +-------------------+   abandon | fail
             | vcl_backend_fetch |   error(...) -------------------------.
             +-------------------+                                     |
                  fetch |                                              |
                        v                                              |
            connect, send bereq, read response headers                 |
          failed (connect/timeout/bad response) ---------------------->|
                        |  (a 304 to a conditional fetch arrives       |
                        v   here too, with beresp.was_304 true)        |
             +----------------------+  retry (back to vcl_backend_fetch)
             | vcl_backend_response |  error(...) -------------------->|
             +----------------------+  abandon | fail                  |
            deliver | pass(DURATION)                                   v
                    |                                   +-------------------+
                    v                                   | vcl_backend_error |
       body read through fetch filters,                 +-------------------+
       stored, streamed to waiting clients                deliver (synthetic object)
                                                        retry | abandon | fail
```

| Sub | Runs when | Typical job |
|---|---|---|
| `vcl_backend_fetch` | Before the backend request is sent | Edit `bereq` (headers, URL), choose `bereq.backend` |
| `vcl_backend_response` | Response headers received, including a 304 revalidation (`beresp.was_304` true, body taken from the stale object) | Set TTL/grace/keep, cacheability, ESI, gzip, storage |
| `vcl_backend_error` | Fetch failed, `return(error(...))`, or retries exhausted from `vcl_backend_response` | Build a synthetic `beresp`; optionally `return(retry)` |

Notes:

- Before `vcl_backend_fetch`, for non-pass fetches Varnish sets `bereq.method = GET`, protocol HTTP/1.1, `Accept-Encoding: gzip` (with `http_gzip_support`), and adds `If-Modified-Since`/`If-None-Match` from a stale object. To cache POST or other methods you must restore the method yourself and hash it.
- `abandon` and `fail` end the fetch with nothing cached; the waiting client gets a 503 through `vcl_synth` (a background fetch just stops).
- There is no `vcl_backend_refresh` on 6.0. 304 handling is not scriptable beyond reading `beresp.was_304` in `vcl_backend_response`.
- Enterprise adds `bereq.last_byte_timeout` (total time for the whole response, default `last_byte_timeout` 0 = off). TTL rules for `beresp.ttl` before your code runs: [caching-policy.md](caching-policy.md).

Further reading: <https://docs.varnish-software.com/book/vcl/the-finite-state-machine/>, <https://varnish-cache.org/docs/6.0/reference/states.html>

## Return actions

Every legal `return()` per subroutine on 6.0.18r8, verified with `varnishd -C` (every sub against every action). Anything else is a compile error (`Invalid return "x"`). **Bold** = what the built-in VCL returns when you do not.

| Subroutine | Legal actions |
|---|---|
| `vcl_recv` | **`hash`**, `pass`, `pipe`, `purge`, `synth(status[, reason])`, `restart`, `vcl(label)`, `fail` |
| `vcl_hash` | **`lookup`**, `fail` |
| `vcl_purge` | **`synth(200, "Purged")`**, `restart`, `fail` |
| `vcl_hit` | **`deliver`**, `pass`, `miss`, `synth(...)`, `restart`, `fail` |
| `vcl_miss` | **`fetch`**, `pass`, `synth(...)`, `restart`, `fail` |
| `vcl_pass` | **`fetch`**, `synth(...)`, `restart`, `fail` |
| `vcl_pipe` | **`pipe`**, `synth(...)`, `fail` |
| `vcl_deliver` | **`deliver`**, `synth(...)`, `restart`, `fail` |
| `vcl_synth` | **`deliver`**, `restart`, `fail` |
| `vcl_backend_fetch` | **`fetch`**, `error(status[, reason])`, `abandon`, `fail` |
| `vcl_backend_response` | **`deliver`**, `pass(DURATION)`, `error(...)`, `retry`, `abandon`, `fail` |
| `vcl_backend_error` | **`deliver`**, `retry`, `abandon`, `fail` |
| `vcl_init` | **`ok`**, `fail` |
| `vcl_fini` | **`ok`** |

Not legal (common confusion): `fetch` in `vcl_hit`; `synth` in `vcl_synth`; `retry` in `vcl_backend_fetch`; `error` in `vcl_backend_error`; `restart` in `vcl_pipe`; `pass` in `vcl_pass`/`vcl_deliver`. `pass(DURATION)` also compiles in client subs, but the duration only means something in `vcl_backend_response`. Bare `return;` (no action) is legal only in your own subs; in a `vcl_*` sub it is a compile error (`Expected '(' got ';'`).

```sh
# Re-check one action yourself (absolute -f path; varnishd chdirs into -n)
printf 'vcl 4.1;\nbackend default none;\nsub vcl_hit { return (fetch); }\n' > /tmp/t.vcl
varnishd -C -f /tmp/t.vcl -n /tmp/vcc-check 2>&1 >/dev/null | tail -8   # Invalid return "fetch"
```

## What each action does

| Action | Effect |
|---|---|
| `hash` | Continue to lookup (via `vcl_hash`). |
| `lookup` | Look up the hash; route to hit/miss/pass/purge. |
| `pass` | Fetch from backend, never store in the cache. In `vcl_backend_response`, `pass(DURATION)` instead makes a hit-for-pass object for DURATION. |
| `miss` | From `vcl_hit` on a grace (stale) object: fetch now and make this client wait for it, instead of serving stale with a background fetch. On a fresh object there is nothing to refresh: Varnish logs `VCL_Error: vcl_hit{} returns miss without busy object.  Doing pass.` and passes. |
| `pipe` | Hand the connection to the backend; bytes copied both ways, no more VCL, no logging of later requests on that connection. |
| `purge` | Remove the object and its variants, then `vcl_purge`. See [invalidation.md](invalidation.md). |
| `fetch` | Start (or wait for) the backend fetch. |
| `deliver` | Client: send the response. Backend: commit the object (body fetched, stored, streamed). |
| `synth(status, reason)` | Jump to `vcl_synth` with `resp.status`/`resp.reason` preset. |
| `restart` | Back to `vcl_recv` with `req` changes kept, `req.restarts` + 1. |
| `retry` | Back to `vcl_backend_fetch` with `bereq` changes kept, `bereq.retries` + 1. |
| `error(status, reason)` | Jump to `vcl_backend_error` with `beresp.status`/`beresp.reason` preset (default 503). |
| `abandon` | Drop the fetch; client gets 503 via `vcl_synth`. |
| `fail` / `fail("msg")` | Client side: roll back request state, go to `vcl_synth` with 503 `VCL failed`, close the connection after, `MAIN.vcl_fail` + 1. Backend side: like `abandon`. In `vcl_init`: VCL load fails. Message logged as `VCL_Error`. Also what happens on runtime VCL errors (workspace overflow, `ban()` with `feature -vcl_ban`). |
| `vcl(label)` | Switch this request to the VCL labelled `label` and run its `vcl_recv`. Only from the active VCL and only when `req.restarts == 0`; otherwise 503. See [vcl-reference.md](vcl-reference.md#labels-several-vcls-in-one-instance). |
| `ok` | `vcl_init`/`vcl_fini` succeeded. |

## Built-in VCL

Print it from your binary: `varnishd -x builtin` (it starts with `vcl 4.0;`). The Docker image also ships a commented copy as `/etc/varnish/verbose_builtin.vcl`. Unlike 9.x, each step is one block with no hook subs to override.

| Subroutine | Built-in behaviour (only if your code did not return) |
|---|---|
| `vcl_recv` | URL not starting with `/` gives `synth(400)` (except `OPTIONS *` and `CONNECT`). Method `PRI` gives `synth(405)`. HTTP/1.1 without Host (top-level request) gives `synth(400)`. Methods other than GET HEAD PUT POST TRACE OPTIONS DELETE PATCH give **`pipe`** (9.x answers 501). Anything but GET/HEAD gives `pass`. Authorization or Cookie header gives `pass`. A HEAD request loses its `Range` header (`if (req.method != "GET") { unset req.http.Range; }`). Then `hash`. Host is **not** lower-cased. |
| `vcl_hash` | `hash_data(req.url)`, then `req.http.host` (or `server.ip` if no Host); `lookup`. |
| `vcl_purge` | `synth(200, "Purged")`. |
| `vcl_hit`, `vcl_miss`, `vcl_pass` | Nothing; `deliver` / `fetch` / `fetch`. |
| `vcl_pipe` | Nothing; `pipe`. Varnish forces `Connection: close` on the piped request before `vcl_pipe` runs (undo with `unset bereq.http.connection;`). |
| `vcl_deliver` | Adds `Connection: close` for HTTP/1.0 clients without keep-alive; `deliver`. |
| `vcl_synth` | Returns at once if `req.is_reset` (client gone). Adds `Connection: close` for HTTP/1.0 clients without keep-alive, then an HTML "Guru Meditation" page with status, reason and XID; `Content-Type: text/html; charset=utf-8`, `Retry-After: 5`; `deliver`. |
| `vcl_backend_fetch` | Removes the request body for GET; `fetch`. |
| `vcl_backend_response` | HTTP/1.0 with Transfer-Encoding gives `abandon`. A pass fetch (`bereq.uncacheable`) is delivered as is. Otherwise `beresp.ttl <= 0s`, Set-Cookie, Surrogate-Control no-store, (without Surrogate-Control) Cache-Control no-cache/no-store/private, or `Vary: *` make a hit-for-miss object: `ttl = param.uncacheable_ttl` (120s), `uncacheable = true`. Then `deliver`. |
| `vcl_backend_error` | Same HTML page in `beresp.body`; `deliver` (TTL 0, not cached). |
| `vcl_init`, `vcl_fini` | `ok`. |

Most changes need no copy: edit the request and fall through. Unsetting a header before the built-in runs removes its effect:

```vcl
sub vcl_recv {
    if (req.url ~ "^/static/") {
        unset req.http.Cookie;  # built-in no longer sees a Cookie: cacheable
    }
    if (req.method !~ "^(GET|HEAD|PUT|POST|TRACE|OPTIONS|DELETE|PATCH)$") {
        return (synth(501));    # refuse unknown methods instead of piping them
    }
}
```

To drop one built-in decision you cannot undo that way (here: cache some authenticated requests), copy the whole step, change it, and end with the return:

```vcl
sub vcl_recv {
    if ((req.url != "*" || req.method != "OPTIONS") &&
        req.url !~ "^/" && req.method != "CONNECT") {
        return (synth(400));
    }
    if (req.method == "PRI") {
        return (synth(405));
    }
    if (!req.http.host && req.esi_level == 0 && req.proto ~ "^(?i)HTTP/1.1") {
        return (synth(400));
    }
    if (req.method !~ "^(GET|HEAD|PUT|POST|TRACE|OPTIONS|DELETE|PATCH)$") {
        return (pipe);
    }
    if (req.method != "GET" && req.method != "HEAD") {
        return (pass);
    }
    if (req.http.Cookie ||
        (req.http.Authorization && req.url !~ "^/shared-reports/")) {
        return (pass);          # changed: Authorization alone no longer passes here
    }
    if (req.method != "GET") {
        unset req.http.Range;
    }
    return (hash);              # built-in vcl_recv never runs
}
```

Caching authenticated content also needs the Authorization value in the hash, or one user's response serves another; see [caching-policy.md](caching-policy.md).

Further reading: <https://docs.varnish-software.com/book/http/varnish-built-in-vcl-behavior/>

## Restarts vs retries

| | Restart | Retry |
|---|---|---|
| Side | Client (`return(restart)`) | Backend (`return(retry)`) |
| From | `vcl_recv`, `vcl_hit`, `vcl_miss`, `vcl_pass`, `vcl_purge`, `vcl_deliver`, `vcl_synth` | `vcl_backend_response`, `vcl_backend_error` |
| Goes to | `vcl_recv` (full new lookup) | `vcl_backend_fetch` (same busyobj, no new lookup) |
| Counter | `req.restarts` | `bereq.retries` |
| Limit | `max_restarts` (4); exceeded gives a 503 via `vcl_synth` (`VCL_Error: Too many restarts`, `MAIN.vcl_fail` unchanged) | `max_retries` (4); exceeded from `vcl_backend_response` goes to `vcl_backend_error`, from `vcl_backend_error` the fetch fails (client 503) |
| Use for | Try another backend or URL after a bad response, from the client point of view | Transient backend errors, e.g. retry a 503 once on another director member |

```vcl
sub vcl_backend_response {
    if (beresp.status >= 500 && bereq.retries < 1) {
        return (retry);
    }
}
```

Always bound loops with the counter: a restart or retry that repeats unconditionally burns the limit and ends in 503.

## vcl_synth vs vcl_backend_error

<!-- shared:fsm-synth-vs-backend-error -->

| | `vcl_synth` | `vcl_backend_error` |
|---|---|---|
| Side | Client | Backend |
| Reached by | `return(synth(...))`, `fail`, abandoned fetch, too many restarts | Fetch failure (connect, timeout, bad response), `return(error(...))`, too many retries from `vcl_backend_response` |
| Variables | `resp.*`, `req.*` | `beresp.*`, `bereq.*` |
| Body | `set resp.body = "...";` | `set beresp.body = "...";` |
| Then | Sent directly; **`vcl_deliver` is not called** | Becomes an object that goes through `vcl_deliver` |
| Cached | Never | Only if you set `beresp.ttl > 0s`; set `beresp.uncacheable = true` when unsure |

<!-- /shared:fsm-synth-vs-backend-error -->

6.0 also accepts the older `synthetic("...")` in both subs; prefer the body variables, as the built-in VCL does. To brand every error page, edit both subs. Backend failure pages and outage handling: [backends.md](backends.md).

## Common mistakes

| Mistake | Fix |
|---|---|
| `return (hash);` at the end of `vcl_recv` | Fall through instead, or you lose Host/URL/method checks and the Cookie/Authorization pass. If you must, copy the whole built-in step as above. |
| `sub vcl_req_cookie { ... }` or `call vcl_builtin_recv;` copied from 9.x | Compile error (`The names 'vcl*' are reserved`, `Undefined sub`): 6.0 has no hook subs. Unset the header before falling through, or copy the step. |
| `return (fetch);` in `vcl_hit` (pre-5.0 idiom) | Compile error. Use `return (pass);`, `return (miss);` for grace objects, or `set req.hash_always_miss = true;` in `vcl_recv` to replace a fresh object. |
| `set req.ttl = 0s;` to force a refetch (the 9.x `req.max_age = 0s` trick) | No effect on 6.0: a zero or negative `req.ttl` means "no limit". Use `req.hash_always_miss`. |
| Unknown or WebDAV methods reach the origin as pipes | The 6.0 built-in pipes them (`MAIN.s_pipe` rises). Refuse them with `synth(501)` before falling through, as above. |
| `return (synth(...));` in `vcl_synth` | Compile error. Set `resp.status`/`resp.body` and `return (deliver);`. |
| `return (retry);` in `vcl_backend_fetch` | Compile error. Retry from `vcl_backend_response`/`vcl_backend_error`. |
| Expecting `vcl_deliver` headers on synth responses | Set them in `vcl_synth` too. |
| `set beresp.ttl = 0s; return (deliver);` to "not cache" | Leaves no hit-for-miss marker, so concurrent requests queue behind each fetch. Use `set beresp.uncacheable = true; set beresp.ttl = 120s;` (hit-for-miss), or `return (pass(120s));`. See [caching-policy.md](caching-policy.md). |
| Using `req.*` in backend subs | Not available; copy data into `bereq.http.*` in `vcl_recv`/`vcl_miss`/`vcl_pass` (or read `bereq`). |
| `return (pipe);` for WebSockets on HTTP/2 or ESI | Becomes pass. Pipe only HTTP/1 `Upgrade` requests. |
| Caching `vcl_backend_error` pages by accident | Leave `beresp.ttl` at 0, or set `beresp.uncacheable = true`. |
| Unbounded `restart`/`retry` | Guard with `req.restarts`/`bereq.retries`. |

## Seeing the path in varnishlog and VTC

```sh
varnishlog -g request -i VCL_call,VCL_return,VCL_Error,ReqURL,RespStatus,BerespStatus -q 'ReqURL eq "/path"'
```

`VCL_call`/`VCL_return` pairs (`RECV hash`, `HASH lookup`, `MISS fetch`, `BACKEND_RESPONSE deliver`, `DELIVER deliver`) are the path; `VCL_Error` shows silent rewrites (pipe turned into pass, `miss` turned into pass). `X-Varnish` in the response carries one XID on miss/pass and two (`<this request> <request that stored the object>`) on a hit.

[`../assets/fsm-tour.vtc`](../assets/fsm-tour.vtc) walks miss, hit, pass (Cookie), hit-for-miss (Set-Cookie), synth and the built-in pipe of an unknown method, asserting `X-Varnish` and counters (note `cache_miss` also counts hit-for-miss). Run it with `varnishtest -v ../assets/fsm-tour.vtc`; more on VTC in [testing.md](testing.md).

## Rarely needed

- **`vcl_init` / `vcl_fini`**: run at VCL load/discard; create VMOD objects (directors, `udo`, `kv` from `varnish-plus-vmods-extra`) in `vcl_init`. `return (fail);` there aborts `vcl.load`. They may `call` your own subs.
- **`vcl_connect`**: Enterprise-only, handles `CONNECT` tunnelling (`return (connect)`); compiling it needs `-p experimental=+vcl_connect`. `vcl_vha_internal` belongs to VHA: never write it.
- **Housekeeping states** without VCL: `transport`, `restart`, `lookup`, `fetch`, `vclfail`, `transmit` in the client FSM; `mkbereq`, `startfetch`, `retry`, `condfetch`, `fetch`, `fetchbody`, `error`, `fail`, `done` in the fetch FSM. They appear in panics and `varnishscoreboard`, not in VCL.
- **`req.is_hitmiss` / `req.is_hitpass`**: readable in every client sub on 6.0; tell whether a hit-for-miss/hit-for-pass object sent you to `vcl_miss`/`vcl_pass`.
- **`return (vcl(label))`** for multi-tenant VCL routing needs `vcl.label` set first; see [vcl-reference.md](vcl-reference.md#labels-several-vcls-in-one-instance).
- **Background fetch**: `bereq.is_bgfetch` is true in backend subs when a grace hit triggered the fetch; failures there never reach a client.
- **ESI sub-requests** run the full client side per include with `req.esi_level > 0`; see [vcl-cookbook.md](vcl-cookbook.md).

Further reading: <https://varnish-cache.org/docs/6.0/reference/vcl.html> (open-source 6.0; Enterprise adds variables and VMODs, see [vcl-reference.md](vcl-reference.md))

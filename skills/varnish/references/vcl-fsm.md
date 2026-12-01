# VCL state machine: subroutines, return actions, built-in VCL

Which `vcl_*` subroutine runs when, which `return()` actions each accepts at 9.1.0, and what the built-in VCL does after your code.
Read this when writing or debugging VCL, when `varnishd` rejects a `return()`, or when a request takes an unexpected path (pass instead of hit, 503 from nowhere).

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

Consequence: `return (hash);` at the end of your `vcl_recv` disables the built-in safety checks (Host required, URL sanity, unknown methods, Cookie/Authorization pass). Prefer falling through, or override only the hook you disagree with (see [Built-in VCL](#built-in-vcl)).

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
            deliver |      fetch |           | fetch
                    |            `-----------+--> BACKEND SIDE (separate thread)
                    |                                  |
                    v                                  v
               +-------------+  <----------------- object or stream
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
| `vcl_hit` | Lookup found a fresh object, or a stale one still within grace | Rarely needed; `return(pass)` to bypass |
| `vcl_miss` | Nothing usable cached, a hit-for-miss object (`req.is_hitmiss`), or only a keep-period object (used for a conditional 304 fetch) | Rarely needed |
| `vcl_pass` | `return(pass)` from recv/hit/miss, or a hit-for-pass object (`req.is_hitpass`) | Rarely needed |
| `vcl_pipe` | `return(pipe)` from `vcl_recv` | Set `bereq` headers; after this Varnish only copies bytes both ways |
| `vcl_deliver` | Before sending any response that came from cache or backend | Add/remove response headers |
| `vcl_synth` | `return(synth(...))` from any client sub, or a failure | Build an error page or redirect in `resp.body` |

Notes:

- Not drawn: every client sub except `vcl_hash` and `vcl_synth` can also `return(synth(...))`, most can `return(restart)`, and all can `return(fail)`. Exact list: [Return actions](#return-actions).
- `return(deliver)` in `vcl_hit` on a stale (grace) object serves it and starts a background fetch.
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
                        |                                              |
              304 to a conditional fetch?                              |
             yes v                    no |                             |
   +---------------------+               |                             |
   | vcl_backend_refresh |  error(...) / retry / abandon / fail        |
   +---------------------+               |                             |
   merge | obj_stale | beresp            |                             |
             `------------+--------------'                             |
                          v                                            |
             +----------------------+  retry (back to vcl_backend_fetch)
             | vcl_backend_response |  error(...) -------------------->|
             +----------------------+  abandon | fail                  |
            deliver | pass(DURATION)                                   v
                    |                                   +-------------------+
                    v                                   | vcl_backend_error |
       body read through fetch filters,                 +-------------------+
       stored (or Transient), streamed to waiting clients  deliver (synthetic object)
                                                        retry | abandon | fail
```

| Sub | Runs when | Typical job |
|---|---|---|
| `vcl_backend_fetch` | Before the backend request is sent | Edit `bereq` (headers, URL), choose `bereq.backend` |
| `vcl_backend_refresh` | Backend answered 304 to a conditional request (stale object in keep) | Choose how headers are merged; body is always the stale object's |
| `vcl_backend_response` | Response headers received (also after `vcl_backend_refresh`, with `beresp.was_304` true) | Set TTL/grace/keep, cacheability, ESI, gzip, storage |
| `vcl_backend_error` | Fetch failed, `return(error(...))`, or retries exhausted from `vcl_backend_response` | Build a synthetic `beresp`; optionally `return(retry)` |

Notes:

- Before `vcl_backend_fetch`, for non-pass fetches Varnish sets `bereq.method = GET`, protocol HTTP/1.1, `Accept-Encoding: gzip` (with `http_gzip_support`), and adds `If-Modified-Since`/`If-None-Match` from a stale object. To cache POST or other methods you must restore the method yourself and hash it.
- `abandon` and `fail` end the fetch with nothing cached; the waiting client gets a 503 through `vcl_synth` (a background fetch just stops).
- TTL rules for `beresp.ttl` before your code runs: [caching-policy.md](caching-policy.md).

Further reading: <https://www.varnish.org/docs/reference/states/>, <https://www.varnish.org/docs/reference/vcl-step/>

## Return actions

Every legal `return()` per subroutine at 9.1.0, verified with `varnishd -C`. Anything else is a compile error (`Invalid return "x"`). **Bold** = what the built-in VCL returns when you do not.

| Subroutine | Legal actions |
|---|---|
| `vcl_recv` | **`hash`**, `pass`, `pipe`, `purge`, `synth(status[, reason])`, `restart`, `vcl(label)`, `fail` |
| `vcl_hash` | **`lookup`**, `fail` |
| `vcl_purge` | **`synth(200, "Purged")`**, `restart`, `fail` |
| `vcl_hit` | **`deliver`**, `pass`, `synth(...)`, `restart`, `fail` |
| `vcl_miss` | **`fetch`**, `pass`, `synth(...)`, `restart`, `fail` |
| `vcl_pass` | **`fetch`**, `synth(...)`, `restart`, `fail` |
| `vcl_pipe` | **`pipe`**, `synth(...)`, `fail` |
| `vcl_deliver` | **`deliver`**, `synth(...)`, `restart`, `fail` |
| `vcl_synth` | **`deliver`**, `restart`, `fail` |
| `vcl_backend_fetch` | **`fetch`**, `error(status[, reason])`, `abandon`, `fail` |
| `vcl_backend_refresh` | **`merge`**, `obj_stale`, `beresp`, `error(...)`, `retry`, `abandon`, `fail` |
| `vcl_backend_response` | **`deliver`**, `pass(DURATION)`, `error(...)`, `retry`, `abandon`, `fail` |
| `vcl_backend_error` | **`deliver`**, `retry`, `abandon`, `fail` |
| `vcl_init` | **`ok`**, `fail` |
| `vcl_fini` | **`ok`** |

Not legal (common confusion): `fetch` or `miss` in `vcl_hit`; `synth` in `vcl_synth`; `retry` in `vcl_backend_fetch`; `error` in `vcl_backend_error`; `restart` in `vcl_pipe`; `pass` in `vcl_pass`/`vcl_deliver`. Bare `return;` (no action) is legal only in custom subs and the built-in hook subs (`vcl_req_*`, `vcl_beresp_*`, `vcl_refresh_*`); in a `vcl_*` sub it is a compile error (`Expected '(' got ';'`).

```sh
# Re-check one action yourself (absolute -f path: varnishd changes directory)
printf 'vcl 4.1;\nbackend default none;\nsub vcl_hit { return (fetch); }\n' > /tmp/t.vcl
varnishd -C -f /tmp/t.vcl 2>&1 >/dev/null | tail -8      # Invalid return "fetch"
```

## What each action does

| Action | Effect |
|---|---|
| `hash` | Continue to lookup (via `vcl_hash`). |
| `lookup` | Look up the hash; route to hit/miss/pass/purge. |
| `pass` | Fetch from backend, never store (object goes to Transient). In `vcl_backend_response`, `pass(DURATION)` instead makes a hit-for-pass object for DURATION; a duration given in client subs is ignored. |
| `pipe` | Hand the connection to the backend; bytes copied both ways, no more VCL, no logging of later requests on that connection. |
| `purge` | Remove the object and its variants, then `vcl_purge`. See [invalidation.md](invalidation.md). |
| `fetch` | Start (or wait for) the backend fetch. |
| `deliver` | Client: send the response. Backend: commit the object (body fetched, stored, streamed). |
| `synth(status, reason)` | Jump to `vcl_synth` with `resp.status`/`resp.reason` preset. |
| `restart` | Back to `vcl_recv` with `req` changes kept, `req.restarts` + 1. |
| `retry` | Back to `vcl_backend_fetch` with `bereq` changes kept, `bereq.retries` + 1. |
| `error(status, reason)` | Jump to `vcl_backend_error` with `beresp.status`/`beresp.reason` preset (default 503). |
| `abandon` | Drop the fetch; client gets 503 via `vcl_synth`. |
| `fail` / `fail("msg")` | Client side: roll back request state, go to `vcl_synth` with 503, close the connection after. In `vcl_synth`: minimal 500. Backend side: like `abandon`. In `vcl_init`: VCL load fails. Message logged as `VCL_Error`. Also what happens on runtime VCL errors (workspace overflow, bad regex input). |
| `vcl(label)` | Switch this request to the VCL labelled `label` and run its `vcl_recv`. Only from the active VCL and only when `req.restarts == 0`; otherwise 503. See [vcl-reference.md](vcl-reference.md). |
| `merge` / `obj_stale` / `beresp` | 304 handling: RFC header merge / keep stale headers / use the 304's headers (length, encoding, ETag, Last-Modified taken from stale). |
| `ok` | `vcl_init`/`vcl_fini` succeeded. |

## Built-in VCL

Print it from your binary: `varnishd -x builtin`. Each `vcl_X` is `call vcl_builtin_X; return (<default>);`, and the larger ones are split into small hook subs you can override individually.

| Subroutine | Built-in behaviour (only if your code did not return) |
|---|---|
| `vcl_recv` | `vcl_req_url`: URL not starting with `/` gives `synth(400)` (except `OPTIONS *` and `CONNECT`). `vcl_req_host`: lower-cases Host; HTTP/1.1 without Host gives `synth(400)`. `vcl_req_method`: methods other than GET HEAD PUT POST TRACE OPTIONS DELETE PATCH QUERY give `synth(501)` and close; anything but GET/HEAD gives `pass`. `vcl_req_authorization`: Authorization header gives `pass`. `vcl_req_cookie`: Cookie header gives `pass`. `vcl_req_range`: drops Range on non-GET. Then `hash`. |
| `vcl_hash` | `hash_data(req.url)`, then `req.http.host` (or `server.ip` if no Host); `lookup`. |
| `vcl_purge` | `synth(200, "Purged")`. |
| `vcl_hit`, `vcl_miss`, `vcl_pass` | Nothing; `deliver` / `fetch` / `fetch`. |
| `vcl_pipe` | Nothing; `pipe`. Varnish forces `Connection: close` on the piped request (undo with `unset bereq.http.connection;`). |
| `vcl_deliver` | Nothing; `deliver`. |
| `vcl_synth` | HTML "Guru Meditation" page with status, reason and XID; `Content-Type: text/html; charset=utf-8`, `Retry-After: 5`; `deliver`. |
| `vcl_backend_fetch` | Removes the request body for GET; `fetch`. |
| `vcl_backend_refresh` | `vcl_refresh_valid`, `vcl_refresh_conditions`, `vcl_refresh_status`: `error(503)` if the stale object is invalid, the request was not conditional, or the stale status is not 200; else `merge`. |
| `vcl_backend_response` | `vcl_beresp_http10`: HTTP/1.0 with Transfer-Encoding gives `abandon`. `vcl_beresp_range`: drops Content-Range unless 206/416. If not already uncacheable: `vcl_beresp_stale` (`beresp.ttl <= 0s`), `vcl_beresp_cookie` (Set-Cookie), `vcl_beresp_control` (Surrogate-Control no-store, or without Surrogate-Control a Cache-Control no-cache/no-store/private), `vcl_beresp_vary` (`Vary: *`) each call `vcl_beresp_hitmiss`: `ttl = uncacheable_ttl` (2m), `uncacheable = true`, `deliver` (a hit-for-miss object). Then `deliver`. |
| `vcl_backend_error` | Same HTML page in `beresp.body`; `deliver` (TTL 0, not cached). |
| `vcl_init`, `vcl_fini` | `ok`. |

Override one hook instead of re-implementing the step. Example: allow caching despite cookies on static paths, keep every other built-in check.

```vcl
sub vcl_req_cookie {
    if (req.url ~ "^/static/") {
        unset req.http.Cookie;
        return;                 # leave the hook; built-in vcl_recv continues
    }
}
```

`return;` inside a hook sub leaves only that hook. Your hook body runs first and the built-in body of the same hook runs after it, unless yours ends with `return;` or a `return (action)`. Never call `vcl_builtin_*` from your own `vcl_builtin_*` (recursion error).

Further reading: <https://www.varnish.org/docs/users-guide/vcl-built-in-code/>

## Restarts vs retries

| | Restart | Retry |
|---|---|---|
| Side | Client (`return(restart)`) | Backend (`return(retry)`) |
| From | `vcl_recv`, `vcl_hit`, `vcl_miss`, `vcl_pass`, `vcl_purge`, `vcl_deliver`, `vcl_synth` | `vcl_backend_response`, `vcl_backend_refresh`, `vcl_backend_error` |
| Goes to | `vcl_recv` (full new lookup) | `vcl_backend_fetch` (same busyobj, no new lookup) |
| Counter | `req.restarts` | `bereq.retries` |
| Limit | `max_restarts` (4); exceeded gives a 503 via `vcl_synth` (`VCL_Error: Too many restarts`) | `max_retries` (4); exceeded from response/refresh goes to `vcl_backend_error`, from `vcl_backend_error` the fetch fails (client 503) |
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

`synthetic()` no longer exists at 9.1; assign the body variable. To brand every error page, edit both subs. Backend failure pages and outage handling: [backends.md](backends.md).

## Common mistakes

| Mistake | Fix |
|---|---|
| `return (hash);` at the end of `vcl_recv` | Fall through instead, or you lose Host/URL/method checks and the Cookie/Authorization pass. |
| `return (fetch);` in `vcl_hit` (pre-5.0 idiom) | Compile error at 9.x. Use `return (pass);`, or `set req.max_age = 0s;` in `vcl_recv` to force a fresh fetch with coalescing. |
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
varnishlog -g request -i VCL_call,VCL_return,ReqURL,RespStatus,BerespStatus -q 'ReqURL eq "/path"'
```

`VCL_call`/`VCL_return` pairs (`RECV hash`, `HASH lookup`, `MISS fetch`, `BACKEND_RESPONSE deliver`, `DELIVER deliver`) are the path. `X-Varnish` in the response carries one XID on miss/pass and two (`<this request> <request that stored the object>`) on a hit.

[`../assets/fsm-tour.vtc`](../assets/fsm-tour.vtc) walks miss, hit, pass (Cookie), hit-for-miss (Set-Cookie) and synth, asserting `X-Varnish` and counters (note `cache_miss` also counts hit-for-miss). Run it with `varnishtest -v ../assets/fsm-tour.vtc`; more on VTC in [testing.md](testing.md).

## Rarely needed

- **`vcl_init` / `vcl_fini`**: run at VCL load/discard; create VMOD objects (directors) in `vcl_init`. `return (fail);` there aborts `vcl.load`. Since 9.0 they may `call` other subs.
- **Housekeeping states** without VCL: `transport`, `restart`, `lookup`, `fetch`, `vclfail`, `finish` in the client FSM; `mkbereq`, `startfetch`, `retry`, `fetch`, `fetchbody`, `fetchend`, `condfetch`, `error`, `fail`, `done` in the fetch FSM. They appear in panics and debug logs, not in VCL.
- **`req.is_hitmiss` / `req.is_hitpass`**: tell, in `vcl_miss`/`vcl_pass`, whether a hit-for-miss/hit-for-pass object sent you there.
- **`return (vcl(label))`** for multi-tenant VCL routing needs `vcl.label` set first; see [vcl-reference.md](vcl-reference.md).
- **Background fetch**: `bereq.is_bgfetch` is true in backend subs when a grace hit triggered the fetch; failures there never reach a client.
- **ESI sub-requests** run the full client side per include with `req.esi_level > 0`; see [vcl-cookbook.md](vcl-cookbook.md).

Further reading: <https://www.varnish.org/docs/reference/vcl/>, <https://www.varnish.org/docs/reference/vcl-var/>

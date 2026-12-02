# Troubleshooting Varnish: symptom → proof → cause → fix

Symptom-driven runbook for a running Varnish Cache 9 instance: which counter or log record proves the problem, what causes it, what to change.
Read this when a user reports 503s or Guru Meditation pages, "Varnish is slow", a low hit rate, a child that keeps restarting, memory growth, or a tool that cannot reach varnishd. On a live incident, collect a [varnishgather](varnishgather.md#collect-one) before you restart or change anything: it is the evidence. For an offline diagnostic archive, use [varnishgather.md](varnishgather.md) instead.

## Contents
- [Rules before you touch anything](#rules-before-you-touch-anything)
- [60-second triage](#60-second-triage)
- [503 and "Backend fetch failed"](#503-and-backend-fetch-failed)
- [Guru Meditation pages and other synthetic errors](#guru-meditation-pages-and-other-synthetic-errors)
- [Panics and child restarts](#panics-and-child-restarts)
- [Low hit rate](#low-hit-rate)
- [LRU nuking and full storage](#lru-nuking-and-full-storage)
- [Thread starvation: queued and dropped sessions](#thread-starvation-queued-and-dropped-sessions)
- [Workspace overflow](#workspace-overflow)
- [Slow responses](#slow-responses)
- [Memory growth beyond -s](#memory-growth-beyond--s)
- [VCL compile and load errors](#vcl-compile-and-load-errors)
- [Log overruns and missing log lines](#log-overruns-and-missing-log-lines)
- [varnishadm, varnishstat or varnishlog cannot connect](#varnishadm-varnishstat-or-varnishlog-cannot-connect)
- [Rarely needed](#rarely-needed)

## Rules before you touch anything

1. **No proof, no tuning.** Every fix below starts from a counter or a log record. If neither shows the problem, do not change a parameter.
2. **Fix the cause before raising a limit.** A slow backend holds threads; huge cookies overflow workspaces. Raising `thread_pool_max` or `workspace_client` first hides the cause and costs memory.
3. **Counters are totals since the child started** (`MAIN.uptime`). The rate column of `varnishstat -1` is a lifetime average. Compare two samples, or use [otel.md](otel.md) for current rates and alerts.
4. **One change at a time.** `varnishadm param.set` is live but lost at restart; persist it with `-p name=value` in the service unit ([parameters.md](parameters.md)). Confirm with `varnishadm param.show changed`.
5. **Same `-n` everywhere.** If varnishd runs with `-n <workdir>`, every tool below needs the same `-n`. In Docker, run them with `docker exec` ([docker.md](docker.md#logs-stats-and-cli-in-a-running-container)).

## 60-second triage

Run these in order and keep the output. Each line maps to a section below.

```sh
varnishadm status                       # "Child in state running"? If it fails: see "cannot connect"
varnishadm panic.show                   # last panic, or "Child has not panicked or panic has been cleared"
varnishstat -1 -f MGT.uptime -f MAIN.uptime -f MGT.child_start -f MGT.child_panic -f MGT.child_died \
  -f MAIN.client_req -f MAIN.cache_hit -f MAIN.cache_miss -f MAIN.s_pass \
  -f MAIN.fetch_failed -f MAIN.backend_fail -f MAIN.backend_unhealthy -f MAIN.backend_busy \
  -f MAIN.threads -f MAIN.threads_limited -f MAIN.threads_failed -f MAIN.sess_queued \
  -f MAIN.sess_dropped -f MAIN.req_dropped -f MAIN.ws_client_overflow -f MAIN.ws_backend_overflow \
  -f MAIN.vcl_fail -f MAIN.n_lru_nuked -f MAIN.n_lru_limited -f 'SMA.*.g_bytes' -f 'SMA.*.g_space'
varnishadm backend.list                 # Health column: healthy / sick
varnishlog -d -g request -q 'RespStatus >= 500' \
  -i ReqURL,RespStatus,FetchError,Error,VCL_Error,LostHeader,VCL_call   # failures still in memory
varnishadm param.show changed           # what someone already tuned
```

| Triage result | Go to |
|---|---|
| `MAIN.uptime` much lower than `MGT.uptime`, `MGT.child_start` > 1, `child_panic`/`child_died` > 0 | [Panics and child restarts](#panics-and-child-restarts) |
| `fetch_failed`, `backend_fail`, `backend_unhealthy`, `backend_busy` rising; `sick` backends | [503 and "Backend fetch failed"](#503-and-backend-fetch-failed) |
| `sess_dropped`/`req_dropped` > 0, `threads_limited`/`sess_queued` rising, `threads_failed` > 0 | [Thread starvation](#thread-starvation-queued-and-dropped-sessions) |
| `ws_*_overflow` > 0, `LostHeader` or `out of workspace` in the log | [Workspace overflow](#workspace-overflow): count the header lines first |
| `n_lru_limited` > 0, `n_lru_nuked` rising, `g_space` near 0 | [LRU nuking and full storage](#lru-nuking-and-full-storage) |
| `cache_hit / (cache_hit + cache_miss)` low, or `s_pass` large | [Low hit rate](#low-hit-rate) |
| `-d` returned nothing | Start a live `varnishlog` (same query, no `-d`), then reproduce |

`varnishlog -d` only reaches back as far as the shared-memory ring (seconds on a busy server). For anything intermittent, start a filtered live reader first, or write to a file with `-w` ([logging.md](logging.md#capture-and-replay-binary-logs)). Query syntax and more filters: [logging.md](logging.md#query-cookbook).

## 503 and "Backend fetch failed"

Proof: client side `RespStatus 503`; on the backend transaction, a `FetchError` record followed by `BerespStatus 503` and `VCL_call BACKEND_ERROR`. Counter: `MAIN.fetch_failed`.

```sh
varnishlog -g request -q 'RespStatus == 503' -i ReqURL,RespStatus,FetchError,BerespStatus,VCL_call
varnishlog -b -q FetchError -i BereqURL,FetchError          # reasons only, backend side
varnishadm backend.list -p                                   # health plus probe detail
varnishstat -1 -f 'VBE.*.fail*' -f 'VBE.*.helddown' -f 'VBE.*.busy' -f 'VBE.*.unhealthy'
```

Reproduced on 9.1.0 with a backend on a closed port:

```text
**  << BeReq    >> 3
--  FetchError     backend dead: fail errno 111 (Connection refused)
--  BerespStatus   503
--  VCL_call       BACKEND_ERROR
```

FetchError text (from the 9.1.0 source) → cause → fix:

| `FetchError` | Proof counter (if any) | Cause | Fix |
|---|---|---|---|
| `backend <name>: fail errno 111 (Connection refused)` | `MAIN.backend_fail`, `VBE.*.fail_econnrefused` | Nothing listens on `.host`:`.port` | Start the backend; fix host/port; check firewall |
| `backend <name>: fail errno 110 (Connection timed out)` | `VBE.*.fail_etimedout` | Connect exceeded `connect_timeout` (3.5s): packets dropped, wrong IP, overloaded origin | Fix network; per-backend `.connect_timeout` for WAN backends ([backends.md](backends.md#timeouts-and-connection-limits)) |
| `backend <name>: fail errno 99 (...)` | `VBE.*.fail_eaddrnotavail` | Local ephemeral ports exhausted | Widen `net.ipv4.ip_local_port_range`; reuse connections |
| `backend <name>: fail errno 0 (Success)` | `VBE.*.helddown` | Connect skipped: the backend failed moments ago and is in hold-down (`backend_remote_error_holddown` 0.25s, `backend_local_error_holddown` 10s) | Fix the first error (look for the earlier errno line) |
| `backend <name>: unhealthy` | `MAIN.backend_unhealthy`, `VBE.*.unhealthy` | Probe says sick, or `backend.set_health <name> sick` was used (Admin column) | Check the probe URL/expected status ([backends.md](backends.md#health-probes)); `backend.set_health <name> auto` |
| `backend <name>: busy` | `MAIN.backend_busy`, `VBE.*.busy` | `.max_connections` reached | Raise `.max_connections` if the origin can take it, or queue with `.wait_limit`/`.wait_timeout` |
| `first byte timeout` | `MAIN.fetch_failed` | No response headers within `first_byte_timeout` (60s, or the backend's own) | Fix the origin; raise `.first_byte_timeout` only for legitimately slow backends |
| `first byte timeout (reused connection)` | | Same, on a pooled connection | Same |
| `timeout` | | Stall between bytes while reading headers (`between_bytes_timeout`) | Fix origin; per-backend `.between_bytes_timeout` |
| `backend closed` | `MAIN.backend_retry` (one automatic retry on a fresh connection when a reused one fails empty) | Origin closed the connection before answering; on reused connections, a keep-alive race | Make the origin keep-alive timeout longer than `backend_idle_timeout` (60s), or lower `backend_idle_timeout` |
| `straight insufficient bytes`, `chunked ... EOF`, `eof socket fail` | | Body cut short: origin crashed mid-body, wrong `Content-Length`, body timeout | Origin logs; `between_bytes_timeout` |
| `http format error`, `Received junk`, `overflow` | | Malformed response, or headers over `http_resp_hdr_len` (8k) / `http_resp_size` (32k) / `http_max_hdr` (64); `overflow` = response headers exceeded `http_resp_size` | Fix the origin; raise the limit only for legitimate headers |
| `out of workspace`, `Workspace overflow` | `MAIN.ws_backend_overflow` | Backend workspace exhausted | [Workspace overflow](#workspace-overflow) |
| `Could not get storage` | `MAIN.n_lru_limited`, `SMA.*.c_fail` | Storage full and `nuke_limit` evictions were not enough | [LRU nuking](#lru-nuking-and-full-storage) |
| `No thread available for bgfetch` | `MAIN.bgfetch_no_thread` | Thread pools exhausted | [Thread starvation](#thread-starvation-queued-and-dropped-sessions) |
| `Director <dir> returned no backend` | | All director members sick or empty | Fix members' health; check `backend.list` |
| `No backend` | | No backend chosen (`backend none`, unset `req.backend_hint`) | Fix VCL backend selection |
| `req.body read error: ...`, `backend write error: ...` | | Client aborted or stalled while uploading a body | Client side; usually not a Varnish problem |
| `backend <name>: proxy write errno ...` | | Sending the PROXY header failed | Origin does not expect `.proxy_header` |

Notes:

- The backend name is `<name>` for backends declared in the active VCL; counters use `VBE.<vcl>.<name>` (e.g. `VBE.boot.dead`).
- A backend 5xx is not a FetchError: Varnish got a valid response. Look at `BerespStatus` and the origin.
- Avoid serving the 503 at all: grace serves stale content while the origin is down ([caching-policy.md](caching-policy.md#grace-and-keep)); `return (retry)` in `vcl_backend_error` tries another backend ([backends.md](backends.md#retries-and-vcl_backend_error)).

## Guru Meditation pages and other synthetic errors

The "Guru Meditation" page is the body of the built-in `vcl_backend_error` (title `503 Backend fetch failed`) or `vcl_synth`. It is not a crash. Its `XID` is the vxid of the transaction that produced it (the backend fetch for a 503 Backend fetch failed):

```sh
varnishlog -d -g request -q 'vxid == 32771'        # XID from the page (or the X-Varnish header)
```

| Status / log | Proof | Cause | Fix |
|---|---|---|---|
| 503 `Backend fetch failed` | `FetchError` in the backend transaction | Fetch failed | [Above](#503-and-backend-fetch-failed) |
| 503 with `VCL_Error` and no FetchError | `MAIN.vcl_fail`, `VCL_Error <text>` | VCL runtime failure: `return (fail)`, VMOD error, regex/workspace failure in VCL | Read the `VCL_Error` text; fix the VCL or VMOD call |
| 500 with `Error workspace_client overflow` | `MAIN.ws_client_overflow`, `MAIN.client_resp_500` | Client workspace exhausted at delivery | [Workspace overflow](#workspace-overflow) |
| Any status with `VCL_call SYNTH` | `VCL_return` before it | Your VCL called `return (synth(...))` | Intended behaviour; check the VCL condition |
| 400 to clients | `MAIN.client_req_400`, `BogoHeader` / `HttpGarbage` (session level) | Request header too long, too many headers, malformed request | Legitimate big Cookie/JWT: raise `http_req_hdr_len`/`http_req_size` with `workspace_client` ([parameters.md](parameters.md)) |

Customise the page in `vcl_synth`/`vcl_backend_error` and hide internals in production: [vcl-fsm.md](vcl-fsm.md#vcl_synth-vs-vcl_backend_error), [security.md](security.md#hide-debug-and-origin-headers).

## Panics and child restarts

Proof: `MGT.child_panic` > 0, or `MAIN.uptime` far below `MGT.uptime`, or `MGT.child_start` > 1. A panic is an abort, so on 9.1.0 it also increments `MGT.child_died` (and `child_dump` if a core is written). Every restart empties the cache ([architecture.md](architecture.md#restarts-panics-and-what-survives)).

```sh
varnishadm panic.show > /tmp/panic.txt         # only the LAST panic is kept; save it first
varnishstat -1 -f 'MGT.child_*' -f MGT.uptime -f MAIN.uptime
journalctl -u varnish | grep -E 'Child \([0-9]+\) (Panic|died|said|not responding)'
dmesg -T | grep -iE 'oom|killed process'
```

| Evidence | Cause | Fix |
|---|---|---|
| `panic.show`: `Signal 11 (Segmentation fault) ... THIS PROBABLY IS A STACK OVERFLOW - check thread_pool_stack parameter` | Thread stack too small for deep ESI, heavy regexes or a VMOD | Raise `thread_pool_stack` (80k default) to 128k, then 192k/256k; restart so every thread gets it. Stop when panics stop |
| `panic.show`: `Assert error in <function>(), <file> line N` with backtrace | Varnish or VMOD bug | Report it: `panic.show` text, `varnishd -V`, `param.show changed`, VCL, a [varnishgather](varnishgather.md#collect-one). Remove third-party VMODs to isolate |
| `Worker Pool Queue does not move - see thread_pool_watchdog parameter` | Threads stuck for `thread_pool_watchdog` (60s): deadlocked VMOD, threads all blocked | Find what blocks threads ([Thread starvation](#thread-starvation-queued-and-dropped-sessions)); don't raise the watchdog |
| `MGT.child_died` > 0, no new panic, syslog `Child (pid) died signal=9`, OOM in dmesg | Kernel OOM killer | [Memory growth](#memory-growth-beyond--s) |
| syslog `Child (pid) not responding to CLI, killed it.` | Child stalled longer than `cli_timeout` (60s): swapping, huge VCL load, CPU starvation | Check swap and load; raise `cli_timeout` only for very large VCLs |
| `MGT.child_stop` / `child_exit` > 0 | Child exited with an error status | Read syslog around the restart time |

After saving the text: `varnishadm panic.clear`. Do not test panics on production; `debug.panic.worker` deliberately crashes the child.

Further reading: <https://www.varnish.org/docs/users-guide/troubleshooting/>

## Low hit rate

Proof: hit ratio = `Δcache_hit / (Δcache_hit + Δcache_miss)` over an interval; also look at `Δs_pass` against `Δclient_req`. `cache_hitmiss` is already inside `cache_miss` and `cache_hitpass` inside `s_pass`: never add them again. Offload (`1 − Δbackend_req/Δclient_req`) says more about backend load ([metrics.md](metrics.md)).

```sh
varnishstat -1 -f MAIN.cache_hit -f MAIN.cache_miss -f MAIN.cache_hitmiss -f MAIN.cache_hitpass -f MAIN.s_pass
varnishtop -i BereqURL                                     # what reaches the backend most
varnishlog -q 'VCL_call eq PASS' -i ReqURL,ReqHeader       # why requests pass
varnishlog -b -q 'TTL[6] eq uncacheable' -i BereqURL,TTL,BerespHeader
```

| Evidence | Cause | Fix |
|---|---|---|
| Many passes; `ReqHeader Cookie` or `Authorization` on them | Built-in `vcl_recv` passes requests with Cookie/Authorization | Strip or allow-list cookies ([caching-policy.md](caching-policy.md#cookies-set-cookie-authorization)) |
| `HitMiss` records; `TTL ... uncacheable` with `Set-Cookie`, `Cache-Control: private/no-cache/no-store`, `max-age=0` | Backend marks responses uncacheable; built-in VCL creates a hit-for-miss marker for `uncacheable_ttl` (2m) | Fix origin headers, or override in `vcl_backend_response` ([caching-policy.md](caching-policy.md#hit-for-miss-vs-hit-for-pass)) |
| `Error Illegal 'Vary' header from backend, making this a pass.` | Malformed `Vary` | Fix the origin header |
| Many objects per URL; `Vary: User-Agent`/`Cookie` in `BerespHeader` | Variants fragment the cache | Normalise or remove the Vary'd header ([caching-policy.md](caching-policy.md#vary)) |
| `TTL RFC 0` or very small TTL | Origin `max-age=0` or past `Expires` | Set `beresp.ttl` for those paths |
| Same content, many URLs (`varnishtop -i ReqURL`) | Query-string order, tracking parameters, host aliases | Normalise in `vcl_recv` |
| `n_lru_nuked` rising | Objects evicted before they expire | [LRU nuking](#lru-nuking-and-full-storage) |
| Misses right after each expiry | No grace | Add `beresp.grace` |
| Misses after each deploy/edit | Broad bans or purges | Invalidate narrowly ([invalidation.md](invalidation.md)) |

Full checklist: [caching-policy.md](caching-policy.md#raising-the-hit-rate-checklist).

## LRU nuking and full storage

Proof: `MAIN.n_lru_nuked` rising together with `SMA.<store>.g_space` near 0 (default store `SMA.s0`; file storage `SMF.*`). A full cache that evicts slowly is normal; worry about the churn rate and about `MAIN.n_lru_limited` > 0, which means fetches failed (503, `FetchError Could not get storage`).

```sh
varnishstat -1 -f MAIN.n_lru_nuked -f MAIN.n_lru_limited -f MAIN.n_object -f 'SMA.*.g_bytes' -f 'SMA.*.g_space' -f 'SMA.*.c_fail'
varnishadm storage.list
```

| Evidence | Cause | Fix |
|---|---|---|
| `n_lru_nuked` rising, hit ratio dropping | Working set larger than `-s` | Raise `-s malloc,<size>` (restart) if RAM allows |
| A few huge objects (`varnishlog -b -q 'BerespHeader:Content-Length > 100000000'`) | Large files evicting many small ones | Pass or stream them uncached, or put them in a separate `-s` storage |
| `n_lru_limited` > 0 | One allocation needed more than `nuke_limit` (50) evictions | Bigger cache or fewer huge objects; raising `nuke_limit` is the last resort |
| `SMA.Transient.c_fail` > 0 | Transient capped by `-s Transient=malloc,<size>` and full | Raise the cap or set `transit_buffer` ([Memory growth](#memory-growth-beyond--s)) |

## Thread starvation: queued and dropped sessions

Proof, in the order pressure builds: `MAIN.threads` climbs to `thread_pools × thread_pool_max` → `MAIN.threads_limited` rises → `MAIN.sess_queued` rises (`MAIN.thread_queue_len` > 0) → `MAIN.sess_dropped` (HTTP/1) or `MAIN.req_dropped` (HTTP/2) rise. Dropped connections are **not logged**: counters are the only trace. There is no `sess_drop` counter on 9.x (only `sess_dropped`).

```sh
varnishstat -1 -f MAIN.threads -f MAIN.threads_limited -f MAIN.threads_failed -f MAIN.sess_queued \
  -f MAIN.thread_queue_len -f MAIN.sess_dropped -f MAIN.req_dropped -f MAIN.bgfetch_no_thread \
  -f MAIN.busy_sleep -f MAIN.busy_wakeup
varnishadm param.show thread_pool_max ; varnishadm param.show thread_pool_min
```

| Evidence | Cause | Fix |
|---|---|---|
| Threads at max, slow `Timestamp:Beresp` on fetches | Slow backends hold threads | Fix the origin, shorten `first_byte_timeout`, use grace ([Slow responses](#slow-responses)) |
| `busy_sleep` far ahead of `busy_wakeup`, `Timestamp:Waitinglist` records | Requests piled on the waiting list behind one slow fetch of an uncacheable object | Make it cacheable or hit-for-miss/pass ([caching-policy.md](caching-policy.md#hit-for-miss-vs-hit-for-pass)) |
| `threads_limited` rising, CPU idle, backend healthy | Genuine concurrency above `thread_pool_max` (5000 per pool) | `param.set thread_pool_max 10000`, persist with `-p`; costs stack memory |
| `sess_queued` rising while `threads` is well below max | Threads created too slowly for bursts | Raise `thread_pool_min` (100 per pool); prefer this over raising `thread_queue_limit` |
| `threads_failed` > 0 | OS refused thread creation | `sysctl vm.max_map_count` (≥ 262144; ~2 maps per thread), systemd `TasksMax`, nproc/pids limits |
| `sess_fail_emfile` > 0 | Out of file descriptors | Raise `LimitNOFILE`; look for connection leaks |

Background: [architecture.md](architecture.md#threads-and-thread-pools), parameter details: [parameters.md](parameters.md).

## Workspace overflow

Proof: `MAIN.ws_client_overflow` / `ws_backend_overflow` / `ws_session_overflow` / `ws_thread_overflow` rising, plus `MAIN.losthdr`. In the log: `LostHeader` (a header that did not fit), `Error out of workspace (req)`, `Error workspace_client overflow`, `VCL_Error Workspace overflow` or `regsub: Out of workspace`, `FetchError out of workspace`.

Reproduced on 9.1.0 with VCL that keeps doubling a request header (default 96k workspace):

```text
-   LostHeader     x-big:
-   RespStatus     503
-   Error          out of workspace (req)
-   LostHeader     X-Varnish: 32770
-   Error          workspace_client overflow
-   RespStatus     500
```

The `RespStatus 503` is the failed fetch (this test's backend was down); the `500` is what the client actually received, because delivery ran out of workspace. Counters after it: `MAIN.ws_client_overflow 1`, `MAIN.client_resp_500 1`, `MAIN.losthdr`. The same VCL on `bereq` gave `LostHeader` on the backend side and `MAIN.ws_backend_overflow 1`.

```sh
varnishlog -g request -q 'LostHeader or Error ~ "workspace" or VCL_Error ~ "(?i)workspace" or FetchError ~ "workspace"'
varnishlog -q 'LostHeader' -i ReqURL,LostHeader -I 'ReqHeader:^(?i)(cookie|authorization):'   # how big are cookies/JWTs?
```

**Count the header lines first.** A header that does not fit because the header table is full logs exactly what a workspace overflow logs: `LostHeader <name>`, then `Error out of workspace (req)`, and it counts `MAIN.losthdr` and `MAIN.ws_client_overflow`. The table holds `http_max_hdr` (64) lines, 5 of them reserved for the request or status line, so 59 headers fit, whatever the workspace size. Reproduced on 9.1.0 with `workspace_client=1m`: 58 client headers plus `X-Forwarded-For`, then `set req.http.X-Url = req.url` in `vcl_recv` gave `LostHeader X-Url`, `Error out of workspace (req)`, `MAIN.ws_client_overflow 1`. VCL that then copies the lost header back (`set req.url = req.http.X-Url`) fails with `VCL_Error Setting req.url to empty string`: a 503 "VCL failed" on every request.

```sh
# header lines each failing request held when its first header was lost
varnishlog -d -g vxid -q 'LostHeader' -i ReqHeader,ReqUnset,LostHeader | \
  awk '/^\*/{n=0; d=0} d{next} /ReqHeader/{n++} /ReqUnset/{n--} /LostHeader/{print n; d=1}'
```

- Count at `http_max_hdr` − 5, or one more when Varnish merged duplicate headers such as two `X-Forwarded-For` → **header table full**: raise `http_max_hdr` (128) and unset unused headers early in `vcl_recv` (proxy, WAF and tracing `X-*` headers, a duplicated `X-Forwarded-For`). Raising `workspace_client` does nothing. Backend side: the same count with `Bereq*` or `Beresp*`.
- Net count well below it → real workspace overflow: the table below.
- In a gather, `scripts/vg-log -s` prints this count on its `lost headers:` line.

Guard every copy of a header your VCL set earlier (`if (req.http.X-Url) { set req.url = req.http.X-Url; }`), so that one lost header cannot become a 503.

| Evidence | Cause | Fix |
|---|---|---|
| Header lines at `http_max_hdr` − 5 | Header table full, not workspace | Raise `http_max_hdr`; unset unused headers |
| Big `Cookie` or `Authorization` values on the failing requests | Client data fills `workspace_client` | Strip unused cookies early in `vcl_recv`; then raise `workspace_client` |
| VCL concatenates headers, `regsuball` on long values, loops via restarts | VCL copies strings (nothing is freed until the request ends) | Rewrite the VCL to copy less |
| A VMOD call right before the error | VMOD allocates on workspace | Check the VMOD's docs/options |
| `ws_backend_overflow`, `FetchError out of workspace` | Big origin headers, `bereq` manipulation, retries (they reuse the workspace) | Raise `workspace_backend` |
| `ws_session_overflow` | Large PROXY v2 TLVs, TLS/SNI data | Raise `workspace_session` (0.75k) a little |

Raise in 64k steps (96k → 160k → 224k): `varnishadm param.set workspace_client 160k`, then persist with `-p`. Cost = size × concurrent tasks. Explanation: [architecture.md](architecture.md#workspaces-and-why-they-overflow).

## Slow responses

Proof: the `Timestamp` records split the time. Field `[2]` is time since the transaction started, `[3]` since the previous timestamp ([logging.md](logging.md#tags-you-actually-need)).

```sh
varnishlog -g request -q 'Timestamp:Resp[2] > 1.' -i ReqURL,Timestamp,VCL_call   # floats need the dot
varnishlog -b -q 'Timestamp:Beresp[3] > 1.' -i BereqURL,Timestamp                # backend TTFB
varnishhist -P Beresptime                                                        # backend TTFB histogram
```

| Where the time is | Meaning | Fix |
|---|---|---|
| Backend `Connected[3]` large | Slow TCP/TLS connect to origin, or waited in the `.wait_limit` queue (`MAIN.backend_wait`, `backend_wait_fail`) | Network/origin; connection reuse; `.max_connections` |
| Backend `Beresp[3]` large | Origin slow to produce headers | Origin; cache it longer, use grace so clients don't wait |
| Backend `BerespBody[3]` large | Slow body transfer | Origin/network bandwidth |
| Client `Waitinglist` present | Waited for another request fetching the same object | Normal for misses; long waits on uncacheable URLs need hit-for-miss/pass |
| Client `Fetch`/`Process` small, `Resp[3]` large | Slow client or large body delivery | Client network; not a Varnish problem |
| No slow timestamps, clients still slow | Queued before a thread picked the request up (`MAIN.sess_queued`), or the delay is in front of Varnish (LB, TLS terminator) | [Thread starvation](#thread-starvation-queued-and-dropped-sessions); check the front tier |
| Total time ≈ `first_byte_timeout` then 503 | Origin never answered | [503](#503-and-backend-fetch-failed) |

## Memory growth beyond -s

Proof: varnishd (`cache-main`) RSS well above the `-s` size, or `MGT.child_died` with an OOM kill. `-s` is net payload only. Rule of thumb: plan RSS ≈ `-s` + Transient + ~1 KB per object (`MAIN.n_object`) + threads × (`thread_pool_stack` + workspaces) + `vsl_space`, and keep 25–50% RAM headroom.

```sh
varnishstat -1 -f 'SMA.*.g_bytes' -f SMA.Transient.c_bytes -f MAIN.n_object -f MAIN.threads
ps -C cache-main -o pid,ppid,rss,args            # the child is named cache-main; RSS in KB, one per instance
cat /sys/kernel/mm/transparent_hugepage/enabled
```

| Evidence | Cause | Fix |
|---|---|---|
| `SMA.Transient.g_bytes` large or `SMA.Transient.c_bytes` growing fast | Pass/uncacheable bodies, short-lived objects (TTL+grace+keep < `shortlived` 10s), hit-for-miss; Transient is unbounded by default | Cap it: `-s Transient=malloc,<size>`; set `beresp.transit_buffer` (or `transit_buffer`) for large passes to slow clients; give tiny-TTL objects real TTLs |
| `MAIN.n_object` in the millions with small objects | Per-object overhead outside `-s` | Budget for it, or lower `-s` |
| `MAIN.threads` in the thousands | Stacks and workspaces per thread | See [Thread starvation](#thread-starvation-queued-and-dropped-sessions); don't over-raise `thread_pool_min` |
| THP set to `[always]`, RSS creeping far above the sum above | Allocator memory kept in huge pages | Set THP to `madvise` or `never` and restart varnishd |
| Workspaces raised to MBs (`param.show changed`) | Size × concurrent tasks | Return to 96k–256k; fix the cause instead |

## VCL compile and load errors

Proof: the compiler message. `varnishd -C -f` compiles without starting anything; it prints the generated C (or the error) on stderr and exits non-zero on failure. Reproduced on 9.1.0:

```text
$ varnishd -C -f /etc/varnish/default.vcl 2>&1 | tail -8
Message from VCC-compiler:
Symbol not found: 'foo'
At: ('/etc/varnish/default.vcl' Line 3 Pos 33) -- (Pos 35)
...
Running VCC-compiler failed, exited with 2
VCL compilation failed
```

At runtime, `varnishadm vcl.load <name> <file>` returns the same text and `Command failed with error code 106`; the previously active VCL keeps serving. `systemctl reload varnish` (varnishreload) does the same: on failure, nothing changes.

| Message | Fix |
|---|---|
| `Symbol not found: '<name>'`, `Expected ...` | Typo or wrong VCL syntax; [vcl-reference.md](vcl-reference.md) |
| `Variable is read only.` / `Not available in subroutine 'vcl_...'.` | Variable written where it is read-only, or used in the wrong subroutine; [vcl-fsm.md](vcl-fsm.md) |
| `Unused backend <name>, defined:` (also `Unused sub`) | `vcc_feature` `+err_unref` is on by default; use or remove it |
| `Could not find VMOD <name>` / `Could not open VMOD <name>` | VMOD not installed for this Varnish version, or `vmod_path`; [vmods.md](vmods.md) |
| `Cannot read file '<path>' (...)` on `include` | File permissions; SELinux denying files outside `/etc/varnish` |
| `max_vcl` warning, many `vcl.list` entries | Old VCLs never discarded: `varnishadm vcl.discard <name>` (varnishreload does it) |

Test before deploying: [testing.md](testing.md).

## Log overruns and missing log lines

| Evidence | Cause | Fix |
|---|---|---|
| `Log overrun` / `Log reacquired` on the reader's stderr; varnishncsa lines missing | Reader slower than the writer; the ring wrapped (`vsl_space`, 80M) | Filter (`-q`, `-i`), write to local disk, then raise `vsl_space` (restart, plus `LimitMEMLOCK` and workdir tmpfs room) |
| Transactions ending with a `VSL` record `store overflow` and `End synth` | Reader's `-L` limit of incomplete transactions (1000) reached | Raise `-L` |
| `VSL` record `timeout` | Transaction open longer than reader's `-T` (120s): long pipes, slow downloads | Raise `-T` |
| Values cut at 255 bytes | `vsl_reclen` | Raise `vsl_reclen` |

Details: [logging.md](logging.md#overruns-and-missing-records). For durable logs, export with [otel.md](otel.md) rather than raising buffers forever.

## varnishadm, varnishstat or varnishlog cannot connect

| Message | Cause | Fix |
|---|---|---|
| `Could not get hold of varnishd, is it running?` | Wrong or missing `-n` (varnishd runs with `-n`), varnishd stopped, or no read access to the workdir | Same `-n` as varnishd (`ps -o args -C varnishd`); run as root or a member of group `varnish`; `systemctl status varnish` |
| `Connection failed (<host>:<port>): Connection refused` | `-T` address wrong or not listening | Use the `-T` from the varnishd command line, or just `-n` |
| `Rejected 500` (or an authentication failure) | Wrong secret file for `-S` | Use the same `-S` file as varnishd (`/etc/varnish/secret`); check its permissions ([security.md](security.md#management-cli--t--s-and-the-secret-file)) |
| `Command failed with error code 300` | The command itself failed (e.g. `panic.show` with no panic) | Read the text above it |
| Nothing in a new container | Tools run in a different container/namespace | `docker exec <container> varnishadm ...` ([docker.md](docker.md#logs-stats-and-cli-in-a-running-container)) |

If varnishd itself won't start, run it in the foreground with the same arguments plus `-F` to see the error (e.g. `bind(): Address already in use` → `ss -ltnp`).

## Rarely needed

- **Offline or remote diagnosis**: collect a varnishgather and run `scripts/vg-check` on it ([varnishgather.md](varnishgather.md#triage-workflow)).
- **Core dumps**: enable with systemd `LimitCORE=infinity` and `kernel.core_pattern`, install debug symbols, then `gdb /usr/sbin/varnishd <core>` and `bt`.
- **Debug mode** `varnishd -d`: manager only, CLI on stdin, `start` launches the child; keeps the first panic visible. Never in production.
- **Session-level problems** (TLS handshakes, keep-alive churn, `SessClose` reasons such as `RX_TIMEOUT`, `OVERLOAD`, `VCL_FAILURE`): `varnishlog -g session -i SessClose`; counters `MAIN.sc_*`. A load balancer seeing resets on idle connections usually means `timeout_idle` (5s) is shorter than the LB's idle timeout. TLS and HTTP/2 specifics: [tls-http2.md](tls-http2.md).
- **HTTP/2 connection closed** with `LostHeader` or GOAWAY on large headers: `h2_max_header_list_size`; usually raise `http_req_size` instead.
- **Probe flapping**: `varnishlog -g raw -i Backend_health` shows `Went sick`/`Went healthy` transitions ([backends.md](backends.md#diagnosing-backend-failures)).
- **Ban list growing** (`MAIN.bans` far above `MAIN.bans_completed`, slow lookups): [invalidation.md](invalidation.md).

Further reading: <https://www.varnish.org/docs/tutorials/troubleshooting-varnish/>, <https://www.varnish.org/docs/reference/varnish-counters/>, <https://www.varnish.org/docs/reference/varnishadm/>

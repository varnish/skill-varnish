# Troubleshooting Varnish Enterprise: symptom → proof → cause → fix

Symptom-driven runbook for a running Varnish Enterprise 6.0 server: which command, counter or log record proves the problem, what causes it, what to change, and which reference to read next. Error texts were reproduced on 6.0.18r8 unless marked *docs*.
Read this first for any Enterprise problem: nothing answers on the port, 503s or Guru Meditation pages, MSE4 or memory trouble, OOM kills, panics, a cluster that fetches everything from the origin, purges or DNS changes that do nothing, slow responses, missing traces. On a live incident, collect a [varnishgather](varnishgather.md#collect-one) before you restart or change anything: it is the evidence. For an offline diagnostic archive, use [varnishgather.md](varnishgather.md).

## Contents
- [Rules before you touch anything](#rules-before-you-touch-anything)
- [60-second triage](#60-second-triage)
- [Port does not answer, varnishd running](#port-does-not-answer-varnishd-running)
- [503 and "Backend fetch failed"](#503-and-backend-fetch-failed)
- [Workspace overflow](#workspace-overflow)
- [Threads: queued and dropped work](#threads-queued-and-dropped-work)
- [Memory growth and OOM kills](#memory-growth-and-oom-kills)
- [MSE4 problems](#mse4-problems)
- [Panics and child restarts](#panics-and-child-restarts)
- [Low hit rate](#low-hit-rate)
- [Cluster: every node goes to the origin](#cluster-every-node-goes-to-the-origin)
- [Purge by tag does nothing (ykey)](#purge-by-tag-does-nothing-ykey)
- [Backend DNS changes not picked up (udo + activedns)](#backend-dns-changes-not-picked-up-udo--activedns)
- [Slow responses](#slow-responses)
- [400s and lost headers](#400s-and-lost-headers)
- [Client TLS failures](#client-tls-failures)
- [VCL compile and load errors](#vcl-compile-and-load-errors)
- [Other symptoms](#other-symptoms)
- [Rarely needed](#rarely-needed)

## Rules before you touch anything

1. **License first.** "varnishd runs but nothing answers" is a license problem until `varnishadm license.status` says `valid`.
2. **No proof, no tuning.** Every fix starts from a counter or a log record. If neither shows the problem, do not change a parameter.
3. **Fix the cause before raising a limit.** A slow backend holds threads; huge cookies or VMODs overflow workspaces. Raising `thread_pool_max` or `workspace_client` first hides the cause and costs memory.
4. **Counters are totals since the child started.** The rate column of `varnishstat -1` is a lifetime average; compare two samples ([metrics.md](metrics.md#reading-varnishstat)).
5. **One change at a time.** `varnishadm param.set` is live but lost at restart; persist with `-p` in a systemd drop-in ([parameters.md](parameters.md#set-persist-inspect)); check with `param.show changed`.
6. **Same `-n` everywhere**: `varnishadm`, `varnishstat`, `varnishlog`, `varnishgather`, `mkfs.mse4`, `OTEL_VARNISH_WORKDIR`. In Docker, `docker exec` into the Varnish container ([docker.md](docker.md)).

## 60-second triage

Run these in order and keep the output. Each line maps to a section below.

```sh
varnishadm status                      # "Child in state running"? If it fails: Other symptoms
varnishadm license.status              # {"status": "valid", ...}? If not: Port does not answer
varnishadm panic.show                  # last panic, or "Child has not panicked or panic has been cleared"
varnishstat -1 -f LICENSE.expiry -f MGT.uptime -f MAIN.uptime -f 'MGT.child_*' \
  -f MAIN.client_req -f MAIN.cache_hit -f MAIN.cache_miss -f MAIN.s_pass \
  -f MAIN.fetch_failed -f MAIN.backend_fail -f MAIN.backend_unhealthy -f MAIN.backend_busy \
  -f MAIN.threads -f MAIN.threads_limited -f MAIN.sess_queued -f MAIN.sess_dropped \
  -f MAIN.req_dropped -f MAIN.sess_drop -f 'MAIN.ws_*_overflow' -f MAIN.vcl_fail \
  -f 'GOV.*' -f MAIN.g_mem_rss -f MSE4_MEM.c_eviction -f 'MSE4_*.online'
varnishadm mse4.status                 # books and stores ONLINE? (header only when memory-only)
varnishadm backend.list -p             # health and probe detail
varnishlog -d -g request -q 'RespStatus >= 500' \
  -i ReqURL,RespStatus,FetchError,Error,VCL_Error,LostHeader,VCL_call   # failures still in memory
varnishadm param.show changed          # what someone already tuned
```

| Triage result | Go to |
|---|---|
| `license.status` not `valid`, or the `-a` port refuses connections | [Port does not answer](#port-does-not-answer-varnishd-running) |
| `MAIN.uptime` ≪ `MGT.uptime`, `MGT.child_start` > 1, `child_panic`/`child_died` > 0 | [Panics](#panics-and-child-restarts), [Memory growth](#memory-growth-and-oom-kills) |
| `fetch_failed`, `backend_*` rising; sick backends; 503s | [503](#503-and-backend-fetch-failed) |
| `ws_*_overflow` > 0, `LostHeader`, `out of workspace` | [Workspace overflow](#workspace-overflow): count the header lines first |
| `sess_dropped`/`req_dropped`/`sess_drop` > 0, `threads_limited` rising | [Threads](#threads-queued-and-dropped-work) |
| `GOV.g_overloaded` 1, RSS near RAM or the container limit | [Memory growth](#memory-growth-and-oom-kills) |
| A store or book not `ONLINE`, heavy eviction, cache empty after restart | [MSE4 problems](#mse4-problems) |
| Hit ratio low, `s_pass` large | [Low hit rate](#low-hit-rate) |
| `-d` returned nothing | Start a live `varnishlog` (same query, no `-d`), then reproduce |

`varnishlog -d` only reaches back as far as the shared-memory ring (seconds on a busy server). For intermittent problems start a filtered reader first, or enable the packaged `varnishlog-errors` service ([logging.md](logging.md#varnishncsa-access-logs)).

## Port does not answer, varnishd running

Proof: `varnishadm status` works, but `curl -sI http://127.0.0.1:<port>/` is refused. With no license file, varnishd starts, the child runs, and **the client listen sockets are never opened**; only the CLI answers.

```sh
varnishadm license.status          # {"status": "missing", "enforce": true}
journalctl -u varnish | grep -E 'License: (missing|invalid|expired|valid)'
varnishadm license.show            # features, expiration, shutdown dates
varnishstat -1 -f LICENSE.expiry   # seconds left; 0 = no expiry date, or no license loaded
ss -ltnp | grep varnishd           # only the -T port listening?
```

| Evidence | Cause | Fix |
|---|---|---|
| `License: missing`, status `missing` | No file at `/etc/varnish/varnish-enterprise.lic`, `VARNISH_LICENSE` or `-L` | Put the file in place, then `varnishadm license.load /etc/varnish/varnish-enterprise.lic` (give the path: a daemon started without a license answers a bare `license.load` with `Missing filename`): the sockets open at once, no restart |
| Startup aborts: `license.load: Unable to stat file '<path>' ...` then `Unable to process license file` | Explicit path (`-L`, `VARNISH_LICENSE`) unreadable | Fix the path or permissions |
| Status `expired`, or `Varnish has stopped due to license expiry` | License past its dates | New license, `license.load`; alert on `LICENSE.expiry` from now on ([metrics.md](metrics.md#license)) |
| License valid, port still closed | Usual causes: wrong `-a`, firewall, another process on the port (`bind(): Address already in use` with `varnishd -F`) | Check the unit's `-a` and `ss -ltnp` |
| VCL fails to compile: `VMOD <name> is not available with the loaded Varnish Enterprise license.` | Licensed VMOD not in this license | License with that feature ([architecture.md](architecture.md#license-gating)) |

`license.load -t <file>` tests a file without applying it. `-p exit_no_license=on` makes a missing license fatal, which suits orchestrators. Install and license paths: [getting-started.md](getting-started.md).

## 503 and "Backend fetch failed"

Proof: client side `RespStatus 503`; on the backend transaction a `FetchError` record, then `BerespStatus 503` and `VCL_call BACKEND_ERROR`. Counter: `MAIN.fetch_failed`.

```sh
varnishlog -g request -q 'RespStatus >= 500' -i ReqURL,RespStatus,FetchError,Error,BerespStatus,BackendOpen,Timestamp
varnishlog -b -q FetchError -i BereqURL,FetchError          # reasons only
varnishadm backend.list -p
varnishstat -1 -f 'VBE.*.fail*' -f 'VBE.*.is_healthy' -f 'VBE.*.busy' -f 'VBE.*.unhealthy'
```

```text
**  << BeReq    >> 6
--  FetchError     backend boot.dead: fail errno 111 (Connection refused)
--  Timestamp      Error: 1795938387.619006 0.000178 0.000005
--  BerespStatus   503
--  VCL_call       BACKEND_ERROR
```

| `FetchError` | Cause | Fix |
|---|---|---|
| `backend <vcl>.<be>: fail errno 111 (Connection refused)` | Nothing listens on host:port | Start the backend; fix host/port |
| `... fail errno 110 (Connection timed out)` / `errno 101` | `connect_timeout` (3.5s) hit, packets dropped / network unreachable | Network, firewall, routing |
| `... fail errno 104` | Reset by peer; with backend TLS usually a wrong SNI (*docs*) | `.host_header` / `.tls_sni` ([backends.md](backends.md)) |
| `... fail errno 71 (Protocol error)`, preceded by `Error ssl:-1:SSL_ERROR_SSL` | Backend TLS failed: **certificate verification** (self-signed, unknown CA, wrong name with `.tls_verify_host`) or a backend that does not speak TLS | Trust the CA (`SSL_CERT_FILE`/`SSL_CERT_DIR` of varnishd); `.tls_verify_peer = false` only for tests |
| `HTC eof (-1)` | Backend closed the connection: a reused idle connection it already dropped, or plain HTTP sent to a TLS port | Origin keep-alive longer than `backend_idle_timeout` (60s); add `.tls = true` for TLS ports |
| `HTC idle (3)` | No response headers within `first_byte_timeout` (60s) | Fix the origin; raise per backend only for legitimately slow ones |
| `Resource temporarily unavailable`, then `straight insufficient bytes` | Body stalled longer than `between_bytes_timeout` (60s) | Origin or network; also `last_byte_timeout` if you set it |
| `backend <vcl>.<be>: unhealthy` | Probe says sick, or `backend.set_health ... sick` | Probe URL and expected status; `backend.set_health <be> auto` |
| `backend <vcl>.<be>: busy` | `.max_connections` reached | Raise it if the origin can take it; queue with `backend_wait_timeout`/`backend_wait_limit` |
| `Director <dir> returned no backend`, then `No backend` | Director empty or all members sick; with `udo` + `activedns`, DNS has not resolved | [DNS changes](#backend-dns-changes-not-picked-up-udo--activedns) |
| `overflow`, `out of workspace` | Response headers over `workspace_backend` (64k) | [Workspace overflow](#workspace-overflow) |
| `http format error` (with `BogoHeader`) | Malformed backend response | Fix the origin |
| `No thread available for bgfetch` (`MAIN.bgfetch_no_thread`) | Thread pools exhausted | [Threads](#threads-queued-and-dropped-work) |
| `req.body read error`, `backend write error` | The **client** aborted its upload | Not a Varnish problem; group with `-g request` to see the client side |
| `Could not allocate object storage` (in `Error`) | MSE4 could not store the object | [MSE4 problems](#mse4-problems) |

- A backend 5xx is not a FetchError: Varnish got a valid response. Read `BerespStatus` and the origin logs.
- A 503 with `VCL_Error` and no FetchError is a VCL or VMOD failure (`MAIN.vcl_fail`); with `cluster.vcl` and `otel.vcl` see their sections. A 503 with `VCL_call SYNTH` is your own `return (synth(503))`.
- Avoid serving the 503 at all: grace ([caching-policy.md](caching-policy.md)), `return (retry)` in `vcl_backend_error`, directors with health probes ([backends.md](backends.md)).

## Workspace overflow

Proof: `MAIN.ws_client_overflow` / `ws_backend_overflow` rising, `MAIN.losthdr`, `MAIN.client_resp_500`. Reproduced on 6.0.18r8 (64k default) with VCL doubling a response header:

```text
-   LostHeader     x-big:
-   Error          out of workspace (req)
-   Error          workspace_client overflow
-   RespStatus     500
```

```sh
varnishlog -g request -q 'LostHeader or Error ~ "workspace" or VCL_Error ~ "(?i)workspace" or FetchError ~ "workspace"'
varnishlog -q 'LostHeader' -i ReqURL,LostHeader,ReqHeader -I 'ReqHeader:^(?i)(cookie|authorization):'
```

**Count the header lines first.** A header that does not fit because the header table is full logs exactly what a workspace overflow logs: `LostHeader <name>`, then `Error out of workspace (req)`, and it counts `MAIN.losthdr` and `MAIN.ws_client_overflow`. The table holds `http_max_hdr` (64) lines, 5 of them reserved for the request or status line, so 59 headers fit, whatever the workspace size. Reproduced on 6.0.18r3 and 6.0.18r8 with `workspace_client=1m`: 58 client headers plus `X-Forwarded-For`, then `set req.http.X-Url = req.url` in `vcl_recv` gave `LostHeader X-Url`, `Error out of workspace (req)`, `MAIN.ws_client_overflow 1`. VCL that then copies the lost header back (`set req.url = req.http.X-Url`) fails with `VCL_Error Setting req.url to empty string`: a 503 "VCL failed" on every request.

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
| `VCL_Error <vmod>...: Out of workspace` (`cookieplus`, `headerplus`, `urlplus`, `jwt`, `rewrite`) | An Enterprise VMOD allocates per request | Expected cost of the VMOD: raise `workspace_client` |
| Header lines at `http_max_hdr` − 5 | Header table full, not workspace | Raise `http_max_hdr`; unset unused headers |
| Big `Cookie`/`Authorization` values | Client data fills the workspace | Strip unused cookies early, then raise |
| VCL concatenations, `regsuball` on long values, restarts | Strings are copied, nothing is freed until the request ends | Rewrite the VCL to copy less |
| `ws_backend_overflow`, `FetchError out of workspace` | Big origin headers, bereq manipulation, retries | Raise `workspace_backend` |

Raise in 64k steps (64k → 128k → 192k): `varnishadm param.set workspace_client 128k`, then persist ([parameters.md](parameters.md#workspace_client)). Cost = size × concurrent tasks ([architecture.md](architecture.md#workspaces-and-why-they-overflow)).

## Threads: queued and dropped work

Proof, in the order pressure builds: `MAIN.threads` at `thread_pools × thread_pool_max` (2 × 5000) → `threads_limited` → `sess_queued`, `thread_queue_len` > 0 → `sess_dropped` (HTTP/1), `req_dropped` (HTTP/2), `sess_drop`. Dropped work is **not logged**.

```sh
varnishstat -1 -f MAIN.threads -f MAIN.threads_limited -f MAIN.threads_failed -f MAIN.sess_queued \
  -f MAIN.thread_queue_len -f MAIN.sess_dropped -f MAIN.req_dropped -f MAIN.sess_drop \
  -f MAIN.bgfetch_no_thread -f MAIN.busy_sleep -f MAIN.busy_wakeup
varnishscoreboard                   # what every thread is doing right now
```

`varnishscoreboard` (Enterprise) lists live tasks with age, type, state and URL, plus `Threads running/in pool` and `Tasks waiting/in queue`. Old `fetch`/`startfetch` tasks = slow backends; queue > 0 = starvation. If it prints `Child not running or not tracking tasks`, check `thread_pool_track` (on) and `vst_space`.

| Evidence | Cause | Fix |
|---|---|---|
| Threads at max, old `fetch` tasks, slow `Timestamp:Beresp` | Slow backends hold threads | Fix the origin, lower `first_byte_timeout`, grace ([Slow responses](#slow-responses)) |
| `busy_sleep` far ahead of `busy_wakeup`, `Timestamp:Waitinglist` | Requests piled behind one slow fetch of an uncacheable object | Make it cacheable, or hit-for-miss |
| `threads_limited` rising, CPU idle, backends healthy | Real concurrency above `thread_pool_max` | `param.set thread_pool_max 10000`, persist ([parameters.md](parameters.md#thread_pool_max)) |
| `sess_queued` rising, `threads` well below max | Threads created too slowly for bursts | Raise [thread_pool_min](parameters.md#thread_pool_min) |
| `threads_failed` > 0 | OS refused thread creation | `vm.max_map_count` (≈ 2 maps per thread; e.g. 1048576), `TasksMax`, nproc |
| `sess_fail_emfile` > 0 | Out of file descriptors | Raise `LimitNOFILE` |

## Memory growth and OOM kills

Proof: `MGT.child_died` with an OOM kill in `dmesg`, `MAIN.g_mem_rss` near RAM or the container limit, `GOV.g_overloaded` 1. With MSE4 the memory governor holds the whole cache process (not only objects) at `memory_target` (default `80%` of **host** RAM).

```sh
varnishstat -1 -f 'GOV.*' -f MAIN.g_mem_rss -f MSE4_MEM.g_bytes -f MSE4_MEM.g_space -f MSE4_MEM.c_eviction -f MAIN.threads
varnishadm param.show memory_target
dmesg -T | grep -iE 'oom|killed process'
cat /sys/fs/cgroup/memory.max      # container limit, if any
```

| Evidence | Cause | Fix |
|---|---|---|
| OOM in a container; `GOV.g_mem_target` above the limit | The percentage is taken from the host's RAM, not the cgroup | Absolute `memory_target` below the limit (e.g. limit 8G → `6G`) ([parameters.md](parameters.md#memory_target)) |
| OOM on a host, target near total RAM | Target leaves no room for books, the OS, other processes | Lower `memory_target`; leave headroom |
| `GOV.g_overloaded` 1, `GOV.n_eviction_failed` rising | Over target with nothing left to evict: non-object memory (`GOV.g_mem_non_objects`: threads, workspaces, book slot tables) | Fewer threads or smaller workspaces, or a higher target; `mse4.is_gov_overloaded()` in VCL can shed load |
| Heavy `MSE4_MEM.c_eviction` (memory tier only), hit ratio falling | Memory-only: target too small for the hot set. Persisted: evicted objects stay on disk; check `c_segment_prune`/`MSE4.c_removed` ([mse4.md](mse4.md#counters-to-watch)) | More memory, or persisted stores for the long tail; grow the store if objects leave the disk |
| `-s malloc` instead of MSE4 | No governor: RSS = `-s` + Transient + overhead | Move to MSE4 ([mse4.md](mse4.md#pick-a-mode)) |

Details: [mse4.md](mse4.md#the-memory-governor).

## MSE4 problems

First checks: `varnishadm mse4.status`, `varnishstat -1 -f 'MSE4_*.online'`, service log lines starting `MSE4`. **`MAIN.n_lru_nuked` stays 0 on MSE4**: read eviction from `MSE4_MEM.c_eviction` and `MSE4_STORE.*.*.c_segment_prune`.

| Symptom | Proof | Fix |
|---|---|---|
| Store or book `OFFLINE`/`FAILING` | `mse4.status`, `MSE4_STORE.*.*.online` 0, `dmesg` disk errors | Replace the disk, `mse4.reset <id>` (empties that device) |
| Storage "full", hit rate falling | `c_segment_prune`, `c_segment_pruned_objects` rising | Bigger stores, or categories that keep big objects apart |
| Allocation failures, slow misses | `MSE4_STORE.*.*.c_allocation_failure*`, `MSE4_BOOK.*.g_freeslot_queue` > 0 | Book too small for the object count: resize it |
| Cache nearly empty after restart | Log `Revived`/`Dropped` lines, `MSE4_BANJRN.*.g_overflow_bans` | Larger `banjournal_size`; same `-n` for `mkfs.mse4` and varnishd |
| Objects dropped, deliveries aborted | `MSE4_STORE.*.*.c_checksum_verification_failed` | Disk corruption: check the device |
| varnishd refuses to start | `Insufficient license for memory governor.`, `MSE4 needs to be the single configured stevedore instance.`, `Parse error in key ...` | License with MSE4; one `-s`; fix the file with `mkfs.mse4 check-config` |
| High iowait with no traffic | — | Expected on persisted hosts; not a fault |

Full table and drills: [mse4.md](mse4.md#failure-modes).

## Panics and child restarts

Proof: `MGT.child_panic` > 0, `MAIN.uptime` far below `MGT.uptime`, `MGT.child_start` > 1. Memory-only MSE4 loses its cache on every restart; persisted MSE4 revives objects ([architecture.md](architecture.md#restarts-panics-and-what-survives)).

```sh
varnishadm panic.show > /tmp/panic.txt         # only the LAST panic is kept; save it first
varnishstat -1 -f 'MGT.child_*' -f MGT.uptime -f MAIN.uptime
journalctl -u varnish | grep -E 'Child \([0-9]+\) (Panic|died|said|not responding)'
```

| Evidence | Cause | Fix |
|---|---|---|
| `THIS PROBABLY IS A STACK OVERFLOW - check thread_pool_stack parameter` | 48k stack too small for deep ESI, regexes, VMODs; WAF needs 96k | Raise `thread_pool_stack` (96k, then 128k), restart ([parameters.md](parameters.md#thread_pool_stack)) |
| `Assert error in <function>(), <file> line N` | Varnish or VMOD bug | Support case with `panic.show`, `varnishd -V`, `param.show changed`, the VCL and a [varnishgather](varnishgather.md) |
| `Worker Pool Queue does not move` | Threads stuck for `thread_pool_watchdog` | Find what blocks threads ([Threads](#threads-queued-and-dropped-work)) |
| `child_died`, no new panic, OOM in `dmesg` | OOM killer | [Memory growth](#memory-growth-and-oom-kills) |
| `Child (pid) not responding to CLI, killed it.` | Child stalled past `cli_timeout`: swapping, huge VCL load | Check swap and load |

After saving the text: `varnishadm panic.clear`.

## Low hit rate

Proof: hit ratio and offload from deltas ([metrics.md](metrics.md#hit-ratio-and-offload)); a large `s_pass` share.

```sh
varnishtop -b -i BereqURL                                  # what reaches the backend most
varnishlog -q 'VCL_call eq PASS' -i ReqURL,ReqHeader       # why requests pass
varnishlog -b -q 'TTL[6] eq uncacheable' -i BereqURL,TTL,BerespHeader
```

| Evidence | Cause | Fix |
|---|---|---|
| Passes with `Cookie` or `Authorization` | Built-in `vcl_recv` passes them | Strip or allow-list cookies (`cookieplus`) ([caching-policy.md](caching-policy.md)) |
| `TTL VCL 120 ... uncacheable`, `HitMiss` | Origin sent `Set-Cookie`, `private`, `no-cache`, `max-age=0`: hit-for-miss for 120 s | Fix origin headers or override in `vcl_backend_response` |
| Same page under `Example.com` and `example.com` | The 6.0 built-in does not lower-case `Host` | Normalise the host in `vcl_recv` |
| `Error Illegal 'Vary' header from backend, making this a pass` | Malformed `Vary` | Fix the origin |
| Unknown methods reach the origin | The 6.0 built-in **pipes** unknown methods | Handle them in `vcl_recv` ([vcl-fsm.md](vcl-fsm.md#built-in-vcl)) |
| MSE4 eviction high | Storage too small | [MSE4 problems](#mse4-problems) |
| Several nodes, each fetching | No sharding | [cluster.md](cluster.md) |

## Cluster: every node goes to the origin

Proof: `X-Cluster-Trace` (with `cluster_opts.set("trace", "true")`) shows only `nX->MISS, origin`; `VCL_Log` records starting `Cluster:`. `KVSTORE.cluster_stats.*.error_*` can stay at 0: when one node sees a peer sick (different nodes file, port, one-way firewall), both nodes log `Cluster: Not self-routing, this is a primary node` for the same URL and no counter moves. The decisive check is `varnishadm backend.list -p` on **every** node plus an `md5sum` of the nodes file on every node ([cluster.md](cluster.md#common-problems)).

```sh
varnishlog -g request -q 'VCL_Log ~ "^Cluster:"' -i VCL_Log,BereqHeader,BackendOpen
varnishstat -1 -f 'KVSTORE.cluster_stats.*'
```

Usual causes: different token or VCL between nodes (`403 Bad cluster token`, `error_token`), nodes that disagree on membership (one node's nodes file differs, or a peer unreachable from one side: no counter moves), every peer unreachable (`error_unhealthy`, `no healthy nodes in the cluster`), the request is a pass, a URL/Host rewrite that is not idempotent, invalidation sent once instead of twice. Full table and trace codes: [cluster.md](cluster.md#common-problems). VHA (push replication, *docs*): [add-ons.md](add-ons.md).

## Purge by tag does nothing (ykey)

| Check | Why |
|---|---|
| Tags are added in `vcl_backend_response`/`vcl_backend_error` from `beresp.http.*` | Objects cached before the tagging VCL carry no tags: they only leave by TTL or a ban |
| The purge reads `req.http.*` and its return value | `ykey.purge_header()` returns the number purged; log it with `std.log` and read `VCL_Log` |
| The purge endpoint's ACL and method | A refused purge is a 403/405 from your own VCL |
| Cluster or several nodes | Purge every node, twice ([cluster.md](cluster.md#invalidation-do-it-twice)) |

Counters: `MAIN.c_ykey_purges` (purge calls) against `MSE4.c_ykey_purged` (objects purged; `SMA.*.c_ykey_purged` with `-s malloc`): calls rising with no objects purged = the keys do not match. Recipes: [vmod-recipes.md](vmod-recipes.md), [invalidation.md](invalidation.md).

## Backend DNS changes not picked up (udo + activedns)

Two different failures, both `FetchError Director <name> returned no backend` then `No backend` (no connection attempted, `MAIN.fetch_failed` rises). Reproduced on 6.0.18r8. The name does not resolve:

```text
0    Error      libadns: resolution failed for"nothing.invalid": no (valid) records
1002 FetchError Director pool returned no backend
1002 FetchError No backend
```

```sh
varnishlog -g raw -i ADNS,Error,VCL_Log,Backend_health   # resolutions, "udo: Created backend ...", probes
varnishadm backend.list -p                     # backends named udo.<director>.(sa4:IP:PORT)
varnishstat -1 -f MAIN.fetch_failed -f 'VBE.*.udo.*.is_healthy' -f 'VBE.*.udo.*.fail_*'
```

| Evidence | Cause | Fix |
|---|---|---|
| `libadns: resolution failed`, no `udo.<director>.` backend in `backend.list` | Name does not resolve | Fix the DNS record or the name/port in `dns_group()` |
| `udo: Created backend`, then `Backend_health ... Still sick ... Open error 111` (refused) or `110` (timeout); `is_healthy` 0 | Name resolves, every created backend fails its probe: nothing listens on the new address/port, or the probe `.url`, `Host` or `.timeout` no longer fit the app | `curl -v http://<IP>:<port><probe url>` from the Varnish host first; then fix the record/hosts or the probe |

- The director must `.subscribe(grp.get_tag())` in `vcl_init`; nothing else links the DNS group to it.
- Resolution is asynchronous and re-runs when the DNS record's TTL expires (`.set_ttl()` with `.set_ttl_rule(force)` imposes your own interval): until the first answer the director has no backend and requests get 503.
- Backends created from DNS have no probe unless you set one (`backend.list` shows `Healthy (no probe)`).
- `.refresh(wait=true)` forces a lookup (*docs*). Recipe: [vmod-recipes.md](vmod-recipes.md).

## Slow responses

Proof: `Timestamp` records split the time; `[2]` = since start, `[3]` = since the previous one ([logging.md](logging.md#tags-you-actually-need)).

```sh
varnishlog -g request -q 'Timestamp:Resp[2] > 1.' -i ReqURL,Timestamp,VCL_call   # floats need the dot
varnishlog -b -q 'Timestamp:Beresp[3] > 1.' -i BereqURL,Timestamp                # backend TTFB
varnishhist -P Beresptime
varnishscoreboard                                                                # stuck right now
```

| Where the time is | Fix |
|---|---|
| Backend `Connected[3]` large | Network, TLS to origin, connection reuse, `.max_connections` queue |
| Backend `Beresp[3]` large | Origin slow: cache longer, grace, `last_byte_timeout` to cap total fetch time |
| Client `Waitinglist` | Waited behind another fetch; long waits on uncacheable URLs need hit-for-miss |
| Client `Resp[3]` large, fetch fast | Slow client or big body |
| No slow timestamps, clients still slow | Queued before a thread ([Threads](#threads-queued-and-dropped-work)) or delay in front of Varnish |
| Cluster: an extra hop per miss, `RETRY` in traces | [cluster.md](cluster.md#which-node-fetched-trace-logs-counters) |

## 400s and lost headers

`BogoHeader` = a malformed or oversized request (400 at once) or backend response (fetch fails). `Too many headers` → `http_max_hdr` (64); `Header too long` → `http_req_hdr_len`/`http_resp_hdr_len` (8k). `LostHeader` and `MAIN.losthdr` = VCL added more than fits: more lines than `http_max_hdr`, or no workspace left. Both log `out of workspace`: count the lines ([Workspace overflow](#workspace-overflow)). On HTTP/2 (off by default, `feature +http2`), an oversized header list closes the whole connection: `h2_max_header_list_size`. Raise limits together with `workspace_client` ([parameters.md](parameters.md#http_req_hdr_len-and-the-header-limits)).

## Client TLS failures

No counter. Handshake failures are on the **session**, not on a request:

```sh
varnishlog -g raw -i SessOpen,SessClose,TLS,Error
```

`SNI lookup failed for "<name>", aborting handshake` = no certificate for that name; `ssl:-1:SSL_ERROR_SSL` + `SessClose RX_BAD` = handshake error. `varnishadm tls.cert.list`: a certificate in state `staged` is not served until `tls.cert.commit`. Setup: [tls-http2.md](tls-http2.md).

## VCL compile and load errors

`varnishd -C -f <file>` compiles without starting (needs the license for licensed VMODs); `varnishadm vcl.load` reports the same text and the active VCL keeps serving.

| Message | Fix |
|---|---|
| `VMOD <name> is not available with the loaded Varnish Enterprise license.` | License with that feature, or compile on a host that has it |
| `Symbol not found: 'req.foo'` / `Symbol not found.` | 9.x syntax on 6.0 (`std.ban`, `req.max_age`, hook subs): [vcl-reference.md](vcl-reference.md) |
| `Unused backend <name>, defined:` | A warning, an error only with `vcc_err_unref=on`: use or remove it |
| `Could not load VMOD kv` (or `ratelimit`), `libvmod_kv.so ... No such file or directory` | Install `varnish-plus-vmods-extra` |
| `Cannot read file` on `include` | Permissions; SELinux denies files outside `/etc/varnish` (`ausearch --context varnish`) |

Test before deploying: [testing.md](testing.md).

## Other symptoms

| Symptom | Proof | Next |
|---|---|---|
| No traces in the OTel backend | `varnishadm vcl.show -v` lacks `include "otel.vcl"`; `OTEL_TRACES_EXPORTER=none` | [otel.md](otel.md#troubleshooting-the-exporter) |
| Log lines missing, `Log overrun` | Reader too slow, `-T`/`-L` limits, `vsl_space` | [logging.md](logging.md#overruns-and-missing-records) |
| `Could not get hold of varnishd, is it running?` | Wrong `-n`, no read access to the workdir, varnishd stopped | Same `-n` as varnishd; root or group `varnish` |
| `Rejected 500` / auth failure in `varnishadm` | Wrong `-S` secret | `/etc/varnish/secret` |
| `apt update`: `SHA1 is not considered secure` on `varnishplus/60` (*docs*) | apt's signature policy | [getting-started.md](getting-started.md) |
| varnishd will not start | Run the same command with `-F` to see the error | |

## Rarely needed

- **Offline or remote diagnosis**: collect a varnishgather and run `scripts/vg-check` on it; a gather lacks `license.status`, `mse4.status`, `storage.list` and `backend.cert.list`, so ask for them ([varnishgather.md](varnishgather.md)).
- **Session-level problems** (keep-alive churn, `SessClose` reasons `RX_TIMEOUT`, `OVERLOAD`, `VCL_FAILURE`): `varnishlog -g session -i SessClose`; counters `MAIN.sc_*`. Resets on idle connections behind a load balancer: `timeout_idle` (5s) shorter than the LB idle timeout.
- **Probe flapping**: `varnishlog -g raw -i Backend_health` shows `Went sick`/`Back healthy`.
- **Background-thread errors** (activedns, kv, ratelimit) have vxid 0: `varnishlog -g raw -i Error`.
- **Core dumps**: the packaged unit sets `LimitCORE=infinity`; add `kernel.core_pattern` and debug symbols, then `gdb /usr/sbin/varnishd <core>`.
- **Ban list growing** (`MAIN.bans` far above `MAIN.bans_completed`): [invalidation.md](invalidation.md).

Further reading: <https://docs.varnish-software.com/varnish-enterprise/troubleshooting/>, <https://docs.varnish-software.com/varnish-enterprise/monitoring/>

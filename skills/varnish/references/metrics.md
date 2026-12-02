# Varnish counters: the 25 that matter

How to read `varnishstat`, the exact hit-ratio and offload formulas, and the 25 counters an admin should graph and alert on, each with its healthy range and next step. Developer-only counter families are listed at the end so they can be ignored.
Read this when building dashboards or alerts, when asked "is Varnish healthy?", or when a counter in a gather or exporter looks wrong.

## Contents

- [Reading varnishstat](#reading-varnishstat)
- [Hit ratio and offload](#hit-ratio-and-offload)
- [The 25 first-class counters](#the-25-first-class-counters)
  - [Process health](#process-health)
  - [Traffic and cache effectiveness](#traffic-and-cache-effectiveness)
  - [Backends](#backends)
  - [Threads and sessions](#threads-and-sessions)
  - [Workspaces and VCL](#workspaces-and-vcl)
  - [Storage](#storage)
- [Export with varnish-otel](#export-with-varnish-otel)
- [Developer-only counters](#developer-only-counters)

## Reading varnishstat

| Command | Use |
|---|---|
| `varnishstat -1` | every counter once: name, value, average rate since start, description |
| `varnishstat -1 -f MAIN.cache_hit -f 'VBE.*.happy'` | selected fields; `-f` takes a glob and can repeat |
| `varnishstat -j -f 'MAIN.*'` | JSON, for scripts |
| `varnishstat` | live curses view with current and averaged rates |
| `varnishstat -l` | list field names |

- Give every tool the same `-n <workdir>` as varnishd if it runs with `-n`.
- `-f` is the legacy filter. `-I <glob>` (include) and `-X <glob>` (exclude) are its successors and work the same way.
- Counter names: `MAIN.*` = worker process, `MGT.*` = manager, `VBE.<vcl>.<backend>.*` = per backend, `SMA.<store>.*` = malloc storage (`s0` = the default `-s`, `Transient`), `SMF.*` = file storage.
- Gauges (prefix `g_`, plus `MAIN.threads`, `MAIN.thread_queue_len`) show a current value; their rate column is `.`.
- **The rate column of `-1` is a lifetime average**, not the current rate. A server up for 30 days hides a spike from 5 minutes ago.
- `MAIN.*` resets when the child restarts (panic, crash). `MGT.*` survives. Compare `MAIN.uptime` with `MGT.uptime`: a much smaller `MAIN.uptime` means the child restarted.
- Alert on **increases over a window** (`increase()`, `rate()`), never on lifetime totals. "Non-zero" below means the lifetime value; "any increase" means a delta.

Current rate by hand, two samples 60s apart:

```sh
f="-f MAIN.client_req -f MAIN.backend_req -f MAIN.cache_hit -f MAIN.cache_miss"
varnishstat -1 $f > /tmp/vs.a; sleep 60; varnishstat -1 $f > /tmp/vs.b
awk 'NR==FNR {a[$1]=$2; next} {print $1, $2-a[$1]}' /tmp/vs.a /tmp/vs.b
```

Further reading: [varnishstat](https://www.varnish.org/docs/reference/varnishstat/), [counter reference](https://www.varnish.org/docs/reference/varnish-counters/).

## Hit ratio and offload

<!-- shared:metrics-hit-ratio-offload -->

Use deltas (Δ) over the same interval, never lifetime totals.

```text
offload        = 1 - ΔMAIN.backend_req / ΔMAIN.client_req
hit ratio      = ΔMAIN.cache_hit / (ΔMAIN.cache_hit + ΔMAIN.cache_miss)
request mix    = ΔMAIN.cache_hit + ΔMAIN.cache_miss + ΔMAIN.s_pass + ΔMAIN.s_pipe + ΔMAIN.s_synth
```

- **Offload is the number that matters**: the share of client requests that never reached a backend. It can go negative with ESI, retries or restarts.
- `MAIN.cache_hit_grace` is already inside `cache_hit`; `MAIN.cache_hitmiss` is normally inside `cache_miss` (when `vcl_miss` returns fetch); `MAIN.cache_hitpass` is already inside `s_pass`. **Never add hitpass or hitmiss on top of pass and miss**: that counts them twice.
- Hit ratio ignores passes. A 99% hit ratio with 60% passes is a poor cache; use the request mix to see the pass share.
- Caveats: ESI subrequests count in hit/miss but not in `client_req`. A `return(pass)` from `vcl_hit` counts in both `cache_hit` and `s_pass`.

<!-- /shared:metrics-hit-ratio-offload -->

- PromQL versions: [otel.md](otel.md#metric-names-and-promql). Raising the hit ratio: [caching-policy.md](caching-policy.md).

## The 25 first-class counters

Thresholds appear only where a source gives one; otherwise "trend" means compare with this server's normal baseline. Order within each group: most urgent first.

### Process health

1. `MGT.child_panic`: the worker process panicked and was restarted. A malloc cache is lost.
   - Healthy 0. Alarming: any increase.
   - Do: `varnishadm panic.show` (only the last panic is kept). `THIS PROBABLY IS A STACK OVERFLOW` → [thread_pool_stack](parameters.md#thread_pool_stack). Otherwise keep the assert and backtrace, `varnishd -V`, `varnishadm param.show changed`, the VCL, and run [varnishgather](varnishgather.md). Background: [architecture.md](architecture.md#restarts-panics-and-what-survives).
   - `varnishstat -1 -f MGT.child_panic`
2. `MGT.child_died`: the child was killed by a signal, most often the kernel OOM killer. Siblings: `MGT.child_start` (stays 1 if the child never restarted), `MGT.child_stop`, `MGT.child_dump`.
   - Healthy 0, `child_start` = 1. Alarming: any increase.
   - Do: `dmesg | grep -i oom`; compare RSS with RAM. Memory = `-s` size + Transient + threads x (stack + workspaces) + VSM. See [troubleshooting.md](troubleshooting.md).
   - `varnishstat -1 -f 'MGT.child_*'`

### Traffic and cache effectiveness

3. `MAIN.client_req`: good client requests received (not ESI subrequests, restarts or retries).
   - Trend: a sudden drop or spike against the usual daily curve is the signal.
   - `varnishstat -1 -f MAIN.client_req`
4. `MAIN.backend_req`: requests sent to backends (misses, passes, background fetches). Numerator of offload.
   - Trend; watch offload rather than the raw count. Can exceed `client_req` with ESI, retries, restarts.
   - `varnishstat -1 -f MAIN.backend_req`
5. `MAIN.cache_hit`: lookups served from cache, including grace hits (`MAIN.cache_hit_grace`: stale object served while it refreshes).
   - Trend, through the hit ratio. A falling hit ratio after a deploy usually means new cookies, headers or `Vary`.
   - `varnishstat -1 -f MAIN.cache_hit -f MAIN.cache_hit_grace`
6. `MAIN.cache_miss`: lookups that went to the backend as a miss (includes hit-for-miss).
   - Trend. Rising together with `MAIN.n_lru_nuked` means the cache is too small.
   - `varnishstat -1 -f MAIN.cache_miss`
7. `MAIN.s_pass`: requests passed to the backend, including hit-for-pass (`MAIN.cache_hitpass`).
   - Trend. A large pass share usually means the built-in VCL is passing requests with `Cookie` or `Authorization`, or non-GET/HEAD methods.
   - Do: `varnishlog -g request -q 'VCL_call eq "PASS"'`, then strip or normalize cookies ([caching-policy.md](caching-policy.md), [vcl-cookbook.md](vcl-cookbook.md)).
   - `varnishstat -1 -f MAIN.s_pass -f MAIN.cache_hitpass`
8. `MAIN.cache_hitmiss`: lookups that hit a hit-for-miss marker (normally also counted in `cache_miss`, when `vcl_miss` returns fetch). Cause: the backend sent an uncacheable response (`Set-Cookie`, `Cache-Control: private`/`no-cache`, `Vary: *`, ttl <= 0).
   - Alarming: a large share of `cache_miss` for URLs you expect to cache.
   - Do: `varnishlog -g request -q 'HitMiss'`, then fix the backend headers or override them in `vcl_backend_response`.
   - `varnishstat -1 -f MAIN.cache_hitmiss`

### Backends

Per-backend detail and probe tuning: [backends.md](backends.md#diagnosing-backend-failures).

9. `MAIN.fetch_failed`: backend fetches that failed for any reason. They end in `vcl_backend_error`: a 503 unless grace content can be served.
   - Healthy: flat or near zero. Alarming: rising.
   - Do: `varnishlog -g request -q 'FetchError'` and read the text (connect failure, timeout, workspace, framing).
   - `varnishstat -1 -f MAIN.fetch_failed`
10. `MAIN.backend_fail`: TCP connect failures. Per backend: `VBE.<vcl>.<backend>.fail` and `fail_econnrefused`, `fail_etimedout`, ...
    - Healthy: flat. Alarming: rising.
    - Do: is the backend up; host/port; firewall; [connect_timeout](parameters.md#connect_timeout).
    - `varnishstat -1 -f MAIN.backend_fail -f 'VBE.*.fail*'`
11. `MAIN.backend_unhealthy`: fetches not attempted because the backend was sick. Probe history per backend is the bitmap `VBE.<vcl>.<backend>.happy` (1 = good probe; read it with `varnishadm backend.list -p`).
    - Healthy 0. Alarming: rising, or `varnishadm backend.list` shows `sick`.
    - Do: check the probe URL and expected response. There is no `VBE.*.healthy` counter in Varnish Cache.
    - `varnishstat -1 -f MAIN.backend_unhealthy -f 'VBE.*.happy'`
12. `MAIN.backend_busy`: fetches not attempted because the backend's `.max_connections` was reached (FetchError `busy`). Per backend: `VBE.*.busy`.
    - Healthy 0. Alarming: rising.
    - Do: raise `.max_connections` if the backend can take it, or queue with `.wait_limit`/`.wait_timeout`.
    - `varnishstat -1 -f MAIN.backend_busy -f 'VBE.*.busy'`

### Threads and sessions

Pressure builds in this order: `threads` climbs, then `threads_limited`, then `sess_queued`, then `sess_dropped`/`req_dropped`. Model: [architecture.md](architecture.md#threads-and-thread-pools).

13. `MAIN.threads`: live worker threads (gauge).
    - Healthy: between `thread_pools x thread_pool_min` and `thread_pools x thread_pool_max` (200 to 10000 by default). Alarming: flat at the maximum.
    - `varnishstat -1 -f MAIN.threads`
14. `MAIN.threads_limited`: a thread was wanted but `thread_pool_max` was reached.
    - Some increase during spikes is normal. Alarming: rising while `threads` sits at the maximum.
    - Do: find what holds threads (slow backends, waitinglist `MAIN.busy_sleep`), then [thread_pool_max](parameters.md#thread_pool_max).
    - `varnishstat -1 -f MAIN.threads_limited`
15. `MAIN.threads_failed`: the OS refused to create a thread.
    - Healthy 0. Alarming: any increase.
    - Do: raise `vm.max_map_count` (about 2 maps per thread; e.g. `sysctl -w vm.max_map_count=1048576`, **rule of thumb**); check nproc, pids cgroup and `TasksMax` limits.
    - `varnishstat -1 -f MAIN.threads_failed`
16. `MAIN.sess_queued`: work that had to wait for a thread. Gauge `MAIN.thread_queue_len` is the current queue (should be 0).
    - Alarming: rising.
    - Do: raise [thread_pool_min](parameters.md#thread_pool_min), then check `thread_pool_max`.
    - `varnishstat -1 -f MAIN.sess_queued -f MAIN.thread_queue_len`
17. `MAIN.sess_dropped`: HTTP/1 connections dropped because the queue exceeded `thread_queue_limit`. Dropped sessions are not logged: this counter is the only trace.
    - Healthy 0. Alarming: any increase.
    - Do: treat as overload: thread parameters above, or more capacity.
    - `varnishstat -1 -f MAIN.sess_dropped`
18. `MAIN.req_dropped`: the HTTP/2 equivalent (streams refused).
    - Healthy 0. Alarming: any increase. Do: same as `sess_dropped`.
    - `varnishstat -1 -f MAIN.req_dropped`
19. `MAIN.sess_fail_emfile`: `accept()` failed because the process ran out of file descriptors.
    - Healthy 0. Alarming: any increase.
    - Do: raise `LimitNOFILE` in the drop-in (packaged unit: 131072); look for connection leaks.
    - Do not alert on the `MAIN.sess_fail` total: `sess_fail_econnaborted` is ordinary client disconnects.
    - `varnishstat -1 -f 'MAIN.sess_fail*'`

### Workspaces and VCL

Why workspaces overflow: [architecture.md](architecture.md#workspaces-and-why-they-overflow).

20. `MAIN.ws_client_overflow`: client workspace ran out, or the header table was full (`http_max_hdr`, counted the same way: [troubleshooting.md](troubleshooting.md#workspace-overflow)); the client gets a 500/503 (`MAIN.client_resp_500` counts delivery failures).
    - Healthy 0. Alarming: rising.
    - Do: find the cause in the log first (`varnishlog -g request -q 'VCL_Error ~ "(?i)workspace" or Error ~ "(?i)workspace"'`), then [workspace_client](parameters.md#workspace_client).
    - `varnishstat -1 -f MAIN.ws_client_overflow`
21. `MAIN.ws_backend_overflow`: backend workspace ran out; the fetch fails with a 503, or headers are dropped (`LostHeader`).
    - Healthy 0. Alarming: rising.
    - Do: [workspace_backend](parameters.md#workspace_backend). Rare siblings `ws_session_overflow` and `ws_thread_overflow` follow the same rule with `workspace_session`/`workspace_thread`.
    - `varnishstat -1 -f 'MAIN.ws_*_overflow'`
22. `MAIN.vcl_fail`: VCL failures (`return(fail)`, a VMOD error, out of workspace inside VCL). The client gets a 503. Related close reason: `MAIN.sc_vcl_failure`.
    - Healthy 0. Alarming: rising.
    - Do: `varnishlog -g request -q 'VCL_Error'`.
    - `varnishstat -1 -f MAIN.vcl_fail`

### Storage

Sizing `-s` and Transient: [architecture.md](architecture.md#storage).

23. `MAIN.n_lru_nuked`: objects evicted to make room. Sibling `MAIN.n_lru_limited`: fetches that hit `nuke_limit` and failed with a 503.
    - `n_lru_nuked` at 0: the cache is big enough. Rising: the cache is full; normal, but heavy churn lowers the hit ratio (trend). `n_lru_limited` increasing is alarming.
    - Do: enlarge `-s`, or cache fewer/smaller objects. Do not raise `nuke_limit` first.
    - `varnishstat -1 -f MAIN.n_lru_nuked -f MAIN.n_lru_limited`
24. `SMA.<store>.g_space`: free bytes in a malloc store (`SMA.s0` for an unnamed `-s malloc`; file storage is `SMF.*`). Siblings: `g_bytes` = bytes in use, `c_fail` = allocation failures.
    - Full: `g_space` near 0 together with rising `n_lru_nuked`. Alarming: `c_fail` increasing.
    - Do: resize `-s`.
    - `varnishstat -1 -f 'SMA.*.g_space' -f 'SMA.*.g_bytes' -f 'SMA.*.c_fail'`
25. `SMA.Transient.g_bytes`: bytes in Transient storage (pass and uncacheable bodies, short-lived objects, synthetic responses). Unbounded unless `-s Transient=malloc,<size>` is set.
    - Healthy: small and drops back. Alarming: grows with traffic and drives RSS up (trend).
    - Do: set [transit_buffer](parameters.md#transit_buffer), review `shortlived` and short TTLs, cap Transient.
    - `varnishstat -1 -f 'SMA.Transient.*'`

## Export with varnish-otel

`varnish-otel` is the supported way to ship these counters (and log-derived latency histograms) to Prometheus or any OTLP backend. Do not write scrapers around `varnishstat -j`.

- It exports every counter, renamed OTel-style, and drops `varnish.lock.*` (the `LCK.*` family) by default.
- Examples: `MAIN.client_req` → `varnish.main.client.requests`, `MAIN.cache_hit` → `varnish.main.cache.hits`, `MGT.child_panic` → `varnish.child.panics`, `MAIN.sess_dropped` → `varnish.main.session.dropped`. Prometheus replaces dots with underscores.
- Mapping for all 25 counters, PromQL for offload, hit ratio and alerts, and setup: [otel.md](otel.md#metric-names-and-promql). Full upstream list: [metric names](https://docs.varnish-software.com/varnish-otel/metric_names/).
- Point it at the right instance with `OTEL_VARNISH_WORKDIR` when varnishd uses `-n`.

## Developer-only counters

Varnish developers use these to debug internals. Do not graph or alert on them, and exclude them from exporters.

- `LCK.<lock>.*` (`creat`, `destroy`, `locks`, `dbg_busy`, `dbg_try_fail`): lock operations per internal lock; `dbg_*` fill only with `debug=+lck`.
- `MEMPOOL.<pool>.*` (busyobj, req0/1, sess0/1, ssl_buf0/1): internal memory-pool statistics.
- `WAITER.<pool>.*`: internals of the waiter that parks idle connections.
- `VCP.ref_hit` / `VCP.ref_miss`: connection-pool reference lookups.
- `SSY.synth.*`: internals of the synthetic-response storage.
- `MAIN.hcb_*`: critbit hash internals.
- `MAIN.shm_*`: shared-memory log write statistics.
- `MAIN.summs`, `MAIN.sess_herd`, `MAIN.n_vampireobject`, `MAIN.n_objectcore`, `MAIN.n_objecthead`, `MAIN.exp_mailed`/`exp_received`, `MAIN.bans_*tests_tested`, `MAIN.bans_lurker_contention`, `MAIN.bans_persisted_*`: internal bookkeeping.

Drill-down only (useful while investigating a specific symptom, not for dashboards): `MAIN.sc_*` session-close reasons, `MAIN.bc_*` backend-close reasons, `VBE.*.fail_*` and the other `VBE.*` connection counters, `MAIN.fetch_*` body framing, `MAIN.n_gzip`/`MAIN.n_gunzip`, `SMF.*.g_smf*`.

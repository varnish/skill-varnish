# Varnish Enterprise counters: the ones that matter

How to read `varnishstat` on Varnish Enterprise 6.0, the exact hit-ratio and offload formulas, and the counters an admin should graph and alert on (license, process, traffic, backends, threads, workspaces, memory governor, MSE4, cluster), each with its alarm and next step. Names checked on 6.0.18r8.
Read this when building dashboards or alerts, when asked "is Varnish healthy?", when a counter in a gather or exporter looks wrong, or when eviction numbers on an MSE4 host make no sense.

## Contents

- [Reading varnishstat](#reading-varnishstat)
- [Hit ratio and offload](#hit-ratio-and-offload)
- [First-class counters](#first-class-counters)
  - [License](#license)
  - [Process health](#process-health)
  - [Traffic and cache effectiveness](#traffic-and-cache-effectiveness)
  - [Backends](#backends)
  - [Threads and sessions](#threads-and-sessions)
  - [Workspaces and VCL](#workspaces-and-vcl)
  - [Memory governor](#memory-governor)
  - [MSE4 storage](#mse4-storage)
  - [Cluster](#cluster)
- [Alerting summary](#alerting-summary)
- [Export with varnish-otel](#export-with-varnish-otel)
- [Misleading on Enterprise](#misleading-on-enterprise)
- [Developer-only counters](#developer-only-counters)

## Reading varnishstat

| Command | Use |
|---|---|
| `varnishstat -1` | every counter once: name, value, average rate since start, description |
| `varnishstat -1 -f MAIN.cache_hit -f 'VBE.*.is_healthy'` | selected fields; `-f` takes a glob and can repeat |
| `varnishstat -1 -f 'VBE.*.happy' -f '^VBE.old*'` | a leading `^` excludes (6.0 has no `-I`/`-X`) |
| `varnishstat -j -f 'MAIN.*'` | JSON for scripts: one flat object, counter name as key, plus `timestamp` |
| `varnishstat` | live curses view with current and averaged rates |
| `varnishstat -l` | list field names (what exists depends on the storage and the VMODs in use) |

- Give every tool the same `-n <workdir>` as varnishd if it runs with `-n`.
- Names are `PREFIX[.<ident>].<counter>`: `MAIN.*` = worker process, `MGT.*` = manager, `VBE.<vcl>.<backend>.*` = per backend. Enterprise adds `LICENSE.*`, `GOV.*` (memory governor), `MSE4*` (storage), `ACCG.*` (accounting), `KVSTORE.*` (`cluster.vcl` stats), `SLICER.*`, `BROTLI.*` and per-VMOD groups. MSE4 groups appear only when `-s mse4` is the storage.
- `c_` prefix = counter (alert on its rate), `g_` = gauge (alert on its value). Gauges without the prefix: `MAIN.threads`, `MAIN.thread_queue_len`, `VBE.*.is_healthy`, `*.online`. The rate column of a gauge is `.`.
- **The rate column of `-1` is a lifetime average**, not the current rate. A server up for 30 days hides a spike from 5 minutes ago.
- `MAIN.*` resets when the child restarts (panic, crash). `MGT.*` survives. A much smaller `MAIN.uptime` than `MGT.uptime` means the child restarted.
- Alert on **increases over a window** (`increase()`, `rate()`), never on lifetime totals. "Any increase" below means a delta.
- Per-counter descriptions: the third column of `varnishstat -1`, or `man varnish-counters` on a package install.

Current rate by hand, two samples 60 s apart:

```sh
f="-f MAIN.client_req -f MAIN.backend_req -f MAIN.cache_hit -f MAIN.cache_miss"
varnishstat -1 $f > /tmp/vs.a; sleep 60; varnishstat -1 $f > /tmp/vs.b
awk 'NR==FNR {a[$1]=$2; next} {print $1, $2-a[$1]}' /tmp/vs.a /tmp/vs.b
```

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

- On a cluster, judge offload across all nodes: [Cluster](#cluster). PromQL versions: [otel.md](otel.md#metric-names-and-promql). Raising the hit ratio: [caching-policy.md](caching-policy.md).
- Do not build a hit ratio on `MSE4_MEM.c_memcache_hit`/`c_memcache_miss`: they are inflated (known issue) and measure memory-vs-disk reads, not cache hits.

## First-class counters

"Page" = user impact now; "warn" = look today; "trend" = compare with this server's own baseline. Thresholds appear only where a source gives one.

### License

| Counter | Meaning | Alarm | Do |
|---|---|---|---|
| `LICENSE.expiry` | Seconds until the license expires; 0 = license without an expiry date, and also 0 when no license is loaded (`license.status` tells them apart) | Page below your renewal lead time (e.g. 30 days = 2592000) when non-zero | `varnishadm license.show` (`expiration`, `shutdown` dates); install the new file, `varnishadm license.load` (no restart) |

There is no counter for "no license loaded": the client sockets simply stay closed. Probe the listen port from outside and check `varnishadm license.status` ([troubleshooting.md](troubleshooting.md#port-does-not-answer-varnishd-running)). `license_early_warn` (30 days) also logs a daily warning ([parameters.md](parameters.md#license_early_warn)).

### Process health

| Counter | Meaning | Alarm | Do |
|---|---|---|---|
| `MGT.child_panic` | Worker process panicked and was restarted | Page on any increase | `varnishadm panic.show` (only the last one is kept), then [troubleshooting.md](troubleshooting.md#panics-and-child-restarts) |
| `MGT.child_died` | Child killed by a signal, usually the OOM killer | Page on any increase | `dmesg \| grep -i oom`; memory-only MSE4 lost its cache: [Memory governor](#memory-governor) |
| `MGT.child_start` | Child starts; 1 on a healthy server | Warn above 1 | Siblings `MGT.child_stop`, `MGT.child_exit`, `MGT.child_dump` |
| `MAIN.uptime` vs `MGT.uptime` | Child vs manager uptime | Warn when `MAIN.uptime` is far below | A restart: see the two rows above |

What survives a restart (persisted MSE4 does): [architecture.md](architecture.md#restarts-panics-and-what-survives).

### Traffic and cache effectiveness

| Counter | Meaning | Alarm | Do |
|---|---|---|---|
| `MAIN.client_req` | Good client requests (not ESI subrequests, restarts, retries) | Trend: drop or spike against the daily curve | |
| `MAIN.backend_req` | Requests sent to backends (miss, pass, background fetch) | Trend, through offload | |
| `MAIN.cache_hit` (+ `MAIN.cache_hit_grace`) | Lookups served from cache; grace hits are inside | Trend, through the hit ratio | Falling after a deploy: new cookies, headers or `Vary` |
| `MAIN.cache_miss` | Misses, hit-for-miss included | Trend | Rising with MSE4 eviction: storage too small ([MSE4 storage](#mse4-storage)) |
| `MAIN.s_pass` (+ `MAIN.cache_hitpass`) | Passed requests; hit-for-pass inside | Trend: a large pass share | `varnishlog -g request -q 'VCL_call eq "PASS"'`; cookies and `Authorization` ([caching-policy.md](caching-policy.md)) |
| `MAIN.cache_hitmiss` | Lookups that found a hit-for-miss marker (uncacheable response) | Large share of misses on URLs you expect cached | `varnishlog -g request -q 'HitMiss'`, then fix origin headers |

### Backends

Per-backend detail and probe setup: [backends.md](backends.md).

| Counter | Meaning | Alarm | Do |
|---|---|---|---|
| `MAIN.fetch_failed` | Fetches that failed for any reason (503 unless grace saves it) | Warn on increase | `varnishlog -g request -q 'FetchError'`, table in [troubleshooting.md](troubleshooting.md#503-and-backend-fetch-failed) |
| `MAIN.backend_fail` (+ `VBE.<vcl>.<be>.fail_*`) | TCP connect failures, by errno | Warn on increase | Backend up? host/port, firewall, `connect_timeout` |
| `MAIN.backend_unhealthy` | Fetches not attempted: backend sick | Warn on increase | `varnishadm backend.list -p` |
| `MAIN.backend_busy` | Fetches not attempted: `.max_connections` reached | Warn on increase | Raise `.max_connections` or queue with `backend_wait_timeout`/`backend_wait_limit` |
| `VBE.<vcl>.<be>.is_healthy` | Enterprise-only gauge: 1 = healthy now | Page when 0 for every member of a director | `backend.list -p`, probe URL |
| `VBE.<vcl>.<be>.happy` | Probe history bitmap (not a count) | Read it, don't graph it | `backend.list -p` decodes it |

`is_healthy` is 1 for a backend **without a probe**, even if nothing listens (verified on 6.0.18r8): only alert on it for probed backends, and pair it with `fail_*`. The `<vcl>` level is the VCL name (`boot` at startup), so names change with each `vcl.load`; aggregate over it.

### Threads and sessions

Pressure builds in this order: `MAIN.threads` climbs to `thread_pools × thread_pool_max`, then `threads_limited`, then `sess_queued` and `thread_queue_len`, then drops. Dropped work is **not logged**: these counters are the only trace. Model: [architecture.md](architecture.md#threads-and-thread-pools).

| Counter | Meaning | Alarm | Do |
|---|---|---|---|
| `MAIN.threads` | Live worker threads (gauge) | Flat at the maximum (2 × 5000 by default) | Find what holds threads first |
| `MAIN.threads_limited` | A thread was wanted, `thread_pool_max` reached | Warn: rising while `threads` sits at the max | [thread_pool_max](parameters.md#thread_pool_max) if CPU is idle |
| `MAIN.threads_failed` | OS refused a thread | Warn on any increase | `vm.max_map_count`, `TasksMax`, nproc |
| `MAIN.sess_queued`, `MAIN.thread_queue_len` | Work waiting for a thread; current queue | Watch: rising; queue persistently above 0 | [thread_pool_min](parameters.md#thread_pool_min) |
| `MAIN.sess_dropped` | HTTP/1 sessions dropped, queue over `thread_queue_limit` | Page on any increase | Overload: threads or capacity |
| `MAIN.req_dropped` | HTTP/2 streams refused | Page on any increase | Same |
| `MAIN.sess_drop` | Sessions dropped silently (a third, separate counter on 6.0) | Page on any increase | Same |
| `MAIN.sess_fail_emfile` | `accept()` failed: no file descriptors | Page on any increase | Raise `LimitNOFILE`; do not alert on the `MAIN.sess_fail` total (client aborts) |

### Workspaces and VCL

| Counter | Meaning | Alarm | Do |
|---|---|---|---|
| `MAIN.ws_client_overflow` | Client workspace exhausted, or a full header table (`http_max_hdr`) counted the same way; client gets 500/503 (`MAIN.client_resp_500` counts delivery failures) | Warn on increase | Count the header lines ([troubleshooting.md](troubleshooting.md#workspace-overflow)), then [workspace_client](parameters.md#workspace_client) (64k default) |
| `MAIN.ws_backend_overflow` | Backend workspace exhausted; fetch fails or headers dropped | Warn on increase | [workspace_backend](parameters.md#workspace_backend) |
| `MAIN.vcl_fail` | VCL failures (`return (fail)`, VMOD error, workspace in VCL) | Page on increase | `varnishlog -g request -q 'VCL_Error'` |
| `MAIN.losthdr` | Headers dropped: too many lines (`http_max_hdr`) or no workspace; both log `out of workspace` | Warn | `LostHeader` records; count the header lines ([troubleshooting.md](troubleshooting.md#workspace-overflow)) |

Enterprise VMODs (`cookieplus`, `headerplus`, `urlplus`, `jwt`...) allocate from the workspace: an overflow right after a deploy that added one is the usual story ([architecture.md](architecture.md#workspaces-and-why-they-overflow)).

### Memory governor

With MSE4 the governor holds the cache process at `memory_target` by evicting objects. Background and tuning: [mse4.md](mse4.md#the-memory-governor).

| Counter | Meaning | Alarm | Do |
|---|---|---|---|
| `GOV.g_overloaded` | 1 = over target with nothing left to evict | Page | Non-object memory too high: threads, workspaces, book slot tables |
| `GOV.n_enter_overload` | Times it became overloaded | Warn on increase | Same |
| `GOV.n_eviction_failed` | Times it could not evict anything | Warn on increase | `memory_target` too low for the baseline |
| `GOV.g_mem_target` | Effective target in bytes | Compare with RAM or the container limit | A percentage is taken from **host** RAM: set an absolute value in containers ([memory_target](parameters.md#memory_target)) |
| `GOV.g_mem_non_objects` | Governor's estimate of non-object memory | Trend | |
| `MAIN.g_mem_rss` | Child RSS | Close to RAM or the cgroup limit | OOM kill is next: lower `memory_target` |

### MSE4 storage

**On MSE4, `MAIN.n_lru_nuked` stays 0 whatever is evicted.** Read eviction here:

| Counter | Meaning | Alarm |
|---|---|---|
| `MSE4_MEM.c_eviction` | Objects (or persisted chunks) evicted from memory | Trend: high rate = memory too small for the hot set |
| `MSE4_STORE.<book>.<store>.c_segment_prune`, `c_segment_pruned_objects` | Store full: segments pruned, objects evicted from disk | Trend: disk too small for the working set |
| `MSE4.c_removed` | Persisted objects forcefully removed from disk | Trend |
| `MSE4_MEM.g_space` | Bytes left under the target | 0 = governor evicting to hold it |
| `MSE4_STORE.<book>.<store>.online`, `MSE4_BOOK.<book>.online` | 1 = device online | Page on 0 (a book takes its stores with it) |
| `MSE4_STORE.*.*.c_allocation_failure` (+ `_timeout`, `_noslot`), `g_allocation_queue` | Store cannot allocate fast enough, book out of slots | Warn |
| `MSE4_BOOK.*.g_freeslot_queue` | Threads waiting for a free book slot | Warn if above 0 for long: book too small |
| `MSE4_STORE.*.*.c_checksum_verification_failed` | Corrupt chunk read from disk (object removed) | Warn: check the disk |
| `MSE4_BANJRN.*.g_overflow_bans` | Bans that did not fit the ban journal | Warn: objects may be dropped at restart |

I/O latency: `MSE4_STORE.*.*.c_io_read_*` / `c_io_write_*` are buckets from 10us to 1s; a shift to the slow buckets means a struggling device. Full list and drills: [mse4.md](mse4.md#counters-to-watch).

### Cluster

`cluster.vcl` keeps its stats under `KVSTORE.cluster_stats.<vcl>.*` (`boot` for the startup VCL):

| Counter | Rising means |
|---|---|
| `KVSTORE.cluster_stats.*.error_token` | Token differs between nodes, or two clusters overlap |
| `KVSTORE.cluster_stats.*.error_unhealthy` | No cluster node at all is healthy in this node's view; stays 0 when only peers are sick or membership is one-sided (check in [cluster.md](cluster.md#which-node-fetched-trace-logs-counters)) |
| `KVSTORE.cluster_stats.*.error_fallback_limit` | Node-to-node fetches keep failing |
| `KVSTORE.cluster_stats.*.self_identified` | Gauge: 1 once the node found itself in the list |

Cluster offload: sum `ACCG.cluster.*` keys across nodes (origin fetches per client request). Routing proof with `X-Cluster-Trace`: [cluster.md](cluster.md#which-node-fetched-trace-logs-counters).

## Alerting summary

| Severity | Condition (increase over 5–10 min unless a gauge) |
|---|---|
| Page | `MGT.child_panic`, `MGT.child_died`, `MAIN.sess_dropped`, `MAIN.req_dropped`, `MAIN.sess_drop`, `MAIN.sess_fail_emfile`, `MAIN.vcl_fail`; `GOV.g_overloaded == 1`; any `*.online == 0`; all probed members of a director with `is_healthy == 0`; `LICENSE.expiry` non-zero and below the renewal lead time; client port not answering (external probe) |
| Warn | `MAIN.fetch_failed`, `MAIN.backend_fail`, `MAIN.backend_unhealthy`, `MAIN.backend_busy`, `MAIN.threads_limited`, `MAIN.threads_failed`, `MAIN.ws_client_overflow`, `MAIN.ws_backend_overflow`, `MAIN.losthdr`, `GOV.n_enter_overload`, `GOV.n_eviction_failed`, MSE4 allocation failures, checksum failures, `g_overflow_bans > 0`, cluster `error_*` |
| Watch | `MAIN.sess_queued`, `MAIN.thread_queue_len`, offload, hit ratio, `MSE4_MEM.c_eviction` and segment prunes, `MAIN.g_mem_rss` against the limit |

## Export with varnish-otel

`varnish-otel` ships every counter (and log-derived latency histograms, logs and traces) to Prometheus or any OTLP backend; do not write scrapers around `varnishstat -j`. Names: `LICENSE.expiry` → `varnish_license_expiry`, `GOV.g_overloaded` → `varnish_gov_g_overloaded`, `MSE4_STORE.b1.s1.online` → `varnish_mse4_store_online{mse4_book="b1",mse4_store="s1"}`, `VBE.*.is_healthy` → `varnish_backend_is_healthy{backend_name,vcl}`. Mapping table, PromQL and setup: [otel.md](otel.md#metric-names-and-promql).

## Misleading on Enterprise

- `MAIN.n_lru_nuked`, `MAIN.n_lru_limited`: LRU of `-s malloc`/`file` storage; on MSE4 `n_lru_nuked` stays 0 while objects are evicted (proved by a VTC in [mse4.md](mse4.md#counters-to-watch)).
- `SMA.*` (`SMA.s0`, `SMA.Transient`): exist only with `-s malloc`. With MSE4, Transient is MSE4's own (`varnishadm storage.list` shows `storage.Transient = mse4_transient`); pass and synthetic bodies are counted in `MSE4_MEM.g_bytes_pass` and `MSE4_MEM.g_bytes_synthetic`, under the governor.
- `MSE4_MEM.c_memcache_hit` / `c_memcache_miss`: inflated (known issue).
- `MAIN.ws_session_overflow`, `MAIN.ws_thread_overflow`: rare; same fix pattern as the client/backend ones.
- `MAIN.backend_tls_sess_new` / `backend_tls_sess_reuse`: backend TLS session reuse, drill-down only. Client TLS failures have no counter: read the session log ([logging.md](logging.md#enterprise-records-and-where-they-appear)).
- `ACCG.<namespace>.<key>.*`: per-tenant accounting from vmod `accounting` (and `cluster.vcl`); graph them only if you set up accounting keys.
- `KVSTORE.vha6_stats.*`: VHA replication ([add-ons.md](add-ons.md)).
- 9.x names that do not exist on 6.0: `s_bgfetch`, `beresp_uncacheable`, `beresp_shortlived`, `n_pipe`, the `bc_*` backend-close family and the per-backend `rx_*`/`tx_*`/`closed` counters. Dashboards imported from Varnish Cache 9 show them empty.

## Developer-only counters

Do not graph or alert on these; exclude them from exporters.

- `LCK.*`, `MEMPOOL.*`, `WAITER.*`, `COND.*`: locks, memory pools, waiter and condition-variable internals.
- `MAIN.hcb_*`, `MAIN.shm_*`, `MAIN.summs`, `MAIN.n_vampireobject`, `MAIN.n_objectcore`, `MAIN.n_objecthead`, `MAIN.exp_mailed`/`exp_received`, `MAIN.task_track_*`, `MAIN.vgs_msg_*`: internal bookkeeping.
- `ACCG_DIAG.*`, `MSE4_LRU.*`, `MSE4_STORE.*.*.g_reserve_*`, `MSE4_BOOK.*.c_io_*`: engine internals.

Drill-down only (useful while investigating, not for dashboards): `MAIN.sc_*` session-close reasons, `VBE.*.fail_*` and connection counters, `MAIN.fetch_*` body framing, `MAIN.n_gzip`/`n_gunzip`, `MSE4_CAT.*` per category.

Further reading: <https://docs.varnish-software.com/varnish-enterprise/monitoring/>

# varnishd parameters on Enterprise 6.0: the few worth changing

How to set, persist and inspect runtime parameters, then the 15 that come up in real Enterprise operations, each tied to the counter or log record that justifies touching it. Defaults are from `varnishd -x parameter` on 6.0.18r8; several differ from Varnish Cache 9.x (`thread_pool_stack` 48k, workspaces 64k, no `vcc_feature`, no `pcre2_*`).
Read this when a counter in [metrics.md](metrics.md) or a log record points at a limit, when sizing memory for MSE4, before editing the service's command line, or when someone proposes "tuning" without data.

## Contents

- [Before touching parameters](#before-touching-parameters)
- [Set, persist, inspect](#set-persist-inspect)
- [The 15 parameters worth knowing](#the-15-parameters-worth-knowing)
  - [memory_target](#memory_target)
  - [thread_pool_min](#thread_pool_min)
  - [thread_pool_max](#thread_pool_max)
  - [thread_pool_stack](#thread_pool_stack)
  - [workspace_client](#workspace_client)
  - [workspace_backend](#workspace_backend)
  - [timeout_idle](#timeout_idle)
  - [first_byte_timeout](#first_byte_timeout)
  - [connect_timeout](#connect_timeout)
  - [last_byte_timeout](#last_byte_timeout)
  - [vsl_space](#vsl_space)
  - [feature](#feature)
  - [http_req_hdr_len and the header limits](#http_req_hdr_len-and-the-header-limits)
  - [shutdown_delay and shutdown_close](#shutdown_delay-and-shutdown_close)
  - [license_early_warn](#license_early_warn)
- [Rarely needed](#rarely-needed)
- [Do not touch](#do-not-touch)

## Before touching parameters

- The defaults are fine for most sites. Change a parameter only when a counter or log record shows the problem, one at a time, and record why.
- The biggest sizing decision is storage and memory: `-s mse4` (one storage only) plus `memory_target`, an absolute value in containers. See [mse4.md](mse4.md) and [memory_target](#memory_target).
- Fix the cause before raising a limit: the oversized cookie before `workspace_client`, the slow backend before `thread_pool_max`. Enterprise VMODs (`cookieplus`, `headerplus`, `urlplus`, `jwt`, ...) also allocate from the workspace.
- Memory cost of threads and workspaces: [architecture.md](architecture.md#threads-and-thread-pools), [architecture.md](architecture.md#workspaces-and-why-they-overflow).

## Set, persist, inspect

| Goal | Command |
|---|---|
| Persist (survives restart) | `-p name=value` on the varnishd command line (service drop-in, see [getting-started.md](getting-started.md)) |
| Change live | `varnishadm param.set name value` (lost at restart) |
| See all non-default values | `varnishadm param.show changed` |
| See one parameter with its default and docs | `varnishadm param.show name` |
| Restore the default | `varnishadm param.reset name` |
| List every parameter with defaults and flags | `varnishd -x parameter` |
| Lock parameters against CLI changes | `-r name[,name...]` on the command line |

Rules:

- Apply live with `param.set`, then copy the same value into the command line. Otherwise the next restart silently reverts it.
- A VCL reload (`varnishreload`) only loads VCL. It never applies `-p`, `-a`, `-s`, `-j` or `-A` changes.
- Listeners (`-a`), storage (`-s`), jail (`-j`), TLS config (`-A`) and `must_restart` parameters need a full restart. That empties memory-only MSE4; persisted MSE4 revives its objects ([mse4.md](mse4.md#restarts-and-persistence)).
- Flags in `varnishd -x parameter` / `param.show name`:
  - `delayed`: accepted live, takes effect gradually (new threads, new requests).
  - `must_restart`: accepted live (`Change will take effect when child is restarted`), applied only after a restart.
  - `must_reload`: applies to the next VCL load.
  - `obj_sticky`: applies only to objects created after the change.
  - `experimental` / `wizard`: you need a very good reason. Several common Enterprise parameters carry `experimental` (`thread_pools`, `thread_queue_limit`, `timeout_req`, `nuke_limit`); that flag alone is not a reason to avoid them.
- Some parameters are command line only (`numa_aware`, `reuseport`): `param.set` answers `parameter "<name>" is protected`.
- `-r` gives the same `is protected` error for anything you list. Lock the code-loading ones: `-r vcc_allow_inline_c,vcc_unsafe_path,cc_command,vmod_path` ([security.md](security.md)).
- `param.show changed` lists `scoreboard_enable on` on a default install (deprecated alias of `thread_pool_track`); ignore it.
- Size suffixes: `b`, `k`, `m`, `g` (`128k`, `256M`). Times are seconds (`5`, `0.5`).

Example command line with validated changes:

```sh
varnishd -a :80 -f /etc/varnish/default.vcl -s mse4 \
    -p memory_target=24g -p thread_pool_min=300 -p feature=+http2 \
    -r vcc_allow_inline_c,vcc_unsafe_path,cc_command,vmod_path
varnishadm param.show changed      # confirm after the restart
```

Further reading: <https://docs.varnish-software.com/varnish-enterprise/features/timeouts/>, <https://docs.varnish-software.com/varnish-enterprise/features/memory_governor/>

## The 15 parameters worth knowing

Ranges marked **rule of thumb** are field practice, not numbers from the Varnish docs.

### memory_target

- Default: `80.00%`. Minimum `1M`. Live OK. Enterprise only.
- Controls: the memory the cache process may use (anonymous RSS: objects plus workspaces, stacks, book tables). The MSE4 memory governor evicts objects to stay there ([mse4.md](mse4.md#the-memory-governor)). Only acts with MSE4 (or MSE3) as storage.
- Change when: OOM kills, `GOV.g_overloaded` = 1, `GOV.n_eviction_failed` rising (target below the baseline), free RAM at peak far from what you expected; **always** in containers.
- Value: an absolute size. **A percentage is of the host's physical RAM, not of the container's limit**: in an 8 GB container on a 64 GB host, 80% means about 51 GB and the child gets OOM-killed. Set `6g` there and check `GOV.g_mem_target`. Bare metal: start at the default 80% (consider `50%` on small or shared hosts), raise while free memory at peak allows. `-2g` = all RAM but 2 GB.
- Set: `varnishadm param.set memory_target 24g`, then `-p memory_target=24g`.

### thread_pool_min

- Default: `100` threads per pool (`thread_pools` 2, so 200 total). Flag `delayed`, live OK.
- Controls: threads kept alive per pool, ready for bursts. Spawning threads under load is slow.
- Change when: `MAIN.sess_queued` keeps rising or `MAIN.thread_queue_len` > 0 at peak, while `MAIN.threads` is still far below `thread_pools x thread_pool_max`.
- Value: `thread_pools x thread_pool_min` at least the normal peak of `MAIN.threads`. A few hundred per pool is a common **rule of thumb**. Prefer raising this over `thread_queue_limit`.
- Set: `varnishadm param.set thread_pool_min 300`, then `-p thread_pool_min=300`.

### thread_pool_max

- Default: `5000` threads per pool. Flag `delayed`, live OK.
- Controls: hard cap per pool. Beyond it, work queues, then is dropped.
- Change when: `MAIN.threads_limited` rises while `MAIN.threads` sits near `thread_pools x thread_pool_max`, followed by `MAIN.sess_queued`, then `MAIN.sess_dropped`/`MAIN.req_dropped`, with CPU to spare. First find what holds the threads: `varnishscoreboard` shows each busy thread and what it waits on; slow backends (`Timestamp Beresp` in `varnishlog -b`, FetchError), the waiting list (`MAIN.busy_sleep`).
- Value: 5000 to 10000. Each thread costs `thread_pool_stack` plus workspaces, and that memory counts against `memory_target`.
- Not this parameter: `MAIN.threads_failed` > 0 means the OS refused to create threads. Raise `vm.max_map_count` and check nproc/pids/`TasksMax`.
- Set: `varnishadm param.set thread_pool_max 10000`, then `-p thread_pool_max=10000`.

### thread_pool_stack

- Default: `48k` (Cache 9.x: 80k). Minimum `16k`. Flag `delayed`: only new threads get the new size.
- Controls: stack size of each worker thread.
- Change when: `MGT.child_panic` increments and `varnishadm panic.show` contains `THIS PROBABLY IS A STACK OVERFLOW - check thread_pool_stack parameter`. Deep ESI, regex-heavy VCL and some VMODs need more; the WAF add-on needs `96k`.
- Value: grow in steps: `64k`, `96k`, `128k`. Stop once the panics stop.
- Set: `-p thread_pool_stack=96k` and restart, so every thread gets it.

### workspace_client

- Default: `64k` (Cache 9.x: 96k). Minimum `9k`. Flag `delayed`, live OK for new requests.
- Controls: per-request scratch memory for client-side headers, VCL strings and VMOD allocations ([architecture.md](architecture.md#workspaces-and-why-they-overflow)).
- Change when: `MAIN.ws_client_overflow` > 0 and rising; VSL `VCL_Error` or `Error` mentioning workspace; clients get 500/503. First rule out a full header table, which logs the same `out of workspace` and counts the same counter: if the failing request carries `http_max_hdr` − 5 header lines, raise `http_max_hdr` instead ([troubleshooting.md](troubleshooting.md#workspace-overflow)).
- Find the cause first: `varnishlog -g request -q 'VCL_Error ~ "(?i)workspace" or Error ~ "(?i)workspace"'`. Typical culprits: huge Cookie/JWT headers, many header rewrites, `cookieplus`/`headerplus`/`jwt` on big inputs, `cluster.vcl` headers (a little).
- Value: `96k`, `128k`, `192k` (**rule of thumb**). Cost = size x concurrent requests.
- Set: `varnishadm param.set workspace_client 128k`, then `-p workspace_client=128k`.

### workspace_backend

- Default: `64k`. Minimum `1k`. Flag `delayed`, live OK.
- Controls: per-fetch scratch memory for `bereq`/`beresp` headers and backend-side VCL. Retries reuse the same workspace.
- Change when: `MAIN.ws_backend_overflow` > 0 and rising; `FetchError` mentioning workspace followed by a 503 from `vcl_backend_error`; `LostHeader` on backend transactions.
- Value: same steps as `workspace_client` (**rule of thumb**).
- Set: `varnishadm param.set workspace_backend 128k`, then `-p workspace_backend=128k`.

### timeout_idle

- Default: `5` seconds. Live OK. Per session in VCL: `sess.timeout_idle`.
- Controls: how long an idle client connection (between requests) stays open.
- Change when: Varnish sits behind a load balancer or TLS terminator that reuses connections: `MAIN.sc_rx_timeout` high, LB logs 502 or resets.
- Value: slightly above the LB's idle timeout, so the LB closes first (**rule of thumb**). Keep it short for direct internet clients.
- Set: `varnishadm param.set timeout_idle 65`, then `-p timeout_idle=65`.

### first_byte_timeout

- Default: `60` seconds. Live OK. Overridden by backend `.first_byte_timeout` and `bereq.first_byte_timeout`; prefer those.
- Controls: wait for the first byte of the backend response.
- Change when: `FetchError` first-byte timeouts and rising `MAIN.fetch_failed` for a legitimately slow backend, or lower it to fail fast and serve from grace.
- Value: per backend in VCL ([backends.md](backends.md)). Sibling: `between_bytes_timeout` (60 s).

### connect_timeout

- Default: `3.5` seconds. Live OK. Overridden by backend `.connect_timeout` and `bereq.connect_timeout`.
- Controls: TCP connect wait for a backend.
- Change when: `FetchError` with errno 110 (connection timed out), `MAIN.backend_fail` or `VBE.<vcl>.<backend>.fail_etimedout` rising for a remote backend. Lower it on a LAN for faster failover.
- Value: about 1 s on a LAN, a few seconds over WAN (**rule of thumb**). Set it per backend.

### last_byte_timeout

- Default: `0` (wait forever). Live OK. Enterprise only. Per backend `.last_byte_timeout`, per fetch `bereq.last_byte_timeout`.
- Controls: maximum time for the **whole** backend response, unlike `between_bytes_timeout`, which a slow trickle never trips.
- Change when: fetches that stream for minutes hold threads (`varnishscoreboard`, long `Timestamp BerespBody`), or a backend dribbles a few bytes at a time.
- Value: above the slowest legitimate full download, per backend in VCL rather than globally.

### vsl_space

- Default: `80M`. Range `1M` to `4G`. Flag `must_restart`. Shortcut: `-l <size>`.
- Controls: size of the shared-memory log ring that `varnishlog`, `varnishncsa` and `varnish-otel` read.
- Change when: readers overrun (`Log overrun`, missing `varnishncsa` lines, a capture covers only seconds). See [logging.md](logging.md).
- Value: `256M` to `1G` on busy servers (**rule of thumb**); raise the memlock limit and the workdir filesystem size with it.
- Set: `-p vsl_space=512M`, then restart.

### feature

- Default: `+https_scheme,+validate_client_responses,+validate_backend_requests,+vcl_req_reset,+vcl_ban`. HTTP/2 is off.
- Controls: on/off bits. Always use `+bit`/`-bit`, never retype the whole list: `varnishadm param.set feature +http2` works live; persist with `-p feature=+http2`.
- Bits worth knowing:
  - `+http2`: HTTP/2 for clients ([tls-http2.md](tls-http2.md)).
  - `vcl_ban` (on): allows `ban()` from VCL. With `-vcl_ban`, a VCL `ban()` fails the request (`VCL_Error ban(): Feature flag vcl_ban is off`, 503, `MAIN.vcl_fail`). Turn it off to force bans through the CLI only.
  - `+strict_governor`: let the memory governor fail new object allocations while overloaded ([mse4.md](mse4.md#the-memory-governor)).
  - `+http_date_postel` (lenient date parsing), `esi_*` bits (tolerate non-XML ESI).

### http_req_hdr_len and the header limits

- Defaults: `http_req_hdr_len` `8k` (one request header), `http_req_size` `32k` (all request headers), `http_max_hdr` `64` (header lines). Backend side: `http_resp_hdr_len` `8k`, `http_resp_size` `32k`. All live OK.
- Change when: legitimate clients get 400 because of large Cookie/JWT headers (`MAIN.client_req_400`, VSL `BogoHeader`), or backends send very large or many headers (`FetchError` http format error, `LostHeader`, `MAIN.losthdr`).
- `http_max_hdr` only: `LostHeader` + `Error out of workspace (req)` on a transaction that already has `http_max_hdr` − 5 header lines (59 at the default): VCL added one header too many. Raise it to `128`; workspace parameters do not help.
- Value: `16k` to `32k` per header (**rule of thumb**); `http_req_size` must cover all headers together. Raise `workspace_client` or `workspace_backend` to match (the 64k defaults leave little room).
- Set: `-p http_req_hdr_len=16k -p http_req_size=64k -p workspace_client=160k`.

### shutdown_delay and shutdown_close

- Defaults: `shutdown_delay` `0` (stop at once), `shutdown_close` `off`. Enterprise only.
- Controls: on SIGTERM, wait `shutdown_delay` seconds before stopping; with `shutdown_close` on, close the listen sockets during that wait so new connections go elsewhere while in-flight requests finish.
- Change when: a load balancer or Kubernetes sends traffic during restarts and clients see resets.
- Value: a little longer than the load balancer's health check needs to mark the node down (**rule of thumb**: 5 to 15 s). Keep the service manager's stop timeout above it.
- Set: `-p shutdown_delay=10 -p shutdown_close=on`.

### license_early_warn

- Default: `30` days. `0` disables. Enterprise only.
- Controls: from this many days before license expiry, varnishd logs a warning once a day.
- Change when: your renewal process needs a longer lead time. Logs are not monitoring: also alert on the `LICENSE.expiry` counter (seconds left; 0 on licenses without expiry) ([metrics.md](metrics.md)).
- Related: `exit_no_license` (off): with on, varnishd exits at startup when no license is found, instead of running with closed listen sockets ([architecture.md](architecture.md#license-gating)).

## Rarely needed

Leave these at their defaults (6.0.18r8 values in parentheses) unless the stated symptom appears.

Threads, acceptor, timeouts:
- `thread_pools` (2): keep 2; with `numa_aware` on a host with more NUMA nodes, Varnish raises it itself.
- `thread_queue_limit` (20): per-pool queue before `sess_dropped`/`req_dropped`. Raise `thread_pool_min` instead.
- `thread_pool_timeout` (300 s), `thread_pool_reserve` (0 = auto).
- `thread_pool_track` (on) and `vst_space` (10M, must restart): what `varnishscoreboard` reads. Keep on.
- `timeout_req` (5 s, experimental): time to receive a request's headers; slow-loris guard. `timeout_reqbody` (0 = off): same for the body.
- `send_timeout` (600 s), `idle_send_timeout` (60 s): delivery to slow clients.
- `between_bytes_timeout` (60 s), `backend_idle_timeout` (60 s, keep below the backend's keep-alive), `pipe_timeout` (60 s), `tls_handshake_timeout` (8 s).
- `backend_wait_limit` / `backend_wait_timeout` (0): queue fetches at `.max_connections`; prefer per backend ([backends.md](backends.md)).
- `listen_depth` (1024, must restart), `accept_filter` (off), `tcp_fastopen` (off), `tcp_keepalive_time` (7200 s), `prefer_ipv6` (off).
- `cli_timeout` (60 s), `startup_timeout` (600 s): raise only if huge VCL loads or child start time out.

Cache policy (set in VCL instead, [caching-policy.md](caching-policy.md)):
- `default_ttl` (120 s), `default_grace` (10 s), `default_keep` (0): fallbacks when neither backend nor VCL sets them.
- `uncacheable_ttl` (120 s): hit-for-miss lifetime in the built-in VCL.
- `shortlived` (10 s): objects below it are memory-only.
- `max_restarts` (4) / `max_retries` (4): loop guards; `cluster.vcl`'s `fallback` relies on `max_retries` ([cluster.md](cluster.md#options)).
- `max_esi_depth` (5), `esi_limit` (10: ESI fragments fetched in parallel per level).
- `transit_buffer` (0 = off): caps how far a pass fetch runs ahead of a slow client; prefer `beresp.transit_buffer` in VCL.
- `nuke_limit` (50) and `lru_interval` (2 s): LRU for `-s malloc`; MSE4 evicts on its own ([mse4.md](mse4.md#counters-to-watch)).
- `rush_exponent` (3), `clock_skew` (10 s).

Bans ([invalidation.md](invalidation.md)):
- `ban_lurker_age` (60 s), `ban_lurker_batch` (1000), `ban_lurker_sleep` (0.010 s): touch only when `MAIN.bans` minus `MAIN.bans_completed` keeps growing.
- `ban_cutoff` (0 = off), `ban_dups` (on).

HTTP, compression, HTTP/2, TLS:
- `http_gzip_support` (on), `http_brotli_support` (on, Enterprise), `http_range_support` (on), `gzip_level` (6).
- `h2_max_concurrent_streams` (100), `h2_initial_window_size` (65535b), `h2_max_frame_size` (16k), `h2_header_table_size` (4k), `h2_max_header_list_size` (0b = 150% of `http_req_size`; exceeding it closes the whole connection), `h2_rapid_reset` (1 s) / `h2_rapid_reset_limit` (100) / `h2_rapid_reset_period` (60 s), `h2_window_timeout` (5 s). See [tls-http2.md](tls-http2.md).
- `ssl_buffer` (20k), `tls_ja3` (off), `tls_err_dup_servername` (off), `backend_tls_sess_cache` (30), `tls_ocsp_auto` (off) and the other `tls_ocsp_*` for OCSP stapling.

Workspaces, logging, VCL, management:
- `workspace_session` (0.75k) / `workspace_thread` (2k): only if `MAIN.ws_session_overflow` / `MAIN.ws_thread_overflow` rise.
- `vsl_mask` (hides Debug, Obj*, VCL_trace, ExpKill, WorkThread, Hash, VfpAcct, H2*, Nodes, ReqTarget, MSE4_Eviction): unmask with `+Tag` while debugging. `vsl_buffer` (4k).
- `vcc_allow_inline_c` (off), `vcc_err_unref` (off: unused subs and backends compile silently; `on` for 9.x-style strictness), `vcc_unsafe_path` (on): VCL compiler switches; lock with `-r` ([security.md](security.md)).
- `vcl_path` / `vmod_path` (`/etc/varnish:/usr/share/varnish-plus/vcl`, `/usr/lib/varnish-plus/vmods`), `cc_command`.
- `vcl_cooldown` (600 s), `max_vcl` (100) / `max_vcl_handling` (1 = warn): discard old VCLs.
- `auto_restart` (on), `ping_interval` (3 s, must restart), `cli_limit` (128k).
- `pcre_match_limit` (10000) / `pcre_match_limit_recursion` (20): regex guards (PCRE1 on 6.0).
- `license_verify` (off): load the license, print its status, exit. `exit_no_license` (off): see [license_early_warn](#license_early_warn).
- `nodes_read_delay` (0.05 s): vmod `nodes` waits this long after a file change before re-reading it.
- `slicer_read_ahead` (1), `slicer_excess_ratio` (0.5): vmod `slicer`.
- `tolerate_unsupported_bans` (off): only when a persisted cache from another version refuses to start with `unsupported ban(s) detected in persisted storage`.

## Do not touch

Change only on Varnish Software support's request:

- `numa_aware` and `reuseport` (off, experimental, command line only): NUMA-aware pools on multi-socket hosts. Need kernel support (`SO_ATTACH_REUSEPORT_EBPF`, `BPF_FUNC_get_numa_node_id`) and at least one NIC per NUMA node; test on one host before a fleet. Docs: <https://docs.varnish-software.com/varnish-enterprise/features/numa/>
- Memory governor internals: `memory_arenas` (must restart, experimental), `memory_eviction_factor`, `memory_eviction_max_items`, `memory_stat_interval`.
- Allocator and internals: `yalloc_*`, `ykey_mem_*`, `object_mutex_slots`, `ban_start_lists`, `epitaphs`, `crypto_buffer`, `pool_*`, `fetch_chunksize`, `fetch_maxchunksize`, `gzip_buffer`, `gzip_memlevel`, `esi_iovs`, `critbit_cooloff`, `thread_pool_add_delay`, `thread_pool_destroy_delay`, `thread_pool_fail_delay`, `thread_pool_watchdog`, `thread_stats_rate`, `timeout_linger`, `acceptor_sleep_*`, `ban_lurker_holdoff`, `backend_cooloff`, `backend_local_error_holddown`, `backend_remote_error_holddown`.
- `vsm_space`, `vsm_publish_interval`, `vsm_free_cooldown`, `shm_reclen`, `vsl_reclen` (4084b, already the maximum).
- `debug` and `experimental` bits, `allow_exec`, `scoreboard_active`.

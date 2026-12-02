# varnishd parameters: the few worth changing

How to set, persist and inspect runtime parameters, then the 12 that come up in real operations, each tied to the counter or log record that justifies touching it. Defaults are from `varnishd -x parameter` on 9.1.0.
Read this when a counter in [metrics.md](metrics.md) or a log record points at a limit, before editing the systemd unit, or when someone proposes "tuning" without data.

## Contents

- [Before touching parameters](#before-touching-parameters)
- [Set, persist, inspect](#set-persist-inspect)
- [The 12 parameters worth knowing](#the-12-parameters-worth-knowing)
  - [thread_pool_min](#thread_pool_min)
  - [thread_pool_max](#thread_pool_max)
  - [thread_pool_stack](#thread_pool_stack)
  - [workspace_client](#workspace_client)
  - [workspace_backend](#workspace_backend)
  - [timeout_idle](#timeout_idle)
  - [first_byte_timeout](#first_byte_timeout)
  - [connect_timeout](#connect_timeout)
  - [vsl_space](#vsl_space)
  - [feature](#feature)
  - [http_req_hdr_len and the header limits](#http_req_hdr_len-and-the-header-limits)
  - [transit_buffer](#transit_buffer)
- [Rarely needed](#rarely-needed)
- [Do not touch](#do-not-touch)

## Before touching parameters

- The defaults are fine for most sites. Change a parameter only when a counter or log record shows the problem, change one at a time, and record why.
- The biggest sizing decision is not a parameter: it is `-s malloc,<size>` for the cache, plus `-s Transient=malloc,<size>` to cap Transient storage, which is unbounded by default. See [architecture.md](architecture.md#storage).
- Fix the cause before raising a limit: the oversized cookie before `workspace_client`, the slow backend before `thread_pool_max`.
- Memory cost of threads and workspaces: [architecture.md](architecture.md#threads-and-thread-pools), [architecture.md](architecture.md#workspaces-and-why-they-overflow).

## Set, persist, inspect

| Goal | Command |
|---|---|
| Persist (survives restart) | `-p name=value` on the varnishd command line, in a systemd drop-in |
| Change live | `varnishadm param.set name value` (lost at restart) |
| See all non-default values | `varnishadm param.show changed` |
| See one parameter with its default and docs | `varnishadm param.show name` |
| Restore the default | `varnishadm param.reset name` |
| List every parameter with defaults and flags | `varnishd -x parameter` |
| Lock a parameter against CLI changes | `-r name[,name...]` on the command line |

Persist with a drop-in (full procedure in [getting-started.md](getting-started.md#change-ports-cache-size-or-parameters)):

```sh
sudo systemctl edit varnish
```

```ini
# <param>=<value>: a parameter you already validated with param.set, per its "Change when" symptom below
[Service]
ExecStart=
ExecStart=/usr/sbin/varnishd -a :80 -a localhost:8443,PROXY -f /etc/varnish/default.vcl \
    -P %t/%N/varnishd.pid -p feature=+http2 -s malloc,4g -s Transient=malloc,512m \
    -p <param>=<value> \
    -r vcc_feature,cc_command,vmod_path
```

```sh
sudo systemctl restart varnish   # restart empties a malloc cache
varnishadm param.show changed     # confirm
```

Rules:
- Apply live with `param.set` to avoid a restart, then copy the same value into the drop-in. Otherwise the next restart silently reverts it.
- `systemctl reload varnish` (varnishreload) only loads VCL. It never applies `-p`, `-a`, `-s`, `-j` or `-A` changes.
- Listeners (`-a`), storage (`-s`), jail (`-j`), TLS config (`-A`) and parameters flagged `must_restart` need a full restart, which empties memory storage.
- Flags in `varnishd -x parameter` / `param.show name`:
  - `delayed`: accepted live, takes effect gradually (new threads, new requests).
  - `must_restart`: accepted live, applied only after a restart.
  - `obj_sticky`: applies only to objects created after the change.
  - `experimental` / `wizard`: you need a very good reason.
- `-r` makes a parameter read-only; `param.set` then fails with `parameter "<name>" is protected`. Lock `vcc_feature`, `cc_command` and `vmod_path` so a CLI user cannot turn on inline C or load arbitrary code ([security.md](security.md)).
- Docker: append the same `-p` flags to the container command ([docker.md](docker.md)).
- Size suffixes: `b`, `k`, `m`, `g` (e.g. `128k`, `256M`). Times are seconds (`5`, `0.5`).

Further reading: [varnishd reference, parameter list](https://www.varnish.org/docs/reference/varnishd/), [users guide: parameters](https://www.varnish.org/docs/users-guide/params/).

## The 12 parameters worth knowing

Ranges marked **rule of thumb** are field practice, not numbers from the Varnish docs.

### thread_pool_min

- Default: `100` threads per pool (`thread_pools=2`, so 200 total). Flag `delayed`, live OK.
- Controls: threads kept alive per pool, ready for bursts. Spawning threads under load is slow.
- Change when: `MAIN.sess_queued` keeps rising or `MAIN.thread_queue_len` > 0 at peak, while `MAIN.threads` is still far below `thread_pools x thread_pool_max`.
- Value: `thread_pools x thread_pool_min` at least the normal peak of `MAIN.threads` (tuning docs: at least the average number of busy threads). Do not go below 10. A few hundred per pool is a common **rule of thumb**.
- Prefer raising this over `thread_queue_limit`.
- Set: `varnishadm param.set thread_pool_min 300`, then `-p thread_pool_min=300`.

### thread_pool_max

- Default: `5000` threads per pool. Flag `delayed`, live OK.
- Controls: hard cap per pool. Beyond it, work queues, then is dropped.
- Change when: `MAIN.threads_limited` rises while `MAIN.threads` sits near `thread_pools x thread_pool_max`, followed by `MAIN.sess_queued`, then `MAIN.sess_dropped`/`MAIN.req_dropped`, and the CPU still has headroom. First find out what holds the threads: slow backends (`Timestamp Beresp` in `varnishlog -b`, `varnishhist -b`, FetchError), the waitinglist (`MAIN.busy_sleep`).
- Value: 5000 to 10000 (the docs' example is `param.set thread_pool_max 10000`). Each thread costs `thread_pool_stack` plus workspaces, so stay put if RAM is tight. Lower it if Varnish overloads its backends.
- Not this parameter: `MAIN.threads_failed` > 0 means the OS refused to create threads. Raise `vm.max_map_count` (about 2 maps per thread) and check nproc/pids/`TasksMax` limits.
- Set: `varnishadm param.set thread_pool_max 10000`, then `-p thread_pool_max=10000`.

### thread_pool_stack

- Default: `80k` (older tutorials say 48k). Flag `delayed`: only new threads get the new size.
- Controls: stack size of each worker thread.
- Change when: `MGT.child_panic` increments and `varnishadm panic.show` contains `THIS PROBABLY IS A STACK OVERFLOW - check thread_pool_stack parameter`. Deep ESI nesting, regex-heavy VCL and some VMODs need more.
- Value: grow in steps (the parameter text suggests 150-200%): `128k`, then `160k`, then `256k`. Stop once the panics stop.
- Set: `-p thread_pool_stack=128k` and restart, so every thread gets it.

### workspace_client

- Default: `96k` (older tutorials say 64k). Minimum `9k`; HTTP/2 needs at least `20k`. Flag `delayed`, live OK for new requests.
- Controls: per-request scratch memory for client-side headers, VCL string operations and VMOD allocations. See [architecture.md](architecture.md#workspaces-and-why-they-overflow).
- Change when: `MAIN.ws_client_overflow` > 0 and rising; VSL shows `VCL_Error ... out of workspace` or `Error ... Workspace overflow`; clients get 500/503. First rule out a full header table, which logs the same `out of workspace` and counts the same counter: if the failing request carries `http_max_hdr` − 5 header lines, raise `http_max_hdr` instead ([troubleshooting.md](troubleshooting.md#workspace-overflow)).
- Find the cause first: `varnishlog -g request -q 'VCL_Error ~ "(?i)workspace" or Error ~ "(?i)workspace"'`. Typical culprits: huge Cookie/JWT headers, many `regsub`/header rewrites, VMODs that allocate per request.
- Value: 64k steps: `128k`, `192k`, `256k` (**rule of thumb**). Cost = size x concurrent requests, so do not inflate it "just in case".
- Raising `http_req_size` or `vsl_buffer` also needs a larger `workspace_client`.
- Set: `varnishadm param.set workspace_client 128k`, then `-p workspace_client=128k`.

### workspace_backend

- Default: `96k`. Minimum `1k`. Flag `delayed`, live OK.
- Controls: per-fetch scratch memory for `bereq`/`beresp` headers and backend-side VCL. Retries reuse the same workspace.
- Change when: `MAIN.ws_backend_overflow` > 0 and rising; `FetchError` mentioning workspace/overflow followed by a 503 from `vcl_backend_error`; `LostHeader` on backend transactions.
- Value: same steps as `workspace_client`: `128k` to `256k` (**rule of thumb**).
- Set: `varnishadm param.set workspace_backend 128k`, then `-p workspace_backend=128k`.

### timeout_idle

- Default: `5` seconds. Maximum `3600`. Live OK.
- Controls: how long an idle client connection (keep-alive, between requests) stays open.
- Change when: Varnish sits behind a load balancer or TLS terminator that reuses connections. With 5s, Varnish closes connections the LB still wants to reuse: `MAIN.sc_rx_timeout` high, LB logs 502 or connection resets.
- Value: slightly above the LB's idle timeout, so the LB always closes first (**rule of thumb**). Keep it short for direct internet clients (slowloris exposure).
- Set: `varnishadm param.set timeout_idle 65`, then `-p timeout_idle=65`.

### first_byte_timeout

- Default: `60` seconds. Live OK. Overridden by backend `.first_byte_timeout` and `bereq.first_byte_timeout` in VCL; prefer those.
- Controls: wait for the first byte of the backend response.
- Change when: `FetchError` first-byte timeouts and rising `MAIN.fetch_failed` for a backend that is legitimately slow (reports, exports). Or lower it to fail fast and serve stale content from grace.
- Value: depends on the backend. Set it per backend in VCL ([backends.md](backends.md#timeouts-and-connection-limits)), not globally.
- Sibling: `between_bytes_timeout` (default `60`), same rule, VCL `.between_bytes_timeout`.

### connect_timeout

- Default: `3.5` seconds. Live OK. Overridden by backend `.connect_timeout` and `bereq.connect_timeout`.
- Controls: TCP connect wait for a backend connection.
- Change when: `FetchError` with `Connection timed out`, `MAIN.backend_fail` or `VBE.<vcl>.<backend>.fail_etimedout` rising for a remote (WAN, cross-region) backend. Lower it on a LAN so failover is faster.
- Value: about 1s on a LAN, a few seconds over WAN (**rule of thumb**). Set it per backend in VCL.

### vsl_space

- Default: `80M`. Range `1M` to `4G`. Flag `must_restart`. Shortcut: `-l <size>`.
- Controls: size of the shared-memory log ring that varnishlog, varnishncsa and varnish-otel read.
- Change when: readers overrun: `Log overrun` on stderr, missing varnishncsa lines, a captured `varnishlog` covers only seconds on a busy server. See [logging.md](logging.md#overruns-and-missing-records).
- Value: `256M` to `1G` on busy servers (**rule of thumb**). Raise `LimitMEMLOCK` in the drop-in too (the packaged unit sets `100M`, sized for 80M), and make sure the workdir filesystem (`/var/lib/varnish`, often tmpfs) has room.
- Set: `-p vsl_space=512M` plus a `LimitMEMLOCK=` of vsl_space plus headroom in the drop-in, then restart.

### feature

- Default: `none,+https_scheme,+validate_headers,+vcl_req_reset`. HTTP/2 is off in varnishd itself; the packaged unit and the Docker image add `-p feature=+http2`.
- Controls: on/off bits for minor features.
- Change when: clients or the TLS terminator should speak HTTP/2 to Varnish (h2c, or ALPN with built-in TLS). Keep `workspace_client` >= 20k. Details: [tls-http2.md](tls-http2.md#http2).
- How: always use `+bit`/`-bit`, never retype the whole list: `varnishadm param.set feature +http2` works live; persist with `-p feature=+http2`. A hand-written `ExecStart` that drops it silently disables HTTP/2.
- Other bits worth knowing: `+http_date_postel` (lenient Date/Expires parsing), `esi_*` bits (tolerate non-XML ESI). The rest are niche.

### http_req_hdr_len and the header limits

- Defaults: `http_req_hdr_len` `8k` (one request header), `http_req_size` `32k` (all request headers), `http_max_hdr` `64` (header lines, both sides). Backend side: `http_resp_hdr_len` `8k`, `http_resp_size` `32k`. All live OK.
- Change when:
  - legitimate clients get 400 because of large Cookie/JWT/Authorization headers: `MAIN.client_req_400` rising, VSL `BogoHeader` / `Header too long` / `Too many headers`;
  - backends send very large or very many headers: `FetchError http format error`, `MAIN.losthdr`;
  - `http_max_hdr` only: `LostHeader` + `Error out of workspace (req)` on a transaction that already has `http_max_hdr` − 5 header lines (59 at the default): VCL added one header too many. Raise it to `128`; workspace parameters do not help.
- Value: `16k` to `32k` per header (**rule of thumb**); `http_req_size` must cover all headers combined. Raise `workspace_client` (request side) or `workspace_backend` (response side) to match.
- Set: `-p http_req_hdr_len=16k -p http_req_size=64k -p workspace_client=160k`.

### transit_buffer

- Default: `0b` (no limit). Live OK. Per fetch in VCL: `set beresp.transit_buffer = 1M;` in `vcl_backend_response`, which is the preferred way.
- Controls: how far an uncacheable (pass) fetch may run ahead of a slow client. With 0, the whole body is buffered in Transient storage.
- Change when: large pass downloads to slow clients fill Transient: `SMA.Transient.g_bytes` spikes, `SMA.Transient.c_bytes` grows fast, RSS grows.
- Value: a few hundred KB to a few MB (**rule of thumb**). Trade-off: each slow client keeps its backend connection open until delivery ends.
- Set: in VCL for the large-download routes ([vcl-reference.md](vcl-reference.md)), or `-p transit_buffer=1M` globally.

## Rarely needed

Leave these at their defaults (9.1.0 values in parentheses) unless the stated symptom appears.

Threads and acceptor:
- `thread_pools` (2): no measurable gain from changing it; keep 2.
- `thread_queue_limit` (20): per-pool queue before `sess_dropped`/`req_dropped`. Raise `thread_pool_min` instead.
- `thread_pool_timeout` (300s): delay before idle threads above min are reaped.
- `thread_pool_reserve` (0 = 5% of min): threads reserved for vital work such as backend fetches.
- `thread_pool_add_delay` (0): already 0; a non-zero value is leftover tuning, reset it.
- `listen_depth` (1024, must_restart): accept backlog, capped by `net.core.somaxconn`. Raise both only if `netstat -s` shows listen-queue overflows.
- `accept_filter` (on where supported): can hide malformed requests and block GET/HEAD with a body.
- `tcp_keepalive_time` / `_intvl` / `_probes` (platform defaults): client-side TCP keepalive.
- `tcp_fastopen` (off, must_restart): TCP Fast Open on listeners.
- `prefer_ipv6` (off): pick IPv6 for dual-stack backends.

Client and backend timeouts:
- `send_timeout` (600s): total time to deliver an HTTP/1 response. Raise for huge downloads to slow clients.
- `idle_send_timeout` (60s): maximum stall between two writes to the client.
- `between_bytes_timeout` (60s): see [first_byte_timeout](#first_byte_timeout).
- `backend_idle_timeout` (60s): keep it below the backend's keep-alive timeout if you see `HTC eof` / reused-connection failures.
- `backend_wait_limit` (0) / `backend_wait_timeout` (0s): queue fetches when `.max_connections` is reached (`MAIN.backend_busy`). Prefer per-backend `.wait_limit`/`.wait_timeout` ([backends.md](backends.md#timeouts-and-connection-limits)).
- `backend_local_error_holddown` (10s) / `backend_remote_error_holddown` (0.25s): skip connect attempts after connect errors (`VBE.*.helddown`).
- `pipe_timeout` (60s) / `pipe_task_deadline` (0 = none) / `pipe_sess_max` (0 = unlimited): limits for piped connections such as websockets.
- `tls_handshake_timeout` (8s): built-in TLS handshake limit.
- `cli_timeout` (60s): manager wait for a child CLI reply. Raise only if a huge VCL load times out.
- `startup_timeout` (0 = use cli_timeout): child startup limit.

Cache policy defaults (set these in VCL instead, see [caching-policy.md](caching-policy.md)):
- `default_ttl` (2m), `default_grace` (10s), `default_keep` (0s): fallbacks when neither backend nor VCL sets them.
- `uncacheable_ttl` (2m): hit-for-miss lifetime in the built-in VCL.
- `shortlived` (10s): objects with ttl+grace+keep below this go to Transient.
- `nuke_limit` (50): evictions allowed to make room for one object; if hit, the fetch fails (`MAIN.n_lru_limited`). Enlarge `-s` instead.
- `lru_interval` (2s): minimum time between LRU moves of one object.
- `vary_notice` (10): variant count that triggers a `Notice` log record.
- `max_restarts` (4) / `max_retries` (4): loop guards for `return(restart)` / `return(retry)`.
- `max_esi_depth` (5): nested ESI include limit.
- `rush_exponent` (3): waiting requests woken per completed fetch.
- `clock_skew` (10s) / `clock_step` (1s): backend clock skew tolerance; local clock step accepted before panic.

Bans ([invalidation.md](invalidation.md)):
- `ban_lurker_age` (60s), `ban_lurker_batch` (1000), `ban_lurker_sleep` (0.010s): lurker pacing. Touch only when `MAIN.bans` minus `MAIN.bans_completed` keeps growing.
- `ban_cutoff` (0 = off): expurge long-tail objects to cap the ban list.
- `ban_dups` (on): drop older identical bans.
- `ban_any_variant` (0): non-matching variants checked against bans at lookup.

HTTP, gzip, range:
- `http_req_overflow_status` (0 = close the connection): status to send when `http_req_size` is exceeded.
- `http_gzip_support` (on): store gzipped, gunzip for clients that need it. Leave on.
- `http_range_support` (on): Range requests.
- `gzip_level` (6): compression level.
- `http1_iovs` (64, wizard): write vectors per HTTP/1 send; rising `MAIN.http1_iovs_flush` suggests more.

HTTP/2 ([tls-http2.md](tls-http2.md#http2)):
- `h2_max_concurrent_streams` (100), `h2_initial_window_size` (65535b), `h2_max_frame_size` (16k), `h2_header_table_size` (4k): SETTINGS values.
- `h2_max_header_list_size` (0b = 150% of http_req_size): exceeding it closes the whole connection. Raise `http_req_size` instead.
- `h2_rapid_reset` (1s), `h2_rapid_reset_limit` (100), `h2_rapid_reset_period` (60s): rapid-reset (CVE-2023-44487) protection.
- `h2_window_timeout` (5s): time allowed without window credits (`MAIN.sc_bankrupt`).
- `h2_rxbuf_storage` (Transient, must_restart): storage for HTTP/2 receive buffers.

Built-in TLS:
- `ssl_buffer` (20k): TLS record coalescing buffer.
- `tls_ja3` (off): JA3 client fingerprinting.
- `tls_err_dup_servername` (off): reject a duplicate SNI certificate.
- `tls_cleanup_batch` (100): SSL contexts freed per poll.

Workspaces and logging:
- `workspace_session` (0.75k): raise only if `MAIN.ws_session_overflow` rises (e.g. large PROXY TLVs).
- `workspace_thread` (2k): raise only if `MAIN.ws_thread_overflow` rises.
- `vsl_mask` (hides Debug, Obj*, ExpKill, WorkThread, Hash, VfpAcct, H2*, VdpAcct, ReqTarget): unmask with `+Tag` while debugging.
- `vsl_reclen` (255b): raise if long URLs or headers are cut off in logs.
- `vsl_buffer` (16k): per-task log buffer, taken from the workspace.
- `syslog_cli_traffic` (on): turn off if CLI traffic floods syslog.

VCL, management, safety:
- `vcc_feature` (`none,+err_unref,+unsafe_path`): keep `allow_inline_c` off; lock with `-r vcc_feature`.
- `cc_command`, `vcl_path`, `vmod_path`: compiler command and search paths. Lock `cc_command` and `vmod_path` with `-r`.
- `vcl_cooldown` (600s): time a replaced VCL stays warm.
- `max_vcl` (100) / `max_vcl_handling` (1 = warn): cap on loaded VCLs. Discard old ones (varnishreload does).
- `auto_restart` (on): restart the child after a crash.
- `ping_interval` (3s, must_restart): manager-to-child health ping.
- `panic_buffer` (64k, must_restart), `sigsegv_handler` (on, must_restart): crash reporting.
- `cli_limit` (64k): maximum CLI response size; raise if `vcl.show` output is truncated.
- `pcre2_match_limit` (10000) / `pcre2_depth_limit` (20) / `pcre2_jit_compilation` (on): regex guards and JIT.
- `vsm_free_cooldown` (60s): shared-memory retention after deallocation.

## Do not touch

Developer, wizard or experimental internals; change only on a Varnish developer's request: `acceptor_sleep_decay`, `acceptor_sleep_incr`, `acceptor_sleep_max`, `ban_lurker_holdoff`, `cc_warnings`, `critbit_cooloff`, `debug`, `experimental`, `fetch_chunksize`, `fetch_maxchunksize`, `gzip_buffer`, `gzip_memlevel`, `h2_rx_window_increment`, `h2_rx_window_low_water`, `pool_req`, `pool_sess`, `pool_vbo`, `sslbuf_pool`, `thread_pool_destroy_delay`, `thread_pool_fail_delay`, `thread_pool_watchdog`, `thread_stats_rate`, `timeout_linger`.

# Varnish Enterprise architecture: the admin's mental model

How `varnishd` is built on Varnish Enterprise 6.0: two processes, license gating, thread pools, workspaces, MSE4 and the memory governor, shared memory, and the path of one request (checked on 6.0.18r8).
Read this when a symptom ("port does not answer", "cache emptied", "OOM kill", "workspace overflow", "varnishlog shows nothing", "threads maxed out") needs a model of what is going on, or before tuning parameters.

## Contents

- [Two processes: manager and child](#two-processes-manager-and-child)
- [License gating](#license-gating)
- [Restarts, panics and what survives](#restarts-panics-and-what-survives)
- [Threads and thread pools](#threads-and-thread-pools)
- [Workspaces and why they overflow](#workspaces-and-why-they-overflow)
- [Storage and memory: MSE4 and the governor](#storage-and-memory-mse4-and-the-governor)
- [Shared memory: VSM, logs and counters](#shared-memory-vsm-logs-and-counters)
- [Life of a request](#life-of-a-request)
- [Protocols: HTTP/1, HTTP/2, PROXY, TLS](#protocols-http1-http2-proxy-tls)
- [Rarely needed](#rarely-needed)

## Two processes: manager and child

`varnishd` always runs as two processes:

| Process | Does | Never does |
|---|---|---|
| **Manager** (mgt) | Parses the command line, loads the license, binds listen sockets, holds parameters, serves the CLI (`-T`/`-S`, used by `varnishadm`), compiles VCL, forks and watches the child, restarts it when it dies | Serve HTTP |
| **Child** (worker, `cache-main`) | Everything HTTP: accept, VCL, backend fetches, caching, MSE4 and the memory governor, expiry, ban lurker, probes | Compile VCL, own the CLI socket |

- VCL loading: the manager translates VCL to C, compiles it in the workdir, the child loads it. Bad VCL (or a VMOD the license does not cover) fails in the manager; the running VCL keeps serving. Reload = `vcl.load` + `vcl.use` (`varnishreload`), no restart, no cache loss ([vcl-reference.md](vcl-reference.md#load-and-switch-vcl-at-runtime)).
- The processes talk over a CLI pipe and shared memory. `ping_interval` (3 s) is how often the manager pings the child; `cli_timeout` (60 s) is how long it waits before treating the child as hung and killing it.
- Privilege separation: the child runs unprivileged under the default jail ([security.md](security.md)).
- Thread names (`ps -L -o comm -p <child-pid> | sort | uniq -c`): `cache-worker` (one per worker thread), `cache-acceptor`, `cache-epoll` (waiter), `cache-exp` (expiry), `ban-lurker`, `pool_herder`, `backend-poller`, and Enterprise ones such as `memory-stats`.

## License gating

The manager loads the license at startup from `/etc/varnish/varnish-enterprise.lic`, or from `VARNISH_LICENSE=/path` or `-L /path`. What happens when it is not right:

| Situation | Behaviour | How you see it |
|---|---|---|
| No license file at all | varnishd starts and the child runs, but the **client listen sockets (`-a`) are never opened**: only the CLI answers | Log `License: missing`; `varnishadm license.status` prints `{"status": "missing", "enforce": true}`; nothing listens on the `-a` port |
| Explicit path unreadable (`-L`, `VARNISH_LICENSE`) | Fatal at startup | `license.load: Unable to stat file '<path>' ...` then `Error: Unable to process license file` |
| License lacks a VMOD | That VCL does not compile | `VMOD <name> is not available with the loaded Varnish Enterprise license.` |
| License lacks MSE4 / memory governor with `-s mse4` | Fatal at startup. The trial license bundled in the official `varnish/varnish-enterprise` image lacks it: `docker run ... -s mse4` fails until you mount your own license | `Insufficient license for memory governor.` |
| License close to expiry | Daily warning in the log from `license_early_warn` (30) days before | `LICENSE.expiry` counter: seconds left (0 = no expiry date, or no license loaded) |

Fix without a restart: copy the file into place and run `varnishadm license.load /etc/varnish/varnish-enterprise.lic` (a daemon started without a license needs the path: a bare `license.load` answers `Missing filename`; `license.load -t <file>` tests a file without applying it). After a successful load, the listen sockets open at once. `varnishadm license.show` lists the features, add-ons and expiry. `-p exit_no_license=on` makes a missing license fatal instead of silent, which suits orchestrators that restart failed containers.

**Rule**: on Enterprise, "varnishd runs but the port does not answer" is a license problem until `license.status` says `valid`. Install and license handling: [getting-started.md](getting-started.md); symptom flow: [troubleshooting.md](troubleshooting.md).

## Restarts, panics and what survives

| Event | Cause | Effect |
|---|---|---|
| `vcl.use` (reload) | Operator | New requests use the new VCL. Cache, connections and counters stay. |
| Child **panic** | Assert failure, `thread_pool_watchdog` (queue stuck), crash | Manager logs the panic and restarts the child (`auto_restart` on). Memory-only MSE4: **cache lost**. Persisted MSE4: objects revived from the books. In-flight requests fail. |
| Child killed by manager | No CLI answer within `cli_timeout` | Same as a panic. |
| OOM kill of the child | RSS above what the host or container allows | Same as a panic; usually `memory_target` too high ([storage](#storage-and-memory-mse4-and-the-governor)). |
| `varnishadm stop` / `start` | Operator | Child only; manager and sockets stay. Same cache effect as a panic. |
| Service restart | Service manager | Both processes restart; VSM recreated (readers reconnect); same cache effect. |

After a crash:

```sh
varnishadm panic.show          # last panic: assert, backtrace, request state
varnishstat -1 -f MGT.child_panic -f MGT.child_died -f MAIN.uptime -f MGT.uptime
varnishadm panic.clear         # reset after you have saved the text
```

`MAIN.uptime` much smaller than `MGT.uptime` means the child restarted. On persisted MSE4 the log then shows `Revived N objects` per book ([mse4.md](mse4.md#restarts-and-persistence)). A repeating panic is a bug or a resource limit: save `panic.show` and a [varnishgather](varnishgather.md) for support.

## Threads and thread pools

Worker threads do all request work. They live in `thread_pools` pools (default 2); each pool grows between `thread_pool_min` (100) and `thread_pool_max` (5000) threads. Idle threads above min die after `thread_pool_timeout` (300 s).

| Work | Threads |
|---|---|
| One client request on HTTP/1 | 1 for the duration of the request |
| One backend fetch (miss or pass) | 1 more; the client thread streams from it |
| One HTTP/2 connection | 1 for the session plus 1 per active stream |
| Idle keep-alive connection | 0: parked on the waiter (epoll) |
| A `cluster.vcl` miss on a non-primary node | The usual 2 here, plus a client and a fetch thread on the primary ([cluster.md](cluster.md)) |

A miss costs two threads, and a slow backend holds them for its whole response time: the usual reason thread counts climb. When all threads of a pool are busy, work queues (up to `thread_queue_limit`, 20 per pool), then is dropped.

| Counter | Meaning | Action |
|---|---|---|
| `MAIN.threads` | Threads alive | Compare with pools x max |
| `MAIN.threads_limited` | Hit `thread_pool_max` | Find the slow backend; then raise `thread_pool_max` |
| `MAIN.sess_queued` | Work waited for a thread | Raise `thread_pool_min` |
| `MAIN.sess_dropped`, `MAIN.req_dropped` | Queue full, connection or stream refused | Same, urgently |
| `MAIN.thread_queue_len` | Current queue length | Should be 0 |
| `MAIN.threads_failed` | OS refused a thread | `vm.max_map_count`, nproc/pids limits |

`varnishscoreboard` (Enterprise) shows what every busy thread is doing right now and for how long: the fastest way to see which backend or request holds the threads. Parameters: [parameters.md](parameters.md); counters: [metrics.md](metrics.md).

## Workspaces and why they overflow

A workspace is a fixed-size scratch arena per task. Allocation only moves a pointer forward; nothing is freed until the task ends. Every header you set, every string you build in VCL and every VMOD result uses workspace.

| Parameter | 6.0 default | Used by | Overflow counter |
|---|---|---|---|
| `workspace_client` | 64k | Client request: `req.*`, `resp.*`, client-side VCL strings | `MAIN.ws_client_overflow` |
| `workspace_backend` | 64k | Backend fetch: `bereq.*`, `beresp.*`, backend-side VCL | `MAIN.ws_backend_overflow` |
| `workspace_session` | 0.75k | Per connection: addresses, PROXY data, TLS info | `MAIN.ws_session_overflow` |
| `workspace_thread` | 2k | Per thread scratch, delivery I/O vectors | `MAIN.ws_thread_overflow` |

The 6.0 defaults are smaller than Cache 9.x (96k), and Enterprise VMODs (`cookieplus`, `headerplus`, `urlplus`, `jwt`, `json`) work in the workspace, so overflows come sooner. Causes: large or many headers (copied in; `http_req_size`/`http_resp_size` 32k are carved out of it), VCL that builds long strings, VMODs with big results, PROXY v2 with many TLVs.

Symptoms: `VCL_Error` or `Error` mentioning workspace, a 500/503 for that transaction, the matching counter rising. Fix the VCL first, then raise the parameter; the cost is size x concurrent tasks.

```sh
varnishlog -g request -q 'VCL_Error ~ "(?i)workspace" or Error ~ "(?i)workspace" or FetchError ~ "(?i)workspace"'
varnishadm param.set workspace_client 128k   # new tasks only; add -p workspace_client=128k to the service too
```

## Storage and memory: MSE4 and the governor

Enterprise storage is MSE4, given as the **single** `-s`:

| Command line | Result |
|---|---|
| `-s mse4` | Memory-only cache, memory governor on. The usual choice. |
| `-s mse4,/etc/varnish/mse4.conf` | Persisted cache on disk (books and stores), or memory-only with categories |
| no `-s` | Falls back to `malloc`, 100 MB, no governor. Never in production. |

How memory works with MSE4:

- You do not size a cache: you size the **process**. `memory_target` (default 80% of the host's physical RAM, **not** of a container limit) is the anonymous RSS the child may use, objects plus everything else. The governor evicts objects to stay under it; when only non-object memory is left (threads, workspaces, book slot tables) it reports `GOV.g_overloaded`.
- There is no unbounded Transient storage: pass bodies, hit-for-miss and short-lived objects are memory-only objects inside MSE4, under the same target (`storage.list` shows `storage.Transient = mse4_transient`; no `SMA.*` counters).
- Persisted objects are delivered from memory too: the needed chunks are read from the store on demand, so memory holds the hot set and the disks hold the rest.
- Eviction does not show in `MAIN.n_lru_nuked` (always 0 on MSE4): watch `MSE4_MEM.c_eviction` and `MSE4_STORE.*.*.c_segment_prune`.

```sh
varnishadm storage.list
varnishstat -1 -f GOV.g_mem_target -f GOV.g_overloaded -f MSE4_MEM.g_bytes -f MSE4_MEM.c_eviction
```

Modes, config, sizing and failure modes: [mse4.md](mse4.md). Parameter: [parameters.md](parameters.md#memory_target).

## Shared memory: VSM, logs and counters

Varnish does not write request logs or statistics to files. The manager and child publish them in shared memory (VSM) under the **workdir**; tools read that memory.

- Readers: `varnishlog`, `varnishlog-json`, `varnishncsa`, `varnishtop`, `varnishhist` (log, VSL), `varnishstat` (counters), `varnishscoreboard` (live threads), `varnishadm` (finds the CLI address and secret there).
- **`-n` must match**: if `varnishd` runs with `-n <dir-or-name>`, pass the same `-n` to every tool (and to `varnishgather`, `mkfs.mse4`, `OTEL_VARNISH_WORKDIR`); otherwise they report that varnishd is not running or show nothing.
- The log is a ring buffer (`vsl_space`, 80M). Readers that fall behind miss records; nothing is stored. To keep logs and metrics, run `varnish-otel` ([otel.md](otel.md)) or `varnishncsa` as a service.
- Readers need read access to the workdir (group `varnish` on packaged installs), not root. In containers, share the workdir volume with sidecar readers ([docker.md](docker.md)).

```sh
varnishlog -n /var/lib/varnish/myinstance -g request -q 'RespStatus >= 500'
varnishstat -n /var/lib/varnish/myinstance -1
```

Details: [logging.md](logging.md), [metrics.md](metrics.md).

## Life of a request

```
client TCP/UDS                       (no license: the -a sockets are not open, nothing below runs)
   |  acceptor thread: accept(), hand off to a worker
   v
session ----> HTTP/1 parser, or HTTP/2 (one task per stream); PROXY header first if configured;
   |          TLS handshake first on -A listeners
   v  CLIENT SIDE (client worker thread, workspace_client)
vcl_recv -> vcl_hash -> lookup
   |-- hit  -------------------------------------------> vcl_hit -> vcl_deliver
   |                                  (vcl_hit may return miss: refetch, keep the stale copy)
   |-- miss / hit-for-miss --> vcl_miss --+
   |-- pass / hit-for-pass --> vcl_pass --+
   |                                      v  BACKEND SIDE (separate worker thread, workspace_backend)
   |                         vcl_backend_fetch -> backend (origin, or a cluster peer via cluster.vcl)
   |                         vcl_backend_response (a 304 revalidation lands here: beresp.was_304)
   |                         | vcl_backend_error
   |                         body through fetch filters (gunzip/gzip/ESI parse), into MSE4 memory
   |                         (and a store, if persisted), streamed to waiting clients
   |                                      |
   |                                      v
   |                         client thread streams it: vcl_deliver -> delivery filters (gunzip, ESI, range)
   v
response sent; keep-alive connection parked on the waiter until the next request
```

- Concurrent misses for the same object wait on one fetch (the waiting list) and stream it together. Uncacheable responses must be marked (hit-for-miss/hit-for-pass) or requests serialise ([caching-policy.md](caching-policy.md)). With `cluster.vcl` the coalescing extends across nodes.
- States, legal `return()` actions and the 6.0 built-in VCL: [vcl-fsm.md](vcl-fsm.md#client-side) and [vcl-fsm.md](vcl-fsm.md#backend-side).
- Following one request end to end: `varnishlog -g request -q 'ReqURL eq "/path"'` shows the client transaction with its backend transaction.

## Protocols: HTTP/1, HTTP/2, PROXY, TLS

- **HTTP/1.1**: always on for `-a` listeners.
- **HTTP/2**: off by default; enable with `-p feature=+http2` ([tls-http2.md](tls-http2.md)).
- **PROXY protocol** (v1 and v2): `-a :8443,PROXY` to receive client addresses from a TLS terminator or load balancer.
- **Client TLS**: built in, with listeners and certificates in an `-A` file and live certificate changes through `varnishadm tls.cert.*`. **Backend TLS**: `.ssl = 1;` on a backend ([tls-http2.md](tls-http2.md), [backends.md](backends.md)).
- **Unix domain sockets**: `-a /run/varnish.sock,user=varnish,mode=660` for a local proxy in front.

## Rarely needed

- **Waiter** (`-W`): epoll on Linux; only parks idle connections. Unrelated to the waiting list.
- **Hash algorithm** (`-h`): `critbit` (default) is right.
- **Thread pool internals**: `thread_pool_reserve` (0 = auto), `thread_pool_add_delay`, `thread_pool_destroy_delay`, `thread_pool_fail_delay`, `thread_pool_stack` (48k; raise only when a panic says `THIS PROBABLY IS A STACK OVERFLOW`).
- **NUMA**: `-p reuseport=on -p numa_aware=on` (command line only, experimental) gives one pool per NUMA node and keeps sessions on the node where they arrived; the cache itself is shared. Test before a fleet rollout ([parameters.md](parameters.md#do-not-touch)).
- **Fetch and delivery filters**: VFP (gunzip, gzip, ESI parse) and VDP (ESI, gunzip, range); VMODs add their own (brotli, slicer).
- **`transit_buffer`** (0 = off) / `beresp.transit_buffer`: caps how far a pass fetch runs ahead of a slow client.
- **Startup**: `startup_timeout` (600 s) bounds child startup, which includes reviving persisted MSE4 books.
- **Core structs** for reading panics: `sess` (connection), `req` (client request), `busyobj` (backend fetch), `objcore` (cache object handle: TTL, grace, keep, ban), `ws` (workspace).

Further reading: <https://docs.varnish-software.com/varnish-enterprise/features/memory_governor/>, <https://docs.varnish-software.com/varnish-enterprise/installation/license-management/>

# Varnish architecture: the admin's mental model

How `varnishd` is built at 9.1.0: two processes, thread pools, workspaces, storage, shared memory, and the path of one request.
Read this when a symptom ("cache emptied", "workspace overflow", "varnishlog shows nothing", "threads maxed out") needs a model of what is going on, or before tuning parameters.

## Contents

- [Two processes: manager and child](#two-processes-manager-and-child)
- [Restarts, panics and what survives](#restarts-panics-and-what-survives)
- [Threads and thread pools](#threads-and-thread-pools)
- [Workspaces and why they overflow](#workspaces-and-why-they-overflow)
- [Storage](#storage)
- [Shared memory: VSM, logs and counters](#shared-memory-vsm-logs-and-counters)
- [Life of a request](#life-of-a-request)
- [Protocols: HTTP/1, HTTP/2, PROXY, TLS](#protocols-http1-http2-proxy-tls)
- [Rarely needed](#rarely-needed)

## Two processes: manager and child

`varnishd` always runs as two processes:

| Process | Does | Never does |
|---|---|---|
| **Manager** (mgt) | Parses the command line, binds listen sockets, holds parameters, serves the CLI (`-T`/`-S`, used by `varnishadm`), compiles VCL, forks and watches the child, restarts it when it dies | Serve HTTP |
| **Child** (worker, `cache-main`) | Everything HTTP: accept, VCL execution, backend fetches, caching, storage, expiry, ban lurker, probes | Compile VCL, own the CLI socket |

- VCL loading: the manager translates VCL to C, compiles it to a shared object in the workdir, and the child loads it. Bad VCL fails in the manager; the running VCL keeps serving. Reload = `vcl.load` + `vcl.use`, with no restart and no cache loss (see [getting-started.md](getting-started.md)).
- The two processes talk over a CLI pipe and shared memory (VSM). `ping_interval` (3 s) is how often the manager pings the child; `cli_timeout` (60 s) is how long it waits for an answer before it treats the child as hung and kills it.
- Privilege separation: with the default jail (`linux` on Linux, which extends `unix`), the child runs as an unprivileged user (often `vcache`). See [security.md](security.md).
- Process check: `ps -L -o comm -p <child-pid> | sort | uniq -c` shows `cache-worker` (one per worker thread), `cache-acceptor`, `cache-epoll` (waiter), `cache-exp` (expiry), `ban-lurker`, `pool_herder`.

## Restarts, panics and what survives

| Event | Cause | Effect |
|---|---|---|
| `vcl.use` (reload) | Operator | New requests use the new VCL. Cache, connections and counters stay. |
| Child **panic** | Assert failure, `thread_pool_watchdog` (queue stuck 60 s), crash | Manager logs the panic, restarts the child if `auto_restart` is on (default). **The whole cache is lost**: `malloc` and `file` storage are not persistent. In-flight requests fail. |
| Child killed by manager | No CLI answer within `cli_timeout` | Same as a panic. |
| `varnishadm stop` / `start` | Operator | Stops/starts the child only; the manager and sockets stay. Cache lost. |
| Service restart | systemd/init | Both processes restart; cache lost; VSM recreated (readers reconnect). |

After a crash:

```sh
varnishadm panic.show          # last panic: assert, backtrace, request state
varnishstat -1 -f MGT.child_panic -f MGT.child_died -f MAIN.uptime
varnishadm panic.clear         # reset after you have saved the text
```

`MAIN.uptime` much smaller than `MGT.uptime` means the child restarted. A repeating panic is a bug or a resource limit; collect `panic.show` output and see [troubleshooting.md](troubleshooting.md) and [varnishgather.md](varnishgather.md).

## Threads and thread pools

Worker threads do all request work. They live in `thread_pools` pools (default 2); each pool grows between `thread_pool_min` (100) and `thread_pool_max` (5000) threads. Total threads = pools x min .. pools x max. Idle threads above min die after `thread_pool_timeout` (300 s).

What occupies a worker thread:

| Work | Threads |
|---|---|
| One client request on HTTP/1 | 1 for the duration of the request (VCL, lookup, delivery) |
| One backend fetch (miss or pass) | 1 more, separate from the client thread; the client thread streams from it |
| One HTTP/2 connection | 1 for the session plus 1 per active stream |
| Idle keep-alive connection (client or backend) | 0: parked on the waiter (epoll on Linux) |
| Accepting connections | Dedicated acceptor threads hand new connections to workers |

A cache miss therefore costs two threads. A slow backend holds threads for its whole response time: the usual reason thread counts climb.

When all threads in a pool are busy, new work queues (up to `thread_queue_limit`, 20 per pool); beyond that, sessions are dropped.

| Counter | Meaning | Action |
|---|---|---|
| `MAIN.threads` | Threads alive | Compare with pools x max |
| `MAIN.threads_limited` | Wanted a thread, hit `thread_pool_max` | Raise `thread_pool_max`, find slow backends |
| `MAIN.sess_queued` | Work had to wait for a thread | Raise `thread_pool_min` so threads exist before the spike |
| `MAIN.sess_dropped`, `MAIN.req_dropped` | Queue full, connection/stream refused | Same, urgently |
| `MAIN.thread_queue_len` | Current queue length | Should be 0 |

Rules of thumb: keep 2 pools (more only for lock contention on many-core hosts, never more pools than CPUs); set `thread_pool_min` to normal peak concurrency; 5000 max per pool is usually plenty. Parameter details: [parameters.md](parameters.md). Counter details: [metrics.md](metrics.md).

## Workspaces and why they overflow

A workspace is a fixed-size scratch arena allocated per task. Allocation only moves a pointer forward; nothing is freed until the task ends. Every header you set, every string you build in VCL, and every VMOD scratch result uses workspace.

| Parameter | Default | Used by | Overflow counter |
|---|---|---|---|
| `workspace_client` | 96k | Client request: `req.*`, `resp.*`, VCL strings in client subs, HTTP/2 state (needs at least 20k) | `MAIN.ws_client_overflow` |
| `workspace_backend` | 96k | Backend fetch: `bereq.*`, `beresp.*`, VCL strings in backend subs | `MAIN.ws_backend_overflow` |
| `workspace_session` | 0.75k | Per connection: addresses, PROXY protocol data, TLS info | `MAIN.ws_session_overflow` |
| `workspace_thread` | 2k (max 8k) | Per thread scratch, I/O vectors for delivery | `MAIN.ws_thread_overflow` |

Why overflow happens:

- Large or many headers: request and response headers are copied into workspace (`http_req_size`/`http_resp_size` 32k each are carved out of it; `http_max_hdr` 64 lines).
- VCL that builds strings in loops or concatenates big values (cookies, regsuball on long URLs).
- VMODs that allocate large results (JSON, header manipulation, blob decoding).
- PROXY v2 with many TLVs overflowing `workspace_session`.

Symptoms: `VCL_Error` "Workspace overflow", `Error`/`FetchError` "out of workspace" in `varnishlog`, a 503 or 500 for that transaction, the matching `ws_*_overflow` counter rising. Fix: first stop the VCL from copying so much; only then raise the matching parameter (e.g. `workspace_client`). Memory cost is per concurrent task, so threads x workspace is what you pay.

```sh
varnishlog -g request -q 'VCL_Error ~ "(?i)workspace" or Error ~ "workspace" or FetchError ~ "workspace"'
varnishadm param.set workspace_client 128k   # new tasks only; persist it in your service unit
```

## Storage

Storage backends ("stevedores") are chosen with `-s [name=]kind[,options]`, repeatable. At 9.1.0:

| Kind | Use |
|---|---|
| `malloc,<size>` | Default choice. Objects in RAM. |
| `file,<path>,<size>` | Bigger-than-RAM cache on fast disk via mmap. **Not persistent**: emptied on every restart. |
| `default[,<size>]` | Alias for `malloc` on Linux. No `-s` at all means `-s default,100m`. |
| `deprecated_persistent` | Experimental, has known problems, scheduled for removal. Do not use. |

Two named storages exist besides yours:

- `Transient`: short-lived and uncacheable objects (pass, hit-for-miss, hit-for-pass, objects with TTL under `shortlived`, 10 s). Unbounded by default; cap it (`-s Transient=malloc,512m`) if passes of large bodies can exhaust memory.
- `Synth`: bodies from `vcl_synth`.

Sizing:

- The `-s` size is net payload. Real memory use is higher: per-object overhead (about 1 KB per object, outside the storage), fragmentation, workspaces, threads, Transient. Leave 25-50% of RAM headroom; see [parameters.md](parameters.md).
- Full storage evicts least-recently-used objects: `MAIN.n_lru_nuked` rising means the cache is too small for the working set.
- Several storages are used round-robin unless VCL picks one: `set beresp.storage = storage.<name>;` in `vcl_backend_response`.

```sh
varnishd ... -s main=malloc,8G -s Transient=malloc,1G
varnishadm storage.list
varnishstat -1 -f 'SMA.*.g_bytes' -f 'SMA.*.g_space' -f MAIN.n_lru_nuked
```

Further reading: <https://www.varnish.org/docs/users-guide/storage-backends/>, <https://www.varnish.org/docs/users-guide/sizing-your-cache/>

## Shared memory: VSM, logs and counters

Varnish does not write request logs or statistics to files. The manager and child publish them in shared memory files (VSM) under the **workdir**; tools read that memory.

- Readers: `varnishlog`, `varnishncsa`, `varnishtop`, `varnishhist` (log, VSL), `varnishstat` (counters, VSC), `varnishadm` (finds the CLI address and secret there).
- **`-n` must match**: readers look in the default workdir. If `varnishd` was started with `-n /path` (or a name), pass the same `-n` to every tool, otherwise they report that varnishd is not running or show nothing. `varnishadm -x workdir` (new in 9.1) prints the default.
- The log is a ring buffer (`vsl_space`, 80M). Readers that fall behind miss records ("overrun"); nothing is stored. To keep logs, run a persistent reader: `varnish-otel` is the primary export path for logs and metrics (see [otel.md](otel.md)); `varnishncsa` as a service for access logs.
- Readers are read-only and need file access to the workdir (group `varnish` on packaged installs), not root.
- Containers: share the workdir volume with sidecar readers; set `VSM_NOPID=1` when they run in another PID namespace. "mlock() of VSM failed" at startup means the memlock limit is too low (raise `ulimit -l` or give the container `--ulimit memlock=-1`). See [docker.md](docker.md).

```sh
varnishlog -n /var/lib/varnish/myinstance -g request -q 'RespStatus >= 500'
varnishstat -n /var/lib/varnish/myinstance -1
```

Details: [logging.md](logging.md), [metrics.md](metrics.md). Further reading: <https://www.varnish.org/docs/reference/vsm/>

## Life of a request

```
client TCP/UDS
   |  acceptor thread: accept(), hand off to a worker
   v
session ----> transport: HTTP/1 parser, or HTTP/2 (one task per stream), PROXY header first if configured
   |
   v  CLIENT SIDE (client worker thread, workspace_client)
vcl_recv -> vcl_hash -> lookup
   |-- hit  ------------------------------------------> vcl_hit -> vcl_deliver
   |-- miss / hit-for-miss --> vcl_miss --+
   |-- pass / hit-for-pass --> vcl_pass --+
   |                                      v  BACKEND SIDE (separate worker thread, workspace_backend)
   |                         vcl_backend_fetch -> backend connection (reused from pool)
   |                         vcl_backend_response | vcl_backend_refresh (304) | vcl_backend_error
   |                         body through fetch filters (gunzip/gzip/ESI parse), stored or streamed
   |                                      |
   |                                      v
   |                         client thread streams it: vcl_deliver -> delivery filters (gunzip, ESI, range)
   v
response sent; keep-alive connection parked on the waiter until the next request
```

- Concurrent misses for the same object wait on one fetch (request coalescing, the "waiting list"); they are released when the response headers arrive and then stream the body together. Uncacheable responses must be marked (hit-for-miss/hit-for-pass) or requests serialise. See [caching-policy.md](caching-policy.md).
- Bodies stream to the client while they are fetched (`beresp.do_stream`, default true).
- The exact states, legal `return()` actions and the built-in VCL: [vcl-fsm.md](vcl-fsm.md#client-side) and [vcl-fsm.md](vcl-fsm.md#backend-side).
- Observing one request end to end: `varnishlog -g request -q 'ReqURL eq "/path"'` shows the client transaction and its backend transaction together.

## Protocols: HTTP/1, HTTP/2, PROXY, TLS

- **HTTP/1.1**: always on for `-a` listeners (`-a :80` is the default).
- **HTTP/2**: off by default; enable with `-p feature=+http2` (h2 over TLS, or h2c prior knowledge). See [tls-http2.md](tls-http2.md).
- **PROXY protocol** (v1 and v2): `-a :8443,PROXY` to receive client addresses from a TLS terminator or load balancer. See [tls-http2.md](tls-http2.md).
- **TLS**: native termination since 9.0 with `-a :443,https` and `-A <tls-config>`, certificates managed via `varnishadm tls.cert.*`. See [tls-http2.md](tls-http2.md).
- **Unix domain sockets**: `-a /run/varnish.sock,user=varnish,mode=660` for a local proxy in front.

Further reading: <https://www.varnish.org/docs/reference/varnishd/>

## Rarely needed

- **Waiter** (`-W`): epoll on Linux, kqueue on BSD; only parks idle connections. Unrelated to the waiting list.
- **Hash algorithm** (`-h`): `critbit` (default) is right; `classic` and `simple_list` exist for testing.
- **Thread pool internals**: `thread_pool_reserve` (threads kept so backend fetches and HTTP/2 streams can run under load; 0 = auto, 5% of min, at least 5), `thread_pool_add_delay`, `thread_pool_destroy_delay`, `thread_pool_fail_delay`, `thread_pool_stack` (80k; raise only if a panic mentions stack overflow with deep ESI or regex).
- **Fetch and delivery filter chains**: VFP (fetch processors: gunzip, gzip, ESI parse, testgunzip) and VDP (delivery processors: ESI, gunzip, range). VMODs can add their own; selected via `beresp.filters` / `resp.filters`.
- **`transit_buffer`** (0 = off): caps how far an uncacheable fetch runs ahead of a slow client, bounding Transient usage for large passes.
- **Startup**: `startup_timeout` (0 = use `cli_timeout`) bounds child startup; raise for huge `file` storages.
- **Shutdown (9.1)**: `varnishadm stop` now shuts down worker pools; acceptors and waiters exit promptly.
- **Core structs** for reading panics: `sess` (connection), `req` (client request), `busyobj` (backend fetch), `objcore` (cache object handle: TTL, grace, keep, ban), `ws` (workspace). In `panic.show`, a workspace id printed with an upper-case first letter (`Req` instead of `req`) is the one that overflowed.

Further reading: <https://www.varnish.org/docs/users-guide/performance/>, <https://www.varnish.org/docs/whats-new/changes-9.1/>

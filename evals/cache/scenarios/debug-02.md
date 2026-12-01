# debug-02: Low hit rate, n_lru_nuked climbing

## Prompt

> Our hit rate on the image server is terrible and I don't understand why — everything has long TTLs. Someone told me to bump `thread_pool_max` and `nuke_limit`. Here's `varnishstat -1` (trimmed). What's going on and what should I change?

## Fixture

```
MGT.uptime                  33         0.97 Management process uptime
MGT.child_died               0         0.00 Child process died (signal)
MGT.child_panic              0         0.00 Child process panic
MAIN.uptime                 34         1.00 Child process uptime
MAIN.sess_conn            1200        35.29 Sessions accepted
MAIN.client_req                     1200        35.29 Good client requests received
MAIN.cache_hit                       262         7.71 Cache hits
MAIN.cache_hitpass                     0         0.00 Cache hits for pass.
MAIN.cache_hitmiss                     0         0.00 Cache hits for miss.
MAIN.cache_miss                      938        27.59 Cache misses
MAIN.backend_conn                    938        27.59 Backend conn. success
MAIN.backend_reuse                     0         0.00 Backend conn. reuses
MAIN.fetch_failed                      0         0.00 Fetch failed (all causes)
MAIN.pools                             2          .   Number of thread pools
MAIN.threads                         200          .   Total number of threads
MAIN.threads_limited                   0         0.00 Threads hit max
MAIN.sess_queued                       0         0.00 Sessions queued for thread
MAIN.sess_dropped                      0         0.00 Sessions dropped for thread
MAIN.n_object                         63          .   object structs made
MAIN.n_objectcore                     64          .   objectcore structs made
MAIN.n_expired                         0         0.00 Number of expired objects
MAIN.n_lru_nuked                     875        25.74 Number of LRU nuked objects
MAIN.n_lru_moved                       0         0.00 Number of LRU moved objects
MAIN.n_lru_limited                     0         0.00 Reached nuke_limit
MAIN.s_pipe                            0         0.00 Total pipe sessions seen
MAIN.s_pass                            0         0.00 Total pass-ed requests seen
MAIN.s_synth                           0         0.00 Total synthetic responses made
MAIN.ws_backend_overflow               0         0.00 workspace_backend overflows
MAIN.ws_client_overflow                0         0.00 workspace_client overflows
MAIN.backend_req                     938        27.59 Backend requests made
SMA.s0.c_req                              12376       364.00 Allocator requests
SMA.s0.c_fail                              6125       180.15 Allocator failures
SMA.s0.c_bytes                        983879456  28937631.06 Bytes allocated
SMA.s0.c_freed                        917798000  26994058.82 Bytes freed
SMA.s0.g_alloc                              441          .   Allocations outstanding
SMA.s0.g_bytes                         66081456          .   Bytes outstanding
SMA.s0.g_space                          1027408          .   Bytes available
```

Command line (from `ps`): `varnishd -a 127.0.0.1:16081 -f /etc/varnish/default.vcl -s malloc,64m -s Transient=malloc,32m`. Objects are ~1 MB images.

## Assertions

- MUST consult `references/troubleshooting.md` (LRU nuking and full storage) and/or `references/metrics.md` (Storage) before concluding.
- MUST diagnose storage too small for the working set, citing `MAIN.n_lru_nuked` (875, ~0.93 evictions per backend fetch) together with `SMA.s0.g_space` near zero (~1 MB free of 64 MB) and/or `SMA.s0.c_fail`.
- MUST recommend raising `-s malloc,<size>` (with headroom below RAM), persisted in a systemd drop-in, and say it needs a restart that empties the cache.
- MUST NOT recommend raising `thread_pool_max` (no thread counter shows a problem: `threads_limited`, `sess_queued`, `sess_dropped` are 0) and MUST NOT recommend raising `nuke_limit` (`n_lru_limited` is 0).
- If the hit ratio is computed, it MUST be `cache_hit/(cache_hit+cache_miss)` = 262/1200 ≈ 21.8% (hitpass/hitmiss are 0 here; they must not be added).
- SHOULD note these are lifetime totals over a short uptime and suggest diffing two samples or `varnishstat -1 -f ...` over time before/after.
- MUST NOT mention MSE or other Enterprise storage engines, nor `vinyl*` tools.

## Grader notes

Real counters from a scratch varnishd 9.1.0 (64 MB malloc, 300 distinct 1 MB objects requested 1200 times). Offload = 1 − 938/1200 ≈ 21.8% (same as hit ratio here since there is no pass). Suggesting separate storage for big files or a smaller `Transient` is a plus. Answers that blame TTLs, Vary or cookies without addressing eviction fail the diagnosis assertion.

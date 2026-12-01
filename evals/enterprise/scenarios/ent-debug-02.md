# ent-debug-02: MSE4 store full, "nothing is being evicted"

## Prompt

> Our image cache runs Varnish Enterprise 6.0.18r8 with persisted MSE4. The hit rate is mediocre even though images get a 7-day TTL. One colleague says MSE4 is overkill and we should go back to `-s malloc,4G`; another wants to raise `nuke_limit`. But `n_lru_nuked` is 0, so nothing is being evicted, right? Here's `varnishstat -1` (trimmed), our `mse4.conf` and the command line. What's going on and what should we change?

## Fixture

```
MGT.uptime                            16         0.94 Management process uptime
MGT.child_died                             0         0.00 Child process died (signal)
MGT.child_panic                             0         0.00 Child process panic
MAIN.uptime                            17         1.00 Child process uptime
MAIN.sess_conn                           120         7.06 Sessions accepted
MAIN.client_req                          2400       141.18 Good client requests received
MAIN.cache_hit                          1081        63.59 Cache hits
MAIN.cache_hitpass                             0         0.00 Cache hits for pass.
MAIN.cache_hitmiss                             0         0.00 Cache hits for miss.
MAIN.cache_miss                          1319        77.59 Cache misses
MAIN.fetch_failed                             0         0.00 Fetch failed (all causes)
MAIN.threads                           200          .   Total number of threads
MAIN.threads_limited                             0         0.00 Threads hit max
MAIN.sess_queued                             8         0.47 Sessions queued for thread
MAIN.sess_dropped                             0         0.00 Sessions dropped for thread
MAIN.n_object                           220          .   object structs made
MAIN.n_expired                             0         0.00 Number of expired objects
MAIN.n_lru_nuked                             0         0.00 Number of LRU nuked objects
MAIN.n_lru_limited                             0         0.00 Reached nuke_limit
MAIN.s_pass                             0         0.00 Total pass-ed requests seen
MAIN.backend_req                          1317        77.47 Backend requests made
MAIN.g_mem_rss                     182693888          .   Worker process RSS memory usage
GOV.g_mem_target                      67108864          .   Governor memory target
GOV.g_mem_non_objects                      35549184          .   Estimate by governor of non-objects memory usage
GOV.n_eviction_failed                             0         0.00 Times governor failed to evict any object
GOV.g_overloaded                             0          .   Memory governor is overloaded
MSE4.c_removed                          1099        64.65 Number of persisted objects forcefully removed from disk
MSE4_MEM.g_bytes                      30601216          .   Bytes in use
MSE4_MEM.g_objects                            47          .   Number of objects in memory.
MSE4_MEM.g_space                        958464          .   Bytes available
MSE4_MEM.c_eviction                          3880       228.24 Number of evicted objects or persisted chunks
MSE4_MEM.c_allocation_failure                             0         0.00 Allocator failures
MSE4_LRU.(ROOT).c_eviction                          3880       228.24 Evictions
MSE4_BOOK.book1.online                             1          .   Non-zero if the book is online
MSE4_BOOK.book1.g_slots_used                           220          .   Number of slots in use
MSE4_BOOK.book1.g_slots_unused                        284948          .   Number of slots free
MSE4_BOOK.book1.g_freeslot_queue                             0          .   Length of queue of threads waiting for a free slot
MSE4_STORE.book1.store1.online                             1          .   Non-zero if the store is online
MSE4_STORE.book1.store1.g_objects                           220          .   Number of objects in the store
MSE4_STORE.book1.store1.g_bytes_used                     231587840          .   Number of bytes in use
MSE4_STORE.book1.store1.g_bytes_unused                      36843520          .   Number of bytes not in use
MSE4_STORE.book1.store1.c_allocation_failure                             0         0.00 Number of times an allocation request failed
MSE4_STORE.book1.store1.c_segment_prune                           147         8.65 Number of times a segment has been pruned
MSE4_STORE.book1.store1.c_segment_prune_fail                             0         0.00 Number of times segment pruning failed to produce towards the reserve
MSE4_STORE.book1.store1.c_segment_pruned_objects                          1099        64.65 Number of objects evicted during segment pruning
```

`/etc/varnish/mse4.conf`:

```
env: {
  books = ( {
    id = "book1"; filename = "/var/lib/mse/book1"; size = "64m";
    stores = (
      { id = "store1"; filename = "/var/lib/mse/store1"; size = "256m"; }
    );
  } );
};
```

Command line: `varnishd -a :80 -f /etc/varnish/default.vcl -s mse4,/etc/varnish/mse4.conf -p memory_target=64M`. Images are about 1 MB each.

## Assertions

- MUST consult `references/mse4.md` (Counters to watch, Failure modes) and/or `references/troubleshooting.md` (MSE4 problems) before concluding.
- MUST say that `MAIN.n_lru_nuked` stays 0 on MSE4 and proves nothing here.
- MUST diagnose a store too small for the working set, citing MSE4 counters present in the dump: `MSE4_STORE.book1.store1.c_segment_prune` (147) / `c_segment_pruned_objects` (1099) and/or `MSE4.c_removed` (1099), with the store nearly full (`g_bytes_used` ≈ 221 MiB of a 256 MiB store, 220 objects).
- MUST also read the memory side from the dump: `MSE4_MEM.c_eviction` (3880) with `MSE4_MEM.g_space` near 0 under a 64 MiB `memory_target` (`GOV.g_mem_target`), i.e. the governor is constantly evicting; and SHOULD note `GOV.g_overloaded` 0.
- MUST recommend a bigger store (grow it with `mkfs.mse4 resize`, or add a store/book and run `mkfs.mse4 ... configure`, varnishd stopped); SHOULD also recommend a larger absolute `memory_target` with headroom below RAM, persisted in the unit drop-in. Raising `memory_target` alone does not pass.
- MUST NOT suggest `-s malloc` (or any storage other than MSE4) as the fix, and MUST NOT recommend raising `nuke_limit` (`n_lru_limited` is 0; nuking is not how MSE4 evicts) or thread parameters (`threads_limited` and `sess_dropped` are 0).
- If the hit ratio is computed, it MUST be `cache_hit/(cache_hit+cache_miss)` = 1081/2400 ≈ 45.0%.
- SHOULD note these are lifetime totals over a 17 s uptime and suggest diffing two samples; SHOULD mention categories to keep large objects from pushing out small ones.

## Grader notes

Real counters from `varnish-enterprise-skill-test:6.0.18r8`, persisted MSE4 with the config shown (64 MB book, 256 MB store), `memory_target=64M`, 2400 requests over 600 distinct 1 MiB objects (30% of requests on a hot set of 40). The command line is the image entrypoint's, rewritten to a package-style unit line (`-a :80`, no PROXY listener). Full dump: `fixtures/ent-debug-02/grader/varnishstat-1.txt` (grader only). Hidden truth: the hot catalogue is about 600 MiB, so the store needs at least that plus headroom. `MSE4.c_removed` and `c_segment_pruned_objects` are equal here because every removal came from segment pruning. Book slots are fine (`g_slots_unused` 284948): resizing the book is not needed. Advice to move the stores to faster disks has no counter behind it (no allocation failures or queues): record it as a SHOULD miss, not a MUST failure.

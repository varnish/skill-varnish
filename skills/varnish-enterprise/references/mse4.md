# MSE4: storage and the memory governor

How to run the Massive Storage Engine 4 on Varnish Enterprise 6.0: memory-only or persisted, `memory_target`, books, stores, categories, `mkfs.mse4`, operations, the counters to watch and the usual failures (checked on 6.0.18r8).
Read this when choosing or sizing storage, writing an `mse4.conf`, when memory grows or the host OOM-kills Varnish, when a store goes offline, or when eviction or hit rate look wrong on an MSE4 host.

## Contents

- [Pick a mode](#pick-a-mode)
- [Memory-only MSE4 and memory_target](#memory-only-mse4-and-memory_target)
- [The memory governor](#the-memory-governor)
- [Persisted MSE4: books and stores](#persisted-mse4-books-and-stores)
- [The configuration file](#the-configuration-file)
- [Categories](#categories)
- [VCL: vmod mse4](#vcl-vmod-mse4)
- [Restarts and persistence](#restarts-and-persistence)
- [Operations: status, fail, reset](#operations-status-fail-reset)
- [Counters to watch](#counters-to-watch)
- [Failure modes](#failure-modes)
- [Rarely needed](#rarely-needed)

## Pick a mode

| Need | Command line | Notes |
|---|---|---|
| Memory cache (most sites) | `-s mse4` | No config file, no disks. Size with `memory_target`. The documented way to run a pure memory cache on Enterprise. |
| Memory cache with memory shares per content type | `-s mse4,/etc/varnish/mse4.conf` with `categories` and no `books` | [Categories](#categories) |
| Cache bigger than RAM, kept across restarts | `-s mse4,/etc/varnish/mse4.conf` with `books` and stores | Run `mkfs.mse4` first ([persisted](#persisted-mse4-books-and-stores)) |

Rules that apply to every mode:

- MSE4 must be the **only** `-s`. `-s mse4 -s malloc,1g` fails at child start: `MSE4 needs to be the single configured stevedore instance.` There is no separate Transient storage to cap: pass and short-lived objects become memory-only objects in MSE4 (`storage.list` shows `storage.Transient = mse4_transient`), and `SMA.*` counters do not exist.
- `-s mse4` needs a license that includes the memory governor and MSE4. With a license that lacks it, varnishd refuses to start: `Insufficient license for memory governor.` then `License does not satisfy currently loaded feature set.` The trial license bundled in the official `varnish/varnish-enterprise` image lacks it, so `docker run ... -s mse4` fails with that message until you mount your own license. Check with `varnishadm license.show` ([getting-started.md](getting-started.md)).
- Without any `-s`, Enterprise falls back to `malloc` with 100 MB and no memory governor. That is never what you want in production.
- MSE3 (`-s mse`) is the older engine; MSE4 needs 6.0.13r2 or later, the on-disk formats are incompatible and the cache is lost on migration: <https://docs.varnish-software.com/varnish-enterprise/features/mse_4/migrating-from-mse3/>.

## Memory-only MSE4 and memory_target

```sh
varnishd -a :80 -f /etc/varnish/default.vcl -s mse4 -p memory_target=6g
varnishstat -1 -f GOV.g_mem_target -f MSE4_MEM.g_bytes -f MSE4_MEM.g_space
```

`memory_target` (default `80.00%`, runtime parameter, minimum `1M`) is the memory the **whole cache process** may use (its anonymous RSS: objects, workspaces, thread stacks, book slot tables), not the object store size. Values:

- Absolute: `48g`, `6g`. Use this whenever Varnish shares the host or runs in a container.
- Percentage: `80%`, `50%`. **A percentage is taken from the host's physical RAM, not from a container or cgroup memory limit.** In an 8 GB container on a 64 GB host, the default targets about 51 GB and the kernel OOM-kills the child. Set `memory_target` to an absolute value below the limit (for example `6g` in an 8g container) and confirm with `GOV.g_mem_target` (bytes).
- Negative absolute: `-2g` means "all RAM but 2 GB".

Tuning loop (from the docs): start at the default 80% (consider `50%` on small or shared hosts), watch free memory at peak, then raise or lower live with `varnishadm param.set memory_target 48g`, leaving headroom for the OS and for book slot tables that grow as a persisted cache fills. Copy the value into the service's `-p memory_target=` so a restart keeps it ([parameters.md](parameters.md#memory_target)).

## The memory governor

The governor is always on with MSE4 (there is no switch). When the process is above `memory_target` it evicts objects from memory, least recently used first within the [category](#categories) that is most over its share. A memory-only object is then gone; a persisted object only leaves memory and is read back from its store on the next hit.

The governor cannot shrink memory that is not objects (workspaces, thread stacks, VCL, book slot tables). If the process stays above target with nothing left to evict, it enters the **overloaded** state:

| Counter | Meaning | Action |
|---|---|---|
| `GOV.g_overloaded` | 1 while overloaded | Page. Raise `memory_target` or cut non-object memory (threads, workspaces) |
| `GOV.n_enter_overload` | Times overload was entered | Warn on increase |
| `GOV.n_eviction_failed` | Governor found nothing to evict | Target too low for the baseline |
| `GOV.g_mem_non_objects` | Estimated non-object memory | Compare with `GOV.g_mem_target` |
| `GOV.n_alloc_failed_overload` | Allocations refused while overloaded | Only with `+strict_governor` |

By default nothing fails while overloaded. Two opt-in reactions:

```vcl
import mse4;

sub vcl_recv {
	# shed load instead of growing further
	if (mse4.is_gov_overloaded()) {
		return (synth(503, "Memory overloaded"));
	}
}
```

or `-p feature=+strict_governor`, which makes new object allocations fail while overloaded (the fetch ends in `vcl_backend_error`, `GOV.n_alloc_failed_overload` counts them).

Docs: <https://docs.varnish-software.com/varnish-enterprise/features/memory_governor/>

## Persisted MSE4: books and stores

- **Store**: one large file holding object payload (headers and body). An object lives entirely in one store.
- **Book**: a journaled metadata database for up to 16 stores (object hash, Vary, TTL/grace, ykeys, where each chunk sits, checksums). Its whole slot table stays in RAM at runtime, so book size costs memory too.
- Objects on disk are always delivered from memory: needed chunks are read back on demand. The governor keeps memory at `memory_target`; the stores hold the rest.

Sizing:

| Item | Rule |
|---|---|
| Book | About 235 bytes per object (a 64 MB book gave 285 168 slots on 6.0.18r8; the docs say a 5 GB book holds about 27 million objects), plus the ban journal (`banjournal_size`, 10 MB) and slot journal (10 %). Objects with many chunks or ykeys use extra slots. |
| Store | The disk space you want for payload. Shrinking later drops the objects at the end of the store. |
| Layout | One book and one store per SSD, on the same disk. With mixed drives, books on the fast drive. Keep data under `/var/lib/mse`: the packages' SELinux rules cover only that path. |

Create the files with varnishd stopped:

```sh
mkfs.mse4 -c /etc/varnish/mse4.conf check-config   # parse only
mkfs.mse4 -c /etc/varnish/mse4.conf configure      # create missing files; safe to rerun
mkfs.mse4 -c /etc/varnish/mse4.conf headers        # print file headers (maxslots, sizes)
varnishd ... -s mse4,/etc/varnish/mse4.conf
```

`configure` is idempotent: running it before every start (as a unit `ExecStartPre=`) creates new devices and leaves populated ones alone. Other commands: `resize` (grow or shrink a book or store; a book resize needs free disk space unless `-f`), `delete`. If varnishd runs with `-n`, pass the same `-n` to `mkfs.mse4`.

Docs: <https://docs.varnish-software.com/varnish-enterprise/features/mse_4/persisted/>

## The configuration file

The format is libconfig: `key = value;`, strings quoted, lists `( ... )`, groups `{ ... }`, everything under one top-level `env`. Unknown keys are rejected (`Parse error in key 'bogus' ... (Unknown key)`), so a typo stops the start instead of being ignored. A working file with one book, two stores and two categories:

```
env: {
  categories = {
    small = { *memory_weight* = 1; *stores* = ("s1"); };
    big   = { *memory_weight* = 3; *stores* = ("s2"); };
  };
  default_category = "small";
  books = ( {
    id = "b1"; filename = "/var/lib/mse/book1"; size = "64m";
    stores = (
      { id = "s1"; filename = "/var/lib/mse/store1"; size = "256m"; },
      { id = "s2"; filename = "/var/lib/mse/store2"; size = "256m"; }
    );
  } );
};
```

- **Category property keys contain literal asterisks**: `*memory_weight*`, `*stores*`, `*subdivisions*`, `*reorder_interval*`, `*store_select*`. The docs render them as italics, so they are easy to copy wrong. Without the asterisks, `stores = ("s1")` inside a category is read as a child category and fails: `Parse error in key 'stores' ... (Expected integer or group)`.
- Book and store `id`: 1 to 16 characters, starting with a letter, unique across all books and stores.
- Sizes are quoted strings with a unit: `"64m"`, `"500G"`.
- `required = true` on a device (or `require_all_devices = true` in `env`) makes a missing file fatal at startup; by default a missing device is skipped with a warning.
- Current values: `varnishadm mse4.param.show` and `mse4.param.show changed`. Full key list: <https://docs.varnish-software.com/varnish-enterprise/features/mse_4/configuration-reference/>

## Categories

Categories split memory (and stores) between kinds of content so that, for example, video cannot evict the HTML. They form a tree under `categories`; VCL assigns a leaf in `vcl_backend_response`; anything unassigned goes to `default_category`. With no `default_category`, objects VCL does not assign cannot be created, so always set it.

- `*memory_weight*`: memory share among siblings. Either all siblings set it or none do; violations stop varnishd at start.
- `*stores*`: which stores the category writes to (persisted mode). A store belongs to one category. A category with no online store gets memory-only objects.
- Per-category counters: `varnishstat -1 -f 'MSE4_CAT.*' -f 'MSE4_LRU.*'` (the path is in parentheses, `MSE4_CAT.(big).g_objects`).

Memory-only categories, proved in the 6.0.18r8 image (also the shape of a test for your own config):

```vtc
varnishtest "MSE4 memory-only categories: set_category picks the category"

filewrite ${tmpdir}/mse4.conf {env: {
  categories = { small = { *memory_weight* = 1; }; big = { *memory_weight* = 3; }; };
  default_category = "small";
};}

server s1 {
	rxreq
	txresp -body "page"
	rxreq
	txresp -bodylen 1000
} -start

varnish v1 -arg "-s mse4,${tmpdir}/mse4.conf" -vcl+backend {
	import mse4;
	sub vcl_backend_response {
		if (bereq.url ~ "^/video/") {
			mse4.set_category("big");
		}
	}
	sub vcl_deliver {
		set resp.http.X-Store = mse4.get_location(STORE);
	}
} -start

client c1 {
	txreq -url "/index.html"
	rxresp
	expect resp.body == "page"
	txreq -url "/video/1"
	rxresp
	expect resp.bodylen == 1000
	# memory-only: no store, so no location
	expect resp.http.X-Store == ""
} -run

varnish v1 -expect MSE4_CAT.(big).g_objects == 1
varnish v1 -expect MSE4_CAT.(small).g_objects == 1
```

Docs: <https://docs.varnish-software.com/varnish-enterprise/features/mse_4/categories/>

## VCL: vmod mse4

`import mse4;` needs the `mse4` license feature. It compiles and loads on any storage, but without MSE4 the functions do nothing: on `-s malloc` in the image, `set_category()` and `is_mse4()` return false, `get_location()` is empty, and no error is logged. Guard MSE4-only logic with `mse4.is_mse4()` if one VCL serves both kinds of instances.

| Function | Where | Use |
|---|---|---|
| `mse4.set_category("a.b")` | backend subs | Put the object in a category (path with dots). Unknown name: returns false, logs `Error MSE4: Unknown category '<name>'`, object goes to `default_category`. |
| `mse4.set_storage(EPHEMERAL)` / `(PERSISTED)` | backend subs | Keep this object memory-only (default `PERSISTED`; falls back to memory if no store is online) |
| `mse4.get_location(STORE)` / `(BOOK)` | `vcl_hit`, `vcl_deliver` | `"b1.s2"` / `"b1"`; empty for memory-only objects |
| `mse4.is_gov_overloaded()` | anywhere | [Shed load](#the-memory-governor) |
| `mse4.is_mse4()` | anywhere | True when MSE4 is the storage |

Debug header to see where objects land (remove it afterwards): `set resp.http.X-Store = mse4.get_location(STORE);` in `vcl_deliver`. Pass bodies, request bodies, hit-for-miss and hit-for-pass objects are always memory-only. Docs: <https://docs.varnish-software.com/varnish-enterprise/vmods/mse4/>

## Restarts and persistence

| Event | Memory-only MSE4 | Persisted MSE4 |
|---|---|---|
| VCL reload | Cache kept | Cache kept |
| Child restart (panic, `varnishadm stop`/`start`) or service restart | Cache lost | Objects revived from the books; read into memory on first hit |

At startup each book logs `Revived N objects` and `Dropped N objects (N expired, N missing ban entry)`. Objects are dropped when expired, when their store is offline or missing, or when the ban journal (`banjournal_size`, 10 MB per book) no longer covers their ban timestamp. Watch `MSE4_BANJRN.*.g_overflow_bans`: above 0, persisted objects may not survive the next restart.

Objects written in the last moments before the child stops may not be in the book yet: in a test, `stop` right after two writes revived 0 objects, and `varnishadm mse4.sync` first revived both. Run `mse4.sync` before a planned stop.

Persisted, categories and a child restart, proved in the image (`mkfs.mse4` runs from the test):

```vtc
varnishtest "MSE4 persisted: categories pick the store, objects survive a restart"

filewrite ${tmpdir}/mse4.conf {env: {
  categories = {
    small = { *memory_weight* = 1; *stores* = ("s1"); };
    big = { *memory_weight* = 3; *stores* = ("s2"); };
  };
  default_category = "small";
  books = ( {
    id = "b1"; filename = "${tmpdir}/book1"; size = "64m";
    stores = (
      { id = "s1"; filename = "${tmpdir}/store1"; size = "256m"; },
      { id = "s2"; filename = "${tmpdir}/store2"; size = "256m"; }
    );
  } );
};}

shell "mkfs.mse4 -c ${tmpdir}/mse4.conf configure"

# one fetch per URL: a second fetch for /video/1 would fail the test
server s1 {
	rxreq
	txresp -body "page"
	rxreq
	txresp -bodylen 4096
} -start

varnish v1 -arg "-s mse4,${tmpdir}/mse4.conf" -vcl+backend {
	import mse4;
	sub vcl_backend_response {
		set beresp.ttl = 1h;
		if (bereq.url ~ "^/video/") {
			mse4.set_category("big");
		}
	}
	sub vcl_deliver {
		set resp.http.X-Store = mse4.get_location(STORE);
	}
} -start

client c1 {
	txreq -url "/index.html"
	rxresp
	expect resp.http.X-Store == "b1.s1"
	txreq -url "/video/1"
	rxresp
	expect resp.http.X-Store == "b1.s2"
} -run

varnish v1 -expect MSE4_BOOK.b1.g_objects == 2
varnish v1 -cliok "mse4.sync"
varnish v1 -stop
varnish v1 -start

client c2 {
	txreq -url "/video/1"
	rxresp
	expect resp.bodylen == 4096
	expect resp.http.X-Store == "b1.s2"
} -run

varnish v1 -expect MAIN.cache_hit == 1
```

## Operations: status, fail, reset

| Command | Does |
|---|---|
| `varnishadm mse4.status` | Books and stores with state `ONLINE`, `FAILING`, `OFFLINE` (header only in memory-only mode) |
| `varnishadm mse4.fail <id>` | Take a book or store out of service: `FAILING`, then `OFFLINE` after at least 10 s; its objects are removed, varnishd keeps serving |
| `varnishadm mse4.reset <id>` | Recreate an `OFFLINE` device empty and bring it `ONLINE` (data loss for that device). On an online device: `Store is not offline` |
| `varnishadm mse4.sync [book]` | Flush book journals to disk |
| `varnishadm mse4.param.show [changed]` | Effective MSE4 configuration |
| `varnishadm storage.list` | `storage.s0 = mse4` confirms the engine |

What fails what: an I/O error on a store fails that store only; on a book, the book and all its stores; on the environment ban file, the cache process restarts. A checksum mismatch on read removes that object and aborts that delivery without failing the store. Objects of a category whose stores are all offline are refetched as memory-only objects (`X-Store` empty). Logs: `MSE4 Store 'b1.s2': Failed ...` in the service log.

Drill before production: `mse4.fail s2`, check `mse4.status` and `MSE4_STORE.b1.s2.online` go to 0, traffic keeps flowing, then `mse4.reset s2`. Docs: <https://docs.varnish-software.com/varnish-enterprise/features/mse_4/operations/>

## Counters to watch

**On MSE4, `MAIN.n_lru_nuked` stays 0 whatever is evicted.** Dashboards and alerts built on it are blind. Read eviction here instead:

| Counter | Meaning | Alert |
|---|---|---|
| `MSE4_MEM.c_eviction` | Objects (or persisted chunks) evicted from memory by the governor | Trend: high rate = memory too small for the hot set |
| `MSE4_LRU.*.c_eviction` | Memory evictions per category (`MSE4_LRU.(ROOT)` without categories) | Trend: which category is squeezed |
| `MSE4.c_removed` | Persisted objects forcefully removed from disk (stays 0 on memory-only MSE4) | Trend |
| `MSE4_STORE.*.*.c_segment_prune`, `c_segment_pruned_objects` | Store full: whole segments pruned to make room | Trend: disk too small for the working set |
| `MSE4_MEM.g_bytes`, `MSE4_MEM.g_space` | Object memory used / left under the target | `g_space` at 0 = governor evicting to hold the target |
| `MSE4_STORE.*.*.online`, `MSE4_BOOK.*.online` | 1 = device online | Page on 0 |
| `MSE4_STORE.*.*.c_allocation_failure` (+ `_timeout`, `_noslot`), `g_allocation_queue` | Store cannot allocate fast enough / book out of slots | Warn |
| `MSE4_BOOK.*.g_freeslot_queue`, `g_slots_unused` | Book slot pressure | Warn if the queue stays above 0: book too small |
| `MSE4_STORE.*.*.c_checksum_verification_failed` | Corrupt data read from disk | Warn: check the disk |
| `MSE4_BANJRN.*.g_overflow_bans` | Ban journal overflowed | Warn: raise `banjournal_size` |
| `GOV.g_overloaded` | Governor overloaded | Page |

`MSE4_MEM.c_memcache_hit` and `c_memcache_miss` are inflated (known issue): never build a hit ratio on them; use `MAIN.cache_hit / (MAIN.cache_hit + MAIN.cache_miss)` ([metrics.md](metrics.md)).

Reading `MSE4_MEM.c_eviction` on a persisted cache: it counts objects (or chunks) leaving **memory**, not the cache. A persisted object evicted from memory stays in its store and the next hit reads it back from disk, without a backend fetch. Judge the two tiers apart:

- Memory: `MSE4_MEM.g_space` near 0 with `c_eviction` climbing means the hot set is larger than `memory_target`. Raise it (absolute value) if RAM allows; it costs disk reads, not misses.
- Disk: `MSE4_STORE.*.*.c_segment_prune`, `c_segment_pruned_objects` and `MSE4.c_removed` climbing means objects are leaving the cache: the store is too small for the working set. Grow the store (`mkfs.mse4 resize`, varnishd stopped). This is the one that lowers the hit ratio.

The trap and the two tiers, proved: twenty 1 MB objects with `memory_target=1M` on a 256 MB store. Memory evictions only MSE4 counts, nothing removed from disk, and the first object is still a hit (with `-s mse4` alone, the same test fails: the object is gone).

```vtc
varnishtest "MSE4 evictions: counted in MSE4_MEM only, persisted objects stay on disk"

filewrite ${tmpdir}/mse4.conf {env: { books = ( {
  id = "b1"; filename = "${tmpdir}/book1"; size = "64m";
  stores = ( { id = "s1"; filename = "${tmpdir}/store1"; size = "256m"; } );
} ); };}
shell "mkfs.mse4 -c ${tmpdir}/mse4.conf configure"

# 20 fetches only: refetching /first from the backend would fail the test
server s1 -repeat 20 {
	rxreq
	txresp -bodylen 1048576
} -start

varnish v1 -arg "-s mse4,${tmpdir}/mse4.conf" -arg "-p memory_target=1M" -vcl+backend {
	sub vcl_recv {
		if (req.url != "/first") { set req.url = req.url + "?" + req.xid; }
	}
} -start

client c1 {
	txreq -url "/first"
	rxresp
} -run
client c2 -repeat 19 {
	txreq
	rxresp
} -run
# /first left memory long ago: read back from the store
client c3 {
	txreq -url "/first"
	rxresp
	expect resp.bodylen == 1048576
} -run

varnish v1 -expect MAIN.cache_hit == 1
varnish v1 -expect MSE4_MEM.c_eviction > 0
varnish v1 -expect MAIN.n_lru_nuked == 0
varnish v1 -expect MSE4.c_removed == 0
```

## Failure modes

| Symptom | Check | Fix |
|---|---|---|
| varnishd will not start: `Insufficient license for memory governor.` | `varnishadm license.show` features | A license with MSE4; see [getting-started.md](getting-started.md) |
| Child fails at launch: `MSE4 needs to be the single configured stevedore instance.` | Several `-s` on the command line | Keep only `-s mse4[,conf]` |
| OOM kills in a container or pod | `GOV.g_mem_target` vs the container limit | Absolute `memory_target` below the limit |
| RSS above target, `GOV.g_overloaded` 1 | `GOV.g_mem_non_objects`, thread count, workspaces | Raise the target or reduce non-object memory; optionally `mse4.is_gov_overloaded()` |
| `Parse error in key ...` at start or in `mkfs.mse4 check-config` | Category keys without asterisks, unknown key | Fix the file; rerun `check-config` |
| Store or book `OFFLINE` | `mse4.status`, service log, `dmesg` for disk errors | Replace the disk, `mse4.reset <id>` |
| Cache nearly empty after a restart | `Revived`/`Dropped` lines in the log, `MSE4_BANJRN.*.g_overflow_bans` | Larger `banjournal_size`; `mse4.sync` before planned stops; same `-n` for `mkfs.mse4` and varnishd |
| varnishd aborts after an upgrade | Log mentions a format version | Recreate devices (`mkfs.mse4 delete`, `configure`): content is lost |
| Low hit rate with heavy `c_segment_prune` | Store size vs working set | Bigger stores, or [categories](#categories) so large objects cannot push out small ones |
| `mse4.*` calls have no effect (`set_category` false, empty `X-Store`) | `storage.list` | MSE4 is not the storage on this instance |
| `Error` record `MSE4: Unknown category` | Name passed to `set_category` | Match the config path exactly; set `default_category` |
| `Failed to read statelog` warning at start | — | Benign |
| High iowait on the data disk with no traffic | — | Expected on persisted hosts; not a fault |

Troubleshooting flow across the whole server: [troubleshooting.md](troubleshooting.md).

## Rarely needed

- `*store_select*` / `default_store_select` (`smooth`): how a category picks among its stores (`smooth`, `size`, `available`, `round-robin`). Only online stores count.
- `*subdivisions*` / `default_subdivisions` (1) and `*reorder_interval*` (2 s): LRU internals for very hot categories.
- Store keys `segment_size` (1G), `reserve_size` (10G), `alloc_chunksize` (2M): allocation granularity. Leave them at their defaults, small stores included: a store is always cut into at least 16 segments (a 256 MB store prunes about 16 MB at a time) and the free-space reserve is capped at 10 % of the store (`reserve_size` cannot go below 10G anyway). A small store that prunes a lot needs more disk, not smaller segments.
- `write_checksum` / `verify_checksum` (on, xxh3): keep them on.
- `aio_engine` (`auto`: io_uring when the kernel allows, else classic); check with `varnishadm mse4.can_iouring`.
- `mse4.flush_memcache [category]`: drop memory copies of persisted objects (they stay on disk).
- `mse4.purge_unreachable_objects <book>`: clean objects left unreachable (`MSE4_BOOK.*.g_unreachable_objects`).
- `mse4.param.set`: change an MSE4 setting live where the docs allow it; persist in the file.
- Cluster storage sharding (persist each object on N nodes only): [cluster.md](cluster.md#storage-sharding-with-mse4).
- Parameters around the governor (`memory_eviction_factor`, `memory_eviction_max_items`, `memory_stat_interval`, `memory_arenas`): leave at defaults ([parameters.md](parameters.md#do-not-touch)).
- NUMA hosts: [parameters.md](parameters.md#do-not-touch) (`numa_aware`, `reuseport`).

Further reading: <https://docs.varnish-software.com/varnish-enterprise/features/mse_4/>, <https://docs.varnish-software.com/varnish-enterprise/features/mse_4/getting-started/>

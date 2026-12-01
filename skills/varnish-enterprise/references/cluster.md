# cluster.vcl: several Varnish nodes as one cache

How to make several Enterprise nodes share their caches with the `cluster.vcl` that ships with Varnish Enterprise, membership from a file with vmod `nodes`, how a request is routed, and how to see which node fetched what (checked on 6.0.18r8, Cluster v2.1).
Read this when running more than one Enterprise node in front of the same origin, when every node hits the origin for the same object, when a cluster returns 403 "Bad cluster token", or before choosing between `cluster.vcl` and VHA.

## Contents

- [What it does](#what-it-does)
- [Requirements](#requirements)
- [Static cluster](#static-cluster)
- [Membership from a file: vmod nodes](#membership-from-a-file-vmod-nodes)
- [Membership from DNS](#membership-from-dns)
- [Options](#options)
- [How a request is routed](#how-a-request-is-routed)
- [Prove it with a test](#prove-it-with-a-test)
- [Which node fetched? Trace, logs, counters](#which-node-fetched-trace-logs-counters)
- [Common problems](#common-problems)
- [Invalidation: do it twice](#invalidation-do-it-twice)
- [Storage sharding with MSE4](#storage-sharding-with-mse4)
- [VHA instead?](#vha-instead)
- [Rarely needed](#rarely-needed)

## What it does

Each object gets a **primary node**, chosen by consistent hashing over the cluster members (default key: `Host` + URL). A node that is not the primary fetches the object from the primary instead of the origin; the primary fetches from the origin. Result:

- One origin fetch per object for the whole cluster (request coalescing across nodes), instead of one per node.
- Both nodes keep a copy: hot objects are served locally afterwards.
- Nodes talk plain HTTP(S) through their normal listeners: no side channel, no extra daemon, no extra package. `cluster.vcl` is in `/usr/share/varnish-plus/vcl/`, found by `include` without a path.

This is the default recommendation for multi-node Enterprise. Put any load balancer in front (round robin is fine); the cluster does the sharding.

## Requirements

- **License**: `cluster.vcl` imports `udo`, `kvstore` (used internally by `cluster.vcl`; for your own key-value needs use `kv`), `headerplus` and `accounting`; membership from a file adds `nodes`, from DNS `activedns`. Each must be in the license, otherwise the VCL does not compile: `VMOD udo is not available with the loaded Varnish Enterprise license.` Check with `varnishadm license.show` ([getting-started.md](getting-started.md)).
- **Same VCL on every node**, listing every node, **itself included**.
- **`include "cluster.vcl";` before your own `vcl_*` subs**: its subs run first and yours are appended after them ([vcl-fsm.md](vcl-fsm.md)).
- **Idempotent request hash**: a request can pass through `vcl_recv` on two nodes, so rewrites of `req.url` and `req.http.Host` must give the same result when applied twice.
- Same `token` on all nodes; nodes reachable from each other on their client port.
- Enterprise 6.0.13r6 or later (Cluster 2.x); vmod `nodes` since 6.0.14r6.

## Static cluster

Each node is a backend; good when membership rarely changes.

```vcl
vcl 4.1;

include "cluster.vcl";

# every node, this one included; IPs, because backend hostnames are
# resolved when the VCL compiles and a peer that is down would fail it
backend node_a { .host = "192.0.2.11"; .port = "80"; }
backend node_b { .host = "192.0.2.12"; .port = "80"; }
backend node_c { .host = "192.0.2.13"; .port = "80"; }

backend origin { .host = "192.0.2.50"; .port = "8080"; }

sub vcl_init {
	cluster.add_backend(node_a);
	cluster.add_backend(node_b);
	cluster.add_backend(node_c);
	cluster_opts.set("token", "change-me-long-random-string");
}

sub vcl_recv {
	set req.backend_hint = origin;
}
```

Set the origin with `req.backend_hint` in `vcl_recv` as usual; `cluster.vcl` swaps in the cluster director on the backend side when the request should go to another node, and restores your backend otherwise.

## Membership from a file: vmod nodes

vmod `nodes` reads an INI-style file and creates the backends; the cluster director subscribes to them. Editing the file adds or removes nodes live, without a VCL reload (a new node appeared within about 5 s in a test: `VCL_Log udo: Created backend udo.cluster.cluster_n3`).

```ini
# /etc/varnish/cluster-nodes.conf: identical on every node (md5sum it on each node)
[cluster]
n1 = 192.0.2.11:80
n2 = 192.0.2.12:80
n3 = https://192.0.2.13
```

- `[section]` is prepended to the backend name (`cluster_n1`); when sections are used every entry must be in one.
- Address: IPv4, IPv6 or hostname, optional port (default 80, change with `nodes.set_default_port()`); an `https://` prefix means TLS to that node (port 443).
- Read errors do not fail the VCL load: check `varnishlog -g raw -q 'vxid == 0' -i Error`.
- Not the same file as `/etc/varnish/nodes.conf`, which the image ships as a Broadcaster example.

```vcl
vcl 4.1;

import nodes;
include "cluster.vcl";

backend origin { .host = "192.0.2.50"; .port = "8080"; }

# health checks between nodes: a dead node leaves the hash ring
probe cluster_probe { .url = "/cluster-health"; }

sub vcl_init {
	# templates apply to config groups created after the call
	nodes.set_default_probe_template(cluster_probe);
	new cluster_nodes = nodes.config_group("/etc/varnish/cluster-nodes.conf", "cluster");
	cluster.subscribe(cluster_nodes.get_tag());
	cluster_opts.set("token", "change-me-long-random-string");
}

sub vcl_recv {
	# answer the peers' probes before anything else
	if (req.url == "/cluster-health") {
		return (synth(200));
	}
	set req.backend_hint = origin;
}
```

`nodes.set_default_backend_template(<backend>)` copies other attributes (timeouts, TLS) onto the generated backends. Docs: <https://docs.varnish-software.com/varnish-enterprise/vmods/nodes/>

## Membership from DNS

For autoscaling groups and Kubernetes, one name that resolves to every node:

- Easiest: `include "cluster_auto_dns.vcl";` and set `VARNISH_CLUSTER_PEER_DOMAIN` (for example `http://varnish-nodes.example.com:80`) and `VARNISH_CLUSTER_TOKEN` in varnishd's environment (optional: `VARNISH_CLUSTER_PRIMARIES`, `VARNISH_CLUSTER_FALLBACK`, `VARNISH_CLUSTER_TRACE`). If they are missing the VCL still loads, but every request logs `VCL_Log cluster replication deactivated: <reason>` and goes to the origin.
- More control: `import activedns;`, then in `vcl_init` `new cluster_group = activedns.dns_group("http://varnish-nodes.example.com:80");` and `cluster.subscribe(cluster_group.get_tag());` (probes: `cluster_group.set_probe_template(cluster_probe);`). DNS events: `varnishlog -g raw -i ADNS`. More on `activedns` with `udo`: [backends.md](backends.md).

## Options

Set in `vcl_init` with `cluster_opts.set(<key>, <value>)` (strings):

| Key | Default | Meaning |
|---|---|---|
| `token` | `Warning, default token!` | Shared secret proving a request comes from a member. Always set it, identical on all nodes |
| `trace` | `false` | Add `X-Cluster-Trace` to client responses. Turn on while testing; it shows your topology to clients |
| `primaries` | `1` | Primaries per object; `2` spreads load over two nodes at the cost of up to two origin fetches |
| `fallback` | `3` | Retries to other nodes after a failed node fetch before going to the origin; `0` = origin at once. Bounded by `max_retries` (4) |

## How a request is routed

On a miss, `vcl_backend_fetch` of `cluster.vcl` sends the fetch to the primary node, except when:

- the request carries `X-Cluster-Skip: true` (set it in your `vcl_recv` to exclude URLs),
- it is a pass, a hit-for-miss or hit-for-pass,
- this node is the primary,
- the request came from another node (it carries `X-Cluster-Token`): **at most one hop**, so no loops,
- an origin retry already happened, or the `fallback` limit is reached,
- no cluster node is healthy (all of them, itself included).

Then it goes to your backend (`req.backend_hint`). Each node computes the primary from **its own** list of healthy members (its nodes file, its probes). Two nodes that see different members (one node's nodes file differs, or a probe fails in one direction only) both conclude they are the primary for the same objects: both log `Cluster: Not self-routing, this is a primary node` and both fetch from the origin, while every `error_*` counter stays 0. A failed fetch from a node is retried automatically, then falls back to the origin.

Loop protection and identity:

- Node-to-node requests carry `X-Cluster-Token`, `X-Cluster-Identifier` and `X-Cluster-Is-Bgfetch`. A wrong token gets `403 Bad cluster token`. Background fetches routed to the primary ignore a stale copy there.
- **Self-identification**: after each VCL load a node does not know which backend is itself. It routes with a random identifier; when a request comes back to itself it answers status `242 Self-Identified`, learns its identity, sets the `self_identified` gauge and retries. Clients never see the 242; the trace shows `->RETRY(1)` once.

Docs: <https://docs.varnish-software.com/varnish-enterprise/features/cluster/>

## Prove it with a test

Two nodes, the file-based membership above, one origin that answers exactly once. Runs in the Enterprise image; reuse it to check your own `vcl_recv` keeps the hash idempotent.

```vtc
varnishtest "cluster.vcl + nodes: one origin fetch per object, debug with the trace"

# one rxreq: a second origin fetch would fail the test
server s1 {
	rxreq
	expect req.http.X-Cluster-Token == <undef>
	txresp -body "from origin"
} -start

# start both nodes with a placeholder VCL so their addresses exist
varnish v1 -arg "-i n1" -vcl+backend { sub vcl_recv { return (synth(200)); } } -start
varnish v2 -arg "-i n2" -vcl+backend { sub vcl_recv { return (synth(200)); } } -start

# membership file: every node listed, itself included
filewrite ${tmpdir}/cluster-nodes.conf {[cluster]
n1 = ${v1_addr}:${v1_port}
n2 = ${v2_addr}:${v2_port}
}

# the same VCL file on every node
filewrite ${tmpdir}/node.vcl {vcl 4.1;
import nodes;
include "cluster.vcl";
backend origin { .host = "${s1_addr}"; .port = "${s1_port}"; }
probe cluster_probe { .url = "/cluster-health"; .interval = 1s; }
sub vcl_init {
	nodes.set_default_probe_template(cluster_probe);
	new cluster_nodes = nodes.config_group("${tmpdir}/cluster-nodes.conf", "cluster");
	cluster.subscribe(cluster_nodes.get_tag());
	cluster_opts.set("token", "s3cret");
	cluster_opts.set("trace", "true");
}
sub vcl_recv {
	if (req.url == "/cluster-health") {
		return (synth(200));
	}
	set req.backend_hint = origin;
}
}

varnish v1 -cliok "vcl.load cl ${tmpdir}/node.vcl"
varnish v1 -cliok "vcl.use cl"
varnish v2 -cliok "vcl.load cl ${tmpdir}/node.vcl"
varnish v2 -cliok "vcl.use cl"
# let the probes mark both peers healthy
delay 3

logexpect l1 -v v1 -g raw -q "VCL_Log ~ Cluster" {
	expect * * VCL_Log "Cluster: Self-routing to primary node"
} -start

# n2 is the primary for /obj: n1 asks n2, n2 asks the origin
client c1 -connect ${v1_sock} {
	txreq -url "/obj"
	rxresp
	expect resp.body == "from origin"
	expect resp.http.X-Cluster-Trace == "n1->MISS, n2->MISS, origin"
} -run

logexpect l1 -wait

# the primary already has it; a forged token is refused
client c2 -connect ${v2_sock} {
	txreq -url "/obj"
	rxresp
	expect resp.http.X-Cluster-Trace ~ "^n2->HIT"
	txreq -url "/obj" -hdr "X-Cluster-Token: wrong"
	rxresp
	expect resp.status == 403
} -run

varnish v2 -expect KVSTORE.cluster_stats.cl.error_token == 1
```

### One-sided membership test

Same setup, but n2 has a stale nodes file (wrong port for n1), so n2's probes mark n1 sick while n1 sees both nodes healthy. One object, two origin fetches, n2 logs `this is a primary node` for an object n1 also fetched itself, `error_unhealthy` stays 0 on both. Use it to reproduce a suspected membership mismatch.

```vtc
varnishtest "cluster.vcl: n2's nodes file differs, both nodes act as primary"

server s1 -repeat 2 {
	rxreq
	txresp
} -start

varnish v1 -arg "-i n1" -vcl+backend { sub vcl_recv { return (synth(200)); } } -start
varnish v2 -arg "-i n2" -vcl+backend { sub vcl_recv { return (synth(200)); } } -start

filewrite ${tmpdir}/n1.conf {[cluster]
n1 = ${v1_addr}:${v1_port}
n2 = ${v2_addr}:${v2_port}
}
# stale copy on n2: wrong port for n1, so n2's probes mark n1 sick
filewrite ${tmpdir}/n2.conf {[cluster]
n1 = ${v1_addr}:1
n2 = ${v2_addr}:${v2_port}
}

filewrite ${tmpdir}/node.vcl {vcl 4.1;
import nodes;
include "cluster.vcl";
backend origin { .host = "${s1_addr}"; .port = "${s1_port}"; }
probe cluster_probe { .url = "/cluster-health"; .interval = 1s; }
sub vcl_init {
	nodes.set_default_probe_template(cluster_probe);
	new cluster_nodes = nodes.config_group("${tmpdir}/" + server.identity + ".conf", "cluster");
	cluster.subscribe(cluster_nodes.get_tag());
	cluster_opts.set("token", "s3cret");
	cluster_opts.set("trace", "true");
}
sub vcl_recv {
	if (req.url == "/cluster-health") {
		return (synth(200));
	}
	set req.backend_hint = origin;
}
}

varnish v1 -cliok "vcl.load cl ${tmpdir}/node.vcl"
varnish v1 -cliok "vcl.use cl"
varnish v2 -cliok "vcl.load cl ${tmpdir}/node.vcl"
varnish v2 -cliok "vcl.use cl"
delay 3

logexpect l2 -v v2 -g raw -q "VCL_Log ~ Cluster" {
	expect * * VCL_Log "Cluster: Not self-routing, this is a primary node"
} -start

client c1 -connect ${v1_sock} {
	txreq -url "/h"
	rxresp
	expect resp.http.X-Cluster-Trace ~ "^n1->MISS.*, origin$"
} -run
client c2 -connect ${v2_sock} {
	txreq -url "/h"
	rxresp
	expect resp.http.X-Cluster-Trace ~ "^n2->MISS.*, origin$"
} -run

logexpect l2 -wait
server s1 -wait
varnish v1 -expect KVSTORE.cluster_stats.cl.error_unhealthy == 0
varnish v2 -expect KVSTORE.cluster_stats.cl.error_unhealthy == 0
```

## Which node fetched? Trace, logs, counters

**Trace.** With `cluster_opts.set("trace", "true")`, `curl -sI http://node1.example.com/path | grep X-Cluster-Trace`. Names are each node's `server.identity` (hostname, or varnishd `-i`); the last element after a comma is the backend that answered the last hop.

| `X-Cluster-Trace` | Meaning |
|---|---|
| `n1->MISS, origin` | n1 is the primary and fetched from the origin |
| `n1->MISS, n2->MISS, origin` | n1 routed to primary n2, which fetched from the origin |
| `n2->MISS, n1->HIT` (or `HITSTREAM`) | n2 got the object from n1's cache: the cluster saved an origin fetch |
| `n1->HIT` / `n1->HITSTREAM` | Local hit (`HITSTREAM`: object still arriving) |
| `n1->MISS->RETRY(1), origin` | First requests after a VCL load: self-identification. Repeating later = node fetches failing |
| `n1->PASS, origin`, `n1->HITMISS, origin` | Not cacheable: never routed |
| `...->ERROR` | The fetch failed |
| `n1->SYNTH` | Synthetic answer (probe endpoint, 403 token) |

**Logs.** `cluster.vcl` writes `VCL_Log` records starting with `Cluster:` on the backend side, one per routing decision (`Self-routing to primary node`, `Not self-routing, this is a primary node`, `... request is a PASS`, `... fallback limit reached`, `... no healthy nodes in the cluster`, `Node self-identified`, `Error, bad token`):

```sh
varnishlog -g request -q 'VCL_Log ~ "^Cluster:"' -i VCL_Log -i BereqHeader -i BackendOpen
varnishlog -g raw -q 'VCL_Log ~ "^udo:"' -i VCL_Log     # nodes added or removed (nodes, activedns)
```

`BackendOpen` names the backend actually used (`udo.cluster.cluster_n2` or `origin`). More query patterns: [logging.md](logging.md).

**Counters** (the VCL name is part of the path, for example `boot` for the VCL loaded at start):

```sh
varnishstat -1 -f 'KVSTORE.cluster_stats.*'
varnishadm backend.list -p        # one backend per node, itself included; all healthy?
```

| Counter | Rising means |
|---|---|
| `KVSTORE.cluster_stats.*.error_token` | Requests with a wrong token: token differs between nodes, or two clusters overlap |
| `KVSTORE.cluster_stats.*.error_unhealthy` | No cluster node at all is healthy in this node's view (`Cluster: ... no healthy nodes in the cluster`). Stays 0 when only peers are sick: the node then is primary for everything, silently |
| `KVSTORE.cluster_stats.*.error_fallback_limit` | Node fetches keep failing |
| `KVSTORE.cluster_stats.*.passed`, `hitmiss`, `skipped` | Fetches that bypassed the cluster (pass, hit-for-miss, `X-Cluster-Skip`) |
| `KVSTORE.cluster_stats.*.self_identified` | Gauge: 1 once the node knows itself |

Cluster-wide offload: `cluster.vcl` adds accounting keys in the `cluster` namespace (`varnishstat -1 -f 'ACCG.cluster.*'`): `client_deliver`, `cluster_deliver`, `origin_backend_response`, `cluster_backend_response`. Origin fetches per client request across all nodes is the number that matters ([metrics.md](metrics.md)).

## Common problems

| Symptom | Check | Fix |
|---|---|---|
| VCL does not compile: `VMOD udo is not available with the loaded Varnish Enterprise license.` | `license.show` | License with the cluster features |
| VCL load fails: `Backend host ... could not be resolved` | Static backends by hostname | IPs, or vmod `nodes` / DNS membership |
| Every node fetches the same object from the origin | Trace shows only `nX->MISS, origin`; `error_unhealthy`; `error_token` on peers | Same token and VCL everywhere; peers healthy and reachable; probe URL answered in `vcl_recv`; idempotent URL/Host rewrites; check the request is not a pass |
| Two nodes both log `Not self-routing, this is a primary node` for the same URL, `error_*` all 0 | Their member views differ. On **every** node: `varnishadm backend.list -p` (each `udo.cluster.*` backend, itself included, must be `Healthy`), and `md5sum` the deployed nodes file (diff it if sums differ) | Same nodes file, token and VCL on every node; open the node-to-node port both ways ([test below](#one-sided-membership-test)) |
| Clients get `403 Bad cluster token` | `error_token` on the node that answered | Tokens differ; a different VCL label with its own token; or a client sending `X-Cluster-Token` |
| `RETRY` in every trace, slow misses | `Cluster:` log lines, `BackendOpen`, peer reachability | Fix the node-to-node path (firewall, TLS, port) |
| Old content after a purge | Done once? | [Invalidate twice](#invalidation-do-it-twice) |
| POST arrives as GET at the origin | Requests routed between nodes | [Rarely needed](#rarely-needed) workaround |

Broader flow: [troubleshooting.md](troubleshooting.md).

## Invalidation: do it twice

PURGE, bans and ykey purges all work in a cluster, but must be sent to **every node, twice**: the second round, started after the first has finished, removes copies that non-primary nodes fetched from a primary while the first round was running. Same for every invalidation script or broadcast you use. Methods: [invalidation.md](invalidation.md).

## Storage sharding with MSE4

By default every node stores what passes through it (full replication). With persisted [MSE4](mse4.md), you can keep disk copies on the primary only and memory-only copies elsewhere:

```vcl
import mse4;
include "cluster.vcl";

sub vcl_backend_response {
	# persisted only on the primary; other nodes keep a memory-only copy
	if (bereq.backend == cluster.backend() && !cluster.self_is_next(1)) {
		mse4.set_storage(EPHEMERAL);
	}
}
```

`!cluster.self_is_next(N)` keeps disk copies on N nodes, so the cluster survives losing a node without a burst to the origin. Needs MSE4 as storage: on other storage `import mse4` still loads but `set_storage()` does nothing.

## VHA instead?

VHA (Varnish High Availability) pushes every object fetched from the origin to all peers through the Broadcaster. It needs the `varnish-plus-ha` package and Broadcaster and replicates everything everywhere. Prefer `cluster.vcl`; keep VHA for existing VHA deployments or when every node must hold every object. Setup and debugging: [add-ons.md](add-ons.md).

## Rarely needed

- **POST bodies downgraded to GET between nodes** (known issue): first thing in `vcl_recv`, `if (req.http.X-Cluster-Token && req.http.X-Body-Len) { set req.method = "POST"; }`.
- **Hash key**: change what selects the primary with `vcl_hash` or `cluster.set_hash()` (vmod `udo`, <https://docs.varnish-software.com/varnish-enterprise/vmods/udo/>).
- **TLS between nodes**: `.ssl = 1;` on static node backends, `https://` in the nodes file, or a DNS group on port 443.
- **VCL labels**: each labelled VCL can include `cluster.vcl`; give each its own token so label mix-ups show as `error_token`.
- **ESI and slicer** work; slicer subrequests follow the top request's primary. Do not set `resp.do_esi` in `vcl_deliver`.
- **Skip accounting** for a request: `set req.http.X-Cluster-Skip-Accounting = "true";` in `vcl_recv`.
- **Helm**: the official Varnish Enterprise chart enables the cluster with `cluster.enabled: true`.
- `nodes_read_delay` (0.05 s): wait after a file change before vmod `nodes` re-reads it.

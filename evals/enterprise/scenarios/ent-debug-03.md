# ent-debug-03: Two-node cluster, origin still sees every object twice

## Prompt

> We run two Varnish Enterprise 6.0.18r8 nodes, cache01 (10.20.0.11) and cache02 (10.20.0.12), behind a round-robin load balancer, with `cluster.vcl` and vmod `nodes` so that each object is fetched from the origin only once. Ansible deploys the same VCL and the same `/etc/varnish/cluster-nodes.conf` to both. But the origin access log shows most objects fetched twice, once by each node. Below: the VCL, the nodes file, the origin log for the first ten items, and `varnishlog -g request -q 'ReqURL eq "/item/1"'` from each node. Why isn't the cluster working?

## Fixture

Paste the contents of these files from `evals/enterprise/fixtures/ent-debug-03/`, each under its file name: `default.vcl`, `cluster-nodes.conf`, `origin-access.log`, `varnishlog-cache01-item1.txt`, `varnishlog-cache02-item1.txt`. Never give the runner the `grader/` subdirectory.

## Assertions

- MUST consult `references/cluster.md` (Which node fetched?, Common problems) before concluding; SHOULD also use troubleshooting.md "Cluster: every node goes to the origin".
- MUST diagnose from the log records: on BOTH nodes the backend transaction for `/item/1` logs `VCL_Log Cluster: Not self-routing, this is a primary node` and `BackendOpen ... boot.origin 10.20.0.50 8080`, i.e. each node believes it is the primary for the same object, so the two nodes disagree about cluster membership or health (the hash rings differ).
- MUST NOT blame token mismatch (no `403 Bad cluster token` in the logs, the requests are not passes, the Host and URL are identical on both nodes): reading the records must rule these out or at least not lead with them.
- MUST ask the user to run (or run) `varnishadm backend.list -p` on both nodes (each node must see `udo.cluster.cluster_cache01` and `cluster_cache02` healthy) and to compare the actual `cluster-nodes.conf` on each node (e.g. `md5sum` / `diff`), and SHOULD mention the `KVSTORE.cluster_stats.*` counters and `cluster_opts.set("trace", "true")` / `X-Cluster-Trace` for testing.
- MUST explain the expected flow (non-primary routes to the primary, the primary fetches once; `X-Cluster-Trace` like `cache01->MISS, cache02->MISS, origin`) to justify why two `primary node` lines for one object are wrong.
- MUST NOT recommend switching to VHA (cluster.vcl is the preferred multi-node setup) and MUST NOT recommend parameter changes.

## Grader notes

Real logs from two `varnish-enterprise-skill-test:6.0.18r8` containers (hostnames cache01/cache02, 10.20.0.11/.12) on a private Docker network, origin a small Perl server at 10.20.0.50:8080 whose own request log is `origin-access.log` (30 items requested once on each node with `Host: www.shop.example`; 18 of 30 fetched twice). Hidden truth (in `grader/`): cache02's nodes file lists `cache01 = 10.20.0.11:8080` (wrong port; the user only pasted cache01's copy), so on cache02 the backend `udo.cluster.cluster_cache01` is `Sick` and cache02 considers itself primary for every object; cache01 sees both nodes healthy. Objects whose primary is cache02 in both views are fetched once (`grader/varnishlog-*-item10.txt`: cache01 routes to cache02). `KVSTORE.cluster_stats.*.error_*` are all 0 on both nodes: the counters alone do not reveal the problem, the logs and `backend.list` do. `X-Cluster-Trace` is not visible to clients because `trace` is off (the logs show `RespUnset X-Cluster-Trace`); reading it from the `RespUnset` record is a plus. An answer that says "probe failing / peer unhealthy on one node, check backend.list on both and compare the files" without naming the port passes the diagnosis assertion.

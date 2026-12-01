# Add-ons: Broadcaster, VHA, WAF

Three products that run beside Varnish Enterprise 6.0: Broadcaster (fan out one HTTP request, usually an invalidation, to every node), VHA (Varnish High Availability: push replication of cached objects between nodes) and the WAF (ModSecurity inside Varnish). Essentials, failure modes and links; the product docs hold the full option lists.
Read this when invalidating on several nodes at once, when a setup already uses VHA (`include "vha6/…"`, `KVSTORE.vha6_stats.*` counters, `vha6-origin` headers), when someone asks how to replicate the cache between nodes, or when the WAF blocks too much, too little, or crashes Varnish.

## Contents
- [Which one do you need?](#which-one-do-you-need)
- [Broadcaster](#broadcaster)
- [VHA: push replication](#vha-push-replication)
- [WAF](#waf)
- [Rarely needed](#rarely-needed)

## Which one do you need?

| Need | Use | Notes |
|---|---|---|
| Several nodes, one cache: each object fetched from the origin once | **`cluster.vcl`** ([cluster.md](cluster.md)) | Ships with varnish-plus, no extra daemon. The default answer for multi-node caching |
| Every node must hold every object (e.g. nodes behind a dumb load balancer that must survive the loss of any peer with a warm cache) | VHA | Package `varnish-plus-ha` + Broadcaster. Keep for existing VHA setups or when this replication is a stated requirement |
| Send one PURGE, ban or ykey purge to all nodes | Broadcaster | Also needed by VHA |
| Block attacks (SQL injection, XSS, ...) with ModSecurity / OWASP CRS rules | WAF | Package `varnish-plus-waf`; only scans requests that go to the origin |

Packages: `varnish-broadcaster` ships in the `varnish/varnish-enterprise` image; `varnish-plus-ha` installs from the same `varnishplus/60-enterprise` repo as `varnish-plus` ([getting-started.md](getting-started.md)); the WAF is a separate product, ask Varnish Software for access. VHA and the WAF also need the license to cover them (`varnishadm license.show` lists features and add-ons).

## Broadcaster

A small daemon that receives one HTTP request and replays it, method, URL and headers, to every node in a list, then reports each node's status. It does not invalidate anything itself: every node must already handle the request (PURGE endpoint, ban, ykey purge: [invalidation.md](invalidation.md#purge-endpoint-behind-an-acl)), and the node ACL must allow the Broadcaster's address. Verified with varnish-broadcaster 1.6.4.

Node list, `/etc/varnish/nodes.conf` (the package's default `-cfg`; the image ships an example). Either plain `name = address` lines, or `[Group]` sections, never both in one file:

```ini
[Edge]
edge1 = http://10.0.0.11:6081
edge2 = http://10.0.0.12:6081
[Shield]
shield1 = https://10.0.1.11:443
```

Run it: `systemctl enable --now broadcaster` (unit runs `broadcaster -cfg /etc/varnish/nodes.conf -port 8088 -mgmt-port 8089 ...` as user `vbcast`; reload the node list with `systemctl reload broadcaster`, i.e. SIGHUP). Ports: **8088** requests to broadcast, **8089** management API and UI, 8443 instead of 8088 when `-crt` and `-key` are set.

```sh
# URL purge on every node: the Host header is part of the object hash
curl -s -X PURGE -H 'Host: www.example.com' http://bcast:8088/products/42
# ykey purge, matching the endpoint in invalidation.md
curl -s -X PURGE -H 'Ykey-Purge: product-42' http://bcast:8088/
# only one group, then groups in order (shield first, then edge)
curl -s -X PURGE -H 'Host: www.example.com' -H 'X-Broadcast-Group: Shield' http://bcast:8088/a
curl -s -X PURGE -H 'Host: www.example.com' -H 'X-Broadcast-Group: Shield Edge' -H 'X-Broadcast-InOrder: true' http://bcast:8088/a
```

Read the answer, do not just check for HTTP 200 (the Broadcaster answers 200 even when nodes failed). Verified response with one dead node:

```json
{
	"method": "PURGE",
	"uri": "/foo",
	"nodes": { "dead": 500, "n1": 200, "n2": 200 },
	"rate": 66,
	"done": true,
	"err": "Purge \"http://127.0.0.1:1/foo\": dial tcp 127.0.0.1:1: connect: connection refused\n"
}
```

- `nodes.<name>` is the node's own status, **or 500 when the Broadcaster could not reach it**; the reason is then in `err` (connection refused, or `context deadline exceeded` after `-timeout`, default 10s). A 403 is the node's ACL; a 503 comes from the node's own VCL.
- `rate` is the percentage of nodes that answered 2xx. Alert or retry when it is below 100.
- On a `cluster.vcl` cluster or with VHA, send each invalidation **twice**, the second after the first has completed ([cluster.md](cluster.md#invalidation-do-it-twice)).
- Other routing headers: `X-Broadcast-Random: *` (one node per group, the next one if it does not answer), `X-Broadcast-Skip: <names>`. `X-Broadcast-*` headers are not forwarded; the request body is never forwarded.

Debugging:
- On the nodes, broadcast requests carry `X-Broadcaster-Ua: Broadcaster/<version>`: `varnishlog -g request -q 'ReqHeader:X-Broadcaster-Ua' -i ReqMethod,ReqURL,RespStatus` ([logging.md](logging.md)).
- Broadcaster logs to stdout (journald): `journalctl -u broadcaster`; `-log DEBUG` shows every batch.
- `curl -s bcast:8089/api/ping` (answers 200 with `X-Pong`), `/api/configuration` (the node list it loaded), `/api/status` (jobs, for async mode), `/api/stats`.

Pitfalls:
- Boolean flags need `=`: `-a=true` (async: 202 + `X-Job-Id`, poll `/api/status`), `-mgmt-on=false`, `-keep-alive-disabled=true`. `-mgmt-on false` is silently ignored.
- Run by hand or in a container, it exits at startup when `/run/varnish-broadcaster` does not exist (`open /run/varnish-broadcaster/broadcaster.pid: no such file or directory`): add `-pid /tmp/broadcaster.pid`. The systemd unit creates the directory.
- Both ports bind `0.0.0.0` with no authentication: anyone who reaches 8088 can purge your whole cache. Bind with `-host`/`-mgmt-host` or firewall them ([security.md](security.md)).
- `-tls-verify` (`AUTO`, `CLIENT`, `SERVER`, `NONE`) applies to `https://` nodes; `NONE` trusts any certificate.

Docs: <https://docs.varnish-software.com/varnish-broadcaster/>, [configuration](https://docs.varnish-software.com/varnish-broadcaster/configuration/), [examples](https://docs.varnish-software.com/varnish-broadcaster/examples/).

## VHA: push replication

VHA6 replicates objects: when a node fetches an object from the origin, it asks the Broadcaster to tell its peers, and each peer fetches the object from that node (not from the origin) through a token-signed internal request. Every node ends up with every cacheable object. Compared with `cluster.vcl`: more memory and network per object, a Broadcaster to run, a second package to keep in step with `varnish-plus`; but a node can lose all peers and still serve everything it holds. Without that specific need, use [cluster.md](cluster.md).

Setup, on every node (docs procedure; the VCL below compiles with `varnish-plus-ha` 6.0.18r8 installed):
1. `apt-get install varnish-plus-ha varnish-broadcaster` (same version as `varnish-plus`).
2. `/etc/varnish/nodes.conf` identical on all nodes. Entry names must be the nodes' hostnames (FQDN), or VHA falls back to the public interface.
3. Broadcaster running (`systemctl enable --now broadcaster`).
4. At the top of the VCL (and of every VCL label that should replicate):

```vcl-snippet
vcl 4.1;

include "vha6/vha_auto.vcl";

sub vcl_init {
	vha6_opts.set("token", "same-long-random-secret-on-every-node");
	call vha6_token_init;
}
```

- `vcl 4.0` files: use `include "vha6/vha_auto_legacy_40.vcl";`. `vha_auto.vcl` in a 4.0 file fails with `VCL version 4.1 higher than the top level version 4.0`.
- It needs licensed VMODs (`accounting`, `kvstore`, `http`, ...): with the image's trial license, `varnishd -C` fails with `VMOD accounting is not available with the loaded Varnish Enterprise license`.
- Opt one node out: replace the include with `include "vha6/vha_disable.vcl";`. With Total Encryption, include it before VHA6.
- Old VHA4 setups: stop and disable `vha-agent`, remove `vha_40.vcl`/`vha_41.vcl` and `vha_opts.set()`.
- Invalidation: run it twice, on every node (Broadcaster), as for `cluster.vcl`.

Debugging (from the documentation, except the last item):
- Counters per VCL: `varnishstat -1 -f '*vha6_stats*'`. Healthy: `KVSTORE.vha6_stats.*.broadcasts` grows on the node that fetched, `KVSTORE.vha6_stats.*.fetch_peer_insert` on the others, `KVSTORE.vha6_stats.*.fetch_origin_deliver` on the node that served peers. Problems: `KVSTORE.vha6_stats.*.error_fetch` (peer unreachable), `KVSTORE.vha6_stats.*.error_fetch_insert`, `KVSTORE.vha6_stats.*.error_bad_token` (tokens differ), `KVSTORE.vha6_stats.*.error_version_mismatch` (different VHA versions across nodes). Full list: [monitoring](https://docs.varnish-software.com/varnish-high-availability/monitoring/); traffic per operation in `ACCG.vha6_*` (6.0.16r6+).
- Logs: `varnishlog -g request -q 'ReqMethod ~ "VHA"'` (replication traffic), `varnishlog -g request -q 'VHA6 ~ ERROR'` (VSL tag `VHA6`).
- Responses served from a replicated copy carry `vha6-origin: <hostname of the node that fetched it>`.
- Nothing replicates: check the Broadcaster first (`/api/configuration` lists every node, `journalctl -u broadcaster`), then that `nodes.conf` names match `hostname -f`.
- Child panic at VCL load with `Assert error in crypto_hash_kernel_init()`, or VCL init failing with `Kernel does not support AF_ALG SOCK_SEQPACKET`: the token code uses the kernel crypto API (AF_ALG socket), which containers with a restrictive seccomp profile or kernels without `algif_hash` do not offer (reproduced in a Docker container with the default seccomp profile).
- Never write `sub vcl_vha_internal` yourself ([vcl-fsm.md](vcl-fsm.md)).

Docs: <https://docs.varnish-software.com/varnish-high-availability/>, [installation](https://docs.varnish-software.com/varnish-high-availability/installation/), [settings](https://docs.varnish-software.com/varnish-high-availability/settings/) (rate limits, `min_ttl`, `max_bytes`, groups).

## WAF

This section is from the documentation: the WAF package is not in the official image. Varnish WAF embeds ModSecurity 3 in Varnish; you supply the rules, usually the OWASP Core Rule Set (CRS).

```vcl-snippet
vcl 4.1;

include "waf.vcl";

sub vcl_init {
	varnish_waf.add_files("/etc/varnish/modsec/modsecurity.conf");
	varnish_waf.add_files("/etc/varnish/modsec/owasp-crs-<version>/crs-setup.conf");
	varnish_waf.add_files("/etc/varnish/modsec/owasp-crs-<version>/rules/*.conf");
}
```

- Install `varnish-plus-waf`, then `sudo get_owasp_crs` to download the CRS into `/etc/varnish/modsec/`. Rule updates are yours to schedule.
- **Set `-p thread_pool_stack=96k`** (default 48k). Without it, expect child panics with `THIS PROBABLY IS A STACK OVERFLOW` ([parameters.md](parameters.md#thread_pool_stack)).
- Self-test after install: `varnishtest /etc/varnish/modsec/waf.vtc`.
- **The WAF only inspects misses and passes**: cache hits never reach ModSecurity. It protects the origin, not the delivery of cached content. Do cheap filtering (rate limits with `vsthrottle`, geo blocks, static files) in VCL before the WAF: fewer requests scanned, fewer rules run.
- Per request: `set req.http.waf-skip = "true";` skips the WAF; client IP comes from the first `X-Forwarded-For` entry, else `client.ip`.

"The WAF does not block anything": the shipped `modsecurity.conf` has `SecRuleEngine DetectionOnly` (rules run and log, nothing is blocked). Set `SecRuleEngine On` once tuned.

"The WAF blocks legitimate traffic" (false positives, CRS anomaly scoring): raise `inbound_anomaly_score_threshold` (default 5) and `outbound_anomaly_score_threshold` (default 4) temporarily, exercise the application, read the audit log, add `SecRuleRemoveById <id>` exclusions in the CRS after-rules exclusion file, then restore the thresholds. Lower paranoia levels give fewer false positives.

Debugging: `varnishlog -g request -i WAF` (VSL tag `WAF`: matched rules per request); `modsec-rules-check <files>` validates rule files (`Test ok.`); ModSecurity's debug and audit logs (`SecDebugLog`, `SecAuditEngine RelevantOnly`) are expensive, use them while testing only. Keep the package current: past releases fixed ModSecurity CVEs.

Docs: <https://docs.varnish-software.com/varnish-waf/>, [getting started](https://docs.varnish-software.com/varnish-waf/getting-started/), [ModSecurity settings](https://docs.varnish-software.com/varnish-waf/modsecurity/), [OWASP CRS](https://docs.varnish-software.com/varnish-waf/owasp-crs/).

## Rarely needed

Other VCL shipped in `/usr/share/varnish-plus/vcl/` ([vcl-reference.md](vcl-reference.md#vcl-shipped-with-enterprise)); each needs its VMODs in the license:

| Include | Purpose | Docs |
|---|---|---|
| `probe-proxy.vcl` | Send backend health probes through VCL first (routing, caching, collapsing of probes); include it before other includes such as VHA | [probe_proxy](https://docs.varnish-software.com/varnish-enterprise/vmods/probe_proxy/) |
| `veribot.vcl` | Verify that a client claiming to be a search crawler really is one (reverse and forward DNS) | [resolver](https://docs.varnish-software.com/varnish-enterprise/vmods/resolver/) |
| `datadome_api.vcl` | DataDome bot protection (needs a DataDome account) | [datadome](https://docs.varnish-software.com/varnish-enterprise/vmods/datadome/) |
| `total-encryption/*.vcl` | Encrypt cached objects in memory and on disk (`random_key.vcl`, `secret_key.vcl`) | [crypto](https://docs.varnish-software.com/varnish-enterprise/vmods/crypto/) |
| `aws/*.vcl` | Sign requests to AWS origins (S3), read AWS Secrets Manager | [aws](https://docs.varnish-software.com/varnish-enterprise/vmods/aws/) |

- VHA4 (`vha-agent`) is the legacy version: migrate to VHA6 or to `cluster.vcl`.
- Broadcaster `-confwatch 30s` re-reads `nodes.conf` periodically instead of on SIGHUP.

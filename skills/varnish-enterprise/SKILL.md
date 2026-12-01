---
name: varnish-enterprise
description: Varnish Enterprise 6.0 (varnish-plus) for admins and developers. Use when installing, configuring, operating, debugging or tuning Varnish Enterprise; writing, reviewing or testing VCL; or when the task mentions varnishd, varnishadm, varnishlog, varnishstat, varnishncsa, varnishtest or VTC, varnishgather, varnish-otel traces, 503 or Guru Meditation errors, the cache hit rate, backends, grace or TTL, or Enterprise features - the varnish-plus package or varnish/varnish-enterprise image, the license, MSE4 or mkfs.mse4, memory_target, ykey, purge, ban, udo, activedns, cluster.vcl, vmod nodes, kv, headerplus, urlplus, cookieplus, slicer, jwt, VHA.
---

# Varnish Enterprise 6.0

Route to the right reference, then read it. Every reference opens with "Read this when…" and a `## Contents` list; read only the sections you need.

## Edition check

Do this first, before any edition-specific advice (counters, parameters, VCL, storage, VMODs). Run `varnishd -V`, or read `001_varnishd_-V` in a gather.

- `varnish-plus-6.0.*`: Varnish Enterprise. Stay in this skill.
- `varnish-9.*`: Varnish Cache. Use the `varnish` skill. If it is not installed, still answer, but say plainly that counters, parameters and VCL may differ from these references.
- `varnish-6.*`, `varnish-7.*` or `varnish-8.*` without `plus`: an older Varnish Cache that neither skill targets. Say so before giving version-specific advice.
- Any other output, or no output: the edition cannot be determined. Ask the user before giving edition-specific advice.

## Scope

- **Varnish Enterprise 6.0** (`varnish-plus-6.0.*`), checked on `varnish-plus-6.0.18r8` and the `varnish/varnish-enterprise:6.0.18r8` image.
- Varnish Cache 9.x features (hook subs `vcl_req_*`, `vcl_backend_refresh`, `req.max_age`, `std.ban`, `include +glob`…) do not exist on 6.0. Never recommend them here; route to `varnish`.
- Not covered: Varnish Controller, MSE3 (migrate to MSE4), unreleased features.

## Naming rule

Installed tools: `varnishd`, `varnishadm`, `varnishstat`, `varnishlog`, `varnishlog-json`, `varnishncsa`, `varnishtop`, `varnishhist`, `varnishtest`, `varnishscoreboard`, `varnishgather`, `varnishreload`, `varnish-otel`, `broadcaster`, `mkfs.mse4`. Use only these names in commands and advice. The key-value VMOD is `kv` (`kvstore` is internal to shipped VCL).

## Golden rules

1. **License first.** `varnishd` running but nothing answers on the port is a license problem until proven otherwise: without a valid license the listen sockets never open. Check `varnishadm license.status`, fix with `varnishadm license.load <file>` (no restart), watch `LICENSE.expiry`. Licensed VMODs also fail at compile time (`VMOD <name> is not available with the loaded Varnish Enterprise license`).
2. **Data before tuning.** Change a parameter only when a counter or log record shows a problem, one at a time. `param.set` is lost at restart: persist it with `-p` in a systemd drop-in (`systemctl edit varnish`) and confirm with `varnishadm param.show changed`.
3. **Storage is MSE4, memory is the governor's job.** The package default is `-s malloc,256m`: switch to `-s mse4` (memory only) or `-s mse4,/etc/varnish/mse4.conf` (persisted) as the single `-s`, and size memory with `memory_target`. In containers set an absolute value below the limit: a percentage is taken from the host's RAM, not the cgroup limit.
4. **Fix the cause before raising a limit.** Find the VCL or headers that overflow the workspace, or the slow backend that holds threads, before raising `workspace_*` or `thread_pool_*` (6.0 defaults: `thread_pool_stack` 48k, `workspace_client`/`workspace_backend` 64k). Enterprise VMODs (`cookieplus`, `headerplus`, `urlplus`, `jwt`…) allocate from the workspace.
5. **Use 6.0 names.** Many 9.x counters, variables and functions do not exist on 6.0. On MSE4, `MAIN.n_lru_nuked` stays 0: `MSE4_MEM.c_eviction` counts objects leaving memory; on persisted MSE4 they stay on disk, and leaving the cache is `MSE4_STORE.<book>.<store>.c_segment_prune` and `MSE4.c_removed`. Backend health is `VBE.<vcl>.<backend>.is_healthy`. Alert on increases over a window, never on lifetime totals.
6. **Measure offload and hit ratio correctly.** Offload = `1 − backend_req/client_req`, the number that matters; hit ratio = `cache_hit/(cache_hit+cache_miss)`. Never add `cache_hitpass` or `cache_hitmiss` on top of pass and miss.
7. **Compile-check with the license loaded, then reload.** `varnishd -C -f /abs/file.vcl` (absolute path: a relative one is not found) refuses licensed VMODs without the license. Then `systemctl reload varnish` (runs `/usr/sbin/varnishreload`): no restart, no cache loss. Only `-a`, `-s`, `-j` and must-restart parameters need a restart, which empties memory-only MSE4; persisted MSE4 keeps its objects.
8. **Several nodes: `cluster.vcl` first.** `include "cluster.vcl";` plus vmod `nodes` gives one origin fetch per object per cluster, with no extra package. Debug with `X-Cluster-Trace` and `VCL_Log` records starting `Cluster:`; invalidate twice. VHA only when push replication is specifically wanted.
9. **Export with `varnish-otel`, traces included.** Metrics and logs via `OTEL_*` variables, traces via `include "otel.vcl";` in the active VCL. Give every tool the workdir varnishd uses (`-n`): `varnishadm`, `varnishstat`, `varnishlog`, `varnishgather`, `OTEL_VARNISH_WORKDIR`.
10. **VCL is the 6.0 state machine; prove it with a test.** Your `vcl_*` code runs first, then the built-in VCL unless you `return()`. No hook subs: to change one built-in check, copy the whole built-in step. `miss` is legal in `vcl_hit`. Ship each VCL change with a `varnishtest` case (one command per line) that shows the hit, pass, rewrite or failover you claim.

## Routing: if the task is… read…

### Debugging and operations

| Task | Read |
|---|---|
| Port does not answer, 503, "Backend fetch failed", Guru Meditation, slow, low hit rate, panics, restarts, OOM, memory growth, purge or DNS change does nothing | [troubleshooting.md](references/troubleshooting.md) first, then the reference it points to |
| Debug one request, `varnishlog -q` queries, access logs, JSON logs, Enterprise log records | [logging.md](references/logging.md) |
| Read `varnishstat`, hit ratio, offload, license/MSE4/cluster counters, dashboards and alerts | [metrics.md](references/metrics.md) |
| Prometheus, Grafana, OTel collector, Datadog, distributed traces; `OTEL_*` variables | [otel.md](references/otel.md) |
| Live incident, nothing collected yet: run `varnishgather` first, before restarting or changing anything (a varnishd restart loses the panic message, counters and the in-memory log). Or the user hands over a gather archive | [varnishgather.md](references/varnishgather.md) |
| Backend down, probes, timeouts, directors, retries, backend TLS, origin IPs change (`udo` + `activedns`) | [backends.md](references/backends.md) |
| Storage choice and sizing, `mse4.conf`, `mkfs.mse4`, memory governor, store offline, eviction | [mse4.md](references/mse4.md) |
| Several nodes, every node fetches from the origin, `cluster.vcl`, vmod `nodes`, "Bad cluster token" | [cluster.md](references/cluster.md) |
| VHA already in place, Broadcaster (invalidate many nodes), WAF | [add-ons.md](references/add-ons.md) |
| Understand how varnishd works (license gating, threads, workspaces, MSE4, VSM) | [architecture.md](references/architecture.md) |

### Writing VCL and using VMODs

| Task | Read |
|---|---|
| Write or debug any VCL; `return()` rejected; request takes the wrong path | [vcl-fsm.md](references/vcl-fsm.md) first |
| Recipe: cookies, bypass, normalisation, redirects, error pages, X-Cache, WebSockets, ESI, compression | [vcl-cookbook.md](references/vcl-cookbook.md) |
| Exact 6.0 syntax, variables and scope, shipped includes, load/switch VCL, labels, compile or `vcl.load` error | [vcl-reference.md](references/vcl-reference.md) |
| TTL, grace, keep, stale-if-error, Vary, hashing, "why is this not cached?" | [caching-policy.md](references/caching-policy.md) |
| Purge by tag (`ykey`), soft purge, PURGE endpoint, invalidating a cluster | [invalidation.md](references/invalidation.md) |
| Test VCL with varnishtest/VTC, CI gate, failing `.vtc` | [testing.md](references/testing.md) |
| Choose a VMOD, `import` fails, which package or license a VMOD needs | [vmod-catalog.md](references/vmod-catalog.md) |
| Combine VMODs: DNS backend pool, cluster on MSE4, tag purge endpoint, JWT cookie | [vmod-recipes.md](references/vmod-recipes.md) |
| Redirect map (`kv`), normalise with `headerplus`/`urlplus`, rate limit (`ratelimit`), large files (`slicer`) | [vmod-recipes-2.md](references/vmod-recipes-2.md) |

`kv` and `ratelimit` need the `varnish-plus-vmods-extra` package.

### Setup and automation

| Task | Read |
|---|---|
| Install, load the license, first setup, ports, switch to MSE4, first VCL, "where do I start?" | [getting-started.md](references/getting-started.md), then [vcl-fsm.md](references/vcl-fsm.md) |
| Run in Docker or Compose, image env vars, license mount, tools without a local install | [docker.md](references/docker.md) |
| HTTPS listener, certificates, HTTP/2, PROXY protocol, TLS to backends | [tls-http2.md](references/tls-http2.md) |
| Harden: CLI secret, `-r` locked params, purge ACLs, client.ip trust, license file | [security.md](references/security.md) |
| Set, persist or inspect a parameter; "should I tune X?" | [parameters.md](references/parameters.md) |
| Drive Varnish from Go (varnish-go: CLI, counters, logs, vtest) | [automation-go.md](references/automation-go.md) |

Tasks often span two rows: a 503 usually needs troubleshooting.md, then logging.md and backends.md; a new caching rule needs vcl-fsm.md, caching-policy.md and testing.md.

**No local install?** Run `varnishd -C`, `varnishtest`, `varnishlog -r` and the other tools from the `varnish/varnish-enterprise` image: [docker.md](references/docker.md#toolbox-no-local-install).

## Assets (copy and adapt)

| File | What it is |
|---|---|
| [assets/default.vcl](assets/default.vcl) | Starter VCL for a new site |
| [assets/basic.vtc](assets/basic.vtc) | Starter VTC: miss, hit, header rewrite, counters |
| [assets/fsm-tour.vtc](assets/fsm-tour.vtc) | Shows miss, hit, pass, hit-for-miss, synth and pipe paths |
| [assets/grace.vtc](assets/grace.vtc) | Grace and keep behaviour |

## Scripts

| Script | Use |
|---|---|
| [scripts/vg-check](scripts/vg-check) | Read-only triage of an extracted varnishgather (license, MSE4, memory governor, cluster, panics, backends): WARN/CAUTION/OK lines |
| [scripts/vg-log](scripts/vg-log) | Read a gather's `varnishlog.raw` with varnishlog/varnishncsa/varnishlog-json, locally or via Docker |

Usage and follow-up: [varnishgather.md](references/varnishgather.md).

## Verify your work

- VCL compiles, on a host with the license loaded: `varnishd -C -f "$PWD/file.vcl" >/dev/null 2>&1 && echo OK`, always with an absolute path. On failure rerun with `varnishd -C -f "$PWD/file.vcl" 2>&1 | tail -8` to see the error with file, line and position.
- No Varnish installed: the same commands in `varnish/varnish-enterprise:6.0.18r8` with the user's license mounted at `/etc/varnish/varnish-enterprise.lic`; without it, licensed VMODs are refused ([docker.md](references/docker.md#toolbox-no-local-install)). VCL using `kv` or `ratelimit` needs an image with `varnish-plus-vmods-extra`.
- VCL behaves: write a `.vtc` (start from [assets/basic.vtc](assets/basic.vtc)) and run `varnishtest -v test.vtc`. A passing test does not prove the license covers the VCL: run the compile check too.
- Live change took effect: `varnishadm vcl.list`, `varnishadm param.show changed`, then a request with `varnishlog -g request -q 'ReqURL ~ "^/path"'`.
- Never claim a VCL works without at least the compile check.

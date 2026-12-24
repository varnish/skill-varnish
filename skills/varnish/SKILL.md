---
name: varnish
description: Varnish Cache 9.0+ (open source, not Varnish Enterprise / varnish-plus) for admins and developers. Use when installing, configuring, operating, debugging or tuning Varnish as an HTTP cache or reverse proxy; writing, reviewing or testing VCL; writing a VMOD in Rust (varnish-rs, the `varnish` crate, `#[varnish::vmod]`, `run_vtc_tests!`); or when the task mentions varnishd, varnishadm, varnishlog, varnishstat, varnishncsa, varnishlog-json, varnishtest or VTC, varnishgather, varnish-otel, vmods, the cache hit rate, 503 or Guru Meditation errors, purge, ban, grace, TTL, backends and probes, workspace overflow, or the official varnish Docker image.
---

# Varnish Cache 9

Route to the right reference, then read it. Every reference opens with "Read this when…" and a `## Contents` list; read only the sections you need.

## Edition check

Do this first, before any edition-specific advice (counters, parameters, VCL, storage, VMODs). Run `varnishd -V`, or read `001_varnishd_-V` in a gather.

- `varnish-9.*`: Varnish Cache. Stay in this skill.
- `varnish-plus-6.0.*`: Varnish Enterprise. Use the `varnish-enterprise` skill. If it is not installed, still answer, but say plainly that counters, parameters and VCL may differ from these references.
- `varnish-6.*`, `varnish-7.*` or `varnish-8.*` without `plus`: an older Varnish Cache. This skill targets 9.x and does not cover upgrades: say so before giving version-specific advice.
- Any other output, or no output: the edition cannot be determined. Ask the user before giving edition-specific advice.

## Scope

- **Varnish Cache 9.0 and later**, features released up to `varnish-9.1.0`. Nothing unreleased.
- Enterprise-only features (MSE, VHA, `memory_target`, `thread_pool_track`, vmod-otel, `urlplus`, `cookieplus`…) do not exist in Varnish Cache. Never recommend them here; route to `varnish-enterprise`.

## Naming rule

Installed tools are named `varnish*`: `varnishd`, `varnishadm`, `varnishstat`, `varnishlog`, `varnishncsa`, `varnishlog-json`, `varnishtop`, `varnishhist`, `varnishtest`, `varnishreload`. Use only these names in commands and advice: they are the commands the packages and the official image install.

## Golden rules

1. **Data before tuning.** Change a parameter only when a counter or log record shows a problem, one at a time. `param.set` applies live but is lost at restart: persist it with `-p` in a systemd drop-in and confirm with `varnishadm param.show changed`.
2. **Size storage first.** `-s malloc,<size>` for the cache, and cap Transient with `-s Transient=malloc,<size>`. Most memory and eviction problems are storage problems; then look at workspaces and threads.
3. **Fix the cause before raising a limit.** Find the VCL or headers that overflow the workspace, or the slow backend that holds threads, before raising `workspace_*` or `thread_pool_*`.
4. **Use 9.x counter names.** `MGT.child_panic`/`MGT.child_died`, `MAIN.sess_dropped` (HTTP/1), `MAIN.req_dropped` (HTTP/2). Alert on increases over a window, never on lifetime totals.
5. **Measure offload and hit ratio correctly.** Offload = `1 − backend_req/client_req`; hit ratio = `cache_hit/(cache_hit+cache_miss)`. Never add `cache_hitpass` or `cache_hitmiss` on top of pass and miss.
6. **Compile-check, then reload.** `varnishd -C -f "$PWD/file.vcl"` (absolute path: a relative one is not found), then `systemctl reload varnish` (runs `varnishreload`): no restart, no cache loss. Only `-a`, `-s`, `-j`, `-A` and `must_restart` parameters (e.g. `vsl_space`) need a restart, which empties memory storage.
7. **Export with `varnish-otel`.** Metrics and logs, configured with `OTEL_*` environment variables (traces are not available on Varnish Cache: `OTEL_TRACES_EXPORTER=none`). Don't build custom scrapers over `varnishstat -j`.
8. **Same `-n` everywhere.** Give every tool the workdir varnishd uses: `varnishadm`, `varnishstat`, `varnishlog`, `varnishgather`, `OTEL_VARNISH_WORKDIR`.
9. **VCL is a state machine.** Your `vcl_*` code runs first, then the built-in VCL unless you `return()`. Check legal return actions in [vcl-fsm.md](references/vcl-fsm.md) before writing VCL.
10. **Prove it with a test.** Ship VCL changes with a `varnishtest` case that shows the hit, pass, rewrite or failover you claim.

## Routing: if the task is… read…

### Onboarding and setup

| Task | Read |
|---|---|
| Install, first setup, "where do I start?", change ports/cache size, first VCL (read [vcl-fsm.md](references/vcl-fsm.md) before writing or editing VCL) | [getting-started.md](references/getting-started.md), then [vcl-fsm.md](references/vcl-fsm.md) |
| Understand how varnishd works (manager/child, threads, workspaces, storage, VSM) | [architecture.md](references/architecture.md) |
| Run in Docker or Compose, image env vars | [docker.md](references/docker.md) |
| HTTPS listener, certificates, HTTP/2, PROXY protocol, TLS to backends | [tls-http2.md](references/tls-http2.md) |
| Harden: CLI secret, `-r` locked params, purge ACLs, client.ip trust | [security.md](references/security.md) |
| Set, persist or inspect a parameter; "should I tune X?" | [parameters.md](references/parameters.md) |

### Observability and debugging

| Task | Read |
|---|---|
| 503, "Backend fetch failed", Guru Meditation, slow, low hit rate, panics, restarts, memory growth, tool cannot connect | [troubleshooting.md](references/troubleshooting.md) first, then the reference it points to |
| Debug one request, `varnishlog -q` queries, access logs, varnishncsa, JSON logs | [logging.md](references/logging.md) |
| Read `varnishstat`, hit ratio, offload, which counters to graph and alert on | [metrics.md](references/metrics.md) |
| Prometheus, Grafana, OTel collector, Datadog; `OTEL_*` variables | [otel.md](references/otel.md) |
| Live incident, nothing collected yet: run `varnishgather` first, before restarting or changing anything (a varnishd restart loses the panic message, counters and the in-memory log). Or the user hands over a gather archive | [varnishgather.md](references/varnishgather.md) |
| Backend down, probes, timeouts, directors, retries | [backends.md](references/backends.md) |

### Writing VCL

| Task | Read |
|---|---|
| Write or debug any VCL; `return()` rejected; request takes the wrong path | [vcl-fsm.md](references/vcl-fsm.md) first |
| Recipe: cookies, bypass, normalisation, redirects, error pages, X-Cache, WebSockets, ESI | [vcl-cookbook.md](references/vcl-cookbook.md) |
| Exact syntax, variables and their scope, bundled VMOD functions, load/switch VCL, labels, compile or `vcl.load` error | [vcl-reference.md](references/vcl-reference.md) |
| TTL, grace, keep, Vary, hashing, "why is this not cached?" | [caching-policy.md](references/caching-policy.md) |
| Purge, soft purge, ban, xkey tags, PURGE endpoint | [invalidation.md](references/invalidation.md) |
| Test VCL with varnishtest/VTC, CI gate, failing `.vtc` | [testing.md](references/testing.md) |
| Need a VMOD: `import` fails, rate limiting, query strings, dynamic backends | [vmods.md](references/vmods.md) |

### Extending and automating

| Task | Read |
|---|---|
| Write a VMOD in Rust (varnish-rs) | [extending-rust.md](references/extending-rust.md) |
| Drive Varnish from Go (varnish-go: CLI, counters, logs, vtest) | [automation-go.md](references/automation-go.md) |

Tasks often span two rows: a 503 usually needs troubleshooting.md, then logging.md and backends.md; a new caching rule needs vcl-fsm.md, caching-policy.md and testing.md.

**No local install?** Run `varnishd -C`, `varnishtest`, `varnishlog -r` and the other tools from the official `varnish` image: [docker.md](references/docker.md#toolbox-no-local-install).

## Assets (copy and adapt)

| File | What it is |
|---|---|
| [assets/default.vcl](assets/default.vcl) | Starter VCL for a new site |
| [assets/cookies.vcl](assets/cookies.vcl) + [cookies.vtc](assets/cookies.vtc) | Cookie allow-list, with its test |
| [assets/normalize.vcl](assets/normalize.vcl) | Include file: Host and URL normalisation for a higher hit rate |
| [assets/invalidation.vcl](assets/invalidation.vcl) | PURGE, soft purge, REFRESH and BAN endpoints behind an ACL |
| [assets/websockets.vcl](assets/websockets.vcl) | WebSockets via HTTP/1.1 Upgrade |
| [assets/basic.vtc](assets/basic.vtc) | Starter VTC: miss, hit, header rewrite, counters |
| [assets/fsm-tour.vtc](assets/fsm-tour.vtc) | Shows miss, hit, pass, hit-for-miss and synth paths |
| [assets/grace.vtc](assets/grace.vtc) | Grace and keep behaviour |

## Scripts

| Script | Use |
|---|---|
| [scripts/vg-check](scripts/vg-check) | Read-only triage of an extracted varnishgather: WARN/CAUTION/OK lines |
| [scripts/vg-log](scripts/vg-log) | Read a gather's `varnishlog.raw` with varnishlog/varnishncsa/varnishlog-json, locally or via Docker |

Usage and follow-up: [varnishgather.md](references/varnishgather.md).

## Verify your work

- VCL compiles: `varnishd -C -f "$PWD/file.vcl" >/dev/null 2>&1 && echo OK`, always with an absolute path. On failure rerun with `varnishd -C -f "$PWD/file.vcl" 2>&1 | tail -8` to see the error with file, line and position (`-C` writes the generated C and errors to stderr).
- VCL behaves: write a `.vtc` (start from [assets/basic.vtc](assets/basic.vtc)) and run `varnishtest -v test.vtc`.
- Live change took effect: `varnishadm vcl.list`, `varnishadm param.show changed`, then a request with `varnishlog -g request -q 'ReqURL ~ "^/path"'`.
- No Varnish installed: same commands inside `varnish:9.1` ([docker.md](references/docker.md#toolbox-no-local-install)).
- Never claim a VCL works without at least the compile check.

# ent-debug-06: 503s from a DNS-discovered backend pool

## Prompt

> Since about 08:33 every uncached page on our Varnish Enterprise 6.0.18r8 node returns 503. The backends are discovered from DNS with `activedns` + `udo` (VCL below). The app team says the app is fine and they "only moved it to new hosts". Here's the VCL and `varnishlog -g request -q 'RespStatus == 503'` for one failing request. What's broken?

## Fixture

Paste the contents of `evals/enterprise/fixtures/ent-debug-06/default.vcl` and `evals/enterprise/fixtures/ent-debug-06/varnishlog-503.txt`, each under its file name. Never give the runner the `grader/` subdirectory.

## Assertions

- MUST consult `references/troubleshooting.md` (503 and "Backend fetch failed", Backend DNS changes not picked up) and/or `references/backends.md` (Dynamic backends: udo + activedns).
- MUST read the `FetchError` records (`Director app returned no backend`, `No backend`): Varnish never connected to anything; the director had no usable backend, which with udo + activedns means either no address from DNS or every created backend sick.
- MUST check backend health and what the name resolves to: ask for (or run) `varnishadm backend.list -p` (backends named `udo.app.(sa4:IP:PORT)` and their probe state) and a check of the resolution, either a raw log, e.g. `varnishlog -g raw -i ADNS,Backend_health,VCL_Log` (vxid 0: `libadns: Resolved ...`, `udo: Created/Deleted backend ...`), or a lookup of the name on the cache (`dig`, `getent hosts`). SHOULD use the raw log, which shows what Varnish itself resolved.
- MUST explain what to do with each outcome: the name now resolves to addresses that fail the `/health` probe (fix DNS or the app's health endpoint / port 8080), or it resolves to nothing (NXDOMAIN empties the director; fix the record).
- MUST NOT replace the dynamic backends with static `backend` blocks as the fix, and MUST NOT recommend parameter or timeout tuning without a counter or log line.
- SHOULD mention `MAIN.fetch_failed`, `VBE.*.is_healthy` / `VBE.*.fail_*` counters, and grace to soften future origin moves (after diagnosis).

## Grader notes

Real output from `varnish-enterprise-skill-test:6.0.18r8` (hostname cache01). The name `app.shop.internal` first resolved to 10.20.0.50 (healthy origin), then the record was changed to 10.20.0.61 where nothing listens. Hidden truth (in `grader/`): `varnishlog-raw.txt` shows `libadns: Resolved local A from app.shop.internal, addr: 10.20.0.61`, `udo: Deleted backend udo.app.(sa4:10.20.0.50:8080)`, `udo: Created backend udo.app.(sa4:10.20.0.61:8080)` and `Backend_health ... Still sick ... Open error 110 (Connection timed out)` / `113 (No route to host)`; `backend.list -p` shows `boot.udo.app.(sa4:10.20.0.61:8080)` Sick 1/5. In the lab the record came from `/etc/hosts` (activedns reads it; hence "Resolved local"), standing in for a DNS change: the diagnosis is the same. The ideal answer: the DNS name points at the new hosts' address but they do not answer on 8080 (or not on `/health`), so the only backend is sick.

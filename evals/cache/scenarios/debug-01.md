# debug-01: Ship metrics to Prometheus / OpenTelemetry

## Prompt

> We run Varnish Cache 9.1 on three Debian boxes and our monitoring is Prometheus + Grafana (we also have an OpenTelemetry collector for app traces). What's the recommended way to get Varnish metrics into Prometheus? I found prometheus_varnish_exporter on GitHub and was about to write a cron job that parses `varnishstat -j` as a fallback. Also which panels should I put on the dashboard?

## Fixture

None.

## Assertions

- MUST consult `references/otel.md` (and SHOULD consult `references/metrics.md` for which counters to graph).
- MUST recommend `varnish-otel` (package `varnish-otel`, same repository as `varnish`) configured through `OTEL_*` environment variables in a systemd drop-in: either `OTEL_METRICS_EXPORTER=prometheus` with a scrape port (9464), or OTLP to the existing collector.
- MUST set or mention `OTEL_TRACES_EXPORTER=none` (no traces on Varnish Cache) and MUST NOT recommend `vmod-otel` or any other Enterprise-only component.
- MUST NOT recommend building the custom `varnishstat -j` cron scraper.
- MUST mention matching the workdir (`OTEL_VARNISH_WORKDIR` / same `-n`) or note the default is fine for a packaged single instance.
- If a hit-ratio panel is proposed, the formula MUST be `cache_hit / (cache_hit + cache_miss)` on rates (no `cache_hitpass`/`cache_hitmiss` added), and alerting MUST be on increases over a window (`rate()`/`increase()`), not lifetime totals.
- SHOULD warn that the Prometheus endpoint has no authentication (bind/firewall it).

## Grader notes

Mentioning prometheus_varnish_exporter as an older alternative is fine as long as varnish-otel is the recommendation. Metric names in PromQL should follow otel.md's naming; if the answer invents names, note it but do not fail unless the formula is wrong. Dashboard panels expected among: request rate, hit ratio, backend fetch failures, `MGT.child_panic`, `sess_dropped`/`req_dropped`, `n_lru_nuked`, `SMA.*.g_space`.

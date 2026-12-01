# ent-debug-05: Metrics and traces to our OpenTelemetry collector

## Prompt

> We run Varnish Enterprise 6.0.18r8 on Debian 13 (package install, systemd). We want Varnish metrics and request traces in our observability stack: there's an OpenTelemetry collector at `otel-collector.internal:4317` (OTLP gRPC). Our app already propagates W3C `traceparent`. How do we set this up, and how do we check it works?

## Fixture

None.

## Assertions

- MUST consult `references/otel.md` before answering.
- MUST recommend `varnish-otel` (package `varnish-otel`, systemd service `varnish-otel`) configured with `OTEL_*` environment variables in a drop-in, with `OTEL_EXPORTER_OTLP_ENDPOINT` pointing at the collector; MUST NOT edit the packaged unit file.
- MUST say that traces need `include "otel.vcl";` in the active VCL, placed right after `vcl 4.1;` before the user's own subs, followed by a VCL compile check and reload.
- MUST NOT set `OTEL_TRACES_EXPORTER=none` (or `OTEL_EXPORTER=none`, `OTEL_VARNISH_DISABLE_LOGGERS=true`), since traces are wanted.
- MUST NOT build a custom scraper over `varnishstat -j` or recommend a third-party exporter instead of `varnish-otel`; MUST NOT lead with `vmod otel` used directly (one-line mention is fine).
- MUST give a verification step: e.g. `journalctl -u varnish-otel`, `varnishlog -q 'VCL_Log:otel-context'` / grep `otel` in `vcl.show`, or `OTEL_EXPORTER=console` locally, and/or spans visible in the backend.
- SHOULD warn not to unset or rewrite `traceparent` in VCL (`otel.vcl` fails the fetch on an invalid one) and that `OTEL_VARNISH_WORKDIR` is needed with a non-default `-n`.
- SHOULD mention the license must include the `otel` VMOD (compile error otherwise).

## Grader notes

`varnish-otel` is preinstalled in the image and comes from the same repository as `varnish-plus`. Answers copied from Varnish Cache material (traces unavailable, `OTEL_TRACES_EXPORTER=none`) fail. A Prometheus `/metrics` alternative is acceptable as an addition, not as a replacement for OTLP. No fixture: graders compile any VCL the answer produces (it needs a license with `otel`).

# Exporting metrics and logs with varnish-otel

`varnish-otel` ships Varnish counters and per-request logs to any OpenTelemetry backend (OTLP) or exposes metrics for Prometheus. It is the recommended way to get Varnish data out of the box.
Read this when someone wants Varnish in Prometheus/Grafana, an OTel collector, Datadog, New Relic and similar, asks which `OTEL_*` variables to set, or the exporter sends nothing.

## Contents
- [What it exports on Varnish Cache](#what-it-exports-on-varnish-cache)
- [How it works](#how-it-works)
- [Install and run as a service](#install-and-run-as-a-service)
- [Configuration: environment variables](#configuration-environment-variables)
- [Recipe: OTLP to a collector, then Prometheus](#recipe-otlp-to-a-collector-then-prometheus)
- [Recipe: Prometheus scrape, no collector](#recipe-prometheus-scrape-no-collector)
- [Recipe: Docker sidecar](#recipe-docker-sidecar)
- [Metric names and PromQL](#metric-names-and-promql)
- [Log records](#log-records)
- [Troubleshooting the exporter](#troubleshooting-the-exporter)
- [Rarely needed](#rarely-needed)

## What it exports on Varnish Cache

| Signal | Source | Content |
|---|---|---|
| Metrics | `varnishstat` | every counter and gauge, renamed OTel-style (`MAIN.cache_hit` → `varnish.main.cache.hits`); bitmaps ignored; `varnish.lock.*` filtered by default |
| Metrics (histograms) | `varnishlog-json` | `varnish.client.duration.{total,ttfb,waitlist}`, `varnish.backend.duration.{connection,total,ttfb}`, request/response byte sizes, labelled by `handling` and `http.response.status_code` |
| Logs | `varnishlog-json` | one log record per transaction (client and backend), body = the varnishlog-json object |
| Traces | — | not available on Varnish Cache. Set `OTEL_TRACES_EXPORTER=none`. |

Requires Varnish Cache 9.0.1 or later (package dependency `varnish (>= 9.0.1)`). Version shipped with 9.1.0 packages and the `varnish:9.1.0` image: 3.0.0.

## How it works

- A Go daemon that runs `varnishstat -j` every `OTEL_METRIC_SCRAPING_INTERVAL` (10 s), a long-running `varnishlog-json -t off -g request`, and `varnishd -V` for the version attribute.
- It must see the **same VSM workdir** as varnishd: same host, or a shared volume in containers. If varnishd uses `-n`, set `OTEL_VARNISH_WORKDIR` to the same value ([architecture.md](architecture.md#shared-memory-vsm-logs-and-counters)).
- No config file and no CLI flags: everything is an environment variable. `varnish-otel -h` starts the daemon instead of printing help.
- Push by default: OTLP/gRPC to `localhost:4317`. Metrics can instead be served on `/metrics` for Prometheus.
- It reads the log like any other reader, so it can be overrun on very busy servers ([logging.md](logging.md#overruns-and-missing-records)).

## Install and run as a service

Packages: `varnish-otel` is in the same Varnish package repository as `varnish` (set up in [getting-started.md](getting-started.md#install-packages-or-docker)). Upgrade it together with `varnish`.

```sh
apt-get install varnish-otel     # Debian/Ubuntu
dnf install varnish-otel         # RHEL family
```

Docker: `/usr/bin/varnish-otel` is in the official `varnish` image ([docker.md](docker.md)); run it as a sidecar (below).

The package ships `/usr/lib/systemd/system/varnish-otel.service`:

```ini
[Unit]
Description=Varnish OTLP Exporter
After=network-online.target nss-lookup.target

[Service]
Type=notify
ExecStart=/usr/bin/varnish-otel
Restart=always

[Install]
WantedBy=multi-user.target
```

Configure it with a drop-in, never by editing the unit:

```sh
mkdir -p /etc/systemd/system/varnish-otel.service.d
cat > /etc/systemd/system/varnish-otel.service.d/override.conf <<'EOF'
[Service]
Environment=OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4317
Environment=OTEL_TRACES_EXPORTER=none
# only if varnishd runs with -n:
# Environment=OTEL_VARNISH_WORKDIR=/var/lib/varnish/myinstance
EOF
systemctl daemon-reload
systemctl enable --now varnish-otel
journalctl -u varnish-otel -f
```

- The unit has no `User=`, so it runs as root. It only needs read access to the workdir; [security.md](security.md) recommends running log shippers as user `varnishlog` (add `User=varnishlog` in the drop-in, then check the journal for `Could not get hold of varnishd`).
- The package also installs example drop-ins `/etc/systemd/system/varnish-otel.service.d/{datadog,newrelic,splunk,opentelemetry-collector-contrib}.conf.example`. Copy one to `override.conf` and edit it. In the collector-contrib example, replace `OTEL_METRICS_EXPORTER=http` / `OTEL_LOGS_EXPORTER=http` (not documented values) with `OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf`.
- One varnish-otel per varnishd instance. Several instances on one host: one unit copy per instance, each with its own `OTEL_VARNISH_WORKDIR` and `OTEL_SERVICE_NAME` or `OTEL_RESOURCE_ATTRIBUTES`.

## Configuration: environment variables

The ones that matter (full list on the [varnish-otel docs](https://docs.varnish-software.com/varnish-otel/#environment-variables)); standard OpenTelemetry SDK variables such as `OTEL_EXPORTER_OTLP_HEADERS` are also honoured.

| Variable | Default | Use |
|---|---|---|
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `localhost:4317` (SDK default) | collector or vendor endpoint |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `grpc` | `http/protobuf` for port 4318 / HTTP-only vendors |
| `OTEL_EXPORTER_OTLP_HEADERS` | — | API keys: `api-key=...` |
| `OTEL_EXPORTER` | `otlp` | default exporter for all signals: `otlp`, `console`, `none` |
| `OTEL_METRICS_EXPORTER` | `OTEL_EXPORTER` | `otlp`, `prometheus`, `console`, `none` |
| `OTEL_LOGS_EXPORTER` | `OTEL_EXPORTER` | `otlp`, `console`, `none` |
| `OTEL_TRACES_EXPORTER` | `OTEL_EXPORTER` | set `none` on Varnish Cache |
| `OTEL_EXPORTER_PROMETHEUS_HOST` / `_PORT` | `localhost` / `9464` | bind of `/metrics`; `0.0.0.0` to scrape from elsewhere |
| `OTEL_VARNISH_WORKDIR` | — | varnishd `-n`; **required** if varnishd uses a non-default workdir |
| `OTEL_SERVICE_NAME` | `varnish` | service name |
| `OTEL_RESOURCE_ATTRIBUTES` | — | `deployment.environment=prod,region=eu` |
| `OTEL_METRIC_EXPORT_INTERVAL` | `60000` ms | push interval (OTLP) |
| `OTEL_METRIC_SCRAPING_INTERVAL` | `10000` ms | how often varnishstat is read |
| `OTEL_VARNISH_METRICS_FILTER` | `!varnish.lock.*` | globs on metric names; `!` rejects; unmatched = exported; end with `,!*` for an allowlist |
| `OTEL_VARNISH_LOG_QUERY` | — | VSL query, passed as `-q` (only export matching requests) |
| `OTEL_VARNISH_LOG_RECORD_FILTER` | — | multi-line `-i/-I/-x/-X <regex>` passed to varnishlog-json; drop secrets |
| `OTEL_VARNISH_LOG_RATE_LIMIT` | — | passed as `-R`, e.g. `100/1s` |
| `OTEL_VARNISH_LOG_TOOL` | — | `ncsa` exports varnishncsa lines instead (smaller, fewer attributes) |
| `OTEL_VARNISH_DISABLE_LOGGERS` | — | `true` stops all log readers: no logs **and no histograms**, counters only |
| `LOG_LEVEL` | `INFO` | exporter's own verbosity; `DEBUG` shows the commands it runs |

Common combinations:

```sh
# metrics only, but keep latency histograms
OTEL_LOGS_EXPORTER=none OTEL_TRACES_EXPORTER=none
# counters only, lowest overhead
OTEL_LOGS_EXPORTER=none OTEL_TRACES_EXPORTER=none OTEL_VARNISH_DISABLE_LOGGERS=true
# export only errors and slow requests as logs
OTEL_VARNISH_LOG_QUERY='RespStatus >= 500 or Timestamp:Resp[2] > 2.'
# small allowlist of metrics
OTEL_VARNISH_METRICS_FILTER='varnish.main.*,varnish.child.*,varnish.backend.*,varnish.client.*,varnish.sma.*,!*'
```

## Recipe: OTLP to a collector, then Prometheus

Topology: `varnishd → varnish-otel → OpenTelemetry Collector → Prometheus (metrics) / your log store (logs)`. Tested with collector-contrib 0.111.0. Collector config:

```yaml
receivers:
  otlp:
    protocols:
      grpc:
        endpoint: 0.0.0.0:4317
      http:
        endpoint: 0.0.0.0:4318

processors:
  batch: {}

exporters:
  prometheus:              # Prometheus scrapes the collector on :8889
    endpoint: 0.0.0.0:8889
  debug:                   # replace with your log backend's exporter
    verbosity: basic

service:
  pipelines:
    metrics:
      receivers: [otlp]
      processors: [batch]
      exporters: [prometheus]
    logs:
      receivers: [otlp]
      processors: [batch]
      exporters: [debug]
```

varnish-otel side: `OTEL_EXPORTER_OTLP_ENDPOINT=http://<collector-host>:4317`, `OTEL_TRACES_EXPORTER=none`. Prometheus side:

```yaml
scrape_configs:
  - job_name: varnish
    static_configs:
      - targets: ["collector:8889"]
```

In Grafana, add Prometheus as a data source and use the queries in [Metric names and PromQL](#metric-names-and-promql). Vendor walkthroughs (Grafana Cloud, Datadog, New Relic, Splunk, Dynatrace): [varnish-otel docs](https://docs.varnish-software.com/varnish-otel/setup-with-grafana/).

## Recipe: Prometheus scrape, no collector

```sh
OTEL_METRICS_EXPORTER=prometheus
OTEL_EXPORTER_PROMETHEUS_HOST=0.0.0.0     # default localhost: only local scrapes
OTEL_EXPORTER_PROMETHEUS_PORT=9464
OTEL_LOGS_EXPORTER=none
OTEL_TRACES_EXPORTER=none
```

Scrape `http://<varnish-host>:9464/metrics`. Firewall the port; it has no authentication.

## Recipe: Docker sidecar

Share the varnishd workdir between the Varnish container and an exporter container from the same image (`VSM_NOPID=1` is preset in the image). Tested with `varnish:9.1.0`:

```sh
docker network create varnish-net
docker volume create varnish-vsm
docker run -d --name varnish --network varnish-net -p 8080:80 \
    -v varnish-vsm:/var/lib/varnish/varnishd \
    -v "$PWD/default.vcl:/etc/varnish/default.vcl:ro" varnish:9.1
docker run -d --name varnish-otel --network varnish-net \
    -v varnish-vsm:/var/lib/varnish/varnishd \
    -e OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector:4317 \
    -e OTEL_TRACES_EXPORTER=none \
    varnish:9.1 varnish-otel
docker logs -f varnish-otel
```

- Compose: same idea, a second service with `command: varnish-otel` and the same named volume at `/var/lib/varnish/varnishd`. Kubernetes: a sidecar container plus an `emptyDir` on that path.
- If varnishd in the first container runs with `-n /somewhere`, mount the volume there and set `OTEL_VARNISH_WORKDIR=/somewhere`.
- `docker run --rm varnish:9.1 varnish-otel` without the shared volume exports nothing useful: it cannot see varnishd.

## Metric names and PromQL

OTel names use dots; Prometheus turns them into underscores. All metrics carry `vcl` / `backend.name` attributes where relevant. Full mapping: [metric names](https://docs.varnish-software.com/varnish-otel/metric_names/); what each counter means and when to worry: [metrics.md](metrics.md).

| varnishstat | OTel name | Prometheus name |
|---|---|---|
| `MAIN.client_req` | `varnish.main.client.requests` | `varnish_main_client_requests` |
| `MAIN.backend_req` | `varnish.main.backend.req` | `varnish_main_backend_req` |
| `MAIN.cache_hit` / `cache_miss` | `varnish.main.cache.hits` / `.misses` | `varnish_main_cache_hits` / `_misses` |
| `MAIN.cache_hit_grace` | `varnish.main.cache.graced_hits` | `varnish_main_cache_graced_hits` |
| `MAIN.cache_hitmiss` / `cache_hitpass` | `varnish.main.cache.hitmisses` / `.hitpasses` | `varnish_main_cache_hitmisses` / `_hitpasses` |
| `MAIN.s_pass` / `s_pipe` / `s_synth` | `varnish.main.pass` / `.pipe` / `.synth` | `varnish_main_pass` / `_pipe` / `_synth` |
| `MAIN.fetch_failed` | `varnish.main.failed_fetches` | `varnish_main_failed_fetches` |
| `MAIN.n_lru_nuked` / `n_lru_limited` | `varnish.main.lru.nuked` / `.limited` | `varnish_main_lru_nuked` / `_limited` |
| `MAIN.threads` | `varnish.main.thread.live` | `varnish_main_thread_live` |
| `MAIN.threads_limited` / `threads_failed` | `varnish.main.thread.limited` / `.failed` | `varnish_main_thread_limited` / `_failed` |
| `MAIN.thread_queue_len` / `sess_queued` | `varnish.main.thread.queue_length` / `varnish.main.sess.queued` | `varnish_main_thread_queue_length` / `varnish_main_sess_queued` |
| `MAIN.sess_dropped` / `req_dropped` | `varnish.main.session.dropped` / `varnish.main.request.dropped` | `varnish_main_session_dropped` / `varnish_main_request_dropped` |
| `MAIN.ws_client_overflow` (and backend/session/thread) | `varnish.main.ws.client.overflow` | `varnish_main_ws_client_overflow` |
| `MAIN.vcl_fail` / `losthdr` | `varnish.main.vcl.failed` / `varnish.main.losthdr` | `varnish_main_vcl_failed` / `varnish_main_losthdr` |
| `MGT.child_panic` / `child_died` | `varnish.child.panics` / `.deaths` | `varnish_child_panics` / `_deaths` |
| `MGT.uptime` / `MAIN.uptime` | `varnish.uptime` / `varnish.main.uptime` | `varnish_uptime` / `varnish_main_uptime` |
| `VBE.<vcl>.<be>.fail_*` | `varnish.backend.failed{failure.type}` | `varnish_backend_failed{failure_type=...}` |
| `VBE.<vcl>.<be>.unhealthy` | `varnish.backend.unhealthy` | `varnish_backend_unhealthy` |
| `SMA.s0.g_bytes` / `g_space` | `varnish.sma.s0.g_bytes` / `.g_space` | `varnish_sma_s0_g_bytes` / `_g_space` |

- Counters arrive in Prometheus **typed as gauges, without `_total`** (both with `OTEL_METRICS_EXPORTER=prometheus` and through the collector, verified). They are still monotonic: use `rate()`/`increase()` and ignore linter warnings.
- **Backend health**: Varnish Cache 9.1 has no `is_healthy` counter and `VBE.*.happy` is a bitmap, so the `varnish.backend.is_healthy` metric in the docs does not appear. Alert on `varnish_backend_unhealthy` (fetches refused because the backend is sick) and `varnish_backend_failed`, and check `varnishadm backend.list` ([backends.md](backends.md)).

```text
# offload: share of client requests that did not reach a backend (can go negative with ESI/retries)
1 - sum(rate(varnish_main_backend_req[5m])) / sum(rate(varnish_main_client_requests[5m]))
# cache hit ratio (hitmiss is already inside misses)
sum(rate(varnish_main_cache_hits[5m])) / (sum(rate(varnish_main_cache_hits[5m])) + sum(rate(varnish_main_cache_misses[5m])))
# p95 client response time, from the log-derived histogram
histogram_quantile(0.95, sum by (le) (rate(varnish_client_duration_total_seconds_bucket[5m])))
# p95 backend time to first byte, per status
histogram_quantile(0.95, sum by (le, http_response_status_code) (rate(varnish_backend_duration_ttfb_seconds_bucket[5m])))
# alert: child panicked or died
increase(varnish_child_panics[10m]) > 0 or increase(varnish_child_deaths[10m]) > 0
# alert: requests dropped or thread limit hit
increase(varnish_main_session_dropped[5m]) > 0 or increase(varnish_main_thread_limited[5m]) > 0
# eviction pressure
rate(varnish_main_lru_nuked[5m])
```

Thresholds and the reasoning per counter: [metrics.md](metrics.md). Further reading: [important metrics](https://docs.varnish-software.com/varnish-otel/important-metrics/) (parts on MSE4, memory governor and accounting do not apply to Varnish Cache).

## Log records

- One OTel log record per transaction, client **and** backend (a miss = 2 records). Body = the [varnishlog-json](logging.md#varnishlog-json) object, as a string.
- Attributes include `http.request.method`, `http.response.status_code`, `url.path`, `url.query`, `url.full`, `url.scheme`, `client.address`, `client.port`, `varnish.side`, `varnish.handling`, `varnish.backend.name`, `network.peer.address`, plus `error.type`/`error.message` on failed transactions.
- Resource attributes: `service.name`, `service.instance.id` (hostname), `varnish.version`, `host.name`.
- Volume is high: on busy sites restrict with `OTEL_VARNISH_LOG_QUERY`, `OTEL_VARNISH_LOG_RATE_LIMIT`, or use `OTEL_VARNISH_LOG_TOOL=ncsa`.

Strip secrets before they leave the host. Regexes are case-sensitive and match the raw record (`Authorization: Bearer ...`), so use `(?i)`:

```ini
[Service]
Environment="OTEL_VARNISH_LOG_RECORD_FILTER=-X ReqHeader:^(?i)(authorization|cookie):\n-X RespHeader:^(?i)set-cookie:"
```

Verify the filter by running the same flags by hand: `varnishlog-json -d -X 'ReqHeader:^(?i)(authorization|cookie):' | jq .req.headers`. systemd turns `\n` inside a quoted `Environment=` value into a newline. In Compose, use a `|` block with one flag per line. Confirm with `LOG_LEVEL=DEBUG`: the "executing varnishlog-json" line shows the arguments.

## Troubleshooting the exporter

Start with `LOG_LEVEL=DEBUG` and `journalctl -u varnish-otel` / `docker logs`. The debug log shows each command it runs.

| Message / symptom | Cause | Fix |
|---|---|---|
| `Could not get hold of varnishd, is it running?` (source=varnishstat), `error executing varnishstat` | wrong workdir, no shared volume, or no read permission | set `OTEL_VARNISH_WORKDIR` = varnishd `-n`; share the volume; run as root/`varnishlog`/group `varnish` |
| `failed to upload metrics: ... connection refused` or `name resolver error` | collector unreachable / wrong `OTEL_EXPORTER_OTLP_ENDPOINT` | fix endpoint; gRPC is 4317, HTTP is 4318 with `OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf` |
| Metrics arrive, no logs | `OTEL_LOGS_EXPORTER=none`, `DISABLE_LOGGERS`, a too-narrow `LOG_QUERY`, or the backend has no OTLP log intake | check variables; test the query with `varnishlog-json -d -q '...'` |
| No histograms (`varnish.client.duration.*`) | `OTEL_VARNISH_DISABLE_LOGGERS=true` or no traffic yet | histograms need the log reader |
| `/metrics` unreachable from Prometheus | `OTEL_EXPORTER_PROMETHEUS_HOST` is `localhost` | set `0.0.0.0` |
| Metrics appear only every minute | OTLP push interval 60 s | lower `OTEL_METRIC_EXPORT_INTERVAL` |
| `error decoding JSON for probe log` repeated | `OTEL_VARNISH_LOG_PROBE=true` with varnish-otel 3.0.0 on Varnish 9.1.0 | leave `OTEL_VARNISH_LOG_PROBE` unset; use `varnishlog-json -g probe` by hand |
| Gaps in logs on busy servers | log overrun ([logging.md](logging.md#overruns-and-missing-records)) | `LOG_QUERY`/`LOG_RATE_LIMIT`, raise `vsl_space` |
| Exporter memory grows | log volume or a leak | reduce log volume; profile with `OTEL_VARNISH_PPROF_LISTEN=localhost:6060` |
| Two hosts look like one | identical `service.instance.id` (cloned hostnames) | `OTEL_VARNISH_INSTANCE_ID=uuid` or `OTEL_RESOURCE_ATTRIBUTES` |

Quick local check without a collector: `OTEL_EXPORTER=console varnish-otel` prints metrics and log records to stdout.

## Rarely needed

- `OTEL_VARNISH_DURATION_BUCKETS` (ms, default `5,20,50,100,200,500,1000,5000,10000,30000,60000`) and `OTEL_VARNISH_SIZE_BUCKETS` (bytes, 100 B to 1 GiB): histogram buckets.
- `OTEL_VARNISH_NCSA_FORMAT_STRING`: log format when `OTEL_VARNISH_LOG_TOOL=ncsa`.
- `OTEL_VARNISH_INSTANCE_ID`: `auto` (hostname, else UUID), `hostname`, `uuid`, `none`.
- `OTEL_METRIC_EXPORT_TIMEOUT` (30000 ms).
- `OTEL_EXPORTER_OTLP_{METRICS,LOGS}_ENDPOINT` / `_PROTOCOL`: per-signal overrides.
- Developer counters (`varnish.mempool.*`, `varnish.main.shm.*`, `varnish.waiter.*`, `varnish.vcp.*`) are exported by default; drop them with `OTEL_VARNISH_METRICS_FILTER='!varnish.lock.*,!varnish.mempool.*,!varnish.waiter.*,!varnish.vcp.*'`.
- Custom VMOD counters published through VSC are exported automatically ([extending-rust.md](extending-rust.md)).
- Prefer varnish-otel over third-party exporters or scripts around `varnishstat -j` ([automation-go.md](automation-go.md)).

Further reading: [varnish-otel docs](https://docs.varnish-software.com/varnish-otel/), [changelog](https://docs.varnish-software.com/varnish-otel/changelog/), [OpenTelemetry Collector configuration](https://opentelemetry.io/docs/collector/configuration/).

# Exporting metrics, logs and traces with varnish-otel

`varnish-otel` ships Varnish Enterprise counters, per-request logs and **traces** to any OpenTelemetry backend (OTLP) or exposes metrics for Prometheus. It is the recommended way to get data out of the box. Checked with varnish-otel 3.0.1 on varnish-plus 6.0.18r8.
Read this when someone wants Varnish in Prometheus/Grafana, an OTel collector, Datadog, New Relic and similar, wants distributed traces through Varnish, asks which `OTEL_*` variables to set, or the exporter sends nothing.

## Contents
- [What it exports on Enterprise](#what-it-exports-on-enterprise)
- [How it works](#how-it-works)
- [Install and run as a service](#install-and-run-as-a-service)
- [Configuration: environment variables](#configuration-environment-variables)
- [Traces: include otel.vcl](#traces-include-otelvcl)
- [Recipe: OTLP to a collector](#recipe-otlp-to-a-collector)
- [Recipe: Prometheus scrape, no collector](#recipe-prometheus-scrape-no-collector)
- [Recipe: Docker sidecar](#recipe-docker-sidecar)
- [Metric names and PromQL](#metric-names-and-promql)
- [Log records](#log-records)
- [Troubleshooting the exporter](#troubleshooting-the-exporter)
- [Rarely needed](#rarely-needed)

## What it exports on Enterprise

| Signal | Source | Content |
|---|---|---|
| Metrics | `varnishstat` | every counter and gauge, renamed OTel-style (`MAIN.cache_hit` → `varnish.main.cache.hits`), including `LICENSE`, `GOV`, `MSE4*`, `ACCG` and `VBE.*.is_healthy`; `varnish.lock.*` filtered by default |
| Metrics (histograms) | `varnishlog-json` | `varnish.client.duration.{total,ttfb,waitlist}`, `varnish.backend.duration.{connection,total,ttfb}`, byte sizes, labelled by `handling` and status |
| Logs | `varnishlog-json` | one log record per transaction (client and backend), body = the varnishlog-json object, with native `TraceID`/`SpanID` |
| Traces | `varnishlog-json` + `otel.vcl` | one span per client request and per backend fetch, parented to the incoming `traceparent`; **needs `include "otel.vcl";` in the active VCL** |

The difference from Varnish Cache: traces work. Never set `OTEL_TRACES_EXPORTER=none` on Enterprise when traces are wanted; that advice is for Varnish Cache only.

## How it works

- A Go daemon that runs `varnishstat -j` every `OTEL_METRIC_SCRAPING_INTERVAL` (10 s) and a long-running `varnishlog-json -t off -g request` (seen with `LOG_LEVEL=DEBUG`: `executing varnishlog-json args=[-t off -n <workdir> -g request]`).
- It must see the **same VSM workdir** as varnishd: same host, or a shared volume in containers. If varnishd uses `-n`, set `OTEL_VARNISH_WORKDIR` to the same value. It reads shared memory only and needs no license.
- No config file and no CLI flags: everything is an environment variable. `varnish-otel -h` starts the daemon instead of printing help.
- Push by default: OTLP/gRPC to `localhost:4317`. Metrics can instead be served on `/metrics` for Prometheus.
- It reads the log like any other reader, so it can be overrun on very busy servers ([logging.md](logging.md#overruns-and-missing-records)).

## Install and run as a service

`varnish-otel` comes from the same Varnish Enterprise repository as `varnish-plus` ([getting-started.md](getting-started.md)); upgrade them together. It is preinstalled in the `varnish/varnish-enterprise` image.

```sh
apt-get install varnish-otel     # Debian/Ubuntu
dnf install varnish-otel         # RHEL family
```

The package ships `/usr/lib/systemd/system/varnish-otel.service` (`Type=notify`, `ExecStart=/usr/bin/varnish-otel`, `Restart=always`, no `User=`) and example drop-ins `/etc/systemd/system/varnish-otel.service.d/{datadog,newrelic,splunk,opentelemetry-collector-contrib}.conf.example`. Configure it with a drop-in, never by editing the unit:

```sh
mkdir -p /etc/systemd/system/varnish-otel.service.d
cat > /etc/systemd/system/varnish-otel.service.d/override.conf <<'EOF'
[Service]
Environment=OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4317
Environment=OTEL_SERVICE_NAME=varnish
# only if varnishd runs with -n:
# Environment=OTEL_VARNISH_WORKDIR=/var/lib/varnish/myinstance
EOF
systemctl daemon-reload
systemctl enable --now varnish-otel
journalctl -u varnish-otel -f
```

- The unit runs as root. It only needs read access to the workdir; to run it as `varnishlog`, add `User=varnishlog` in the drop-in and check the journal for `Could not get hold of varnishd`.
- In the collector-contrib example, replace `OTEL_METRICS_EXPORTER=http` / `OTEL_LOGS_EXPORTER=http` (not documented values) with `OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf`.
- One varnish-otel per varnishd instance, each with its own `OTEL_VARNISH_WORKDIR` and `OTEL_SERVICE_NAME` or `OTEL_RESOURCE_ATTRIBUTES`.

## Configuration: environment variables

The ones that matter (full list on the [varnish-otel docs](https://docs.varnish-software.com/varnish-otel/)); standard OpenTelemetry SDK variables such as `OTEL_EXPORTER_OTLP_HEADERS` are also honoured.

| Variable | Default | Use |
|---|---|---|
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `localhost:4317` | collector or vendor endpoint |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `grpc` | `http/protobuf` for port 4318 / HTTP-only vendors |
| `OTEL_EXPORTER_OTLP_HEADERS` | — | API keys: `api-key=...` |
| `OTEL_EXPORTER` | `otlp` | default exporter for all signals: `otlp`, `console`, `none` |
| `OTEL_METRICS_EXPORTER` | `OTEL_EXPORTER` | `otlp`, `prometheus`, `console`, `none` |
| `OTEL_LOGS_EXPORTER` | `OTEL_EXPORTER` | `otlp`, `console`, `none` |
| `OTEL_TRACES_EXPORTER` | `OTEL_EXPORTER` | `otlp` or `console` for traces; `none` only if you do not want them |
| `OTEL_TRACES_SAMPLER` | `always_on` | `always_off` stops traces without touching VCL |
| `OTEL_TRACES_OPT_IN_ATTRIBUTES` | `off` | `on` adds header values to spans (heavier; mind secrets) |
| `OTEL_EXPORTER_PROMETHEUS_HOST` / `_PORT` | `localhost` / `9464` | bind of `/metrics`; `0.0.0.0` to scrape from elsewhere |
| `OTEL_VARNISH_WORKDIR` | — | varnishd `-n`; **required** with a non-default workdir |
| `OTEL_SERVICE_NAME` | `varnish` | service name |
| `OTEL_RESOURCE_ATTRIBUTES` | — | `deployment.environment=prod,region=eu` |
| `OTEL_METRIC_EXPORT_INTERVAL` | `60000` ms | push interval (OTLP) |
| `OTEL_METRIC_SCRAPING_INTERVAL` | `10000` ms | how often varnishstat is read |
| `OTEL_VARNISH_METRICS_FILTER` | `!varnish.lock.*` | globs on metric names; `!` rejects; unmatched = exported; end with `,!*` for an allowlist |
| `OTEL_VARNISH_LOG_QUERY` | — | VSL query passed as `-q` (only export matching requests) |
| `OTEL_VARNISH_LOG_RECORD_FILTER` | — | multi-line `-i/-I/-x/-X <regex>` passed to varnishlog-json; drop secrets |
| `OTEL_VARNISH_LOG_RATE_LIMIT` | — | passed as `-R`, e.g. `100/1s` |
| `OTEL_VARNISH_DISABLE_LOGGERS` | — | `true` stops the log reader: no logs, **no histograms, no traces**, counters only |
| `LOG_LEVEL` | `INFO` | exporter's own verbosity; `DEBUG` shows the commands it runs |

Common combinations:

```sh
# metrics and traces, no log records
OTEL_LOGS_EXPORTER=none
# counters only, lowest overhead
OTEL_LOGS_EXPORTER=none OTEL_TRACES_EXPORTER=none OTEL_VARNISH_DISABLE_LOGGERS=true
# export only errors and slow requests as logs
OTEL_VARNISH_LOG_QUERY='RespStatus >= 500 or Timestamp:Resp[2] > 2.'
# small allowlist of metrics
OTEL_VARNISH_METRICS_FILTER='varnish.main.*,varnish.child.*,varnish.backend.*,varnish.client.*,varnish.gov.*,varnish.license.*,varnish.mse4.*,!*'
```

## Traces: include otel.vcl

Add one line at the top of the VCL, right after `vcl 4.1;`, and reload:

```vcl
vcl 4.1;
include "otel.vcl";

backend default { .host = "127.0.0.1"; .port = "8080"; }

sub vcl_recv {
	# your logic; otel.vcl's own vcl_recv code has already run
}
```

- `otel.vcl` ships in `/usr/share/varnish-plus/vcl/` and does `import otel;`. The license must include the `otel` VMOD (a standard feature on current licenses); otherwise the compile fails with `VMOD otel is not available with the loaded Varnish Enterprise license.` (the trial license in the image lacks it). Check with `varnishd -C -f` on the target host ([vcl-reference.md](vcl-reference.md#validate-vcl)).
- **Put the include first.** Included subroutine code runs before yours; an include placed after a `vcl_recv` that returns never runs its part, and the request gets no trace context.
- What it does: in every subroutine it logs `otel-log: <time> entering vcl_<name>` (these become span events); in `vcl_recv` it sets `req.http.traceparent` to a new child of the incoming one (or a new trace) and creates an empty `tracestate` header; in `vcl_backend_fetch` it sends the backend a fresh span id in `traceparent`.
- `varnish-otel` turns those `VCL_Log` lines into spans named after the method (`GET`), with events such as "request headers received", "backend response headers received", "entering vcl_hash".

Pitfalls, verified on 6.0.18r8:

- **Do not remove `traceparent` in your VCL.** `otel.vcl` makes the fetch `return (fail)` when `bereq.http.traceparent` is not valid: a VCL that unsets or rewrites it in `vcl_recv` (header allowlists, "strip everything" normalisation) turns every miss and pass into a 503.
- Without an incoming `traceparent`, Varnish starts a new trace and exports its spans, but the `traceparent` it sends to the backend ends in `-00` (not sampled), so a backend that follows its parent's sampling decision records nothing. Start traces upstream (load balancer, client SDK) to get the full chain.
- Traces need the log reader: `OTEL_VARNISH_DISABLE_LOGGERS=true` or a narrow `OTEL_VARNISH_LOG_QUERY` also drops spans.

Prove it before shipping:

```sh
varnishadm vcl.show -v $(varnishadm vcl.list | awk '$1=="active"{print $NF}') | grep -n 'otel'
varnishlog -q 'VCL_Log:otel-context' -i VCL_Log,ReqURL      # context lines per request
OTEL_EXPORTER=console OTEL_METRICS_EXPORTER=none varnish-otel   # spans printed locally
```

`vmod otel` can also be used directly from VCL; prefer the include. Docs: <https://docs.varnish-software.com/varnish-otel/>

## Recipe: OTLP to a collector

Topology: `varnishd → varnish-otel → OpenTelemetry Collector → Prometheus (metrics) / trace store / log store`. Collector config:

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
  debug:                   # replace with your trace and log backends' exporters
    verbosity: basic

service:
  pipelines:
    metrics:
      receivers: [otlp]
      processors: [batch]
      exporters: [prometheus]
    traces:
      receivers: [otlp]
      processors: [batch]
      exporters: [debug]
    logs:
      receivers: [otlp]
      processors: [batch]
      exporters: [debug]
```

varnish-otel side: `OTEL_EXPORTER_OTLP_ENDPOINT=http://<collector-host>:4317`. Prometheus scrapes `collector:8889`. Vendor walkthroughs (Grafana Cloud, Datadog, New Relic, Splunk, Dynatrace): [varnish-otel docs](https://docs.varnish-software.com/varnish-otel/setup-with-grafana/).

## Recipe: Prometheus scrape, no collector

```sh
OTEL_METRICS_EXPORTER=prometheus
OTEL_EXPORTER_PROMETHEUS_HOST=0.0.0.0     # default localhost: only local scrapes
OTEL_EXPORTER_PROMETHEUS_PORT=9464
OTEL_LOGS_EXPORTER=none
OTEL_TRACES_EXPORTER=otlp                 # or none if you have nowhere to send traces
```

Scrape `http://<varnish-host>:9464/metrics`. Firewall the port; it has no authentication. Traces still go out over OTLP: set `OTEL_EXPORTER_OTLP_ENDPOINT` to a collector or vendor endpoint, otherwise the exporter keeps retrying `localhost:4317`; with nowhere to send them, set `OTEL_TRACES_EXPORTER=none`.

## Recipe: Docker sidecar

The image's varnishd workdir is `/var/lib/varnish/<container hostname>`, which a second container cannot guess: give varnishd an explicit `-n` inside a shared volume. Tested with `varnish/varnish-enterprise:6.0.18r8`:

```sh
docker network create varnish-net
docker volume create varnish-vsm
docker run -d --name varnish --network varnish-net -p 8080:80 \
    -v varnish-vsm:/var/lib/varnish \
    -v "$PWD/varnish-enterprise.lic:/etc/varnish/varnish-enterprise.lic:ro" \
    -v "$PWD/default.vcl:/etc/varnish/default.vcl:ro" \
    varnish/varnish-enterprise:6.0.18r8 -n /var/lib/varnish/varnishd
docker run -d --name varnish-otel --network varnish-net \
    -v varnish-vsm:/var/lib/varnish \
    -e OTEL_VARNISH_WORKDIR=/var/lib/varnish/varnishd \
    -e OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector:4317 \
    varnish/varnish-enterprise:6.0.18r8 varnish-otel
docker logs -f varnish-otel
```

- `varnishadm`, `varnishstat` and `varnishlog` in the Varnish container then need `-n /var/lib/varnish/varnishd` too.
- Kubernetes: a sidecar container plus an `emptyDir` on `/var/lib/varnish`, same `-n`. Image details and license mounting: [docker.md](docker.md).

## Metric names and PromQL

OTel names use dots; Prometheus turns them into underscores. Counters arrive in Prometheus **typed as gauges, without `_total`**; they are still monotonic: use `rate()`/`increase()`. Full mapping: [metric names](https://docs.varnish-software.com/varnish-otel/metric_names/); what each counter means: [metrics.md](metrics.md).

| varnishstat | Prometheus name (labels) |
|---|---|
| `MAIN.client_req` / `MAIN.backend_req` | `varnish_main_client_requests` / `varnish_main_backend_req` |
| `MAIN.cache_hit` / `cache_miss` / `cache_hit_grace` | `varnish_main_cache_hits` / `_misses` / `_graced_hits` |
| `MAIN.cache_hitmiss` / `cache_hitpass` / `s_pass` | `varnish_main_cache_hitmisses` / `_hitpasses` / `varnish_main_pass` |
| `MAIN.fetch_failed` | `varnish_main_failed_fetches` |
| `MAIN.threads` / `threads_limited` / `threads_failed` | `varnish_main_thread_live` / `_limited` / `_failed` |
| `MAIN.sess_queued` / `thread_queue_len` | `varnish_main_sess_queued` / `varnish_main_thread_queue_length` |
| `MAIN.sess_dropped` / `req_dropped` / `sess_drop` | `varnish_main_session_dropped` / `varnish_main_request_dropped` / `varnish_main_sess_drop` |
| `MAIN.ws_client_overflow` / `vcl_fail` | `varnish_main_ws_client_overflow` / `varnish_main_vcl_failed` |
| `MGT.child_panic` / `child_died` / `child_start` | `varnish_child_panics` / `_deaths` / `_starts` |
| `MAIN.uptime` / `MGT.uptime` | `varnish_main_uptime` / `varnish_uptime` |
| `VBE.<vcl>.<be>.is_healthy` / `unhealthy` / `fail_*` | `varnish_backend_is_healthy` / `_unhealthy` / `varnish_backend_failed{failure_type}` (`backend_name`, `vcl`) |
| `LICENSE.expiry` | `varnish_license_expiry` |
| `GOV.g_overloaded` / `n_enter_overload` / `g_mem_target` | `varnish_gov_g_overloaded` / `varnish_gov_n_enter_overload` / `varnish_gov_g_mem_target` |
| `MSE4_MEM.c_eviction` / `MSE4.c_removed` | `varnish_mse4_c_eviction` / `varnish_mse4_c_removed` |
| `MSE4_STORE.<b>.<s>.online` / `c_segment_prune` / `c_segment_pruned_objects` | `varnish_mse4_store_online` / `varnish_mse4_store_prunes` / `varnish_mse4_store_pruned_objects` (`mse4_book`, `mse4_store`) |
| `MSE4_STORE.*.*.c_allocation_failure` / `c_checksum_verification_failed` | `varnish_mse4_store_c_allocation_failure` / `varnish_mse4_store_c_checksum_verification_failed` |
| `MSE4_BOOK.<b>.online` / `g_freeslot_queue` | `varnish_mse4_book_online` / `varnish_mse4_book_g_freeslot_queue` (`mse4_book`) |
| `MSE4_BANJRN.<b>.g_overflow_bans` | `varnish_mse4_g_overflow_bans` (`mse4_book`) |

```text
# offload: share of client requests that did not reach a backend
1 - sum(rate(varnish_main_backend_req[5m])) / sum(rate(varnish_main_client_requests[5m]))
# cache hit ratio (hitmiss is already inside misses)
sum(rate(varnish_main_cache_hits[5m])) / (sum(rate(varnish_main_cache_hits[5m])) + sum(rate(varnish_main_cache_misses[5m])))
# p95 client response time, from the log-derived histogram
histogram_quantile(0.95, sum by (le) (rate(varnish_client_duration_total_seconds_bucket[5m])))
# alert: child panicked or died
increase(varnish_child_panics[10m]) > 0 or increase(varnish_child_deaths[10m]) > 0
# alert: work dropped
increase(varnish_main_session_dropped[5m]) > 0 or increase(varnish_main_request_dropped[5m]) > 0 or increase(varnish_main_sess_drop[5m]) > 0
# alert: license expires within 30 days (0 = no expiry date)
varnish_license_expiry > 0 and varnish_license_expiry < 30 * 86400
# alert: memory governor overloaded, MSE4 device offline
varnish_gov_g_overloaded > 0 or varnish_mse4_store_online == 0 or varnish_mse4_book_online == 0
# eviction pressure on MSE4 (varnish_main_lru_nuked stays 0 there)
rate(varnish_mse4_c_eviction[5m]) + sum(rate(varnish_mse4_store_pruned_objects[5m]))
```

`varnish_backend_is_healthy` is 1 for backends without a probe: alert on it only for probed backends. Further reading: [important metrics](https://docs.varnish-software.com/varnish-otel/important-metrics/) (offload, MSE4, governor, accounting).

## Log records

- One OTel log record per transaction, client **and** backend (a miss = 2 records). Body = the [varnishlog-json](logging.md#varnishlog-json) object, as a string. Records carry `TraceID`/`SpanID`, so a slow span leads straight to the full transaction.
- Attributes include `http.request.method`, `http.response.status_code`, `url.path`, `url.full`, `client.address`, `varnish.side`, `varnish.handling`, `varnish.backend.name`, plus `error.type`/`error.message` on failed transactions.
- Volume is high: on busy sites restrict with `OTEL_VARNISH_LOG_QUERY`, `OTEL_VARNISH_LOG_RATE_LIMIT`, or set `OTEL_LOGS_EXPORTER=none` and keep traces.

Strip secrets before they leave the host. Regexes are case-sensitive and match the raw record, so use `(?i)`:

```ini
[Service]
Environment="OTEL_VARNISH_LOG_RECORD_FILTER=-X ReqHeader:^(?i)(authorization|cookie):\n-X RespHeader:^(?i)set-cookie:"
```

Verify the filter by hand: `varnishlog-json -d -X 'ReqHeader:^(?i)(authorization|cookie):' | jq .req.headers`. systemd turns `\n` inside a quoted `Environment=` value into a newline. Confirm with `LOG_LEVEL=DEBUG`: the "executing varnishlog-json" line shows the arguments.

## Troubleshooting the exporter

Start with `LOG_LEVEL=DEBUG` and `journalctl -u varnish-otel` / `docker logs`.

| Message / symptom | Cause | Fix |
|---|---|---|
| `Could not get hold of varnishd, is it running?`, `error executing varnishstat` | Wrong workdir, no shared volume, or no read permission | `OTEL_VARNISH_WORKDIR` = varnishd `-n`; share the volume; run as root, `varnishlog` or group `varnish` |
| `failed to upload metrics: ... dial tcp [::1]:4317: connect: connection refused` | Collector unreachable / wrong endpoint | Fix `OTEL_EXPORTER_OTLP_ENDPOINT`; gRPC is 4317, HTTP is 4318 with `OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf` |
| Metrics and logs arrive, **no traces** | `include "otel.vcl"` missing from the **active** VCL, `OTEL_TRACES_EXPORTER=none`, `OTEL_TRACES_SAMPLER=always_off`, loggers disabled, or the backend has no trace pipeline | `vcl.show -v` of the active VCL; `varnishlog -q 'VCL_Log:otel-context'`; `OTEL_TRACES_EXPORTER=console` to see spans locally |
| Traces stop at Varnish, backend spans missing | Backend not instrumented, or no incoming `traceparent` (backend gets a not-sampled `-00` context) | Start the trace upstream; instrument the origin |
| 503 on every miss after adding `otel.vcl` | VCL removes or rewrites `traceparent` | Keep the header ([Traces](#traces-include-otelvcl)) |
| VCL does not compile: `VMOD otel is not available with the loaded Varnish Enterprise license.` | License without the `otel` VMOD | License with it; ask Varnish Software |
| Metrics arrive, no logs | `OTEL_LOGS_EXPORTER=none`, `DISABLE_LOGGERS`, a too-narrow `LOG_QUERY` | Check variables; test the query with `varnishlog-json -d -q '...'` |
| `/metrics` unreachable from Prometheus | `OTEL_EXPORTER_PROMETHEUS_HOST` is `localhost` | Set `0.0.0.0` |
| Metrics appear only every minute | OTLP push interval 60 s | Lower `OTEL_METRIC_EXPORT_INTERVAL` |
| Gaps in logs and traces on busy servers | Log overrun ([logging.md](logging.md#overruns-and-missing-records)) | `LOG_QUERY`/`LOG_RATE_LIMIT`, raise `vsl_space` |
| Two hosts look like one | Identical `service.instance.id` (cloned hostnames) | `OTEL_VARNISH_INSTANCE_ID=uuid` or `OTEL_RESOURCE_ATTRIBUTES` |

Quick local check without a collector: `OTEL_EXPORTER=console varnish-otel` prints metrics, log records and spans to stdout.

## Rarely needed

- `OTEL_VARNISH_DURATION_BUCKETS` (ms) and `OTEL_VARNISH_SIZE_BUCKETS` (bytes): histogram buckets.
- `OTEL_VARNISH_LOG_TOOL=ncsa` + `OTEL_VARNISH_NCSA_FORMAT_STRING`: export varnishncsa lines instead (smaller, fewer attributes).
- `OTEL_VARNISH_INSTANCE_ID`: `auto` (hostname, else UUID), `hostname`, `uuid`, `none`.
- `OTEL_VARNISH_LOG_PROBE`: probe results as logs; leave unset unless you need them.
- `OTEL_VARNISH_PPROF_LISTEN=localhost:6060`: profile the exporter if its memory grows.
- `OTEL_EXPORTER_OTLP_{METRICS,LOGS,TRACES}_ENDPOINT` / `_PROTOCOL`: per-signal overrides.
- Developer counters (`varnish.mempool.*`, `varnish.cond.*`, `varnish.waiter.*`) are exported by default; drop them with `OTEL_VARNISH_METRICS_FILTER='!varnish.lock.*,!varnish.mempool.*,!varnish.cond.*,!varnish.waiter.*'`.
- Per-tenant accounting (`varnish.accounting.*`, from vmod `accounting` and `cluster.vcl`) gives offload per key.

Further reading: [varnish-otel docs](https://docs.varnish-software.com/varnish-otel/), [changelog](https://docs.varnish-software.com/varnish-otel/changelog/), [OpenTelemetry Collector configuration](https://opentelemetry.io/docs/collector/configuration/).

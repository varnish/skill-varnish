# Varnish Enterprise logs: varnishlog, VSL queries, varnishncsa, varnishlog-json

Read the Varnish Shared Log (VSL) on Varnish Enterprise 6.0: find the request that failed, see why, and turn the stream into access logs or JSON. Commands and output checked on 6.0.18r8.
Read this when you debug one request (503, wrong cache decision, slow response), need a `varnishlog -q` query, set up access logs or JSON logs, look for Enterprise records (MSE4, cluster, activedns, TLS, otel), or must capture logs for later analysis.

## Contents
- [The model: VSL, transactions, grouping](#the-model-vsl-transactions-grouping)
- [Tags you actually need](#tags-you-actually-need)
- [Enterprise records and where they appear](#enterprise-records-and-where-they-appear)
- [varnishlog essentials](#varnishlog-essentials)
- [VSL query syntax](#vsl-query-syntax)
- [Query cookbook](#query-cookbook)
- [varnishncsa: access logs](#varnishncsa-access-logs)
- [varnishlog-json](#varnishlog-json)
- [Logging from VCL: std.log](#logging-from-vcl-stdlog)
- [Capture and replay binary logs](#capture-and-replay-binary-logs)
- [Overruns and missing records](#overruns-and-missing-records)
- [Pitfalls](#pitfalls)
- [Rarely needed](#rarely-needed)

## The model: VSL, transactions, grouping

- VSL is a ring buffer in shared memory (VSM) under the varnishd workdir. Nothing is written to disk. When the buffer wraps (`vsl_space`, default 80M), old records are gone ([architecture.md](architecture.md#shared-memory-vsm-logs-and-counters)).
- Readers (`varnishlog`, `varnishncsa`, `varnishtop`, `varnishhist`, `varnishlog-json`, `varnish-otel`) map it read-only. They never slow varnishd down; a slow reader loses records instead.
- **Pass the same `-n` as varnishd** to every reader. A wrong `-n` prints `VSM: Could not get hold of varnishd, is it running?`.
- For long-term shipping of logs, metrics and traces, run `varnish-otel` ([otel.md](otel.md)), not a homemade `varnishlog` pipeline.

Every unit of work is a **transaction** with a **VXID** (resets at restart):

| Type | What | Shown as (with `-g request`) |
|---|---|---|
| `sess` | client connection | `<< Session >>` |
| `req` | client request (also ESI subrequests) | `<< Request >>` |
| `bereq` | backend fetch (miss, pass, background fetch) | `<< BeReq >>` |

The `X-Varnish` response header carries the request VXID (on a hit: request VXID + VXID of the fetch that stored the object). `Link` records tie a parent to its children (`Link bereq 6 fetch`).

| `-g` | Use it for | Notes |
|---|---|---|
| `vxid` (default) | quick looks, `-c`/`-b` only | each transaction alone; backend ones prefixed `**` |
| `request` | **debugging one request** | client request + its backend fetches + ESI children, nested by level |
| `session` | connection-level problems (client TLS, HTTP/2, keep-alive) | memory-hungry, reported only when the connection closes |
| `raw` | non-transactional records (`Backend_health`, `CLI`, vxid 0 `Error`, `ADNS`) and captures | every record alone |

Default to `-g request` when you investigate a request: the client side shows what was delivered, the backend side shows why.

## Tags you actually need

Full list with formats: `varnishd -x vsl`. Client tags start with `Req`/`Resp`, backend tags with `Bereq`/`Beresp`.

| Tag | Content / why you care |
|---|---|
| `ReqURL`, `ReqMethod`, `ReqHeader` | request as received, then each VCL change (later lines win) |
| `RespStatus`, `RespReason`, `RespHeader` | what the client got |
| `BereqURL`, `BereqHeader`, `BerespStatus`, `BerespHeader` | what was sent to / received from the backend |
| `FetchError` | why a fetch failed: `backend boot.app: fail errno 111 (Connection refused)`, `HTC idle (3)` (first byte timeout), `backend boot.app: unhealthy` ([troubleshooting.md](troubleshooting.md#503-and-backend-fetch-failed)) |
| `Error`, `VCL_Error`, `LostHeader` | Varnish errors (workspace overflow, `Illegal 'Vary' header`), VCL runtime errors (often a VMOD: `cookieplus...: Out of workspace`), headers dropped (no workspace, or header table full at `http_max_hdr`: both log `out of workspace`) |
| `VCL_call` / `VCL_return` | path through the state machine: `RECV`→`HASH`→`HIT`/`MISS`/`PASS`→`DELIVER`, `BACKEND_ERROR`, `SYNTH` ([vcl-fsm.md](vcl-fsm.md)) |
| `VCL_Log` | `std.log()` lines, and the `Cluster:`, `udo:` and `otel-` lines of shipped VCL |
| `Hit`, `HitMiss`, `HitPass` | cache hit; hit on a hit-for-miss / hit-for-pass marker |
| `TTL` | `RFC` line (from headers), then `VCL` lines, `HFM`/`HFP` markers; last field `cacheable`/`uncacheable` |
| `Storage` | where the object went: `mse4_ephemeral s0` (memory) or a persisted book/store |
| `BackendOpen` | backend connection used: `boot.default 127.0.0.1 8081 ... connect` or `reuse` |
| `Timestamp` | timings, below |
| `Backend_health` | probe results (vxid 0, use `-g raw`) |
| `ReqAcct` / `BereqAcct` | header/body/total bytes received and sent |
| `SessClose` | why a connection closed: `REM_CLOSE`, `RX_TIMEOUT`, `TX_ERROR`, `OVERLOAD`, `VCL_FAILURE`, `STREAM_FAILURE`, `RX_BAD` |
| `VCL_use` | VCL that handled a backend fetch; on the client side only after a label switch (`VCL_use vcl1 via lab`) |

**Timestamp** records: `Label: <epoch> <since start> <since previous>`. In a query, field `[2]` is seconds since the transaction started, `[3]` the delta since the previous timestamp.

| Side | Label | Meaning |
|---|---|---|
| client | `Req` | request headers received |
| client | `Fetch` | backend fetch done (miss/pass), time spent waiting on it |
| client | `Process` | VCL done, ready to deliver |
| client | `Resp` | delivery finished: `[2]` = **total request time** |
| client | `Waitinglist` | waited for another request fetching the same object |
| backend | `Connected` / `Bereq` | backend connection obtained / request sent |
| backend | `Beresp` | backend response headers received: `[3]` ≈ **backend time-to-first-byte** |
| backend | `BerespBody` | body fetched: `[2]` = **total fetch time** |
| backend | `Error` | fetch failed |

Masked by default (`vsl_mask`): `Debug`, `Hash`, `ExpKill`, `VCL_trace`, `WorkThread`, `H2*`, `Obj*`, `VfpAcct`, `ReqTarget`, and the Enterprise tags `Nodes` and `MSE4_Eviction`. Unmask one while debugging, then mask it again:

```sh
varnishadm param.set vsl_mask +Hash      # log hash inputs
varnishadm param.set vsl_mask -Hash
```

## Enterprise records and where they appear

| Record | Side / grouping | What it tells you |
|---|---|---|
| `VCL_Log Cluster: ...` | backend, `-g request` | `cluster.vcl` routing decision per fetch ([cluster.md](cluster.md#which-node-fetched-trace-logs-counters)) |
| `VCL_Log udo: ...`, `ADNS` | vxid 0, `-g raw` | backends added or removed by `udo` + `activedns` after DNS changes |
| `Nodes` (masked) | vxid 0 | vmod `nodes` re-reading its file |
| `VCL_Log otel-log:`, `otel-context:`, `otel-parent-context:` | client and backend | trace context written by `otel.vcl` ([otel.md](otel.md#traces-include-otelvcl)) |
| `Storage`, `MSE4_NewObject`, `MSE4_ObjIter`, `MSE4_ChunkFault` | backend / client | MSE4 object creation and payload iteration timings |
| `MSE4_Eviction` (masked) | | work needed to free space |
| `Error MSE4: ...`, `Error MSE: Could not allocate object storage` | either | storage problems ([mse4.md](mse4.md#failure-modes)) |
| `YKEY` | backend | ykey tagging and purges |
| `TLS`, `Error ssl:...` | session (`-g session` or `-g raw`) | client TLS handshake failures, SNI no-match; no counter exists |
| `BackendSSL`, `Error ssl:...` before `FetchError ... errno 71` | backend | backend TLS failure, including certificate verification |
| `VHA6`, `WAF`, `Brotli`, `ConnectAcct`, `OCSP` | | add-ons and features, when installed |
| `Error` with vxid 0 | `-g raw` | background threads (activedns, kv, ratelimit): invisible to request grouping |

```sh
varnishlog -g raw -i Error,ADNS                         # background errors and DNS updates
varnishlog -g raw -i SessOpen,SessClose,TLS,Error       # client TLS handshakes
```

## varnishlog essentials

| Option | Effect |
|---|---|
| `-g request\|vxid\|session\|raw` | grouping (above) |
| `-q 'query'` | only transactions (groups) where the query matches |
| `-i taglist` / `-x taglist` | include / exclude tags (comma list, globs: `-i 'Req*,FetchError'`) |
| `-I [taglist:]regex` / `-X [taglist:]regex` | include / exclude records by content (`-X 'ReqHeader:^Cookie'`) |
| `-c` / `-b` | client side only / backend side only |
| `-d` | read what is already in the ring (oldest first), then exit |
| `-k N` | stop after N transactions |
| `-w file` / `-r file` | write / read binary log (below) |
| `-n workdir` | instance; same as varnishd `-n` |
| `-C` | case-insensitive regexes |
| `-R 10/1m` | rate limit output |
| `-T sec`, `-L n` | incomplete-transaction timeout (120s) and limit (1000) |
| `-t sec\|off` | how long to wait for varnishd to appear (5s) |

Rules that trip people:

- `-i`/`-x` filter the **displayed records**, not the match: `-q 'RespStatus >= 500' -i ReqURL` still matches on RespStatus.
- If the first tag option is an include (`-i`/`-I`), everything else is hidden; if it is an exclude, everything else is shown.
- `-d` gives no guarantee how far back it reaches: on a busy server, seconds. Start a live reader **before** you reproduce the problem.

```sh
varnishlog -g request -q 'ReqURL eq "/checkout"'            # live, full detail for one URL
varnishlog -d -g request -q 'RespStatus >= 500' \
    -i ReqURL,RespStatus,BerespStatus,FetchError,VCL_call  # 5xx already in memory, short form
varnishlog -n /var/lib/varnish/myinst -c -i ReqURL,RespStatus # non-default instance
varnishlog -q 'vxid == 32779' -d -g request                  # one transaction, by X-Varnish
```

## VSL query syntax

`{level}taglist:prefix[field] OPERATOR operand`, combined with `and`, `or`, `not`, parentheses.

| Part | Meaning | Example |
|---|---|---|
| `taglist` | tag, comma list or glob | `RespStatus`, `*Error`, `Beresp*` |
| `:prefix` | header name / part before `:`, case-insensitive | `ReqHeader:host`, `VCL_Log:tenant` |
| `[n]` | n-th whitespace-separated field (1-based) | `Timestamp:Resp[2]` |
| `{n}`, `{n+}`, `{n-}` | only at that request-group level (client = 1, its fetch = 2) | `{2+}Timestamp:Beresp[3] > 1.` |
| Numeric ops | `== != < <= > >=` | `RespStatus >= 500` |
| String ops | `eq ne` | `ReqMethod eq POST` |
| Regex ops | `~ !~` | `ReqURL ~ "^/api/"` |
| No operator | true if the record exists | `HitMiss`, `ReqHeader:cookie` |
| `vxid` | transaction id | `vxid == 47822` |

- A query is true if **any** record in the group matches.
- Quote operands containing anything except `a-z A-Z 0-9 + - _ . *`: `ReqURL eq "/foo"`. Unquoted `/foo` is a syntax error.
- **Floats need a dot**: `Timestamp:Resp[2] > 1.` An integer operand compares only the integer part, so `> 1` misses a 1.2 s request.
- Several `-q` options are OR-ed. `-Q file` reads one query per line (`#` comments), also OR-ed.

The same queries work in `varnishncsa`, `varnishtop`, `varnishhist`, `varnishlog-json`, `varnishtest` logexpect ([testing.md](testing.md)) and `OTEL_VARNISH_LOG_QUERY`.

## Query cookbook

Every query below parses on 6.0.18r8. Add `-d` to search what is already in memory, `-g request` to see the backend side with the client side.

**Errors**

```sh
varnishlog -g request -q 'RespStatus >= 500'                  # every 5xx sent to clients
varnishlog -b -q 'FetchError' -i BereqURL,FetchError          # why fetches fail
varnishlog -q '*Error'                                        # Error, FetchError or VCL_Error anywhere
varnishlog -g request -q "VCL_call eq 'BACKEND_ERROR'"        # fetches that ended in vcl_backend_error
varnishlog -g request -q "VCL_call eq 'SYNTH' and RespStatus >= 500"  # client-side synth errors
varnishlog -q 'Error ~ "workspace" or LostHeader'             # workspace overflow or full header table (often a 500/503)
varnishlog -g raw -i Backend_health                           # probe results, live
```

**Slow requests**

```sh
varnishlog -g request -q 'Timestamp:Resp[2] > 1.'             # total time > 1 s
varnishlog -b -q 'Timestamp:Beresp[3] > 1.'                   # backend first byte > 1 s
varnishlog -b -q 'Timestamp:BerespBody[2] > 5.'               # whole fetch > 5 s
varnishlog -g request -q '{2+}Timestamp:Beresp[3] > 1.'       # client requests whose fetch was slow
varnishlog -q 'Timestamp:Waitinglist'                         # requests that queued behind another fetch
```

**By URL, host, header, client**

```sh
varnishlog -q 'ReqURL ~ "^/api/"'
varnishlog -q 'ReqHeader:host eq api.example.com'
varnishlog -q 'ReqStart ~ "^203\.0\.113\.7 "'                 # by client IP (first field of ReqStart)
varnishlog -q 'ReqHeader:cookie' -i ReqURL,ReqHeader          # requests carrying cookies
```

**Cache behaviour**

```sh
varnishlog -q 'VCL_call eq HIT' -i ReqURL                     # hits
varnishlog -c -q 'VCL_call eq MISS' -i ReqURL                 # misses (includes hit-for-miss)
varnishlog -q 'VCL_call eq PASS' -i ReqURL                    # passes
varnishlog -q 'HitMiss' -i ReqURL,HitMiss                     # hit a hit-for-miss marker
varnishlog -b -q 'TTL[6] eq uncacheable' -i BereqURL,TTL,BerespHeader  # fetches made uncacheable
varnishtop -i BereqURL                                        # what goes to the backend most
```

**Enterprise**

```sh
varnishlog -g request -q 'VCL_Log ~ "^Cluster:"' -i VCL_Log,BackendOpen   # cluster routing
varnishlog -q 'VCL_Log:otel-context' -i VCL_Log                         # requests carrying trace context
varnishlog -q 'ReqHeader:X-Broadcaster-Ua' -i ReqMethod,ReqURL          # invalidations sent by Broadcaster
```

`varnishtop` ranks records (`varnishtop -i ReqURL`, `-b -i BereqURL`, `-i FetchError`, `-1` prints once). `varnishhist` draws response times (`|` hits, `#` misses); profiles `-P responsetime` (default), `Beresptime`, `BerespBodytime`, `Bereqtime`, `size`, `Besize`, `reqbodytime`, or custom `-P [cbE:]tag:[prefix]:field[:min:max]`.

## varnishncsa: access logs

Apache/NCSA-style lines from the same log. Client side by default; `-b` backend side; `-b -c` both (add `%{Varnish:side}x`). Default format: `%h %l %u %t "%r" %s %b "%{Referer}i" "%{User-agent}i"`.

| Formatter | Value |
|---|---|
| `%{Varnish:handling}x` | `hit`, `miss`, `pass`, `pipe`, `synth` |
| `%{Varnish:time_firstbyte}x` | seconds from request start to first byte sent |
| `%D` / `%T` | total time in µs / s |
| `%{Varnish:vxid}x` | VXID, to jump to `varnishlog -q 'vxid == N'` |
| `%{Varnish:side}x` | `c` or `b` |
| `%{X}i` / `%{X}o` | request / response header (request headers as received, before VCL) |
| `%{VCL_Log:key}x` | value of `std.log("key: value")` |
| `%{VSL:Tag[field]}x` | any record, e.g. `%{VSL:Timestamp:Resp[2]}x` |

Output on 6.0.18r8 (a miss, a hit, a failed fetch):

```sh
varnishncsa -F '%{Varnish:handling}x %s %{Varnish:time_firstbyte}x %D %U%q %{Varnish:vxid}x %{VCL_Log:tenant}x'
# miss 200 0.001565 1649 /a 2 shop.example.com
# hit 200 0.000105 174 /a 2050 shop.example.com
# miss 503 0.000555 616 /down 5 shop.example.com
varnishncsa -j -F '{"status": %s, "url": "%U", "handling": "%{Varnish:handling}x"}'
```

- `-j` only JSON-escapes values; you write the JSON shape in `-F`. For complete JSON, use [varnishlog-json](#varnishlog-json).
- `-f file` reads the format from a file; easier than escaping `%` in systemd units (`%%h` there).
- The `varnish-plus` package ships `varnishncsa.service` (user `varnishlog`, writes `/var/log/varnish/varnishncsa.log`); change the format with a drop-in that overrides `ExecStart` ([getting-started.md](getting-started.md)).
- It also ships `varnishlog-errors.service`: a binary log of every 5xx request group (`-g request -q "RespStatus >= 500" -R 10/1m`) in `/var/log/varnish/varnishlog-errors.log`. `systemctl enable --now varnishlog-errors` gives you 5xx evidence that outlives the ring; read it with `varnishlog -r`.

## varnishlog-json

Ships with `varnish-plus` and in the `varnish/varnish-enterprise` image; it is what `varnish-otel` runs. One JSON object per transaction (NDJSON).

| Option | Effect |
|---|---|
| (none) | client transactions, one object per line |
| `-b` / `-c` / `-E` | backend only / client only / include ESI |
| `-g request` | one JSON **array** per request group (client + its fetches) |
| `-g probe` | backend probe results as JSON |
| `-K` | add `kvlogs`: `std.log("key: value")` lines parsed into an object |
| `-F` | add `req_final`: the request as it was after VCL (method, URL, headers) |
| `-p` | pretty-print |
| `-q`, `-i/-I/-x/-X`, `-d`, `-r`, `-w`, `-D -P`, `-n`, `-k`, `-R`, `-T`, `-L` | same as varnishlog |

Object shape (abridged, 6.0.18r8 output with `-K`):

```json
{"side": "client", "id": "2", "type": "rxreq", "handling": "miss",
 "req":  {"method": "GET", "url": "/a", "proto": "HTTP/1.1",
          "headers": {"host": "shop.example.com"}, "hdrBytes": 62, "bodyBytes": 0},
 "resp": {"status": 200, "reason": "OK", "proto": "HTTP/1.1",
          "headers": {"cache-control": "max-age=60"}, "hdrBytes": 228, "bodyBytes": 5},
 "timeline": [{"name": "Start", "timestamp": 1795938387.605626, "since_start": 0.0, "since_last": 0.0},
              {"name": "Resp", "timestamp": 1795938387.607276, "since_start": 0.001649, "since_last": 0.000084}],
 "client": {"rAddr": "127.0.0.1", "rPort": 37034, "sock": "a0"},
 "logs": ["tenant: shop.example.com"], "kvlogs": {"tenant": "shop.example.com"},
 "links": [{"type": "bereq", "id": "3", "reason": "fetch"}]}
```

- Backend objects add `vcl`, `backend` (`name`, `rAddr`, `rPort`, `connReused`), `storage` (`mse4_ephemeral s0`), and `errors` (FetchError/Error/VCL_Error text) when the fetch failed.
- `type`: `rxreq`, `esi`, `restart`, `pass`, `fetch`, `bgfetch`, `pipe`, `retry`, `synth`, `segment` (slicer), `edgestash`. `handling`: `hit`, `miss`, `pass`, `pipe`, `streaming-hit`, `synth`, `fail`, `abandon`, `fetch`, `error`.
- Header keys are lowercase. `req` shows the request **as received**, `resp` **as delivered**; use `-F` or `varnishlog` to see VCL rewrites in between.
- `-X 'ReqHeader:^(?i)(authorization|cookie):'` drops those headers from `req.headers`.

```sh
varnishlog-json -d | jq -c 'select(.resp.status >= 500) | {id, url: .req.url, status: .resp.status, handling}'
varnishlog-json -d -b | jq -c 'select(.errors) | {url: .req.url, errors}'
varnishlog-json -D -w /var/log/varnish/json.log -P /run/varnishlog-json.pid   # daemon, SIGHUP reopens
```

Docs: <https://docs.varnish-software.com/varnish-enterprise/features/json-logging/>

## Logging from VCL: std.log

`std.log("key: value")` writes a `VCL_Log` record into the current transaction. Use a `key: value` shape so queries (`VCL_Log:key`), `%{VCL_Log:key}x` and `varnishlog-json -K` can address it.

```vcl
vcl 4.1;
import std;

backend default { .host = "127.0.0.1"; .port = "8080"; }

sub vcl_recv {
	std.log("tenant: " + regsub(req.http.host, ":.*", ""));
}

sub vcl_backend_response {
	if (beresp.ttl <= 0s) {
		std.log("uncacheable: " + bereq.url);
	}
}
```

`std.timestamp("label")` adds a custom `Timestamp` record to time a VCL section. Records are cut at `vsl_reclen` (4084 bytes on 6.0).

## Capture and replay binary logs

Capture before the evidence wraps out of memory, analyse later or elsewhere:

```sh
varnishlog -d -g raw -w /tmp/vsl.bin                 # snapshot of the whole ring
timeout 300 varnishlog -g raw -w /tmp/vsl.bin        # record 5 minutes of live traffic
varnishlog -g raw -q 'RespStatus >= 500' -w /tmp/5xx.bin  # ... or only what matters
```

- Write with `-g raw` to keep every record; regroup at read time.
- Read with any tool and any filter: `varnishlog -r f -g request -q '...'`, `varnishncsa -r f`, `varnishlog-json -r f`, `varnishhist -r f`.
- `-A` writes text instead (not re-readable). `-a` appends. Long-running: `varnishlog -D -g raw -w file -P pidfile`, SIGHUP to reopen after rotation.
- Files grow fast: a request is roughly 50–200 records. Filter with `-q` for long captures.

Reading a binary log without a local install: the Enterprise image works as a toolbox, and reading a file needs no license ([docker.md](docker.md)):

```sh
docker run --rm -v "$PWD:/work:ro" varnish/varnish-enterprise:6.0.18r8 \
    varnishlog -r /work/vsl.bin -g request -q 'RespStatus >= 500'
```

`varnishgather` also captures a raw log; see [varnishgather.md](varnishgather.md).

## Overruns and missing records

The writer never waits for readers. A reader that falls behind (slow disk, blocked pipe, heavy `-g session`) is overtaken.

| Symptom | Meaning |
|---|---|
| `Log overrun` then `Log reacquired` on stderr | records skipped |
| Missing access-log lines, `-` or `0` in fields | transactions incomplete or dropped |
| `VSL` records `timeout` or `store overflow`, transactions ending with `End synth` | reader hit its `-T` timeout or `-L` limit and force-completed them; unrelated to `vsl_space` |

Fixes, in order:
1. Make the reader faster: filter with `-q` and `-i`, write to local disk, avoid `-g session`.
2. For `Log overrun`, raise `vsl_space` (e.g. `-p vsl_space=256M`; needs a restart, costs RAM; [parameters.md](parameters.md#vsl_space)).
3. For `timeout` / `store overflow` records: raise the reader's `-T` (seconds) and `-L` (transactions), or narrow the query. Long pipes and slow downloads hit `-T` first.

## Pitfalls

- Wrong instance: if varnishd runs with `-n`, every reader needs the same `-n` (also `OTEL_VARNISH_WORKDIR`). In Docker, use `docker exec`; a new container sees nothing.
- Readers need read access to the workdir: run as root, user `varnishlog`, or a member of group `varnish`.
- `-d` returned nothing: the ring already wrapped, or no traffic yet. Run a live reader and reproduce.
- A request that never shows up may have been dropped before it got a thread (`MAIN.sess_dropped`, `MAIN.req_dropped`): dropped work is not logged ([metrics.md](metrics.md#threads-and-sessions)).
- Background-thread errors (activedns, kv) have vxid 0: a `-g request` query never shows them; use `-g raw`.
- Header names in queries are case-insensitive (`ReqHeader:host`), but `-I`/`-X` regexes match raw record text and are case-sensitive: use `(?i)` or `-C`.
- `ReqHeader` appears once per VCL change; a query matches if *any* version matches.
- Don't run `varnishlog` without filters on a busy production server into a terminal: it overruns and floods.
- Tags from Varnish Cache 9 that do not exist on 6.0: `Notice`, `Filters`. (`ReqUnset`, `RespUnset`, `BereqUnset`, `BerespUnset` do exist.)

## Rarely needed

- `varnishlog -S` prints raw records as LDJSON (`{id,type,level,parent,records:[{tag,value}]}`); use varnishlog-json for structured logs.
- `-g raw -i CLI` shows manager–child CLI traffic (pings, `vcl.load`).
- `varnishlog -E` shows ESI subrequests; in `-g request` they appear at level 2+.
- `-0` validates options and the query, then exits. Useful in scripts.
- `vsl_buffer` (4k per task) rarely needs touching; `vsl_reclen` is already at its maximum.

Further reading: <https://docs.varnish-software.com/varnish-enterprise/troubleshooting/>

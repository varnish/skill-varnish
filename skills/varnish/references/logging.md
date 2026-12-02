# Varnish logs: varnishlog, VSL queries, varnishncsa, varnishlog-json

Read the Varnish Shared Log (VSL): find the request that failed, see why, and turn the stream into access logs or JSON.
Read this when you debug one request (503, wrong cache decision, slow response), need a `varnishlog -q` query, set up access logs, or must capture logs for later analysis.

## Contents
- [The model: VSL, transactions, grouping](#the-model-vsl-transactions-grouping)
- [Tags you actually need](#tags-you-actually-need)
- [varnishlog essentials](#varnishlog-essentials)
- [VSL query syntax](#vsl-query-syntax)
- [Query cookbook](#query-cookbook)
- [varnishncsa: access logs](#varnishncsa-access-logs)
- [varnishtop and varnishhist](#varnishtop-and-varnishhist)
- [varnishlog-json](#varnishlog-json)
- [Logging from VCL: std.log](#logging-from-vcl-stdlog)
- [Capture and replay binary logs](#capture-and-replay-binary-logs)
- [Overruns and missing records](#overruns-and-missing-records)
- [Pitfalls](#pitfalls)
- [Rarely needed](#rarely-needed)

## The model: VSL, transactions, grouping

- VSL is a ring buffer in shared memory (VSM) under the varnishd workdir. Nothing is written to disk. When the buffer wraps (`vsl_space`, default 80M), old records are gone. See [architecture.md](architecture.md#shared-memory-vsm-logs-and-counters).
- Readers (`varnishlog`, `varnishncsa`, `varnishtop`, `varnishhist`, `varnishlog-json`, `varnish-otel`) map it read-only. They never slow varnishd down; a slow reader loses records instead.
- **Pass the same `-n` as varnishd** to every reader. A wrong `-n` prints `VSM: Could not get hold of varnishd, is it running?`.
- For long-term shipping of logs and metrics, run `varnish-otel` ([otel.md](otel.md)), not a homemade `varnishlog` pipeline.

Every unit of work is a **transaction** with a **VXID** (32-bit, wraps, resets at restart):

| Type | What | Shown as (with `-g request`) |
|---|---|---|
| `sess` | client connection | `<< Session >>` |
| `req` | client request (also ESI subrequests) | `<< Request >>` |
| `bereq` | backend fetch (miss, pass, background fetch) | `<< BeReq >>` |

The `X-Varnish` response header carries the request VXID (on a hit: request VXID + VXID of the fetch that stored the object). `Link` records tie a parent to its children (`Link bereq 10 fetch`).

Grouping (`-g`) decides what one output block contains:

| `-g` | Use it for | Notes |
|---|---|---|
| `vxid` (default) | quick looks, `-c`/`-b` only | each transaction alone; backend ones prefixed `**` |
| `request` | **debugging one request** | client request + its backend fetches + ESI children, nested by level |
| `session` | connection-level problems (TLS, HTTP/2, keep-alive) | memory-hungry, reported only when the connection closes |
| `raw` | non-transactional records (`Backend_health`, `CLI`, vxid 0 `Error`) and captures | every record alone; no grouping |

Default to `-g request` when you investigate a request: the client side shows what was delivered, the backend side shows why.

## Tags you actually need

Full list: `varnishd -x vsl` or [vsl(7)](https://www.varnish.org/docs/reference/vsl/). Client tags start with `Req`/`Resp`, backend tags with `Bereq`/`Beresp`.

| Tag | Content / why you care |
|---|---|
| `ReqURL`, `ReqMethod`, `ReqHeader` | request as received, then each VCL change (later lines win) |
| `RespStatus`, `RespReason`, `RespHeader` | what the client got |
| `BereqURL`, `BereqHeader`, `BerespStatus`, `BerespHeader` | what was sent to / received from the backend |
| `FetchError` | why a fetch failed: `backend app: fail errno 111 (Connection refused)`, `first byte timeout`, `backend app: busy` or `backend app: unhealthy` |
| `Error`, `VCL_Error`, `LostHeader` | Varnish errors (`out of workspace (req)`, `workspace_client overflow`); VCL runtime errors; headers dropped for lack of workspace or because the header table is full (`http_max_hdr`; it also logs `out of workspace`) |
| `VCL_call` / `VCL_return` | path through the state machine: `RECV`→`HASH`→`HIT`/`MISS`/`PASS`→`DELIVER`, `BACKEND_ERROR`, `SYNTH` ([vcl-fsm.md](vcl-fsm.md)) |
| `VCL_Log` | your `std.log()` lines |
| `Hit`, `HitMiss`, `HitPass` | cache hit; hit on a hit-for-miss / hit-for-pass marker |
| `TTL` | TTL decisions: `RFC` (from headers) then `VCL` lines (after `vcl_backend_response`), last field `cacheable`/`uncacheable` |
| `Timestamp` | timings, see below |
| `Backend_health` | probe results (vxid 0, use `-g raw`) |
| `ReqAcct` / `BereqAcct` | header/body/total bytes received and sent |
| `SessClose` | why a connection closed: `REM_CLOSE`, `RX_TIMEOUT`, `TX_ERROR`, `OVERLOAD`, `VCL_FAILURE`, `RAPID_RESET` |
| `VCL_use` | VCL label/name that handled the request |

**Timestamp** records: `Label: <epoch> <since start> <since previous>`. In a query, field `[2]` is seconds since the transaction started, `[3]` the delta since the previous timestamp.

| Side | Label | Meaning |
|---|---|---|
| client | `Req` | request headers received |
| client | `Fetch` | backend fetch done (miss/pass), time spent waiting on it |
| client | `Process` | VCL done, ready to deliver |
| client | `Resp` | delivery finished: `[2]` = **total request time** |
| client | `Waitinglist` | waited for another request fetching the same object |
| backend | `Connected` | backend connection obtained |
| backend | `Beresp` | backend response headers received: `[3]` ≈ **backend time-to-first-byte** |
| backend | `BerespBody` | body fetched: `[2]` = **total fetch time** |
| backend | `Error` | fetch failed |

Masked tags: `vsl_mask` hides `Debug`, `Hash`, `ExpKill`, `H2*`, `Obj*` and a few others by default. Unmask one while debugging, then mask it again:

```sh
varnishadm param.set vsl_mask +Hash      # log hash inputs
varnishadm param.set vsl_mask -Hash
```

## varnishlog essentials

| Option | Effect |
|---|---|
| `-g request\|vxid\|session\|raw` | grouping (above) |
| `-q 'query'` | only transactions (groups) where the query matches |
| `-i taglist` / `-x taglist` | include / exclude tags (comma list, globs: `-i 'Req*,FetchError'`) |
| `-I [taglist:]regex` / `-X [taglist:]regex` | include / exclude records by content (`-X 'ReqHeader:^Cookie'`) |
| `-c` / `-b` | client side only / backend side only |
| `-d` | read what is already in the ring (oldest first), then exit; without it, wait for new traffic |
| `-k N` | stop after N transactions (counts backend ones too with `-g vxid`) |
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

Further reading: [varnishlog(1)](https://www.varnish.org/docs/reference/varnishlog/).

## VSL query syntax

`{level}taglist:prefix[field] OPERATOR operand`, combined with `and`, `or`, `not`, parentheses.

| Part | Meaning | Example |
|---|---|---|
| `taglist` | tag, comma list or glob | `RespStatus`, `*Error`, `Beresp*` |
| `:prefix` | header name / part before `:`, case-insensitive | `ReqHeader:host` |
| `[n]` | n-th whitespace-separated field (1-based) | `Timestamp:Resp[2]` |
| `{n}`, `{n+}`, `{n-}` | only at that request-group level (client = 1, its fetch = 2) | `{2+}Timestamp:Beresp[3] > 1.` |
| Numeric ops | `== != < <= > >=` | `RespStatus >= 500` |
| String ops | `eq ne` | `ReqMethod eq POST` |
| Regex ops | `~ !~` (PCRE2) | `ReqURL ~ "^/api/"` |
| No operator | true if the record exists | `HitMiss`, `ReqHeader:cookie` |
| `vxid` | transaction id | `vxid == 47822` |

- A query is true if **any** record in the group matches.
- Quote operands containing anything except `a-z A-Z 0-9 + - _ . *`: `ReqURL eq "/foo"`.
- **Floats need a dot**: `Timestamp:Resp[2] > 1.` An integer operand compares only the integer part, so `> 1` misses a 1.2 s request.
- Several `-q` options are OR-ed. `-Q file` reads one query per line (`#` comments), also OR-ed:

```text
# errors.vslq
*Error
BerespStatus >= 500
```

`varnishlog -g request -Q errors.vslq`. The same queries work in `varnishncsa`, `varnishtop`, `varnishhist`, `varnishlog-json`, `varnishtest` logexpect ([testing.md](testing.md)) and the varnish-go log API ([automation-go.md](automation-go.md)).

Further reading: [vsl-query(7)](https://www.varnish.org/docs/reference/vsl-query/), [VSL cheatsheet](https://www.varnish-software.com/developers/tutorials/vsl-cheatsheet/).

## Query cookbook

Each query below was run against Varnish 9.1.0 with live traffic. Add `-d` to search what is already in memory, `-g request` to see the backend side with the client side.

**Errors**

```sh
varnishlog -g request -q 'RespStatus >= 500'                  # every 5xx sent to clients
varnishlog -b -q 'FetchError' -i BereqURL,FetchError          # why fetches fail
varnishlog -b -q 'BerespStatus >= 500' -i BereqURL,BerespStatus  # backend 5xx (and Varnish's own 503 on fetch failure)
varnishlog -q '*Error'                                        # Error, FetchError or VCL_Error anywhere
varnishlog -g request -q "VCL_call eq 'BACKEND_ERROR'"        # fetches that ended in vcl_backend_error
varnishlog -g request -q "VCL_call eq 'SYNTH' and RespStatus >= 500"  # client-side synth errors
varnishlog -q 'Error ~ "workspace" or LostHeader'             # workspace overflow or full header table (often a 500/503)
varnishlog -g raw -i Backend_health                           # probe results, live
```

A `503 Backend fetch failed` shows on the client side as `RespStatus 503` and on the backend side as `FetchError` + `BerespStatus 503`. Read the FetchError text: errno 111 = nothing listening, `first byte timeout` = slow backend, `backend app: busy` = `max_connections` reached, `backend app: unhealthy` = sick backend. Method: [troubleshooting.md](troubleshooting.md), [backends.md](backends.md).

**Slow requests**

```sh
varnishlog -g request -q 'Timestamp:Resp[2] > 1.'             # total time > 1 s
varnishlog -b -q 'Timestamp:Beresp[3] > 1.'                   # backend first byte > 1 s
varnishlog -b -q 'Timestamp:BerespBody[2] > 5.'               # whole fetch > 5 s
varnishlog -g request -q '{2+}Timestamp:Beresp[3] > 1.'       # client requests whose fetch was slow
varnishlog -q 'Timestamp:Waitinglist'                          # requests that queued behind another fetch
```

If `Resp[2]` is high but the fetch was fast, the time went to delivery: slow client or a large body.

**By URL, host, header, client**

```sh
varnishlog -q 'ReqURL ~ "^/api/"'
varnishlog -q 'ReqHeader:host eq api.example.com'
varnishlog -q 'ReqHeader:user-agent ~ "bot" and RespStatus == 404'
varnishlog -q 'ReqStart ~ "^203\.0\.113\.7 "'                 # by client IP (first field of ReqStart)
varnishlog -q 'ReqHeader:cookie' -i ReqURL,ReqHeader          # requests carrying cookies
```

**Cache behaviour (hit, miss, pass)**

```sh
varnishlog -q 'VCL_call eq HIT' -i ReqURL                     # hits
varnishlog -c -q 'VCL_call eq MISS' -i ReqURL                 # misses (includes hit-for-miss)
varnishlog -q 'VCL_call eq PASS' -i ReqURL                    # passes (also: 'Link[3] eq pass')
varnishlog -q 'HitMiss' -i ReqURL,HitMiss                     # hit a hit-for-miss marker
varnishlog -q 'HitPass' -i ReqURL,HitPass                     # hit a hit-for-pass marker
varnishlog -b -q 'TTL[6] eq uncacheable' -i BereqURL,TTL,BerespHeader  # fetches made uncacheable
varnishtop -i BereqURL                                        # what goes to the backend most
```

To find out *why* an object is uncacheable, read the `TTL` lines and `BerespHeader: Set-Cookie`/`Cache-Control` of that fetch; built-in rules are in [caching-policy.md](caching-policy.md).

## varnishncsa: access logs

Apache/NCSA-style lines from the same log. Client side by default; `-b` backend side; `-b -c` both (add `%{Varnish:side}x`).

Default format: `%h %l %u %t "%r" %s %b "%{Referer}i" "%{User-agent}i"`. `%r` includes the Host: `GET http://shop.example.com/ HTTP/1.1`.

Useful formatters:

| Formatter | Value |
|---|---|
| `%{Varnish:handling}x` | `incomplete`, `hit`, `miss`, `pass`, `pipe`, `synth`, `hitmiss`, `hitpass` |
| `%{Varnish:hitmiss}x` | `hit` / `miss` |
| `%{Varnish:time_firstbyte}x` | seconds from request start to first byte sent |
| `%D` / `%T` / `%{ms}T` | total time in µs / s / ms |
| `%{Varnish:vxid}x` | VXID, to jump to `varnishlog -q 'vxid == N'` |
| `%{Varnish:side}x` | `c` or `b` |
| `%{X}i` / `%{X}o` | request / response header (request headers as received, before VCL) |
| `%{VCL_Log:key}x` | value of `std.log("key: value")` |
| `%{VSL:Tag[field]}x` | any record, e.g. `%{VSL:Timestamp:Beresp[3]}x` |
| `%U%q`, `%s`, `%b`, `%t` | path+query, status, body bytes, time |

```sh
varnishncsa -F '%{Varnish:handling}x %s %{Varnish:time_firstbyte}x %D %U%q %{Varnish:vxid}x'
# miss 200 1.201541 1201661 /slow 32776
varnishncsa -q 'RespStatus >= 500' -F '%t %s %U %{VCL_Log:tenant}x'
varnishncsa -b -c -F '%{Varnish:side}x %{Varnish:vxid}x %s %U'
varnishncsa -j -F '{"status": %s, "url": "%U", "handling": "%{Varnish:handling}x", "ttfb": %{Varnish:time_firstbyte}x}'
```

- `-j` only JSON-escapes values; you write the JSON shape in `-F`. For complete JSON, use [varnishlog-json](#varnishlog-json).
- `-f file` reads the format from a file; easier than escaping `%` in systemd units (`%%h` there).
- Packages ship `varnishncsa.service` (writes `/var/log/varnish/varnishncsa.log` as user `varnishlog`, reload = SIGHUP for logrotate). Change the format with a drop-in that overrides `ExecStart` ([getting-started.md](getting-started.md#files-users-and-the-systemd-unit)).

Further reading: [varnishncsa(1)](https://www.varnish.org/docs/reference/varnishncsa/).

## varnishtop and varnishhist

`varnishtop` ranks the most frequent records (live, decaying counts). `-1` prints once and exits; with `-d` it ranks what is in memory.

```sh
varnishtop -i ReqURL                  # hottest URLs
varnishtop -b -i BereqURL             # URLs that reach the backend (low hit rate hunt)
varnishtop -i RespStatus -1           # status code mix
varnishtop -i FetchError              # top fetch failure reasons
varnishtop -I 'ReqHeader:^User-Agent' # top user agents
varnishtop -i VCL_Log                 # your std.log keys
```

`varnishhist` draws a live log-scale histogram of response times: `|` = hits, `#` = misses. Hits pile up on the left (µs), misses on the right (ms+).

```sh
varnishhist                        # client response time (-P responsetime)
varnishhist -P Beresptime          # backend time-to-first-byte
varnishhist -q 'ReqURL ~ "^/api/"' # one part of the site
```

Other profiles: `reqbodytime`, `size`, `Bereqtime`, `BerespBodytime`, `Besize`, or custom `-P [cbE:]tag:[prefix]:field[:min:max]`.

## varnishlog-json

Shipped with Varnish Cache 9.x packages and the `varnish` Docker image. One JSON object per transaction (NDJSON); the format `varnish-otel` exports.

| Option | Effect |
|---|---|
| (none) | client transactions, one object per line |
| `-b` / `-c` / `-E` | backend only / client only / include ESI |
| `-g request` | one JSON **array** per request group (client + its fetches) |
| `-g probe` | backend probe results as JSON |
| `-p` | pretty-print |
| `-q`, `-i/-I/-x/-X`, `-d`, `-r`, `-w`, `-D -P`, `-n`, `-k`, `-R`, `-T`, `-L` | same as varnishlog |

Object shape (abridged, from 9.1.0 output):

```json
{"side": "client", "id": "9", "vcl": "boot", "handling": "miss",
 "req":  {"method": "GET", "url": "/down", "proto": "HTTP/1.1",
          "headers": {"host": "shop.example.com"}, "hdrBytes": 84, "bodyBytes": 0},
 "resp": {"status": 503, "reason": "Backend fetch failed",
          "headers": {"x-varnish": "9"}, "hdrBytes": 244, "bodyBytes": 279},
 "timeline": [{"name": "Start", "timestamp": 1795710736.683351},
              {"name": "Resp", "timestamp": 1795710736.683824}],
 "client": {"rAddr": "127.0.0.1", "rPort": 37144, "sock": "a0", "proto": "http"},
 "logs": ["tenant: shop.example.com"],
 "links": [{"type": "bereq", "id": "10", "reason": "fetch"}]}
```

- Backend objects add `backend` (`name`, `rAddr`, `rPort`, `connReused`), `storage`, and `errors` (FetchError/Error/VCL_Error text). `handling` is `error` for a failed fetch.
- `handling` values: `hit`, `miss`, `pass`, `pipe`, `streaming-hit`, `synth`, `fail`, `abandon`, `fetch`, `error`.
- Header keys are lowercase. Headers show the request **as received, plus headers Varnish adds before `vcl_recv`**, and the response **as delivered**; VCL rewrites in between are not visible. Use `varnishlog` to see them.
- `-x`/`-X` remove fields: `-X 'ReqHeader:^(?i)(authorization|cookie):'` drops those headers from `req.headers`.

```sh
varnishlog-json -d | jq -c 'select(.resp.status >= 500) | {id, url: .req.url, status: .resp.status, handling}'
varnishlog-json -d -b | jq -c 'select(.errors) | {url: .req.url, errors}'
varnishlog-json -D -w /var/log/varnish/json.log -P /run/varnishlog-json.pid   # daemon, SIGHUP reopens
```

Further reading: `man varnishlog-json`, [varnishlog-json repository](https://github.com/varnish/varnishlog-json).

## Logging from VCL: std.log

`std.log("key: value")` writes a `VCL_Log` record into the current transaction. Use a `key: value` shape so queries and formatters can address it.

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

Then: `varnishlog -q 'VCL_Log:tenant eq api.example.com'`, `varnishncsa -F '%{VCL_Log:tenant}x %U %s'`, `varnishtop -i VCL_Log`. `std.timestamp("label")` adds a custom `Timestamp` record to time a VCL section. Records longer than `vsl_reclen` (255 bytes) are truncated. Further reading: [vmod_std](https://www.varnish.org/docs/reference/vmod_std/).

## Capture and replay binary logs

Capture before the evidence wraps out of memory, analyse later or elsewhere:

```sh
varnishlog -d -g raw -w /tmp/vsl.bin                 # snapshot of the whole ring
timeout 300 varnishlog -g raw -w /tmp/vsl.bin        # record 5 minutes of live traffic
varnishlog -g raw -q 'RespStatus >= 500' -w /tmp/5xx.bin  # ... or only what matters
```

- Write with `-g raw` to keep every record; regroup at read time.
- Read with any tool and any filter: `varnishlog -r f -g request -q '...'`, `varnishncsa -r f`, `varnishlog-json -r f`, `varnishhist -r f`.
- `-A` writes text instead (not re-readable). `-a` appends. Long-running: `varnishlog -D -g raw -w file -P pidfile`, send SIGHUP to reopen after rotation.
- Files grow fast: a request is roughly 50–200 records. Filter with `-q` for long captures.

**Reading a binary log without a local install**: use the `varnish` Docker image as a toolbox, as shown in [docker.md](docker.md#read-a-binary-log-file-varnishlog--r):

```sh
docker run --rm -v "$PWD:/work:ro" varnish:9.1 \
    varnishlog -r /work/vsl.bin -g request -q 'RespStatus >= 500'
```

`varnishgather` also captures a raw log; see [varnishgather.md](varnishgather.md).

## Overruns and missing records

The writer never waits for readers. A reader that falls behind (slow disk, blocked pipe, heavy `-g session`) is overtaken.

| Symptom | Meaning |
|---|---|
| `Log overrun` then `Log reacquired` on stderr (varnishncsa, varnishlog) | records skipped |
| Missing access-log lines, `-` or `0` in fields | transactions incomplete or dropped |
| `VSL` tag records (`timeout`, `store overflow`), transactions ending early | reader hit its `-T` timeout or `-L` limit (`store overflow`) and force-completed them; unrelated to `vsl_space` |
| `Assert error in vslc_vtx_next() ... overrun` and exit | seen with 9.1.0 `varnishlog -g request` on overrun; restart the reader (run it under systemd with `Restart=`) |

Fixes, in order:
1. Make the reader faster: filter with `-q` and `-i`, write to local disk, avoid `-g session`.
2. For `Log overrun`, raise `vsl_space` (e.g. `-p vsl_space=256M`; needs a restart, costs RAM). See [parameters.md](parameters.md).
3. For `VSL` `store overflow` / `timeout` records (not a `vsl_space` problem): raise the reader's `-L` (transaction limit) and `-T` (seconds), or narrow the query.

Long values cut off at 255 bytes: raise `vsl_reclen`. `vsl_buffer` (16k, per task, taken from workspace) rarely needs touching.

## Pitfalls

- Wrong instance: if varnishd runs with `-n`, every reader needs the same `-n` (also `OTEL_VARNISH_WORKDIR` for varnish-otel). In Docker, use `docker exec`; a new container sees nothing ([docker.md](docker.md#logs-stats-and-cli-in-a-running-container)).
- Readers need read access to the workdir: run as root, user `varnishlog`, or a member of group `varnish`.
- `-d` returned nothing: the ring already wrapped, or no traffic yet. Run a live reader and reproduce.
- Integer vs float: `Timestamp:Resp[2] > 1` is not `> 1.`.
- Header names in queries are case-insensitive (`ReqHeader:host`), but `-I`/`-X` regexes match raw record text and are case-sensitive: use `(?i)` or `-C`.
- `ReqHeader` appears once per VCL change; a query matches if *any* version matches.
- Don't run `varnishlog` without filters on a busy production server into a terminal: it overruns and floods. Filter with `-q`, `-i`, `-k`.

## Rarely needed

- `-g raw` also shows vxid-0 `CLI` records (manager–child pings, `vcl.load`) and background-thread `Error` records: `varnishlog -g raw -i CLI,Error`.
- `-g session -i SessClose,ReqURL` explains keep-alive and connection churn; TLS handshake failures only appear at session level ([tls-http2.md](tls-http2.md)).
- `varnishlog -E` shows ESI subrequests; in `-g request` they appear at level 2+.
- `-0` validates options and the query, then exits. Useful in scripts.
- Rate-limit a noisy query: `varnishlog -q '*Error' -R 10/1m`.
- The "Logging in Varnish" chapter of the users guide shows a pre-4.0 output format; trust [vsl(7)](https://www.varnish.org/docs/reference/vsl/) and [vsl-query(7)](https://www.varnish.org/docs/reference/vsl-query/).

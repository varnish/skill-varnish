# Automating Varnish Enterprise from Go (varnish-go)

Drive Varnish Enterprise 6.0 from Go programs with the varnish-go SDK: the management CLI, counters, the shared-memory log, VCL parsing and process management. Plus the example tools in varnish-go-examples. Every example below was built and run against varnish-plus 6.0.18r8 with varnish-go v0.2.0.
Read this when you write a Go controller, deploy tool, log processor or test harness for Varnish Enterprise, or a varnish-go program fails on Enterprise but works on Varnish Cache.

## Contents
- [When to use it](#when-to-use-it)
- [Setup](#setup)
- [Enterprise differences in v0.2.0](#enterprise-differences-in-v020)
- [Packages](#packages)
- [Example: read counters](#example-read-counters)
- [Example: stream log transactions with a query](#example-stream-log-transactions-with-a-query)
- [Example: CLI commands and VCL deploy](#example-cli-commands-and-vcl-deploy)
- [adm reference](#adm-reference)
- [Embedding varnishd: the varnish package](#embedding-varnishd-the-varnish-package)
- [Static VCL analysis: the vcl package](#static-vcl-analysis-the-vcl-package)
- [The varnish-go-examples tools](#the-varnish-go-examples-tools)
- [Pitfalls](#pitfalls)
- [Rarely needed](#rarely-needed)

## When to use it

| Goal | Use |
|---|---|
| Ship metrics, logs and traces to Prometheus, an OTel collector, Datadog, ... | `varnish-otel`, not custom Go ([otel.md](otel.md)) |
| One-off look at counters or logs | `varnishstat`, `varnishlog` ([metrics.md](metrics.md), [logging.md](logging.md)) |
| VCL tests in a Go codebase | `vtest` ([testing.md](testing.md#go-test-suites-varnish-go-vtest)) |
| Deploy/rollback VCL, drain backends, ban, tune parameters, check the license from a Go service or operator | `adm` |
| Custom log processing (sampling, enrichment, routing to a bespoke sink) | `log` |
| Custom health/autoscaling signal from counters | `stat` |
| A Go supervisor that owns the `varnishd` process | `varnish` |
| Lint or analyse VCL in CI | `vcl` |

varnish-go is a work in progress: latest release **v0.2.0** (Aug. 2026), API may still change. Module: `github.com/varnish/varnish-go` (public, BSD 3-Clause). It supports both Varnish Cache and Varnish Enterprise (`varnish-plus`) 6.0 and detects the edition at runtime.

## Setup

```sh
go get github.com/varnish/varnish-go@v0.2.0
```

- Go 1.25+.
- Every package except `vcl` uses CGo and links `libvarnishapi` through pkg-config (`varnishapi`): install **`varnish-plus-dev`** (Debian/Ubuntu, from the same `varnishplus/60-enterprise` repo as `varnish-plus`, same version) or `varnish-plus-devel` (RHEL). It installs the headers under `/usr/include/varnish-plus`. Plus a C compiler and `pkg-config`.
- Runtime access, as for the C tools ([security.md](security.md#secrets-on-disk-license-keys-shared-memory)): `stat` and `log` read the instance's working directory; `adm.Connect` also reads the CLI address and secret file it finds there. With the packaged unit (`-S /etc/varnish/secret`, mode `0600 root`), `adm` needs root; `stat` and `log` need group `varnish`.
- Instance name: every package takes the `varnishd -n` value, a name or an absolute path. On Enterprise 6.0 the default workdir is **`/var/lib/varnish/<hostname>`**: pass it explicitly (see the next section).
- With Docker, give varnishd an explicit `-n` in a volume shared with the Go container, as for any sidecar reader ([docker.md](docker.md)).

## Enterprise differences in v0.2.0

Verified on 6.0.18r8:

| Area | On Enterprise | What to do |
|---|---|---|
| `adm.Connect(ctx, "")` | Looks in `/var/lib/varnish/varnishd` (the Varnish Cache 9 default) and fails: `open /var/lib/varnish/varnishd/_.vsm_mgt/_.index: no such file or directory` | Always pass the workdir: `adm.Connect(ctx, "/var/lib/varnish/"+hostname)` or the `-n` you set |
| `stat`/`log` with `SetName("")` | Work (libvarnishapi resolves the 6.0 default) | Still pass the same `-n` as `adm` for consistency |
| `stat.SetFieldIncludes` / `SetFieldExcludes` | `Attach()` returns `SetFieldIncludes: not supported on Varnish Enterprise 6.0.18r8` | Read all counters, filter by name in Go |
| `log` reconnects | On every VCL load (reported as `worker restarted` to `SetErrHandler`), not only child restarts | De-duplicate by VXID with `SetBacklog(true)`; see [Pitfalls](#pitfalls) |
| VSL tags | Enterprise tags exist: `vsl.TagVHA6`, `TagWAF`, `TagYKEY`, `TagMSE4NewObject`, `TagNodes`, ... | Tags of the other edition are `0`: check before filtering |
| `adm.BackendList` | Parses the Enterprise JSON (`probe_health`, `last_updated`) | Nothing |
| `adm.TLSCertList` | Parses Enterprise in-core TLS; without TLS returns an error with `TLS has not been configured` | Treat that message as "no certificates" |
| `varnish` / `vtest` builders | `SetLicensePath(path)` sets `VARNISH_LICENSE` for the started `varnishd` | Use your license file in production code |
| `version.IsEnterprise()`; `IsEnterprise` field of `conn.Version(ctx)` | `true`, version `6.0.18r8` | Branch on it in tools that serve both editions |

## Packages

| Package | Equivalent | Key API |
|---|---|---|
| `adm` | `varnishadm` | `adm.Connect(ctx, workdir)` → `*Conn`; `Ask`, typed `VCL*`, `Backend*`, `Ban*`, `Param*` methods |
| `stat` | `varnishstat` | `stat.New()...Attach()` → `*StatReader`; `Update()`, `Counter(name)`, `Stats` map |
| `log` | `varnishlog` | `log.New()...Attach()` → `*LogReader`; `Run(ctx, handler)` |
| `vtest` | `varnishtest` | `vtest.New()` → `*VarnishTestBuilder` ([testing.md](testing.md#go-test-suites-varnish-go-vtest)) |
| `varnish` | `varnishd` lifecycle | `varnish.New()...Build()` → `Varnish` with `AdmConn()`, `StatReaderBuilder()`, `LogReaderBuilder()`, `Stop()` |
| `vcl` | (none, pure Go) | `vcl.NewParser(src).Parse()` → AST, re-render |
| `version` | headers version | `version.Version()`, `version.IsEnterprise()`: the library it was **built** against, not the running daemon; use `conn.Version(ctx)` for that |

API docs: <https://pkg.go.dev/github.com/varnish/varnish-go>.

## Example: read counters

```go
import "github.com/varnish/varnish-go/stat"

r, err := stat.New().
	SetName("/var/lib/varnish/edge1").   // varnishd -n
	Attach()                             // no SetFieldIncludes on Enterprise
if err != nil {
	return err
}
defer r.Close()

if _, _, err := r.Update(); err != nil { // load the counter list
	return err
}
for name, c := range r.Stats {
	if strings.HasPrefix(name, "MAIN.cache_") || strings.HasPrefix(name, "MSE4") {
		fmt.Printf("%s = %d (%s, %s)\n", name, *c.Value, c.Semantics, c.SDesc)
	}
}
expiry, _ := r.Counter("LICENSE.expiry") // seconds left; 0 for licenses without expiry
```

- `Counter.Value` is a `*uint64` into shared memory: it stays current without calling `Update()` again.
- Call `Update()` periodically anyway: it returns `added, removed []string`; backends (`VBE.<vcl>.<backend>.*`) and VMOD counters (`KVSTORE.*`, `ACCG.*`) appear and disappear with VCL loads. After an `Update()`, `Counter` structs from before may be invalid.
- `Semantics` (counter, gauge, bitmap, boolean) tells you rate vs level. Which counters matter on Enterprise (`LICENSE.expiry`, `MSE4_*`, `GOV.*`): [metrics.md](metrics.md).

## Example: stream log transactions with a query

```go
import vsl "github.com/varnish/varnish-go/log"

r, err := vsl.New().
	SetName("/var/lib/varnish/edge1").
	SetGrouping(vsl.GroupingRequest).          // client request + its backend fetches
	SetQuery(`RespStatus >= 500 or Timestamp:Resp[2] > 1.0`).
	SetErrHandler(func(e vsl.LogErr) { log.Println("vsl:", e) }).
	Attach()
if err != nil {
	return err
}
defer r.Close()

err = r.Run(ctx, func(txs []vsl.Transaction) error {
	for _, tx := range txs {
		for _, rec := range tx.Records {
			switch rec.Tag {
			case vsl.TagReqURL, vsl.TagRespStatus, vsl.TagVCLError:
				fmt.Println(tx.VXID, tx.Type, rec.Tag, rec.Data)
			}
		}
	}
	return nil // a non-nil error stops Run and is returned
})
```

- The package is named `log`; alias it (`vsl`) to keep the standard `log`.
- Query syntax is the same as `varnishlog -q` ([logging.md](logging.md)).
- Grouping: `GroupingVXID` (default, one transaction each), `GroupingRequest`, `GroupingSession`, `GroupingRaw` (needed for `Backend_health` and other records outside transactions; unsafe in v0.2.0, see [Pitfalls](#pitfalls)).
- `SetBacklog(true)` = `varnishlog -d` (start with what is still in the ring buffer). `SetFile(path)` reads a file written by `varnishlog -w`.
- `Run` blocks until `ctx` ends (it then returns the context error) or the handler returns an error. It reconnects when the child restarts and, in v0.2.0, on every VCL load.
- The handler runs inline. Slow handlers make the reader fall behind and lose records (overrun, reported to `SetErrHandler`). Hand work off to a channel.
- `Record.Tag` constants: `vsl.TagReqURL` etc.; `vsl.TagByName("VHA6")` from a string.

## Example: CLI commands and VCL deploy

```go
import "github.com/varnish/varnish-go/adm"

conn, err := adm.Connect(ctx, "/var/lib/varnish/edge1") // never "" on Enterprise
if err != nil {
	return err
}
defer conn.Close()

// Any CLI command, like varnishadm; error if status != 200
out, err := conn.Ask(ctx, "license.status")  // {"status": "valid", "enforce": true}

// Deploy: load, switch, then discard the old one
if err := conn.VCLLoad(ctx, "v20261129", "/etc/varnish/default.vcl", adm.VCLStateAuto); err != nil {
	return err // the VCC compiler message is in err
}
if err := conn.VCLUse(ctx, "v20261129"); err != nil {
	return err
}
vcls, _ := conn.VCLList(ctx)                  // map[name]VCLEntry{Status, State, Temperature, Busy}

// Ban, parameter
err = conn.Ban(ctx, "obj.http.x-url ~ ^/api/")
p, err := conn.ParamSet(ctx, "default_ttl", "300")   // returns the new ParamInfo
```

- All methods take a `context.Context` first; its deadline applies to the socket.
- `Ask(ctx, args...)` joins arguments with spaces; use `AskRaw` to get the status code instead of an error.
- Enterprise CLI commands have no typed wrapper: use `Ask` for `license.status`, `license.show`, `license.load <file>`, `mse4.status`, `storage.list`, `backend.cert.list` ([getting-started.md](getting-started.md), [mse4.md](mse4.md)).
- Load/use/discard and labels: [vcl-reference.md](vcl-reference.md#load-and-switch-vcl-at-runtime). Bans and ykey: [invalidation.md](invalidation.md). On a `cluster.vcl` cluster, deploy the same VCL to every node and invalidate on every node, twice ([cluster.md](cluster.md)).

## adm reference

| Area | Methods |
|---|---|
| Connect | `Connect(ctx, workdir)`, `ConnectRaw(ctx, netip.AddrPort, secretPath)` (explicit `-T`/`-S`), `Accept(ctx, listener, secretPath)` (varnishd `-M` reverse connection) |
| Raw | `Ask`, `AskRaw`, `ReadMessage` |
| VCL | `VCLList`, `VCLDeps`, `VCLLoad(ctx, name, file, state)`, `VCLInline(ctx, name, src, state)`, `VCLUse`, `VCLDiscard(ctx, names...)`, `VCLLabel(ctx, label, vcl)`, `VCLSetState`, `VCLShow`, `VCLSymtab` |
| Backends | `BackendList` (all VCLs, with probe details), `BackendSetHealth(ctx, pattern, adm.ProbeSick / ProbeHealthy / ProbeProbe)` |
| Bans | `Ban(ctx, expr)`, `BanList` |
| Params | `ParamShow`, `ParamShowChanged`, `ParamSet`, `ParamReset` |
| Process | `Status`, `Ping`, `PID`, `Start`, `Stop`, `Banner`, `Version`, `PanicShow`, `PanicClear`, `Quit` |

`VCLState`: `adm.VCLStateAuto` (default), `VCLStateCold`, `VCLStateWarm`. Draining a backend: `conn.BackendSetHealth(ctx, "v20261129.app1", adm.ProbeSick)`, restore with `adm.ProbeProbe` ([backends.md](backends.md)).

## Embedding varnishd: the varnish package

For a Go program that owns the `varnishd` process (sidecar, supervisor, appliance). New in v0.2.0; `vtest` is built on it.

```go
import "github.com/varnish/varnish-go/varnish"

v, err := varnish.New().
	WorkDir("/var/lib/varnish/edge1").      // -n; default /var/lib/varnish/varnishd
	HTTPListener("HTTP", ":6081").
	VclFile("/etc/varnish/default.vcl").
	Parameter("thread_pool_min", "200").
	SetLicensePath("/etc/varnish/varnish-enterprise.lic"). // VARNISH_LICENSE
	Build()                                 // starts varnishd
if err != nil {
	return err
}
defer v.Stop()

conn := v.AdmConn()                         // ready *adm.Conn
stats, err := v.StatReaderBuilder().Attach()
```

Other builder methods: `VclString`, `Address(...)`, `HTTPSListener(name, addr, pem...)` (Enterprise in-core TLS), `UDSSocket(name, path, opts)`, `Jail`, `ReadOnlyParameter` (`-r`), `StopTimeout`, `Output(io.Writer)`, `SetEnv`/`ClearEnv`; `v.ListenAddr("HTTP")` returns the bound address. There is no storage (`-s`) option in v0.2.0, so the builder cannot configure MSE4; `Storage("...")` exists only on the unreleased main branch. For plain servers, systemd or Docker are simpler ([getting-started.md](getting-started.md), [docker.md](docker.md)).

## Static VCL analysis: the vcl package

Pure Go, no CGo, no Varnish install. Use it for linters and CI checks; it does not replace `varnishd -C` (the real compiler, which also checks VMODs and the license, see [vcl-reference.md](vcl-reference.md#validate-vcl)).

```go
import "github.com/varnish/varnish-go/vcl"

parsed, err := vcl.NewParser(src).
	Filename("default.vcl").
	ResolveIncludes("/etc/varnish").
	DisableInlineC(true).
	Parse()
if err != nil {
	return err // syntax errors with positions
}
ast := parsed.AST()                          // *ast.Program for custom checks
```

Limits seen in v0.2.0, relevant on Enterprise:
- `ResolveIncludes` takes one directory. The shipped includes (`cluster.vcl`, `otel.vcl`, ...) live in `/usr/share/varnish-plus/vcl` (second entry of `vcl_path`), so `include "cluster.vcl";` from `/etc/varnish` fails with `failed to read include file cluster.vcl`. Either parse without `ResolveIncludes` (includes stay unresolved) or copy the shipped files next to yours.
- Re-rendering (`parsed.String()`, `RenderBuilder()...Render()`) **panics** with `unknown node type` on a bare `return;`, which `cluster.vcl` and `veribot.vcl` use. Parsing succeeds; only rendering panics. Do not use it as a formatter on VCL that includes them.
- `backend default none;` is a parse error (`expected next token to be {`), although `varnishd` accepts it.

## The varnish-go-examples tools

<https://github.com/varnish/varnish-go-examples>: four small command-line programs, one per directory under `cmd/`. Demo quality (the README says they are not production-hardened). All four build and run against Enterprise 6.0 (they pin varnish-go v0.1.2) **when given `-n`**. No `go install`; run from a clone on a host with `varnish-plus-dev`:

```sh
git clone https://github.com/varnish/varnish-go-examples && cd varnish-go-examples
go run ./cmd/varnish-stat-tree/ -n /var/lib/varnish/$(hostname) -f 'MAIN.cache_*'
```

| Tool | Package | What it does | Example |
|---|---|---|---|
| `varnish-stat-tree` | `stat` | Counters as a tree split on dots (`MAIN`, `MSE4_STORE.<book>.<store>`, ...). `-f glob` (repeatable, filtered in Go so it works on Enterprise), `-v` adds descriptions | `go run ./cmd/varnish-stat-tree/ -n "$N" -f 'MSE4*' -v` |
| `varnish-log-tables` | `log` | Each request as a two-column table: client request vs response, with start time, client address and handling (hit/miss/pass/synth). `-color none\|handling\|status`, `-width` | `go run ./cmd/varnish-log-tables/ -n "$N" -q 'VCL_call eq "MISS"'` |
| `varnish-dot` | `log` | One Graphviz graph per request: client request → backend request → backend response → client response, headers per stage with `+`/`-`/`~` diff marks where VCL changed them | `go run ./cmd/varnish-dot/ -n "$N" -q 'ReqURL eq "/"' \| dot -Tsvg -o flow.svg` |
| `varnish-vcl-mermaid` | `adm` | Mermaid flowchart of VCL labels and the VCLs they point to, coloured by state. Without `-n` it fails on Enterprise (looks in `/var/lib/varnish/varnishd`) | `go run ./cmd/varnish-vcl-mermaid/ -n "$N" \| mmdc -i - -o vcl.svg` |

- Common flags: `-n` instance, `-t` attach timeout (5s), and for log tools `-q` query, `-d` start with the backlog, `-r file` read a `varnishlog -w` file.
- `varnish-dot` is a good way to show someone what their VCL does to headers on a real request. Feed it a captured file (`varnishlog -w dump.bin -q '...'`, then `-r dump.bin`), for example one taken from a production node.

## Pitfalls

- `adm.Connect(ctx, "")` on Enterprise: fails with `open /var/lib/varnish/varnishd/_.vsm_mgt/_.index: no such file or directory`. Pass the real workdir (`/var/lib/varnish/<hostname>` by default, or your `-n`).
- `stat.SetFieldIncludes`/`SetFieldExcludes` on Enterprise: `Attach()` fails with `not supported on Varnish Enterprise`. Code written for Varnish Cache that uses them must filter in Go instead.
- `log` in v0.2.0: `LogReader.Run` reconnects on every VCL load. With `SetBacklog(true)` it re-delivers transactions already seen (verified on 6.0.18r8); with `GroupingRaw` it can crash the process (SIGSEGV, seen on Varnish Cache). Avoid `GroupingRaw` on v0.2.0 and de-duplicate by VXID when using the backlog. Fixed on the main branch (unreleased).
- Building without `varnish-plus-dev`: CGo fails to find `varnishapi.pc`. The `vcl` package alone builds without it.
- Permission denied / "Could not open VSM" / no secret: wrong user or wrong `-n`. Test with `varnishstat -n <same> -1` and `varnishadm -n <same> ping` as the same user.
- `vtest.VarnishBuilder` is the pre-v0.2.0 name; it is `VarnishTestBuilder` now. Older docs still show the old name.
- `version.Version()` reports the library at build time. A binary built against 6.0.18r6 but run against 6.0.18r8 needs `conn.Version(ctx)`.
- Do not write a Prometheus or OTel exporter on top of `stat`/`log` unless `varnish-otel` cannot do the job: on Enterprise it already exports counters, logs and traces ([otel.md](otel.md)).
- `go test` in the varnish-go repo runs real `varnishd` integration tests: it needs `varnishd` in `PATH`.

Further reading: <https://github.com/varnish/varnish-go>, <https://pkg.go.dev/github.com/varnish/varnish-go>, <https://github.com/varnish/varnish-go-examples>, <https://varnish-cache.org/docs/6.0/reference/varnish-cli.html>.

## Rarely needed

- `adm.Accept(ctx, listener, secretPath)`: accept the connection `varnishd -M host:port` opens towards you (reverse CLI), for controllers that cannot reach the `-T` port.
- `adm.Conn` TLS certificate helpers (`TLSCertList`, `TLSCertLoad`, `TLSCertCommit`, `TLSCertRollback`, `TLSCertDiscard`) wrap the Enterprise `tls.cert.*` commands; the CLI flow is in [tls-http2.md](tls-http2.md).
- `log.Transaction` fields: `Level`, `VXID`, `ParentVXID`, `Type` (session/request/backend/raw), `Reason` (rxreq, esi, restart, pass, fetch, bgfetch, pipe), `Records`. Recoverable reader errors passed to `SetErrHandler`: overrun, abandoned, worker restarted, cursor lost, I/O.
- `stat` flags (`Integer`, `Bytes`, `Duration`, ...) give the unit for display.

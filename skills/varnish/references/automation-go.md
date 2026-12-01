# Automating Varnish from Go (varnish-go)

Drive `varnishd` from Go programs with the varnish-go SDK: the management CLI, counters, the shared-memory log, VCL parsing, and process management. Plus the example tools in varnish-go-examples.
Read this when you write a Go controller, deploy tool, log processor or test harness for Varnish, or need a reference for one of the example tools.

## Contents
- [When to use it](#when-to-use-it)
- [Setup](#setup)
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
| Ship metrics and logs to Prometheus, an OTel collector, Loki, ... | `varnish-otel`, not custom Go ([otel.md](otel.md)) |
| One-off look at counters or logs | `varnishstat`, `varnishlog` ([metrics.md](metrics.md), [logging.md](logging.md)) |
| VCL tests in a Go codebase | `vtest` ([testing.md](testing.md#go-test-suites-varnish-go-vtest)) |
| Deploy/rollback VCL, drain backends, ban, tune parameters from a Go service or operator | `adm` |
| Custom log processing (sampling, enrichment, routing to a bespoke sink) | `log` |
| Custom health/autoscaling signal from counters | `stat` |
| A Go supervisor that owns the `varnishd` process | `varnish` |
| Lint, format or analyse VCL in CI | `vcl` |

varnish-go is a work in progress: latest release **v0.2.0** (Aug. 2026), API may still change. Module: `github.com/varnish/varnish-go`. It works with Varnish Cache 9.x (verified here with 9.1.0).

## Setup

```sh
go get github.com/varnish/varnish-go@v0.2.0
```

- Go 1.25+.
- Every package except `vcl` uses CGo and links `libvarnishapi` through pkg-config: install `varnish-dev` (Debian/Ubuntu) or `varnish-devel` (RHEL) matching the installed `varnish`.
- Runtime access, as for the C tools ([security.md](security.md#shared-memory-and-log-readers)): `stat` and `log` read the instance's working directory (`-n`, default `/var/lib/varnish/varnishd`); `adm.Connect` also reads the `_.secret` file there. Run as root or as a user in the group owning that directory.
- Instance name: every package takes the `varnishd -n` value. `""` means the default instance.
- With Docker, share the workdir volume with the Go container, as for any sidecar reader ([docker.md](docker.md)).

## Packages

| Package | Equivalent | Key API |
|---|---|---|
| `adm` | `varnishadm` | `adm.Connect(ctx, name)` → `*Conn`; `Ask`, typed `VCL*`, `Backend*`, `Ban*`, `Param*` methods |
| `stat` | `varnishstat` | `stat.New()...Attach()` → `*StatReader`; `Update()`, `Counter(name)`, `Stats` map |
| `log` | `varnishlog` | `log.New()...Attach()` → `*LogReader`; `Run(ctx, handler)` |
| `vtest` | `varnishtest` | `vtest.New()` → `*VarnishTestBuilder` ([testing.md](testing.md#go-test-suites-varnish-go-vtest)) |
| `varnish` | `varnishd` lifecycle | `varnish.New()...Build()` → `Varnish` with `AdmConn()`, `StatReaderBuilder()`, `LogReaderBuilder()`, `Stop()` |
| `vcl` | (none, pure Go) | `vcl.NewParser(src).Parse()` → AST, re-render |
| `version` | headers version | `version.Version()`: the headers it was **compiled** against, not the running daemon; use `conn.Version(ctx)` for that |

API docs: <https://pkg.go.dev/github.com/varnish/varnish-go>.

## Example: read counters

```go
import "github.com/varnish/varnish-go/stat"

r, err := stat.New().
	SetName("").                                   // varnishd -n; "" = default
	SetFieldIncludes("MAIN.client_req", "MAIN.cache_*", "VBE.*.happy").
	Attach()
if err != nil {
	return err
}
defer r.Close()

if _, _, err := r.Update(); err != nil { // load the counter list
	return err
}
for name, c := range r.Stats {
	fmt.Printf("%s = %d (%s, %s)\n", name, *c.Value, c.Semantics, c.SDesc)
}
hits, _ := r.Counter("MAIN.cache_hit")
```

- `Counter.Value` is a `*uint64` into shared memory: it stays current without calling `Update()` again.
- Call `Update()` periodically anyway: it returns `added, removed []string`, and backends appear and disappear with VCL loads (`VBE.<vcl>.<backend>.*`). After an `Update()`, `Counter` structs from before may be invalid.
- `Semantics` (counter, gauge, bitmap, boolean) tells you rate vs level. Which counters matter: [metrics.md](metrics.md).
- Filters are globs, same syntax as `varnishstat -f`; `SetFieldExcludes` removes.

## Example: stream log transactions with a query

```go
import vsl "github.com/varnish/varnish-go/log"

r, err := vsl.New().
	SetName("").
	SetGrouping(vsl.GroupingRequest).          // client request + its backend fetches
	SetQuery(`RespStatus >= 500 or Timestamp:Resp[2] > 1.0`).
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
- `Run` blocks until `ctx` ends (it then returns the context error) or the handler returns an error. It reconnects when the child restarts; v0.2.0 also reconnects on every VCL load (see [Pitfalls](#pitfalls)).
- The handler runs inline. Slow handlers make the reader fall behind and lose records (overrun, reported to `SetErrHandler`). Hand work off to a channel.
- `Record.Tag` constants: `vsl.TagReqURL` etc.; `vsl.TagByName("ReqURL")` from a string.

## Example: CLI commands and VCL deploy

```go
import "github.com/varnish/varnish-go/adm"

conn, err := adm.Connect(ctx, "")            // finds -T address and secret from the workdir
if err != nil {
	return err
}
defer conn.Close()

// Any CLI command, like varnishadm; error if status != 200
out, err := conn.Ask(ctx, "backend.list", "-p")

// Deploy: load, switch, then discard the old one
if err := conn.VCLLoad(ctx, "v20261126", "/etc/varnish/default.vcl", adm.VCLStateAuto); err != nil {
	return err // compile error text is in err
}
if err := conn.VCLUse(ctx, "v20261126"); err != nil {
	return err
}
vcls, _ := conn.VCLList(ctx)                  // map[name]VCLEntry{Status, State, Temperature, Busy}

// Ban, parameter
_, err = conn.Ask(ctx, "ban", "obj.http.x-url", "~", "^/api/")
p, err := conn.ParamSet(ctx, "default_ttl", "300")   // returns the new ParamInfo
```

- All methods take a `context.Context` first; its deadline applies to the socket.
- `Ask(ctx, args...)` joins arguments with spaces; use `AskRaw` to get the status code instead of an error.
- Load/use/discard and labels: [vcl-reference.md](vcl-reference.md#load-and-switch-vcl-at-runtime). Ban expressions: [invalidation.md](invalidation.md).

## adm reference

| Area | Methods |
|---|---|
| Connect | `Connect(ctx, name)`, `ConnectRaw(ctx, netip.AddrPort, secretPath)` (explicit `-T`/`-S`), `Accept(ctx, listener, secretPath)` (varnishd `-M` reverse connection) |
| Raw | `Ask`, `AskRaw`, `ReadMessage` |
| VCL | `VCLList`, `VCLDeps`, `VCLLoad(ctx, name, file, state)`, `VCLInline(ctx, name, src, state)`, `VCLUse`, `VCLDiscard(ctx, names...)`, `VCLLabel(ctx, label, vcl)`, `VCLSetState`, `VCLShow`, `VCLSymtab` |
| Backends | `BackendList` (all VCLs, with probe details), `BackendSetHealth(ctx, pattern, adm.ProbeSick / ProbeHealthy / ProbeProbe)` |
| Bans | `Ban(ctx, expr)`, `BanList` |
| Params | `ParamShow`, `ParamShowChanged`, `ParamSet`, `ParamReset` |
| Process | `Status`, `Ping`, `PID`, `Start`, `Stop`, `Banner`, `Version`, `PanicShow`, `PanicClear`, `Quit` |

`VCLState`: `adm.VCLStateAuto` (default), `VCLStateCold`, `VCLStateWarm`. Draining a backend: `conn.BackendSetHealth(ctx, "boot.app1", adm.ProbeSick)`, restore with `adm.ProbeProbe` ([backends.md](backends.md)).

## Embedding varnishd: the varnish package

For a Go program that owns the `varnishd` process (sidecar, supervisor, appliance). New in v0.2.0; `vtest` is built on it.

```go
import "github.com/varnish/varnish-go/varnish"

v, err := varnish.New().
	WorkDir("/var/lib/varnish/edge").      // -n; default /var/lib/varnish/varnishd
	HTTPListener("HTTP", ":6081").
	VclFile("/etc/varnish/default.vcl").
	Parameter("thread_pool_min", "200").
	Build()                                 // starts varnishd
if err != nil {
	return err
}
defer v.Stop()

conn := v.AdmConn()                         // ready *adm.Conn
stats, err := v.StatReaderBuilder().Attach()
```

Other builder methods: `VclString`, `Address(...)`, `HTTPSListener(name, addr, pem...)`, `UDSSocket(name, path, opts)`, `Jail`, `ReadOnlyParameter` (`-r`), `StopTimeout`, `Output(io.Writer)`, `SetEnv`/`ClearEnv`. There is no `-s` storage method in v0.2.0. For plain servers, systemd or Docker are simpler ([getting-started.md](getting-started.md), [docker.md](docker.md)).

## Static VCL analysis: the vcl package

Pure Go, no CGo, no Varnish install. Use it for linters, formatters and CI checks; it does not replace `varnishd -C` (the real compiler).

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
fmt.Print(parsed.String())                   // re-rendered, 4-space indent
ast := parsed.AST()                          // *ast.Program for custom checks
```

`parsed.RenderBuilder().SpaceIndent(2).RemoveComments(true).Render()` controls output. Limitation seen in v0.2.0: `backend default none;` is a parse error (`expected next token to be {`), although `varnishd` accepts it. The vendored analyzer under `sdk/vcl` also checks return actions per subroutine, variable read/write permissions and VMOD calls.

## The varnish-go-examples tools

<https://github.com/varnish/varnish-go-examples>: four small command-line programs, one per directory under `cmd/`. Demo quality (the README says they are not production-hardened). No `go install`; run from a clone:

```sh
git clone https://github.com/varnish/varnish-go-examples && cd varnish-go-examples
go run ./cmd/varnish-stat-tree/ -help
```

| Tool | Package | What it does | Example |
|---|---|---|---|
| `varnish-stat-tree` | `stat` | Counters as a tree split on dots (`MAIN`, `VBE.<vcl>.<backend>`, ...). `-f glob` (repeatable), `-v` adds descriptions | `go run ./cmd/varnish-stat-tree/ -f 'MAIN.cache_*' -v` |
| `varnish-log-tables` | `log` | Each request as a two-column table: client request vs response, with start time, client address and handling (hit/miss/pass/synth). `-color none\|handling\|status`, `-width` | `go run ./cmd/varnish-log-tables/ -q 'VCL_call eq "MISS"'` |
| `varnish-dot` | `log` | One Graphviz graph per request: client request → backend request → backend response → client response, headers per stage with `+`/`-`/`~` diff marks where VCL changed them, edges labelled `vcl_recv -> miss` | `go run ./cmd/varnish-dot/ -q 'ReqURL eq "/"' \| dot -Tsvg -o flow.svg` |
| `varnish-vcl-mermaid` | `adm` | Mermaid flowchart of VCL labels and the VCLs they point to (`VCLList` + `VCLDeps`), coloured by state | `go run ./cmd/varnish-vcl-mermaid/ -n myinst \| mmdc -i - -o vcl.svg` |

- Common flags: `-n` instance, `-t` attach timeout (5s), and for log tools `-q` query, `-d` start with the backlog, `-r file` read a `varnishlog -w` file.
- `varnish-dot` is a good way to explain to someone what their VCL does to headers on a real request. Feed it a captured file (`varnishlog -w dump.bin -q '...'`, then `-r dump.bin`).
- The examples pin varnish-go v0.1.2; they use `adm`, `log` and `stat` but none of the APIs added in v0.2.0 (e.g. `stat` include/exclude filters).

## Pitfalls

- `log` in v0.2.0: `LogReader.Run` reconnects on every VCL load (VSM change), not only on child restarts. With `GroupingRaw` this can crash the process (SIGSEGV); with `SetBacklog(true)` it re-delivers records already seen. Avoid `GroupingRaw` on v0.2.0 and de-duplicate by VXID when using the backlog.
- Building without the `-dev`/`-devel` package: CGo fails to find `varnishapi.pc`. The `vcl` package alone builds without it.
- Permission denied / "Could not open VSM" / no secret: wrong user or wrong `-n`. Test with `varnishstat -n <same> -1` as the same user.
- `vtest.VarnishBuilder` is the pre-v0.2.0 name; it is `VarnishTestBuilder` now. Older docs still show the old name.
- `version.Version()` reports the headers at build time. A binary built against 9.0 headers but run against 9.1 needs `conn.Version(ctx)`.
- Do not write a Prometheus or OTel exporter on top of `stat`/`log` unless `varnish-otel` cannot do the job: it already handles counters and log-derived metrics (it exports metrics and logs, not traces) ([otel.md](otel.md)).
- `go test` in the varnish-go repo runs real `varnishd` integration tests: it needs `varnishd` in `PATH`.

Further reading: <https://github.com/varnish/varnish-go>, <https://pkg.go.dev/github.com/varnish/varnish-go>, <https://github.com/varnish/varnish-go-examples>, <https://www.varnish.org/docs/reference/varnish-cli/>.

## Rarely needed

- `adm.Accept(ctx, listener, secretPath)`: accept the connection `varnishd -M host:port` opens towards you (reverse CLI), for controllers that cannot reach the `-T` port.
- `adm.Conn` TLS certificate helpers (`TLSCertList`, `TLSCertLoad`, `TLSCertCommit`, ...) are lightly tested on Varnish Cache 9; prefer `Ask(ctx, "tls.cert.load", ...)` as documented in [tls-http2.md](tls-http2.md).
- `log.Transaction` fields: `Level`, `VXID`, `ParentVXID`, `Type` (session/request/backend/raw), `Reason` (rxreq, esi, restart, pass, fetch, bgfetch, pipe), `Records`. Recoverable reader errors passed to `SetErrHandler`: overrun, abandoned, worker restarted, cursor lost, I/O.
- `stat` flags (`Integer`, `Bytes`, `Duration`, ...) give the unit for display.

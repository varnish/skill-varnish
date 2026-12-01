# Testing VCL with varnishtest (VTC)

Write and run regression tests for VCL with `varnishtest` and its `.vtc` scripts, or from Go test suites with varnish-go `vtest`.
Read this when you change VCL and want proof that it caches, rewrites or fails over as intended, when you write a CI gate for VCL, or when a `.vtc` fails and you need to know why.

## Contents
- [Why test VCL with VTC](#why-test-vcl-with-vtc)
- [Anatomy of a VTC file](#anatomy-of-a-vtc-file)
- [Running varnishtest](#running-varnishtest)
- [Assertions: expect, counters, logexpect](#assertions-expect-counters-logexpect)
- [Pattern: hit or miss](#pattern-hit-or-miss)
- [Pattern: header rewrite](#pattern-header-rewrite)
- [Pattern: backend down, custom error page](#pattern-backend-down-custom-error-page)
- [Pattern: grace while the backend fails](#pattern-grace-while-the-backend-fails)
- [Ordering events with barriers](#ordering-events-with-barriers)
- [Testing your production VCL file](#testing-your-production-vcl-file)
- [Pitfalls](#pitfalls)
- [Go test suites: varnish-go vtest](#go-test-suites-varnish-go-vtest)
- [Rarely needed](#rarely-needed)

## Why test VCL with VTC

- `varnishd -C` only proves VCL compiles. A VTC proves behaviour: which requests reach the backend, what headers it sees, what the client gets, which counters move.
- Each test starts a real `varnishd` (its own temporary workdir, random ports), a scripted fake backend and a scripted client. No network, no real origin, about one second per test.
- `varnishtest` ships with every Varnish package and the official Docker image. No local install? Run tests in the official image: [docker.md](docker.md#toolbox-no-local-install).
- Start from [`../assets/basic.vtc`](../assets/basic.vtc): miss, hit, header rewrite and counters in one commented file.

## Anatomy of a VTC file

```vtc
varnishtest "Second request for the same URL is a hit"

server s1 {
	rxreq
	expect req.url == "/a"
	txresp -hdr "Cache-Control: max-age=60" -body "hello"
} -start

varnish v1 -vcl+backend {
	sub vcl_deliver {
		set resp.http.X-Hits = obj.hits;
	}
} -start

client c1 {
	txreq -url "/a"
	rxresp
	expect resp.status == 200
	expect resp.http.X-Hits == 0

	txreq -url "/a"
	rxresp
	expect resp.body == "hello"
	expect resp.http.X-Hits == 1
} -run

varnish v1 -expect cache_hit == 1
```

| Line | Meaning |
|---|---|
| `varnishtest "…"` | Mandatory first command: test title. `vtest "…"` is accepted too. |
| `server s1 {…} -start` | Fake backend running in a thread. Each `rxreq`/`txresp` pair answers one backend fetch on one connection. Names start with `s`. |
| `varnish v1 -vcl+backend {…} -start` | Starts `varnishd` with this VCL. `-vcl+backend` prepends `vcl 4.1;` and a `backend s1 {…}` for every server **already started**. Use `-vcl` to write the backends yourself. Empty `{}` = built-in VCL only. |
| `client c1 {…} -run` | Scripted HTTP client; connects to `v1` by default. `-run` = start then wait. `-start` / `-wait` split it. |
| `varnish v1 -expect …` | Assert a `varnishstat` counter. |

<!-- shared:vtc-syntax-rules -->
Syntax rules:
- One command per line. `;` is **not** a separator (`txreq;` → `Unknown command`). Continue long lines with `\`.
- Strings: a word, `"double quoted"` (one line), or `{curly braced}` (multi-line, nests). `#` starts a comment. Errors surface only when the line runs.
- Macros: `${s1_sock}`, `${v1_sock}`, `${v1_addr}`, `${v1_port}` (exist only after `-start`; unknown macros are fatal), `${tmpdir}` (test's own scratch dir), `${testdir}` (directory of the `.vtc`), `${bad_backend}` (address that refuses connections), `-D name=val` on the command line → `${name}`.
<!-- /shared:vtc-syntax-rules -->

Common client/server commands:

| Command | Use |
|---|---|
| `txreq -url /p -req POST -hdr "N: V" -body "…"` | client sends a request (`-proto`, `-gzipbody`, `-bodylen N` also exist) |
| `rxresp` | client reads a full response (`rxresphdrs` for headers only) |
| `rxreq` | server reads a request |
| `txresp -status 503 -reason "X" -hdr "N: V" -body "…"` | server answers (`-bodylen N`, `-gzipbody`, `-nolen`) |
| `accept` | server waits for a new connection (after Varnish closed the previous one) |
| `delay 1.5` | sleep (fractions allowed), e.g. to let a TTL expire |

## Running varnishtest

```sh
varnishtest -v basic.vtc            # full transcript (headers, VCL calls, log), pass or fail
varnishtest -q -j 4 -k tests/*.vtc  # CI: quiet, 4 in parallel, continue after a failure
varnishtest -l -t 20 flaky.vtc      # keep the vtc.* dir on failure, 20 s timeout
```

| Option | Effect |
|---|---|
| `-v` | Always print the full log. Use while writing a test. |
| `-q` | Print failures only. Use in CI. |
| `-j N` | Run N tests in parallel (each gets its own ports and workdir). |
| `-k` | Keep going after a failure; report all of them. |
| `-n N` | Run each test N times (find flaky timing). |
| `-t SECS` | Per-test timeout (default 60 s). Lower it so a hung server fails fast. |
| `-l` / `-L` | Keep the temporary `vtc.*` dir if the test fails / always (in `$TMPDIR`, else `/tmp`). |
| `-D name=val` | Define a macro for the script. |
| `-p name=val` | Pass a `varnishd` parameter to every `varnish` in the test. |

Exit status: 0 when every test passed, non-zero otherwise. A failing `expect` prints `---- c1 EXPECT resp.http.X (ABC) == "XYZ" failed`, then `TEST x.vtc FAILED`. Do **not** pass `-i`: it points at a Varnish source build tree and is only for developing Varnish itself.

## Assertions: expect, counters, logexpect

- `expect A OP B` in client or server specs. `OP` is `==`, `!=`, `<`, `<=`, `>`, `>=` (numeric when both sides look like numbers) or `~` / `!~` (regex). Left side names: `req.method`, `req.url`, `req.http.NAME` (server side: what the backend received), `resp.status`, `resp.reason`, `resp.http.NAME`, `resp.body`, `resp.bodylen` (client side). An absent header is `<undef>`.
- `varnish v1 -expect NAME OP N` checks a counter (`MAIN.` optional, globs allowed). It polls for up to 5 s before failing, so it is safe right after a background event. `-expect !NAME` asserts the counter does not exist.
- Useful counters: `cache_hit`, `cache_miss` (also counts hit-for-miss), `cache_hit_grace`, `s_bgfetch`, `backend_fail`, `backend_req`, `client_req`, `n_object`. See [metrics.md](metrics.md).
- `logexpect` asserts on the shared-memory log (the same records as `varnishlog`). Start it **before** the traffic, wait for it after:

```vtc
varnishtest "logexpect: a synthetic 418 is logged"

varnish v1 -vcl {
	backend default none;
	sub vcl_recv {
		return (synth(418, "Teapot"));
	}
} -start

logexpect l1 -v v1 -g request {
	expect * *    ReqURL     "^/tea$"
	expect * =    RespStatus "^418$"
} -start

client c1 {
	txreq -url "/tea"
	rxresp
	expect resp.status == 418
	expect resp.reason == "Teapot"
} -run

logexpect l1 -wait
```

In `expect SKIP VXID TAG REGEX`: `SKIP` is how many records may be skipped (`*` = any), `VXID` is a transaction id, `*` or `=` (same as the previous match), `TAG` is a VSL tag name. `-g` and `-q` take the same grouping and [query](logging.md) syntax as `varnishlog`.

## Pattern: hit or miss

Proof of a hit: the server has a single `rxreq`. If Varnish fetched twice, the second fetch finds no server and the test fails. Add counters for a second proof. See the anatomy example above and [`../assets/basic.vtc`](../assets/basic.vtc). Hit signs on the client: `resp.http.X-Varnish` carries two numbers on a hit (`"^[0-9]+ [0-9]+$"`), one on a miss. In VCL, `obj.hits > 0` in `vcl_deliver`. For pass, hit-for-miss and other flows, [`../assets/fsm-tour.vtc`](../assets/fsm-tour.vtc) walks each path; see [vcl-fsm.md](vcl-fsm.md).

## Pattern: header rewrite

Server-side `expect` checks what the backend received; client-side `expect` checks what the client got.

```vtc
varnishtest "VCL rewrites request and response headers"

server s1 {
	rxreq
	expect req.http.X-Forwarded-Proto == "https"
	expect req.http.Cookie == <undef>
	txresp -hdr "Server: Apache" -hdr "X-Powered-By: PHP" -body "ok"
} -start

varnish v1 -vcl+backend {
	sub vcl_recv {
		set req.http.X-Forwarded-Proto = "https";
		unset req.http.Cookie;
	}
	sub vcl_deliver {
		unset resp.http.X-Powered-By;
		set resp.http.Server = "Varnish";
	}
} -start

client c1 {
	txreq -hdr "Cookie: a=b"
	rxresp
	expect resp.status == 200
	expect resp.http.Server == "Varnish"
	expect resp.http.X-Powered-By == <undef>
} -run
```

## Pattern: backend down, custom error page

`${bad_backend}` is an address nobody listens on: the fetch fails, `vcl_backend_error` runs, the client gets 503.

```vtc
varnishtest "Backend down: 503 with a custom body"

varnish v1 -vcl {
	backend default {
		.host = "${bad_backend}";
	}
	sub vcl_backend_error {
		set beresp.http.Content-Type = "text/plain";
		set beresp.body = "Sorry, try again later";
		return (deliver);
	}
} -start

client c1 {
	txreq -url "/"
	rxresp
	expect resp.status == 503
	expect resp.body == "Sorry, try again later"
} -run

varnish v1 -expect backend_fail == 1
```

To test a backend that answers with an error instead, give the server `txresp -status 500`. To test that a `synth()` from `vcl_recv` (e.g. a blocked URL) never reaches the backend, use `varnish v1 -vcl` with `backend default none;` as in the logexpect example.

## Pattern: grace while the backend fails

TTL 1 s, grace 1 h. After the TTL ends, clients get the stale copy at once and a background fetch runs. The VCL abandons failed background fetches, so the stale copy survives. Grace and keep in depth: [`../assets/grace.vtc`](../assets/grace.vtc) and [caching-policy.md](caching-policy.md).

```vtc
varnishtest "Grace: keep serving the stale object while the backend fails"

server s1 {
	rxreq
	txresp -hdr "Cache-Control: max-age=1" -body "v1"
	# background refreshes get a 500; abandon closes the connection
	rxreq
	txresp -status 500
	accept
	rxreq
	txresp -status 500
} -start

varnish v1 -vcl+backend {
	sub vcl_backend_response {
		if (beresp.status >= 500 && bereq.is_bgfetch) {
			return (abandon);
		}
		set beresp.grace = 1h;
	}
} -start

client c1 {
	txreq
	rxresp
	expect resp.body == "v1"

	# let the 1 s TTL run out
	delay 1.5

	txreq
	rxresp
	expect resp.status == 200
	expect resp.body == "v1"

	delay 0.5

	# the failed refresh did not replace the stale copy
	txreq
	rxresp
	expect resp.body == "v1"
} -run

varnish v1 -expect cache_hit_grace == 2
varnish v1 -expect s_bgfetch == 2
```

## Ordering events with barriers

<!-- shared:vtc-barriers -->
Threads (servers, clients, the top-level script) run concurrently. A barrier makes N parties wait for each other: `barrier b1 cond 2` declares it, and each party calls `barrier b1 sync`. Use one to hold a backend response until the test says so (slow backend, request coalescing, background fetch):

```vtc
varnishtest "Barrier: hold the backend until the script releases it"

barrier b1 cond 2

server s1 {
	rxreq
	barrier b1 sync
	txresp -body "late"
} -start

varnish v1 -vcl+backend {} -start

client c1 {
	txreq
	rxresp
	expect resp.body == "late"
} -start

# c1 is now waiting on the backend; release it
barrier b1 sync
client c1 -wait
```

`cond N` needs exactly N `sync` calls; one short and the test hangs until the timeout.
<!-- /shared:vtc-barriers -->

## Testing your production VCL file

Keep backends out of the logic file, then `include` the logic from the test. Included files may start with `vcl 4.1;`.

```text
varnish v1 -vcl+backend {
	include "${testdir}/../vcl/logic.vcl";
} -start
```

- `${testdir}` is the directory of the `.vtc`, so paths stay valid in CI.
- If the production file declares its own backends (hostnames that do not resolve in CI), split them into `backends.vcl` and include that only in production.
- Installed VMODs load normally: `import std;`, `import xkey;`. The official Docker image ships varnish-modules and others ([vmods.md](vmods.md)).

## Pitfalls

| Symptom | Cause / fix |
|---|---|
| `Unknown command: "txreq;"` or `Autoload libvtest_ext_txreq;.so failed` | Several commands on one line. One per line. |
| Test hangs ~60 s, then `HTTP rx timeout` / `Not true` | An extra backend fetch: the server spec has fewer `rxreq` than Varnish sends. Or a barrier with fewer `sync` calls than `cond N`. Use `-t 10` while debugging. |
| `HTTP header is incomplete` on the server | Varnish closed the backend connection (after `abandon`, an error, `Connection: close`). Add `accept` before the next `rxreq`. |
| `Undefined backend s1` / no backend found | `-vcl+backend` came before `server s1 … -start`. Start servers first. |
| `VCL compilation failed` | Read the compiler message in the `-v` log. VCL has no ternary operator, and every statement ends with `;`. |
| `logexpect` never matches | It was started after the traffic. `-start` before, `-wait` after. |
| Flaky timing (`delay` vs TTL) | Leave margin (`delay 1.5` for a 1 s TTL). Prefer barriers and `-expect` (it polls) to fixed sleeps. Check with `-n 20 -j 4`. |

## Go test suites: varnish-go vtest

[`github.com/varnish/varnish-go/vtest`](https://pkg.go.dev/github.com/varnish/varnish-go/vtest) starts a real `varnishd` from a Go test. Backends are `httptest` servers, the client is `net/http`, and assertions are plain Go. It does not call `varnishtest`.

Choose it over VTC when:
- the project is already a Go service or operator with `go test` in CI, and you want VCL tests next to its code;
- the backend logic is easier to fake in Go than in the VTC server DSL (JSON APIs, auth flows, many routes);
- you need to inspect the log programmatically (`Records()`, `TransactionChannel()`).

Stay with VTC for barrier-precise timing, `logexpect`, CLI assertions (`-cliok`), or when the team does not write Go.

Requirements: CGo, `varnishd` in `PATH`, the libvarnishapi development headers (`varnish-dev` / `varnish-devel`, found via pkg-config). Latest release v0.2.0; the builder type is `VarnishTestBuilder` (renamed from `VarnishBuilder` in v0.2.0, older docs still use the old name).

```go
package mycache_test

import (
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/varnish/varnish-go/vtest"
)

func TestHitMiss(t *testing.T) {
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "max-age=60")
		io.WriteString(w, "hello")
	}))
	defer origin.Close()

	// VclString prepends "vcl 4.1;" and the backend definitions
	v := vtest.New().
		Backend("origin", origin.URL).
		VclString(`
			sub vcl_deliver {
				if (obj.hits > 0) { set resp.http.X-Cache = "HIT"; } else { set resp.http.X-Cache = "MISS"; }
			}`).
		AssertStart(t)
	defer v.Stop()

	for i, want := range []string{"MISS", "HIT"} {
		resp, err := http.Get(v.URL + "/a")
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if got := resp.Header.Get("X-Cache"); got != want {
			t.Fatalf("request %d: want %s, got %s", i, want, got)
		}
	}
	v.Counter("MAIN.cache_hit").AssertEquals(t, 1)
	v.Counter("MAIN.cache_miss").AssertEquals(t, 1)
}
```

Builder methods: `VclString`, `VclFile` (used as-is), `Backend(name, url)`, `Parameter(name, value)` (`-p`), `HTTPListener`, `SetEnv`, `Start()` / `AssertStart(t)`. On the running instance: `URL`, `Adm("vcl.list")` (varnishadm), `Counter(name)` with `Equals`/`AtLeast`/`AssertEquals` (polls, like `-expect`), `Records()`, `Stop()`. Each instance has its own workdir and port, so `t.Parallel()` is safe. More for Go: [automation-go.md](automation-go.md).

## Rarely needed

- CLI from a test: `varnish v1 -cliok "param.set default_ttl 5"` (expects 200), `-clierr 106 "vcl.use nope"`, `-cliexpect REGEX "cmd"`, `-clijson "cmd"`.
- Expect a VCL to be rejected:

```vtc
varnishtest "Typo in a VCL variable is rejected"

varnish v1 -errvcl {Unknown property 'foo'} {
	backend default none;
	sub vcl_recv {
		set req.http.x = req.foo;
	}
}
```

- Extra `varnishd` arguments: `varnish v1 -arg "-p feature=+http2" -vcl+backend {…}`; `-p name=val` on the command line applies to every instance.
- Skip a test unless a condition holds: `feature cmd "which curl"`, `feature ipv6`, `feature user_varnish`.
- Testing a VMOD build: `varnishtest -p vmod_path=/build/dir:/usr/lib/varnish/vmods t.vtc`, or `import foo from "${vmod}";` with `-D vmod=/path/libvmod_foo.so`. See [vmods.md](vmods.md) and [extending-rust.md](extending-rust.md).
- Other top-level commands: `shell` (run a command, check output/exit), `process` (drive a CLI tool), `filewrite`, `include`, `setenv`, `haproxy`, HTTP/2 `stream` blocks, `client -proxy2` (PROXY protocol).

Further reading: [varnishtest(1)](https://www.varnish.org/docs/reference/varnishtest/), [vtc(7) full command list](https://www.varnish.org/docs/reference/vtc/), [Testing with varnishtest tutorial](https://www.varnish.org/docs/tutorials/testing-varnish-varnishtest/), [Hands-on varnishtest](https://www.varnish-software.com/developers/tutorials/hands-on-varnishtest/), [varnish-go](https://github.com/varnish/varnish-go).

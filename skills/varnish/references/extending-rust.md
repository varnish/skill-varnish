# Extending Varnish in Rust (varnish-rs)

Write VMODs (functions, objects, custom backends, body filters, counters) in Rust with the `varnish` crate, build them for Varnish Cache 9.x, and test them with varnishtest.
Read this when VCL plus existing VMODs cannot do the job, or when you build, install or debug a Rust VMOD.

## Contents
- [Write a VMOD or not](#write-a-vmod-or-not)
- [Version compatibility](#version-compatibility)
- [Build requirements](#build-requirements)
- [Minimal VMOD](#minimal-vmod)
- [Type mapping and errors](#type-mapping-and-errors)
- [Objects](#objects)
- [State and events](#state-and-events)
- [Testing with VTC](#testing-with-vtc)
- [Install and load](#install-and-load)
- [Backends and filters](#backends-and-filters)
- [Example crates](#example-crates)
- [Pitfalls](#pitfalls)
- [Rarely needed](#rarely-needed)

## Write a VMOD or not

A VMOD runs inside `varnishd` with its privileges. A bug can crash the child process and empty the cache. Use the cheapest option that works:

| Need | Use |
|---|---|
| Header logic, routing, TTLs, purges | Plain VCL ([vcl-cookbook.md](vcl-cookbook.md)) |
| Regex, cookies, query strings, rate limits, tag purge, HTTPS/dynamic backends, files from disk | A packaged VMOD ([vmods.md](vmods.md#which-vmod-for-which-job)) |
| Logic VCL cannot express (parsing, crypto, lookups in a custom data store), a custom backend or director, a body filter | Write a VMOD in Rust |

Prefer Rust to C for new VMODs. The packaged `reqwest`, `rers`, `fileserver` and `k8s_endpoint` VMODs use this crate. The `#[varnish::vmod]` macro replaces the C `.vcc` file and `vmodtool`: it generates the VMOD descriptor, the type conversions and a Markdown API document.

## Version compatibility

A VMOD is compiled against the headers of one Varnish version and only loads into that version ([vmods.md](vmods.md#how-vmods-work)). Rebuild it whenever `varnish` is upgraded.

| Varnish Cache | `varnish` crate |
|---|---|
| 9.1 | `0.8` (current: 0.8.0, Sept. 2026) |
| 9.0 | `0.8` (its changelog: "compile on both 9.0 and 9.1"), or `0.7` |
| 8.0 | `0.6` or `0.7` |
| older than 8.0 | not supported by 0.8 (build prints a warning) |

- 0.8 builds for 9.0 as well as 9.1, although the crate's README names 9.1 only: the build reads the header version through pkg-config and enables version-specific fields with `cfg` flags.
- Rust toolchain: 1.90 or newer (the crate's `rust-version`).
- Use `varnish = "0.8"` for 9.x, whatever version an older tutorial snippet shows.

## Build requirements

- Rust 1.90+, `clang`/`libclang` (bindgen generates the C bindings at build time), `pkg-config`.
- Varnish development headers found by pkg-config as `varnishapi`: package `varnish-dev` (Debian/Ubuntu) or `varnish-devel` (RHEL), from the same repository and version as the `varnishd` you deploy to.
- A working `varnishd` and `varnishtest` on the build machine to run the VTC tests.
- Headers outside pkg-config: `VARNISH_INCLUDE_PATHS=/p1:/p2 cargo build`. The version cannot be detected then, so the build assumes the latest supported version.

Check:

```sh
pkg-config --modversion varnishapi     # 9.1.0
pkg-config --variable=vmoddir varnishapi   # /usr/lib/varnish/vmods
```

## Minimal VMOD

Name the crate `vmod_<name>` and the module `<name>`. The library file is then `libvmod_<name>.so`, which is what `import <name>;` searches for in `vmod_path`.

```sh
cargo new --lib vmod_hello && cd vmod_hello
```

`Cargo.toml`:

```toml
[package]
name = "vmod_hello"
version = "0.1.0"
edition = "2021"

[dependencies]
varnish = "0.8"

[lib]
crate-type = ["cdylib"]
```

`src/lib.rs`. Every `pub fn` in the `#[varnish::vmod]` module becomes a VCL function. Doc comments become the generated `API.md`.

```rust
varnish::run_vtc_tests!("tests/*.vtc");

/// Greetings
#[varnish::vmod(docs = "API.md")]
mod hello {
    use varnish::vcl::{Ctx, LogTag, VclError};

    /// Return "Hello, <name>", or "Hello, world" without argument
    pub fn greet(name: Option<&str>) -> String {
        format!("Hello, {}", name.unwrap_or("world"))
    }

    /// Fail the VCL task if the value is empty
    pub fn require(ctx: &mut Ctx, value: &str) -> Result<(), VclError> {
        if value.is_empty() {
            return Err("hello.require: empty value".into());
        }
        ctx.log(LogTag::Debug, format!("hello.require ok: {value}"));
        Ok(())
    }
}
```

```sh
cargo build            # target/debug/libvmod_hello.so + API.md
cargo build --release  # target/release/libvmod_hello.so for production
```

The generated `API.md` documents the VCL signatures, e.g. `STRING hello.greet([STRING name])` and `VOID hello.require(STRING value)`. Do not edit it: it is rewritten on each build.

Use from VCL (`vcl_init` and object lines are in [Objects](#objects)):

```vcl-snippet
import hello;

sub vcl_recv {
    set req.http.x-greet = hello.greet(req.http.x-user);
    hello.require(req.http.authorization);
}
```

## Type mapping and errors

| Rust argument / return | VCL type |
|---|---|
| `i64` | INT |
| `f64` | REAL |
| `bool` | BOOL |
| `&str` (arg), `&str` / `String` (return) | STRING |
| `std::time::Duration` | DURATION |
| `std::time::SystemTime` | TIME |
| `&[u8]` | BLOB |
| `Option<std::net::SocketAddr>` | IP |
| `Option<Probe>`, `Option<CowProbe>` | PROBE |
| `Subroutine` | SUB |
| `()` or no return | VOID |

- `Option<T>` on an argument makes it optional in VCL (`hello.greet()` works).
- An unset header passed as STRING arrives as `""`.
- `ctx: &mut Ctx` anywhere in the arguments is injected by the macro and is not a VCL argument. It gives logging (`ctx.log(LogTag::..., msg)`), `ctx.fail(msg)`, and the HTTP objects (`ctx.http_req`, `ctx.http_bereq`, `ctx.http_beresp`, ...).
- Returning `Result<T, VclError>`, `Result<T, &'static str>` or `Result<T, String>`: `Err` is a VCL failure. The task stops, a `VCL_Error` record carries the message, and the client gets an error (503 when it happens in `vcl_recv`). For a soft failure, return a default value instead (example `vmod_error` shows the three styles).
- Raw C types (`VCL_BACKEND`, `VCL_STRING`, ...) are accepted if the function is `unsafe fn`.
- `#[restrict(client)]`, `#[restrict(backend)]`, `#[restrict(vcl_recv, vcl_hash)]` on a function: calling it from another subroutine makes `vcl.load` fail at compile time.

## Objects

Declare the struct outside the module, and its `impl` with `pub` methods inside it. A method returning `Self` (or `Result<Self, _>`) is a constructor. **The VCL constructor name is the method name**, not the struct name: `fn new` gives `hello.new(...)`, `fn counter` gives `hello.counter(...)`. Several constructors are allowed. Methods take `&self`: use atomics, `Mutex` or `DashMap` for mutation, because all worker threads share the object.

```rust
use std::sync::atomic::AtomicU64;

pub struct Counter {
    n: AtomicU64,
}

#[varnish::vmod(docs = "API.md")]
mod hello {
    use std::sync::atomic::Ordering;

    use super::Counter;

    impl Counter {
        /// VCL: new c = hello.counter(10);
        pub fn counter(start: Option<i64>) -> Self {
            Self { n: (start.unwrap_or(0).max(0) as u64).into() }
        }

        /// VCL: c.incr()
        pub fn incr(&self) -> i64 {
            self.n.fetch_add(1, Ordering::Relaxed) as i64 + 1
        }
    }
}
```

```vcl-snippet
sub vcl_init {
    new c = hello.counter(10);
}
sub vcl_deliver {
    set resp.http.x-count = c.incr();
}
```

Objects live from `vcl_init` until the VCL is discarded. A constructor argument `#[vcl_name] name: &str` receives the VCL object name (`c`) and is not a VCL argument.

## State and events

- `#[shared_per_task]` argument (PRIV_TASK): state for one client or backend task, dropped at task end. Types: `Option<&T>` (read), `&mut Option<Box<T>>` (write, starts as `None`). One type `T` for the whole VMOD. Example `vmod_timestamp`.
- `#[shared_per_vcl]` argument (PRIV_VCL): state for the whole VCL. `Option<&T>` in normal functions; `&mut Option<Box<T>>` only in the event function and constructors. Mutating it from tasks needs a thread-safe `T`.
- Event function: one `#[event] pub fn` per VMOD, with any of `ctx: &mut Ctx`, a `#[shared_per_vcl]` argument, `event: Event` (Load, Warm, Cold, Discard), and the filter registries. Returning `Err` on Load makes `vcl.load` fail with that message.

```rust
#[event]
pub fn on_event(ctx: &mut Ctx, event: Event) -> Result<(), &'static str> {
    ctx.log(LogTag::Debug, format!("hello event: {event:?}"));
    Ok(())
}
```

(`use varnish::vcl::{Ctx, Event, LogTag};` inside the module.)

## Testing with VTC

Two layers:
- Plain `#[test]` functions call the Rust functions directly (`hello::greet(None)`).
- `varnish::run_vtc_tests!("tests/*.vtc");` (top of `src/lib.rs`) generates one test per `.vtc` file, named `vtc_<file>`. Each runs `varnishtest -D vmod=<abs path to libvmod_hello.so>`, so the VTC imports the freshly built library.

`tests/test01.vtc` (it needs the built library, so it is shown as text here; VTC syntax: [testing.md](testing.md#anatomy-of-a-vtc-file)):

```text
varnishtest "vmod_hello"

server s1 {
	rxreq
	expect req.http.x-greet == "Hello, Varnish"
	txresp
} -start

varnish v1 -vcl+backend {
	import hello from "${vmod}";

	sub vcl_init {
		new c = hello.counter(10);
	}
	sub vcl_recv {
		set req.http.x-greet = hello.greet("Varnish");
		hello.require(req.http.x-greet);
	}
	sub vcl_deliver {
		set resp.http.x-count = c.incr();
	}
} -start

client c1 {
	txreq
	rxresp
	expect resp.status == 200
	expect resp.http.x-count == 11
} -run
```

Run:

```sh
cargo build && cargo test
```

- `cargo build` first. `cargo test` alone does not produce the cdylib, and VTC tests fail with `Unable to find libvmod_hello.so ... Have you built your vmod first?`.
- `VARNISHTEST_DURATION=30s cargo test` raises the per-test timeout (default 10s).
- To test the failure path, assert the `VCL_Error` record with `logexpect` ([testing.md](testing.md#assertions-expect-counters-logexpect)).
- Manual run: `varnishtest -D vmod=$PWD/target/debug/libvmod_hello.so tests/test01.vtc`.

## Install and load

```sh
cargo build --release
sudo install -m 0644 target/release/libvmod_hello.so "$(pkg-config --variable=vmoddir varnishapi)/"
sudo varnishreload   # compiles the VCL (and its imports) first; on error the running VCL stays active
```

- `import hello;` searches `vmod_path` for `libvmod_hello.so`. A file named differently (e.g. `libhello.so`) gives `Could not find VMOD hello`.
- `import hello from "/opt/vmods/libvmod_hello.so";` loads an explicit path. It is refused under `-p vcc_feature=-unsafe_path` ([security.md](security.md#inline-c-and-vmods)).
- Build on the same distribution and Varnish version as production, or in the official image with headers added ([docker.md](docker.md)). Pin your VMOD package to the exact `varnish` package version, like the packaged VMODs do ([vmods.md](vmods.md#installing-packaged-vmods)).
- Packaging template: `vmod-reqwest` in <https://github.com/varnish/pkg-varnish-cache> (Debian rules, RPM spec, PKGBUILD; build-depends on cargo, clang, pkg-config). Out-of-tree starter project: <https://github.com/varnish-rs/vmod-rs-example>.

## Backends and filters

Read the matching example crate before writing one of these. The C structures behind them are refcounted and freed when the VCL goes cold, so a VMOD object must own them (they drop with the VCL), or the event function must drop them on Cold.

**Custom backend.** Implement `VclBackend<Body>` (`get_response(&self, ctx) -> Result<Option<Body>, VclError>`, set status and headers on `ctx.http_beresp`) and `VclResponse` for the body (`read(&mut self, buf) -> Result<usize, VclError>`, optional `len()`). In the object's constructor, create `Backend::new(ctx, "type", name, impl, has_probe)`. Expose it through `pub unsafe fn backend(&self) -> VCL_BACKEND { self.backend.as_ref().vcl_ptr() }`. In VCL, `set req.backend_hint = obj.backend();`. Example `vmod_simple_backend`.

**Native backend.** `NativeBackendBuilder::new_ip(name, addr)` (plus `.probe(...)`, `.tls()`) then `.build(ctx)` creates a regular Varnish IP/UDS backend from Rust, e.g. for dynamic backends. Example `vmod_native_backend`.

**Director.** Implement `VclDirector` and wrap it in `Director` to pick a backend per request. Example `vmod_round_robin`.

**Delivery filter (VDP, client side).** Implement `DeliveryProcessor` (`name() -> &'static CStr`, `new(ctx, &mut DeliveryProcCtx) -> InitResult<Self>`, `push(&mut self, ctx, act: VdpAction, buf: &[u8]) -> PushResult`, forwarding with `ctx.push(act, bytes)`). Register it on Load:

```rust
#[event]
pub fn event(vdp: &mut DeliveryFilters, event: Event) {
    if let Event::Load = event {
        vdp.register::<Flipper>();
    }
}
```

Enable per response with `set resp.filters = "flipper";` in `vcl_deliver`. Example `vmod_vdp`.

**Fetch filter (VFP, before storage).** Implement `FetchProcessor` (`pull(&mut self, ctx, buf: &mut [u8]) -> PullResult`, reading upstream with `ctx.pull(buf)`), register with `vfp.register::<Lower>()` from a `&mut FetchFilters` event argument, and enable with `set beresp.filters = "lower";` in `vcl_backend_response`. Example `vmod_vfp`.

**Custom counters.** A `#[derive(VscMetric)] #[repr(C)]` struct of `AtomicU64` fields tagged `#[counter]` or `#[gauge]`; `Vsc::<MyStats>::new("mystats", "default")` publishes `mystats.default.<field>` to `varnishstat` and to `varnish-otel` ([metrics.md](metrics.md)). Example `vmod_counters`.

## Example crates

All in <https://github.com/varnish-rs/varnish-rs/tree/main/examples>. Each shows one feature; copy the closest one.

| Crate | Shows |
|---|---|
| `vmod_example` | Start here: functions, optional args, unit + VTC tests |
| `vmod_error` | Three error styles: default value, `ctx.fail()`, `Result` |
| `vmod_object` | Object with two constructors (`DashMap` key-value store) |
| `vmod_timestamp` | `#[shared_per_task]` |
| `vmod_event` | `#[event]`, `#[shared_per_vcl]`, failing a load |
| `vmod_counters` | Custom `varnishstat` counters |
| `vmod_restricted_callsites` | `#[restrict(...)]` |
| `vmod_subcall` | `Subroutine` argument, `ctx.call_sub()` |
| `vmod_blobutils` | BLOB arguments |
| `vmod_simple_backend` | Custom backend returning a fixed body |
| `vmod_native_backend` | `NativeBackendBuilder` with probe |
| `vmod_echo_backend` | Backend reading the request body (`Ctx::req_body`) |
| `vmod_round_robin` | Custom director |
| `vmod_vdp`, `vmod_vfp` | Delivery and fetch filters |
| `vmod_synthbuffer` | `Ctx::response_buffer()`: write a `vcl_synth` / `vcl_backend_error` body (0.8.0) |
| `stat_tree` | Standalone binary reading counters with `MetricsReader` (not a VMOD) |

## Pitfalls

- `cargo test` without `cargo build`: VTC tests cannot find the `.so`.
- Constructor named after the struct in VCL (`hello.Counter(...)`): `Symbol not found`. The VCL name is the Rust method name.
- `.so` copied under the wrong file name: `Could not find VMOD`. Keep `libvmod_<module>.so`.
- VMOD built against other headers than the running `varnishd`: the import fails at `vcl.load`. Rebuild after every Varnish upgrade.
- Header values are assumed to be UTF-8; non-UTF-8 values can panic (issue <https://github.com/varnish-rs/varnish-rs/issues/4>). A panic inside a VMOD takes down the child process: validate input and return `Err` rather than `unwrap()`.
- Blocking calls (network, disk) hold a worker thread for the whole call. Keep timeouts short, or use `reqwest` ([vmods.md](vmods.md#reqwest-https-and-dynamic-backends)).
- Generated `API.md`/`README.md` and the bindings are build outputs. Edit the doc comments.

Further reading: <https://docs.rs/varnish/latest/varnish/vcl/index.html> (the VMOD tutorial), <https://github.com/varnish-rs/varnish-rs>, <https://www.varnish.org/docs/reference/vmod/>.

## Rarely needed

- macOS: VMOD symbols resolve against the `varnishd` binary, so linking needs `-C link-arg=-Wl,-undefined,dynamic_lookup` (in `.cargo/config.toml`). Linux needs nothing.
- `varnish::MetricsReader` reads VSC counters from a separate Rust program (example `stat_tree`). For exporting metrics, use `varnish-otel` instead ([otel.md](otel.md)).
- `Acl` type (0.7.1) for ACL arguments; `Ctx::subroutine()` (0.8.0) returns the currently executing VCL subroutine.
- The `ffi` feature re-exports the raw bindings as `varnish::ffi` for what the safe API does not cover; expect `unsafe` code.
- Repository dev tooling: `just test`, `just docker-run <ver>`, `just install-varnish <ver|trunk>` (contributing to varnish-rs itself).

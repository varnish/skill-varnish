# VMOD catalog: every Enterprise VMOD in one line

The 69 VMODs of Varnish Enterprise 6.0 (60 in package `varnish-plus`, 9 in `varnish-plus-vmods-extra`), grouped by job, with license gating and a docs link (checked on 6.0.18r8). Composition recipes that combine them: [vmod-recipes.md](vmod-recipes.md) and [vmod-recipes-2.md](vmod-recipes-2.md).
Read this when choosing a VMOD for a job, when an `import` fails on Enterprise, or before reaching for regex-heavy VCL that a VMOD already does.

## Contents

- [Loading VMODs on Enterprise](#loading-vmods-on-enterprise)
- [Which VMOD for which job](#which-vmod-for-which-job)
- [How to read the tables](#how-to-read-the-tables)
- [Backends and routing](#backends-and-routing)
- [Request and response rewriting](#request-and-response-rewriting)
- [Access control, tokens, rate limits, geo](#access-control-tokens-rate-limits-geo)
- [State and data](#state-and-data)
- [Invalidation and stale content](#invalidation-and-stale-content)
- [Storage](#storage)
- [Content and edge features](#content-and-edge-features)
- [Observability and connection info](#observability-and-connection-info)
- [Rarely needed](#rarely-needed)

## Loading VMODs on Enterprise

- VMODs live in `/usr/lib/varnish-plus/vmods/` (`libvmod_<name>.so`). `import <name>;` finds them there; no path needed.
- **Two packages.** `varnish-plus` ships 60 VMODs. `varnish-plus-vmods-extra` ships 9 more: `curl`, `digest`, `geoip`, `image`, `kv`, `memcached`, `mmdb`, `ratelimit`, `sqlite3`. It installs from the same Enterprise repository (`apt-get install varnish-plus-vmods-extra` or `dnf install varnish-plus-vmods-extra`) and is not in the official Docker image. `kv` and `ratelimit` are standard license features, but they still need this package.
- **License gate.** 41 of the 60 base VMODs and all 9 extras are license features. The check runs when the VCL compiles (`vcl.load`, `varnishd -C`, startup), so a VCL that imports a VMOD missing from the license never loads. The other 19 are called ungated in this skill. Nine are not license features at all: `blob`, `cookie`, `directors`, `h2`, `proxy`, `purge`, `std`, `unix`, `vtc`. Ten are license features that the default license includes, the image's trial license too: `accept`, `bodyaccess`, `goto`, `header`, `saintmode`, `str`, `tcp`, `var`, `vsthrottle`, `xkey`. They still need a license to be loaded; `license.show` lists them as `vmod-<name>`.
- See what the loaded license grants: `varnishadm license.show` (JSON; fields `features` and `addons`). Licensing: [getting-started.md](getting-started.md).
- `cluster.vcl` imports `udo`, `kvstore`, `headerplus` and `accounting`: all four must be licensed even if your own VCL never names them ([cluster.md](cluster.md#requirements)).
- Compile-check with the production license loaded, not on a laptop without one: `varnishd -C -f /etc/varnish/default.vcl > /dev/null 2>&1 && echo OK` ([docker.md](docker.md)).

The two import errors, and what each means:

| Message from `varnishd -C` / `vcl.load` | Cause | Fix |
|---|---|---|
| `Could not load VMOD kv` / `File name: libvmod_kv.so` / `No such file or directory` | Package not installed | Install `varnish-plus-vmods-extra` (for the 9 extras) or fix `vmod_path` |
| `VMOD udo is not available with the loaded Varnish Enterprise license.` | License lacks that feature | Load a license that includes it (`varnishadm license.load`, no restart), or use an ungated alternative |

At runtime most VMODs report problems as `VCL_Error` records (the request fails with 503) and some log under their own tag (`YKEY`, `ADNS`) or as `VCL_Log` lines starting with the VMOD name (`udo:`, `Cluster:`). First look: `varnishlog -g request -q 'VCL_Error'` ([logging.md](logging.md)).

## Which VMOD for which job

Opinionated first choices; the tables below list everything.

| Job | Use | Not |
|---|---|---|
| Backends from DNS, health per address | `udo` + `activedns` ([recipe 1](vmod-recipes.md#1-dns-discovered-backend-pool-udo--activedns)) | `goto` (simpler, fewer controls), hand-written backend lists |
| Several Varnish nodes as one cache | `include "cluster.vcl"` + `nodes` ([cluster.md](cluster.md)) | VHA, unless push replication is required |
| Directors (hash, fallback, random, weights) | `udo` | `directors` for new VCL (still fine, ungated) |
| Tag-based purge | `ykey` ([recipe 3](vmod-recipes.md#3-tag-purge-endpoint-ykey-behind-an-acl)) | `xkey` (ungated, fewer features), bans on custom headers |
| Cookie filtering | `cookieplus` | `cookie`, `regsuball` on `req.http.Cookie` |
| Header edits, duplicate headers | `headerplus` | `header`, chains of `regsub` |
| URL and query normalisation | `urlplus` ([recipe 6](vmod-recipes-2.md#6-normalise-without-regex-headerplus--urlplus)) | `regsuball` chains, `std.querysort` alone |
| Token auth | `jwt` ([recipe 4](vmod-recipes.md#4-token-from-a-cookie-decides-pass-or-hash-jwt--cookieplus)) | parsing tokens with regex |
| Key-value map (redirects, allowlists) | `kv` ([recipe 5](vmod-recipes-2.md#5-redirect-map-kv--urlplus)) | `kvstore` when the extras package is available |
| Rate limiting | `vsthrottle` (per node, ungated) or `ratelimit` (per node too, unless NATS shares the accounts) ([recipe 7](vmod-recipes-2.md#7-rate-limit-with-an-allowlist-ratelimit--kv)) | home-made counters |
| Large files, video | `slicer` ([recipe 8](vmod-recipes-2.md#8-large-files-in-segments-slicer)) | `pipe`, uncached pass |
| Serve stale when the origin fails | `stale` | long grace only |
| Storage control | `mse4` ([mse4.md](mse4.md#vcl-vmod-mse4)) | `mse` (MSE3) |

## How to read the tables

- **Bold name**: first-class, the ones to reach for. The rest are fine but rarer.
- **License**: `gated` = must be a feature of the loaded license; `free` = ungated (see above): not a license feature, or one that the default license includes.
- **Pkg**: `base` = `varnish-plus`; `extra` = `varnish-plus-vmods-extra`.
- Docs links go to the VMOD's page on docs.varnish-software.com; VMODs without their own page link the index.

## Backends and routing

| VMOD | What it does / when | License | Pkg | Docs |
|---|---|---|---|---|
| **`udo`** | Universal director: hash, fallback or random, weights, backends from `activedns`/`nodes`; the base of `cluster.vcl` | gated | base | [udo](https://docs.varnish-software.com/varnish-enterprise/vmods/udo/) |
| **`activedns`** | DNS groups resolved in the background; directors that subscribe (`udo`, `nodes`) create and remove backends as DNS changes | gated | base | [activedns](https://docs.varnish-software.com/varnish-enterprise/vmods/activedns/) |
| **`nodes`** | Backend list from an INI file, re-read on change; cluster membership | gated | base | [nodes](https://docs.varnish-software.com/varnish-enterprise/vmods/nodes/) |
| **`directors`** | Same round-robin, fallback, random, hash and shard directors as Cache | free | base | [directors](https://docs.varnish-software.com/varnish-enterprise/vmods/directors/) |
| `goto` | Simple DNS-resolved dynamic backend, round-robin over the addresses ([backends.md](backends.md)) | free | base | [goto](https://docs.varnish-software.com/varnish-enterprise/vmods/goto/) |
| `leastconn` | Director that picks the backend with the fewest open connections | gated | base | [leastconn](https://docs.varnish-software.com/varnish-enterprise/vmods/leastconn/) |
| `s3` | S3-compatible backend with AWS v4 request signing | gated | base | [s3](https://docs.varnish-software.com/varnish-enterprise/vmods/s3/) |
| `probe_proxy` | Send health probes through Varnish to the real backend | gated | base | [probe_proxy](https://docs.varnish-software.com/varnish-enterprise/vmods/probe_proxy/) |
| `saintmode` | varnish-modules: mark a backend sick for one object for a while | free | base | [index](https://docs.varnish-software.com/varnish-enterprise/vmods/) |

## Request and response rewriting

| VMOD | What it does / when | License | Pkg | Docs |
|---|---|---|---|---|
| **`headerplus`** | Get, set, delete by regex, collapse duplicates, rename headers; one write-back | gated | base | [headerplus](https://docs.varnish-software.com/varnish-enterprise/vmods/headerplus/) |
| **`urlplus`** | Parse the URL; lowercase, filter, sort the query; write `req.url` once | gated | base | [urlplus](https://docs.varnish-software.com/varnish-enterprise/vmods/urlplus/) |
| **`cookieplus`** | Read, keep, delete `Cookie` and `Set-Cookie` entries; write back once | gated | base | [cookieplus](https://docs.varnish-software.com/varnish-enterprise/vmods/cookieplus/) |
| **`std`** | Standard library, with Enterprise additions over Cache 6.0 ([vcl-reference.md](vcl-reference.md)) | free | base | [std](https://docs.varnish-software.com/varnish-enterprise/vmods/std/) |
| `str` | String helpers: contains, starts/ends with, split, length | free | base | [str](https://docs.varnish-software.com/varnish-enterprise/vmods/str/) |
| `accept` | Reduce `Accept`-style headers (`Accept-Language`, `Accept-Encoding`) to a supported set before hashing | free | base | [accept](https://docs.varnish-software.com/varnish-enterprise/vmods/accept/) |
| `rewrite` | Rule sets for URL and header matching and substitution, instead of long if/else chains | gated | base | [rewrite](https://docs.varnish-software.com/varnish-enterprise/vmods/rewrite/) |
| `uri` | Parse and build RFC 3986 URIs | gated | base | [uri](https://docs.varnish-software.com/varnish-enterprise/vmods/uri/) |
| `blob` | Encode, decode, compare binary data (base64, hex, URL) | free | base | [blob](https://docs.varnish-software.com/varnish-enterprise/vmods/blob/) |
| `format` | printf-style string building, dates and lists | gated | base | [format](https://docs.varnish-software.com/varnish-enterprise/vmods/format/) |
| `xbody` | Read and rewrite request and response bodies (regex, streaming) | gated | base | [xbody](https://docs.varnish-software.com/varnish-enterprise/vmods/xbody/) |
| `header` | varnish-modules: handle repeated headers; prefer `headerplus` | free | base | [header](https://docs.varnish-software.com/varnish-enterprise/vmods/header/) |
| `cookie` | Open-source cookie parser; prefer `cookieplus` | free | base | [index](https://docs.varnish-software.com/varnish-enterprise/vmods/) |
| `bodyaccess` | Read, log and hash the request body (POST caching) | free | base | [bodyaccess](https://docs.varnish-software.com/varnish-enterprise/vmods/bodyaccess/) |

## Access control, tokens, rate limits, geo

| VMOD | What it does / when | License | Pkg | Docs |
|---|---|---|---|---|
| **`jwt`** | Parse, verify (HS, RS, ES, JWK) and create JWT/JWS tokens; read claims | gated | base | [jwt](https://docs.varnish-software.com/varnish-enterprise/vmods/jwt/) |
| **`vsthrottle`** | Token-bucket rate limit on any key, with a block period; per node | free | base | [vsthrottle](https://docs.varnish-software.com/varnish-enterprise/vmods/vsthrottle/) |
| **`ratelimit`** | Rate limits per account, local or shared between nodes over NATS | gated | extra | [ratelimit](https://docs.varnish-software.com/varnish-enterprise/vmods/ratelimit/) |
| `aclplus` | Match IPs against ACLs held in strings (from `kv`, a file, a backend reply), not compiled into the VCL | gated | base | [aclplus](https://docs.varnish-software.com/varnish-enterprise/vmods/aclplus/) |
| `crypto` | HMAC, hashes, signatures, symmetric encryption; signed URLs | gated | base | [crypto](https://docs.varnish-software.com/varnish-enterprise/vmods/crypto/) |
| `digest` | Hashes and HMAC with many algorithms, base64/hex encoding | gated | extra | [digest](https://docs.varnish-software.com/varnish-enterprise/vmods/digest/) |
| `cwt` | Verify CBOR Web Tokens | gated | base | [cwt](https://docs.varnish-software.com/varnish-enterprise/vmods/cwt/) |
| `resolver` | Forward-confirmed reverse DNS, e.g. verify a crawler claiming to be Googlebot | gated | base | [resolver](https://docs.varnish-software.com/varnish-enterprise/vmods/resolver/) |
| `datadome` | Bot and fraud checks through the DataDome service | gated | base | [datadome](https://docs.varnish-software.com/varnish-enterprise/vmods/datadome/) |
| `mmdb` | Country, city, ASN lookups from MaxMind MMDB files | gated | extra | [mmdb](https://docs.varnish-software.com/varnish-enterprise/vmods/mmdb/) |
| `asn` | Autonomous System Number of the client IP | gated | base | [asn](https://docs.varnish-software.com/varnish-enterprise/vmods/asn/) |
| `geoip` | Legacy MaxMind GeoIP lookups; prefer `mmdb` | gated | extra | [geoip](https://docs.varnish-software.com/varnish-enterprise/vmods/geoip/) |

## State and data

| VMOD | What it does / when | License | Pkg | Docs |
|---|---|---|---|---|
| **`kv`** | Key-value store with TTLs and typed values (string, int, real), filled in `vcl_init` or shared through Redis | gated | extra | [kv](https://docs.varnish-software.com/varnish-enterprise/vmods/kv/) |
| `kvstore` | Older in-memory key-value store, can load a file; what `cluster.vcl` uses. For your own maps prefer `kv` | gated | base | [kvstore](https://docs.varnish-software.com/varnish-enterprise/vmods/kvstore/) |
| `json` | Parse JSON (request body, header, backend reply) and query it | gated | base | [json](https://docs.varnish-software.com/varnish-enterprise/vmods/json/) |
| `var` | varnish-modules: request-scoped and global variables | free | base | [index](https://docs.varnish-software.com/varnish-enterprise/vmods/) |
| `sqlite3` | Query an SQLite database from VCL | gated | extra | [sqlite3](https://docs.varnish-software.com/varnish-enterprise/vmods/sqlite3/) |
| `memcached` | Memcached client | gated | extra | [index](https://docs.varnish-software.com/varnish-enterprise/vmods/) |

## Invalidation and stale content

| VMOD | What it does / when | License | Pkg | Docs |
|---|---|---|---|---|
| **`ykey`** | Tag objects (surrogate keys) at fetch time, purge or soft-purge by tag; MSE4-aware ([invalidation.md](invalidation.md)) | gated | base | [ykey](https://docs.varnish-software.com/varnish-enterprise/vmods/ykey/) |
| **`purge`** | Hard or soft purge of the current object from VCL, as in Cache | free | base | [purge](https://docs.varnish-software.com/varnish-enterprise/vmods/purge/) |
| **`stale`** | Keep and serve stale content when the backend fails (stale-if-error) ([caching-policy.md](caching-policy.md)) | gated | base | [stale](https://docs.varnish-software.com/varnish-enterprise/vmods/stale/) |
| `xkey` | varnish-modules tag purge, same API as on Cache; ungated but fewer features than `ykey` | free | base | [index](https://docs.varnish-software.com/varnish-enterprise/vmods/) |

## Storage

| VMOD | What it does / when | License | Pkg | Docs |
|---|---|---|---|---|
| **`mse4`** | Per-object category, memory-only or persisted choice, governor state; loads on any storage but does nothing without MSE4 ([mse4.md](mse4.md#vcl-vmod-mse4)) | gated | base | [mse4](https://docs.varnish-software.com/varnish-enterprise/vmods/mse4/) |
| `mse` | MSE3 control; MSE3 setups should migrate to MSE4 | gated | base | [mse](https://docs.varnish-software.com/varnish-enterprise/vmods/mse/) |

## Content and edge features

| VMOD | What it does / when | License | Pkg | Docs |
|---|---|---|---|---|
| **`slicer`** | Fetch and cache large objects as Range segments | gated | base | [slicer](https://docs.varnish-software.com/varnish-enterprise/vmods/slicer/) |
| `brotli` | Brotli compression of response bodies | gated | base | [brotli](https://docs.varnish-software.com/varnish-enterprise/vmods/brotli/) |
| `edgestash` | Mustache templates rendered at delivery: personalise cached pages (alternative to ESI) | gated | base | [edgestash](https://docs.varnish-software.com/varnish-enterprise/vmods/edgestash/) |
| `synthbackend` | Build a response in VCL and cache it as if a backend sent it | gated | base | [synthbackend](https://docs.varnish-software.com/varnish-enterprise/vmods/synthbackend/) |
| `http` | HTTP calls from VCL, synchronous or asynchronous; prefetch | gated | base | [http](https://docs.varnish-software.com/varnish-enterprise/vmods/http/) |
| `file` | Serve static files from disk as a backend; filesystem checks from VCL | gated | base | [file](https://docs.varnish-software.com/varnish-enterprise/vmods/file/) |
| `image` | Convert JPEG and PNG responses to WebP | gated | extra | [image](https://docs.varnish-software.com/varnish-enterprise/vmods/image/) |
| `paywall` | Metered-access paywall decisions | gated | base | [index](https://docs.varnish-software.com/varnish-enterprise/vmods/) |
| `utils` | Miscellaneous helper functions without their own VMOD | gated | base | [utils](https://docs.varnish-software.com/varnish-enterprise/vmods/utils/) |
| `curl` | libcurl client from VCL; prefer `http` | gated | extra | [index](https://docs.varnish-software.com/varnish-enterprise/vmods/) |

## Observability and connection info

| VMOD | What it does / when | License | Pkg | Docs |
|---|---|---|---|---|
| `accounting` | Per-tenant or per-category counters (`ACCG.*`); used by `cluster.vcl` ([metrics.md](metrics.md)) | gated | base | [accounting](https://docs.varnish-software.com/varnish-enterprise/vmods/accounting/) |
| `stat` | Expose varnishstat counters over HTTP (Prometheus or JSON) through a backend | gated | base | [stat](https://docs.varnish-software.com/varnish-enterprise/vmods/stat/) |
| `rtstatus` | Small real-time status page (HTML/JSON) | gated | base | [rtstatus](https://docs.varnish-software.com/varnish-enterprise/vmods/rtstatus/) |
| `otel` | Used by `include "otel.vcl"`; do not call it directly ([otel.md](otel.md)) | gated | base | [index](https://docs.varnish-software.com/varnish-enterprise/vmods/) |
| `tls` | Client TLS details: version, cipher, SNI, client certificate | gated | base | [tls](https://docs.varnish-software.com/varnish-enterprise/vmods/tls/) |
| `h2` | HTTP/2 connection and stream details | free | base | [h2](https://docs.varnish-software.com/varnish-enterprise/vmods/h2/) |
| `proxy` | PROXY protocol v2 TLV fields (e.g. TLS info from a load balancer) | free | base | [proxy](https://docs.varnish-software.com/varnish-enterprise/vmods/proxy/) |
| `session` | Per-session settings (idle timeout) | gated | base | [session](https://docs.varnish-software.com/varnish-enterprise/vmods/session/) |
| `tcp` | TCP details (RTT, congestion window), set the congestion algorithm | free | base | [tcp](https://docs.varnish-software.com/varnish-enterprise/vmods/tcp/) |
| `unix` | Peer credentials on Unix domain socket listeners | free | base | [unix](https://docs.varnish-software.com/varnish-enterprise/vmods/unix/) |

## Rarely needed

- `vtc`: helpers for `varnishtest` only (sleeps, workspace tricks); never in production VCL ([index](https://docs.varnish-software.com/varnish-enterprise/vmods/)). Free, base.
- `prng`: generates large synthetic bodies for benchmarks ([prng](https://docs.varnish-software.com/varnish-enterprise/vmods/prng/)). Gated, base.
- Not in either package on 6.0.18r8: `vha` (comes with the VHA add-on, [add-ons.md](add-ons.md)), `deviceatlas`, `akamai`, `aws`.
- Writing your own VMOD is out of scope for this skill; Enterprise ABI rules differ from Cache, ask Varnish Software support.

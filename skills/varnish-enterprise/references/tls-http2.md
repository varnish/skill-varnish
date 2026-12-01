# TLS, HTTP/2 and the PROXY protocol in Varnish Enterprise 6.0

Varnish Enterprise terminates client TLS in-process, speaks TLS to backends (with certificate verification on by default), and supports HTTP/2, which is off unless the `http2` feature is on (checked on 6.0.18r8).
Read this when adding an HTTPS listener, rotating certificates, enabling HTTP/2, connecting to an HTTPS origin, debugging handshake failures or `errno 71` fetch errors, or placing Varnish behind a TLS terminator or load balancer.

## Contents
- [Choose a setup](#choose-a-setup)
- [Option A: -A TLS config file](#option-a--a-tls-config-file)
- [Option B: -a ...,https and CLI-loaded certificates](#option-b--a-https-and-cli-loaded-certificates)
- [Certificate rotation](#certificate-rotation)
- [SNI behaviour](#sni-behaviour)
- [Debugging client TLS](#debugging-client-tls)
- [HTTP/2](#http2)
- [TLS in VCL](#tls-in-vcl)
- [Backend TLS](#backend-tls)
- [PROXY protocol behind a terminator](#proxy-protocol-behind-a-terminator)
- [Rarely needed](#rarely-needed)

## Choose a setup

| Situation | Use |
|---|---|
| Static set of certificates in files, managed by config management | **Option A**: `-A /etc/varnish/tls.cfg` |
| Certificates pushed at runtime (ACME client, many tenants), no restart | **Option B**: `-a :443,https` + `varnishadm tls.cert.*` |
| A load balancer or CDN already terminates TLS | keep it; send PROXY to Varnish ([below](#proxy-protocol-behind-a-terminator)) |
| HTTPS to the origin | backend `.tls = true` ([Backend TLS](#backend-tls)) |

`-A` and `-a …,https` can be combined, and `-A` certificates can be managed with `tls.cert.*` afterwards. In-process TLS replaces Hitch (`varnish-plus-addon-ssl`), which older Enterprise installs used; it needs the `tls-client` license feature (backend TLS needs `tls-backend`; both are in the trial license).

## Option A: -A TLS config file

The package ships an example at `/etc/varnish/tls.cfg` (Hitch syntax; an existing `hitch.conf` works as is, options Varnish does not implement are ignored):

```
# /etc/varnish/tls.cfg
frontend = {
    name = "https"              # listener name, shown in ReqStart
    host = "*"                  # "*" or "" = all interfaces
    port = "443"
}
pem-file = "/etc/varnish/certs/example.com.pem"   # cert, intermediates, then key, in one PEM
pem-file = "/etc/varnish/certs/example.org.pem"   # several pem-file lines: picked by SNI
tls-protos = TLSv1.2 TLSv1.3
ciphersuites = "TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256"
```

Add `-A /etc/varnish/tls.cfg` to `ExecStart` in the drop-in ([getting-started.md](getting-started.md#ports-mse4-and-parameters-the-drop-in)) and restart. Build a single-file PEM with `cat fullchain.pem privkey.pem > site.pem`, or use the block form:

```
pem-file = {
    cert = "/etc/varnish/certs/site.crt"
    private-key = "/etc/varnish/certs/site.key"
}
```

| Where | Keys |
|---|---|
| top level | `frontend`, `pem-file`, `tls-protos`, `ciphers` (TLS ≤ 1.2), `ciphersuites` (TLS 1.3), `prefer-server-ciphers`, `ecdh-curve`, `sni-nomatch-abort`, `client-verify`, `client-verify-ca`, `client-verify-crl`, `ssl-engine` |
| inside `frontend = { }` | `name`, `host`, `port`, `pem-file`, `match-global-certs`, `sni-nomatch-abort`, the cipher/proto keys, the `client-verify*` keys |

The package keeps `/etc/varnish/certs` root-only (`0700`) and the manager reads the files as root, so root-only keys work for package installs. In Docker the process runs as uid 100: the files must be readable by it ([docker.md](docker.md)).

## Option B: -a ...,https and CLI-loaded certificates

```
-a :80 -a https=:443,https
```

**A TLS listener with no certificate starts without error and fails every handshake**: curl exit code 35, and the session log shows `TLS  c No certificates loaded`. Load certificates through the CLI; changes are staged until committed:

```sh
sudo varnishadm tls.cert.load site /etc/varnish/certs/site.pem   # id, file, then options; prints the staged table
sudo varnishadm tls.cert.commit
sudo varnishadm tls.cert.list
# Frontend  State   Hostname     Certificate ID  Expiration date           OCSP stapling
# default   active  example.com  site            Dec  1 07:56:31 2027 GMT  false
```

- States: `staged`, `active`, `discard`, and `active-shadowed`/`staged-shadowed` when another certificate covers the same hostname (the last loaded one wins). `-A` certificates appear as `cert0`, `cert1`…
- Load options: `-f frontend`, `-k keyfile`, `-p protos`, `-c ciphers`, `-s ciphersuites`, `-o` (prefer server ciphers), `-d` (default), mTLS `-V require|optional|none -C ca.pem [-R crl.pem]`. `tls.cert.discard <id>`, `tls.cert.rollback`, `tls.cert.list -s` (staged only) / `-j` (JSON).
- The child must run: `tls.cert.load` before `start` fails with `Child not running`. Without any TLS listener every `tls.cert.*` answers `TLS has not been configured`.

**CLI-loaded certificates are lost on restart.** Load them at boot with a CLI command file (`-I`), keeping the listeners closed until the certificates are in:

```
# /etc/varnish/cli.cfg  (one command per line, newline-terminated)
socket.close
start
tls.cert.load site /etc/varnish/certs/site.pem
tls.cert.commit
socket.open
```

```
ExecStart=/usr/sbin/varnishd -a :80 -a https=:443,https -I /etc/varnish/cli.cfg -f /etc/varnish/default.vcl ...
```

## Certificate rotation

1. Write the renewed PEM over the same path.
2. `sudo varnishadm tls.cert.reload`: re-reads every certificate from disk (both options) and commits at once; on error nothing changes. Refused while changes are staged (commit or `tls.cert.rollback` first).
3. Check: `varnishadm tls.cert.list` (expiration column) and `openssl s_client -connect host:443 -servername example.com </dev/null | openssl x509 -noout -dates`.

Typical ACME hook: `cat fullchain.pem privkey.pem > /etc/varnish/certs/site.pem && varnishadm tls.cert.reload`. New hostname: `tls.cert.load new /path/new.pem` + `tls.cert.commit`; remove: `tls.cert.discard old` + `tls.cert.commit`.

## SNI behaviour

Observed on 6.0.18r8 with certificates for `foo.test` and `bar.test`:

| Setup | SNI matches a cert | SNI matches nothing | No SNI |
|---|---|---|---|
| `-A` file (default `sni-nomatch-abort = false`) | that cert | succeeds with the **last** `pem-file` as fallback | succeeds (fallback) |
| `-A` file with `sni-nomatch-abort = true` | that cert | rejected (docs) | — |
| `-a …,https` + `tls.cert.load` | that cert | **rejected**: `SNI lookup failed for "other.test", aborting handshake` | succeeds |

- `-a …,https` listeners abort on unknown SNI even when `-A` certificates exist. For a catch-all certificate, serve unknown names through an `-A` frontend.
- Test with the exact hostname: `curl --resolve example.com:443:127.0.0.1 https://example.com/`.
- Duplicate hostnames: the later certificate shadows the earlier one (`active-shadowed`). `-p tls_err_dup_servername=on` turns duplicates into load errors.

## Debugging client TLS

There is **no counter for client handshake failures**. They never become requests; they are only in the session's log records:

```sh
sudo varnishlog -g raw -i SessOpen,Error,TLS,SessClose          # live
sudo varnishlog -d -g raw -i Error,TLS | grep -B1 -A1 SNI        # what is in memory
```

| Records | Meaning |
|---|---|
| `TLS  c No certificates loaded` | listener has no committed certificate (staged but not committed?) |
| `Error  c SNI lookup failed for "x", aborting handshake` + `TLS … callback failed` | SNI matches no certificate on an `-a …,https` listener |
| `Error  c ssl:-1:SSL_ERROR_SSL` + `TLS  c error:…` | other handshake failure (protocol or cipher mismatch, client cert) |
| `SessClose  RX_BAD` | the session ended on the failure |

`ReqStart` shows listener and scheme for requests that did arrive: `ReqStart c 192.0.2.7 60344 https https` (client, port, listener name, scheme); plain listeners log `… a0 http`. `tls_handshake_timeout` (8 s) closes slow handshakes. More in [logging.md](logging.md) and [troubleshooting.md](troubleshooting.md).

## HTTP/2

**Off by default**: the default `feature` is `+https_scheme,+validate_client_responses,+validate_backend_requests,+vcl_req_reset,+vcl_ban`. Enable it:

```
-p feature=+http2
```

- The package unit and the Docker image already pass it. A hand-written `ExecStart` often forgets it; live: `varnishadm param.set feature +http2` (lost at restart).
- Over TLS, `h2` is negotiated by ALPN. Without the feature, clients fall back to HTTP/1.1 (`tls.alpn()` reports `http/1.1`). Cleartext works too: `Upgrade: h2c` and prior knowledge (`curl --http2-prior-knowledge`).
- Check: `curl -sI --http2 https://example.com/ | head -1` gives `HTTP/2 200`; `varnishadm param.show feature` lists `+http2`.
- Backend fetches are always HTTP/1.1. `h2.is()` (vmod `h2`) tells VCL which transport the client used.
- `MAIN.req_dropped` counts HTTP/2 streams refused because no thread was available ([metrics.md](metrics.md)).

| Parameter | Default | Note |
|---|---|---|
| `h2_max_concurrent_streams` | 100 | streams per connection |
| `h2_rapid_reset` / `_limit` / `_period` | 1 s / 100 / 60 s | resets faster than 1 s count against 100 per 60 s, then the session closes. VCL: `h2.rapid_reset_limit(50)` per session |
| `h2_initial_window_size` | 65535b | flow-control window advertised to clients |
| `h2_window_timeout` | 5 s | how long a stream may wait for window credit |
| `h2_max_header_list_size` | 0b | 0 = 150% of `http_req_size`; exceeding it closes the whole connection |

## TLS in VCL

`vmod tls` describes the client connection (in `vcl_backend_response`, the backend one). It is **licensed** (not in the trial license):

| Function | Returns |
|---|---|
| `tls.is_tls()` | BOOL |
| `tls.version()` | `TLSv1.3` |
| `tls.cipher()` | `TLS_AES_256_GCM_SHA384` |
| `tls.authority()` | SNI hostname |
| `tls.alpn()` | `h2`, `http/1.1` |
| `tls.cert_sign()`, `tls.cert_key()` | signature and key type of the served certificate |
| `tls.client_verified()`, `tls.client_cert()` | mTLS result and client certificate |
| `tls.ja3()` | JA3 fingerprint, needs `-p tls_ja3=on` |

Redirect plain HTTP to HTTPS:

```vcl
vcl 4.1;
import tls;

backend default { .host = "127.0.0.1"; .port = "8080"; }

sub vcl_recv {
    if (!tls.is_tls()) {
        return (synth(750));
    }
}

sub vcl_synth {
    if (resp.status == 750) {
        set resp.status = 301;
        set resp.http.Location = "https://" + req.http.host + req.url;
        return (deliver);
    }
}
```

If TLS ends at a load balancer instead, test `proxy.is_ssl()` (PROXY v2) or a header the load balancer always sets and overwrites. Without the `tls` VMOD in your license, `std.port(server.ip) == 443` (the TLS listener's port) is the unlicensed alternative.

## Backend TLS

```vcl
vcl 4.1;

backend origin {
    .host = "192.0.2.10";                   # IP, or a name resolving to one address
    .host_header = "origin.example.com";    # Host if missing, SNI, and the name verify_host checks
    .tls = true;                            # HTTPS; port defaults to 443
    .tls_verify_host = true;                # OFF by default: turn it on
}
```

| Attribute | Default | Meaning |
|---|---|---|
| `.tls` (alias `.ssl`) | false | use TLS. `.tls` takes `true`/`false`; the `.ssl*` aliases take `1`/`0` |
| `.tls_sni` | true | send SNI = `.host_header` if set, else `.host` |
| `.tls_verify_peer` | true | verify the chain against the process trust store |
| `.tls_verify_host` | **false** | check that the certificate names `.host_header`/`.host`. Has **no effect** when `.tls_verify_peer = false` |
| `.certificate` | none | client certificate ID for mTLS to the origin (`-z id=/path.pem` at startup, or `varnishadm backend.cert.load`). An unknown ID does not fail `vcl.load`; fetches fail until it is loaded |

Trust store: OpenSSL's system store, or the `SSL_CERT_FILE` / `SSL_CERT_DIR` environment of varnishd (systemd drop-in: `Environment=SSL_CERT_FILE=/etc/varnish/ca-bundle.pem`, a bundle that includes your private CA). There is no per-backend CA file attribute.

Failures (verified on 6.0.18r8) all end as `503 Backend fetch failed`; find them with `varnishlog -g request -q 'RespStatus == 503' -i FetchError,Error`:

| Backend log | Cause |
|---|---|
| `Error ssl:-1:SSL_ERROR_SSL` + `FetchError … fail errno 71 (Protocol error)` | **certificate verification failed** (self-signed, unknown CA, wrong name with `.tls_verify_host`), or the backend does not speak TLS |
| `FetchError HTC eof (-1)` | `.tls` missing on a backend that speaks only TLS |
| `FetchError … errno 104` | connection reset; with TLS, usually a wrong SNI (*docs*) |

`errno 71` is not only "the backend cannot do TLS": check the CA and hostname first (`openssl s_client -connect 192.0.2.10:443 -servername origin.example.com`). `.tls_verify_peer = false` is for labs only. Counters `MAIN.backend_tls_sess_new` / `MAIN.backend_tls_sess_reuse` show TLS session reuse. Directors, probes, DNS: [backends.md](backends.md).

## PROXY protocol behind a terminator

With an external terminator or load balancer in front, send PROXY v1/v2 so `client.ip` is the real client:

```
-a :80 -a localhost:8443,proxy                                          # package unit default
-a /run/varnish/proxy.sock,PROXY,user=varnish,group=haproxy,mode=660    # UDS alternative
```

- Every connection on a PROXY listener must start with a PROXY header; plain HTTP there fails.
- **Anyone who can reach the PROXY port can spoof `client.ip`**: bind it to localhost or a UDS, or firewall it ([security.md](security.md#proxy-protocol-and-clientip-trust)). The Docker image opens PROXY on `:8443` on all container interfaces.
- PROXY v2 TLVs: `import proxy;` then `proxy.is_ssl()`, `proxy.ssl_version()`, `proxy.alpn()`, `proxy.authority()` (SNI), `proxy.client_cert_cn()`, `proxy.ssl_cipher()`. Client side only; v1 carries no TLVs.


## Rarely needed

- **mTLS (client certificates)**: `tls.cert.load … -V require -C /etc/varnish/clients-ca.pem [-R crl.pem]`, or `client-verify = required` + `client-verify-ca` in `-A` (also per frontend); several CAs = one concatenated PEM; check in VCL with `tls.client_verified()`. CRLs are re-read on `tls.cert.reload`; `tls_crl_strict` (on) fails handshakes when the CRL is missing or expired. Docs: core-ssl page above (*docs-only*).
- **OCSP stapling**: `-p tls_ocsp_auto=on` (startup only), responses cached in `/var/lib/varnish-ocsp`; `tls_ocsp_refresh_ratio` (0.5), `tls_ocsp_fetch_limit`; `tls.cert.staple` loads a response by hand.
- **Per-frontend certificates in `-A`**: `pem-file` inside a `frontend` block is local to it; `match-global-certs` decides whether top-level certificates are also searched.
- **DH parameters**: not needed with ECDHE; `dhparam` in the `pem-file` block pins a group (≥ 2048 bits).
- **Other TLS parameters**: `tls_ja3` (off), `tls_cleanup_batch`, `ssl_buffer`, `backend_tls_sess_cache`; `-p experimental=+ktls_openssl` (kernel TLS, experimental, `tls.ktls_provider()` reports it).
- **Hitch** (`varnish-plus-addon-ssl`, Hitch on 443 → `-a localhost:8443,proxy` with `write-proxy-v2 = on`): legacy. Migrate by passing the `hitch.conf` to `-A`.
- **`feature +https_scheme`** (on by default): accepts absolute-form `https://` request URLs.

Further reading: <https://docs.varnish-software.com/varnish-enterprise/features/core-ssl/>, <https://docs.varnish-software.com/varnish-enterprise/features/backend-tls/>, <https://docs.varnish-software.com/varnish-enterprise/features/http2/>, <https://docs.varnish-software.com/varnish-enterprise/vmods/tls/>, <https://docs.varnish-software.com/varnish-enterprise/vmods/proxy/>.

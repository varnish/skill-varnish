# TLS, HTTP/2 and the PROXY protocol in Varnish Cache 9

Varnish Cache 9.0+ terminates TLS itself (OpenSSL), can speak TLS to backends, and supports HTTP/2. HTTP/2 is off unless you enable it.
Read this when adding an HTTPS listener, rotating certificates, enabling HTTP/2, connecting to an HTTPS origin, or placing Varnish behind a TLS terminator or load balancer.
Everything here is verified against 9.1.0.

## Contents
- [Choose a setup](#choose-a-setup)
- [Option A: -A TLS config file](#option-a--a-tls-config-file)
- [Option B: -a ...,HTTPS and runtime certificates](#option-b--a-https-and-runtime-certificates)
- [Certificate rotation](#certificate-rotation)
- [SNI behaviour](#sni-behaviour)
- [HTTP/2](#http2)
- [TLS in VCL and logs](#tls-in-vcl-and-logs)
- [Backend TLS](#backend-tls)
- [PROXY protocol behind a terminator](#proxy-protocol-behind-a-terminator)
- [Rarely needed](#rarely-needed)

## Choose a setup

| Situation | Use |
|---|---|
| Static set of certificates in files, want everything in config management | **Option A**: `-A /etc/varnish/tls.conf` |
| Certificates pushed at runtime (ACME client, many tenants), no restart | **Option B**: `-a :443,HTTPS` + `varnishadm tls.cert.*` |
| A load balancer or CDN already terminates TLS | keep it; send PROXY to Varnish ([below](#proxy-protocol-behind-a-terminator)) |
| HTTPS to the origin | backend `.ssl = 1` ([Backend TLS](#backend-tls)) |

You can use `-A` and `-a` together, for example `-a :80 -A /etc/varnish/tls.conf`. Native TLS replaces hitch/haproxy/nginx sidecars, which were only needed for TLS before 9.0. Advice that says "Varnish Cache has no TLS" is out of date.

## Option A: -A TLS config file

```
# /etc/varnish/tls.conf
frontend = {
    name = "https"              # listener name, shown in ReqStart (default tls0, tls1, ...)
    host = "*"                  # "*" or "" = all interfaces
    port = "443"
}
pem-file = "/etc/varnish/certs/example.com.pem"    # cert chain + private key in one PEM
pem-file = "/etc/varnish/certs/example.org.pem"    # several pem-file lines: picked by SNI
tls-protos = TLSv1.2 TLSv1.3
```

Add `-A /etc/varnish/tls.conf` to `ExecStart` in your drop-in ([getting-started.md](getting-started.md#change-ports-cache-size-or-parameters)), then `systemctl restart varnish`. Make a single-file PEM with `cat fullchain.pem privkey.pem > site.pem`.

File permissions: the manager process reads PEM, key and dhparam files (with root privileges when started as root, as in the packaged unit) and passes their contents to the worker. The worker never opens them. So `root:root 0600` works for packaged installs. In Docker, varnishd runs as uid 1000, so the files must be readable by that uid (or by group `varnish`, gid 1000).

Grammar (strings in double quotes; booleans `yes/no/on/off/true/false`):

| Where | Keys |
|---|---|
| top level (defaults for all frontends) | `frontend`, `pem-file`, `tls-protos`, `ciphers` (TLS ≤1.2), `ciphersuites` (TLS 1.3), `prefer-server-ciphers`, `sni-nomatch-abort`, `ecdh-curve` |
| inside `frontend = { }` | `name`, `host`, `port`, `pem-file`, `match-global-certs`, `sni-nomatch-abort`, `tls-protos`, `ciphers`, `ciphersuites`, `prefer-server-ciphers` |
| `pem-file = { }` block form | `cert`, `private-key`, `dhparam`, `ciphers`, `ciphersuites`, `name` (cert id) |

`tls-protos` tokens: `SSLv3 TLSv1.0 TLSv1.1 TLSv1.2 TLSv1.3` (use `TLSv1.2 TLSv1.3`). Errors stop startup with `-A: Parsing error in line N` or `-A: Cannot open '<file>'`.

Separate key file:

```
pem-file = {
    cert = "/etc/varnish/certs/site.crt"
    private-key = "/etc/varnish/certs/site.key"
}
```

Certificates from `-A` show up in `varnishadm tls.cert.list` and can be rotated with `tls.cert.reload` ([below](#certificate-rotation)).

## Option B: -a ...,HTTPS and runtime certificates

```
-a :80 -a https=:443,HTTPS
```

`HTTPS` and `TLS` are aliases (case-insensitive), so `-a :443,TLS` is equivalent. Each `-a` takes one protocol: `HTTP` (default), `PROXY`, or `HTTPS`.

**A listener with no certificate starts without error but fails every handshake.** curl reports `unexpected eof while reading`, exit code 35, and varnishlog shows `TLS  No certificates loaded`. Load certificates through the CLI. Changes are staged until committed:

```sh
sudo varnishadm tls.cert.load site /etc/varnish/certs/site.pem      # id, file, THEN options
sudo varnishadm tls.cert.list          # site  staged
sudo varnishadm tls.cert.commit
sudo varnishadm tls.cert.list          # default/https  site  active  example.com
```

`tls.cert.load [cert-id] <file> [-f frontend] [-k keyfile] [-p TLSv1.2,TLSv1.3] [-c ciphers] [-s ciphersuites] [-o] [-d]`

- Put positional arguments first. `tls.cert.load -d site x.pem` fails with `Unknown TLS option`.
- Without `-f`, the certificate applies to every TLS listener. `tls.cert.list` prints one line per frontend (`default` plus each listener).
- `-k` = separate key file. `-o` = prefer server cipher order. `-d` = mark as default fallback (it does not change the SNI rejection described below).
- `tls.cert.discard <id>` stages a removal (sessions in progress finish). `tls.cert.rollback` drops staged changes. `tls.cert.list -s` shows only staged entries, `-j` prints JSON.

**Runtime-loaded certificates are lost on restart.** Persist them with a CLI command file passed with `-I`. `start` must come first, because `tls.cert.load` before the worker starts fails and aborts startup:

```
# /etc/varnish/cli.cfg  (every line newline-terminated)
start
tls.cert.load site /etc/varnish/certs/site.pem
tls.cert.commit
```

```
ExecStart=/usr/sbin/varnishd -a :80 -a https=:443,HTTPS -I /etc/varnish/cli.cfg -f /etc/varnish/default.vcl ...
```

If no TLS listener exists, the `tls.cert.*` commands answer `TLS has not been configured`.

## Certificate rotation

1. Write the renewed PEM over the same path (both options).
2. `sudo varnishadm tls.cert.reload`. This re-reads every active certificate from disk with the same parameters, atomically, and commits it. On error everything is rolled back.
3. Check: `varnishadm tls.cert.list` and `openssl s_client -connect host:443 -servername example.com </dev/null | openssl x509 -noout -dates`.

`tls.cert.reload` is refused while changes are staged ("There are staged changes, please commit or rollback staged changes first"). Typical ACME hook: `cat fullchain.pem privkey.pem > /etc/varnish/certs/site.pem && varnishadm tls.cert.reload`.

New hostname (Option B): `tls.cert.load new /path/new.pem` then `tls.cert.commit`. Remove one: `tls.cert.discard old` then `tls.cert.commit`.

## SNI behaviour

Observed on 9.1.0 with certificates for `example.test` (and `other.test`):

| Setup | Client SNI matches a cert | SNI matches nothing | No SNI (IP literal) |
|---|---|---|---|
| `-A` file (default `sni-nomatch-abort = no`) | that cert | handshake succeeds with a fallback cert | succeeds |
| `-A` file with `sni-nomatch-abort = yes` | that cert | **rejected** (TLS alert `unrecognized name`) | succeeds |
| `-a ...,HTTPS` + `tls.cert.load` (with or without `-d`) | that cert | **rejected** | succeeds |

- `-a ...,HTTPS` listeners always abort on SNI mismatch. To serve a catch-all certificate for unknown hostnames, use `-A`.
- When a handshake is rejected for SNI, varnishlog shows a `TLS` record with `callback failed`. Test with the exact hostnames: `curl --resolve example.com:443:127.0.0.1 https://example.com/`.
- Duplicate hostnames across certificates: the first one wins silently. With `-p tls_err_dup_servername=on` the load fails instead.

## HTTP/2

**Off by default in 9.1.0.** The default `feature` is `none,+https_scheme,+validate_headers,+vcl_req_reset`. Enable HTTP/2:

```
-p feature=+http2
```

- The packaged systemd unit and the Docker image both pass `-p feature=+http2`. A hand-written `ExecStart` often forgets it.
- Over TLS, HTTP/2 is negotiated by ALPN (`h2`). Without the feature, clients fall back to HTTP/1.1 (curl `--http2` gets `HTTP/1.1 200`).
- Check: `curl -sI --http2 https://example.com/ | head -1` should give `HTTP/2 200`, and `varnishadm param.show feature` should list `+http2`.
- VCL sees HTTP/2 requests like any other request. `h2.is()` from `vmod h2` tells you the transport. Requests from an HTTP/2 client are fetched from the backend over HTTP/1.1.
- To mitigate an HTTP/2 advisory, remove `+http2` ([security.md](security.md#keep-up-to-date)).

First-class HTTP/2 parameters (defaults):

| Parameter | Default | Note |
|---|---|---|
| `h2_max_concurrent_streams` | 100 | streams per connection |
| `h2_rapid_reset` / `_limit` / `_period` | 1 s / 100 / 60 s | resets faster than 1 s count against a budget of 100 per 60 s, then the session closes |
| `h2_initial_window_size` | 65535 b | flow-control window advertised to clients |
| `h2_window_timeout` | 5 s | how long a stream may wait for window credit |
| `h2_max_header_list_size` | 0 b | 0 = 150% of `http_req_size`; exceeding it closes the connection (exceeding `http_req_size` only resets the stream) |

Per-session overrides from VCL: `h2.rapid_reset_limit(50)` etc., and `h2.rapid_reset_budget()`. See [parameters.md](parameters.md) for the full list.

## TLS in VCL and logs

`vmod tls` (bundled) describes the client connection. In `vcl_backend_response` it describes the backend connection instead.

| Function | Returns |
|---|---|
| `tls.is_tls()` | BOOL |
| `tls.version()` | `TLSv1.3` |
| `tls.cipher()` | `TLS_AES_256_GCM_SHA384` |
| `tls.authority()` | SNI hostname |
| `tls.alpn()` | `h2`, `http/1.1` or unset |
| `tls.cert_sign()`, `tls.cert_key()` | `SHA256`, `RSA2048` |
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

If TLS ends at a load balancer instead, test `proxy.is_ssl()` (PROXY v2) or a header that the load balancer always sets and overwrites.

Logs:
- `ReqStart` has a 4th field with the scheme: `127.0.0.1 55118 https https` (client IP, port, listener name, scheme). Filter with `varnishlog -q 'ReqStart ~ "https$"'`.
- `TLS` records client handshake information and errors. `BackendSSL` records backend TLS errors.
- Failed handshakes never become requests. Look for them with `varnishlog -g session -i TLS` (or `-g raw -i TLS`). See [logging.md](logging.md).

## Backend TLS

```vcl
vcl 4.1;

backend origin {
    .host = "192.0.2.10";              # IP, or a name resolving to one address per family
    .host_header = "origin.example.com";   # used for Host (if missing), SNI and hostname check
    .ssl = 1;                          # HTTPS; default port becomes 443
    .ssl_verify_host = 1;              # OFF by default: turn it on
    # .ssl_ca_file = "/etc/varnish/origin-ca.pem";   # private CA instead of the system store
}
```

| Attribute | Default | Meaning (1 = on) |
|---|---|---|
| `.ssl` | 0 | use TLS; `.port` defaults to 443 |
| `.ssl_sni` | 1 | send SNI = `.host_header` if set, else `.host` |
| `.ssl_verify_peer` | 1 | verify the chain against the system CA store (or `.ssl_ca_file`) |
| `.ssl_verify_host` | **0** | check that the certificate name matches `.host_header`/`.host` |
| `.ssl_ca_file` | system store | PEM bundle; must be readable at VCL load; changes on disk apply only after every VCL using the backend is discarded, or after a restart |

Verified on 9.1.0:
- A self-signed origin with default settings returns `503`. The log shows `BackendSSL  Server verification failed: self-signed certificate` and `FetchError ... errno 71 (Protocol error)`.
- With `.ssl_ca_file` set and the default `.ssl_verify_host = 0`, a wrong name is accepted. With `.ssl_verify_host = 1`, the same request returns 503.
- `.ssl_verify_peer = 0` accepts any certificate. Use it only for a lab.
- `ssl_*` attributes without `.ssl = 1` compile silently and do nothing (plain HTTP). Only `.ssl_ca_file`, or `ssl_*` next to an explicit `.ssl = 0`, is a compile error.

The upstream reference page says "0 means activated" for these attributes. That is a documentation error: 1 turns them on. Backends, probes and directors are covered in [backends.md](backends.md).

## PROXY protocol behind a terminator

When an external TLS terminator or load balancer (haproxy, hitch, a cloud LB) sits in front, send PROXY v1/v2 so `client.ip` is the real client:

```
-a :80 -a localhost:8443,PROXY                         # packaged unit default
-a /run/varnish/proxy.sock,PROXY,user=varnish,group=haproxy,mode=660   # UDS alternative
```

- Every connection on a PROXY listener must start with a PROXY header. Plain HTTP on that port fails.
- `client.ip`/`server.ip` come from the header, and ReqStart shows `<client> <port> <listener> http`.
- **Anyone who can reach the PROXY port can spoof `client.ip`.** Bind it to localhost or a UDS, or firewall it. Varnish has no allow-list for PROXY senders ([security.md](security.md#proxy-protocol-and-clientip-trust)).
- The Docker image always opens PROXY on `:8443` ([docker.md](docker.md)).
- PROXY v2 TLVs from the terminator are read with `import proxy;`: `proxy.is_ssl()`, `proxy.ssl_version()`, `proxy.alpn()`, `proxy.authority()` (SNI), `proxy.client_cert_cn()`, `proxy.ssl_cipher()`. With v1 there are no TLVs. These functions are client-side only.

Further reading: <https://www.varnish.org/docs/tutorials/tls/>, <https://github.com/varnish/varnish/blob/varnish-9.1.0/doc/sphinx/users-guide/command-line.rst>, <https://github.com/varnish/varnish/blob/varnish-9.1.0/doc/sphinx/reference/vcl-backend.rst>, <https://github.com/varnish/varnish/blob/varnish-9.1.0/vmod/vmod_tls.vcc>, <https://github.com/varnish/varnish/blob/varnish-9.1.0/vmod/vmod_h2.vcc>, <https://github.com/varnish/varnish/blob/varnish-9.1.0/vmod/vmod_proxy.vcc>.

## Rarely needed

- **TLS parameters:** `tls_handshake_timeout` (8 s; slow handshakes are closed), `tls_ja3` (off), `tls_err_dup_servername` (off), `tls_cleanup_batch` (100 SSL contexts freed per CLI poll after reloads).
- **Per-frontend certificates in `-A`:** a `pem-file` inside a `frontend` block is local to it. `match-global-certs` controls whether top-level certificates are also searched. Check the result with `tls.cert.list` and a `curl --resolve` per name before relying on it.
- **`frontend = "<string>"`** short form exists in the grammar. Prefer the block form, which is the documented one.
- **DH parameters:** `pem-file = { cert = "..." dhparam = "/etc/varnish/dh3072.pem" }`. This is only relevant for DHE ciphers on TLS ≤1.2.
- **`feature +https_scheme`** (on by default): accepts absolute-form `https://` request URLs from forward-proxy-style clients.
- **Docker:** add `-A /tls/tls.conf` (mount the directory read-only) or `-a tls=:4443,HTTPS` after the image name. The container user is uid 1000, so pick ports ≥ 1024 unless the runtime allows low ports. See [docker.md](docker.md).

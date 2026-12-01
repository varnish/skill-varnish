# Securing a Varnish Cache 9 instance

Hardening checklist for `varnishd`: who can reach the management CLI, which parameters they can change, what VCL can run, who may purge, and which client addresses to trust.
Read this when exposing Varnish to the internet, giving someone CLI or VCL access, adding PURGE/BAN, or putting a TLS terminator or load balancer in front.

## Contents
- [Threat model in one table](#threat-model-in-one-table)
- [Hardening checklist](#hardening-checklist)
- [Management CLI: -T, -S and the secret file](#management-cli--t--s-and-the-secret-file)
- [Lock dangerous parameters with -r](#lock-dangerous-parameters-with--r)
- [Inline C and VMODs](#inline-c-and-vmods)
- [Jail: privilege separation](#jail-privilege-separation)
- [Protect PURGE and BAN with an ACL](#protect-purge-and-ban-with-an-acl)
- [PROXY protocol and client.ip trust](#proxy-protocol-and-clientip-trust)
- [Hide debug and origin headers](#hide-debug-and-origin-headers)
- [Shared memory and log readers](#shared-memory-and-log-readers)
- [Keep up to date](#keep-up-to-date)
- [Rarely needed](#rarely-needed)

## Threat model in one table

| Authority | Who | Can do | Control |
|---|---|---|---|
| Command line | root / whoever writes the unit | everything | file permissions on the unit and drop-ins |
| CLI (`varnishadm`) | holders of the secret | load VCL, change params, start/stop the worker, purge with `ban` | `-T`, `-S`, `-r`, `vcc_feature` |
| VCL | VCL authors (via CLI) | arbitrary request logic; native code only via inline C or VMODs | `vcc_feature`, `vmod_path`, `-r` |
| HTTP clients | the internet | whatever your VCL permits (PURGE, BAN, debug headers) | VCL ACLs, listener binding |

The HTTP parser is hardened upstream. Most real risks are CLI access, VCL that trusts client input, and PROXY ports reachable by untrusted hosts. If every person with CLI/VCL access is equally trusted, only the HTTP-facing items apply.

## Hardening checklist

1. CLI only on localhost (the default). Never use `-S none` on a reachable `-T`.
2. `-r cc_command,vcc_feature,vmod_path,vcl_path` so CLI users cannot escalate to running arbitrary commands.
3. Inline C off (the default). Install VMODs only from trusted packages.
4. Start `varnishd` as root so the jail drops privileges (the packaged unit does this).
5. Restrict PURGE/BAN with an ACL on `client.ip`.
6. Bind PROXY listeners to localhost or a UDS. Firewall them otherwise.
7. Remove `X-Varnish`, `Via`, and origin `Server`/`X-Powered-By` headers from public responses if you need to hide them.
8. Run 9.1.0, or at least 9.0.4 (check with `varnishd -V`). Upgrade VMOD packages together with `varnish`.

## Management CLI: -T, -S and the secret file

- `-T` default: `localhost:0`. This is a random localhost port, published in shared memory so local `varnishadm` finds it. `-T none` disables TCP CLI.
- The protocol is plain text and is protected only by a challenge-response on a shared secret. For remote access use SSH (`ssh host varnishadm ...`) or a VPN, not a public `-T`.
- Without `-S`, `varnishd` writes a random 256-byte secret to `<workdir>/_.secret` (mode 0640, group `varnish`). Anyone who can read it can run CLI commands, so treat group `varnish` as admin.
- With your own secret file:

```sh
sudo dd if=/dev/urandom of=/etc/varnish/secret bs=32 count=1
sudo chown root:varnish /etc/varnish/secret && sudo chmod 0640 /etc/varnish/secret
# unit: ... -T 127.0.0.1:6082 -S /etc/varnish/secret
varnishadm -T 127.0.0.1:6082 -S /etc/varnish/secret ping
```

- The file must exist before start ("Cannot open -S file"). It is re-read at every authentication, so you can rotate it without a restart.
- `varnishadm` takes either `-n workdir` or `-T`/`-S`, not both.
- To give an operator limited access, put a wrapper script around `varnishadm` behind an SSH `ForceCommand`. Varnish has no per-command CLI permissions.
- `syslog_cli_traffic` (default `on`) logs every CLI command to syslog. Keep it on for audit.

## Lock dangerous parameters with -r

A CLI user who can change these parameters can execute arbitrary code as the Varnish user:

| Parameter | Default | Risk |
|---|---|---|
| `cc_command` | `exec $CC $CFLAGS %w -shared -o %o %s` | any program runs at the next `vcl.load` |
| `vcc_feature` | `none,+err_unref,+unsafe_path` | `+allow_inline_c` enables C in VCL; `unsafe_path` allows absolute `include`/`import ... from` paths |
| `vmod_path` | `/usr/lib/varnish/vmods` (package) | load a rogue `.so` |
| `vcl_path` | `/etc/varnish:/usr/share/varnish/vcl` | where relative VCL/include names are searched |

Make them read-only at startup (add this to the drop-in `ExecStart`; see [getting-started.md](getting-started.md#change-ports-cache-size-or-parameters)):

```
-r cc_command,vcc_feature,vmod_path,vcl_path
```

Then `param.set cc_command ...` fails with `parameter "cc_command" is protected.` (CLI status 107). `vcc_allow_inline_c`, `vcc_err_unref` and `vcc_unsafe_path` are deprecated aliases of `vcc_feature`, so lock `vcc_feature`.

**Stricter: also turn off `unsafe_path`.** With `-p vcc_feature=-unsafe_path`, VCL cannot `include` or `import` absolute paths, and `vcl.load` refuses absolute file names ("VCL filename '/etc/varnish/x.vcl' is unsafe"). That also breaks `varnishreload` with no arguments. Load files by name relative to `vcl_path`:

```sh
sudo varnishadm vcl.load v2 default.vcl    # resolved via vcl_path (/etc/varnish first)
sudo varnishreload default.vcl              # works; plain `varnishreload` fails under -unsafe_path
```

The boot `-f /etc/varnish/default.vcl` still works. Update `ExecReload` in your drop-in to `varnishreload default.vcl`.

## Inline C and VMODs

- Inline C (`C{ ... }C`) is off by default. Only `vcc_feature=+allow_inline_c` enables it. Keep it off and locked with `-r`.
- Every VMOD is native code running in the worker with its privileges. Install VMODs from the Varnish package repository or build them yourself from reviewed source. Keep `vmod_path` read-only to admins.
- With inline C off, `unsafe_path` off, and `vmod_path`/`cc_command` locked, a VCL author can only use the pre-installed VMODs.
- Packaged VMODs outside the core have had their own advisories (listed at <https://www.varnish.org/security/>). Upgrade them with `varnish` because packages are built per Varnish version. See [vmods.md](vmods.md).

## Jail: privilege separation

`-j` selects how `varnishd` drops root after binding ports. Default on Linux: `linux`.

| Jail | Effect |
|---|---|
| `linux` (default on Linux) | `unix` plus: warns if the workdir is not on tmpfs, keeps the process dumpable for core files, `transparent_hugepage=try-disable` by default |
| `unix,user=varnish,workuser=vcache[,ccgroup=<grp>]` | manager runs as `varnish`, worker as `vcache` (same primary group required); `ccgroup` adds a group for the compiler |
| `none` | no privilege drop: last resort or tests only |

- Privileges are dropped only if `varnishd` starts as root. The package unit does this.
- The Docker image runs as uid 1000 `varnish` from the start, so there is no root to drop. That is fine, but the worker and manager share one user (see [docker.md](docker.md)).
- Packages create the `varnish`, `vcache` and `varnishlog` users. By hand: `useradd -g varnish -d /nonexistent -s /bin/false vcache`.

## Protect PURGE and BAN with an ACL

Any HTTP method you turn into an invalidation must check `client.ip` against an ACL:

```vcl
vcl 4.1;
import std;

backend default { .host = "127.0.0.1"; .port = "8080"; }

acl purgers {
    "localhost";
    "192.0.2.0"/24;        # your app servers
}

sub vcl_recv {
    if (req.method == "PURGE" || req.method == "BAN") {
        if (client.ip !~ purgers) {
            return (synth(405, "Not allowed"));
        }
        if (req.method == "BAN") {
            if (std.ban("obj.http.x-url ~ " + req.url)) {
                return (synth(200, "Ban added"));
            }
            return (synth(400, std.ban_error()));
        }
        # Returning here skips the built-in Host lower-casing: redo it.
        if (req.http.host) {
            set req.http.host = req.http.host.lower();
        }
        return (purge);
    }
}
```

- `client.ip` is the TCP peer, or the address from the PROXY header (see next section). Never authorise on `X-Forwarded-For` or other request headers, because clients set them.
- The ban expression above contains client input (`req.url`). Only trusted ACL members can send it, but normalise or validate the URL anyway, because it is used as a regex. `obj.http.x-url` exists only if you copy it in `vcl_backend_response` (`set beresp.http.x-url = bereq.url;`). See [invalidation.md](invalidation.md) for the full pattern.
- For tag-based invalidation (xkey), bans versus purges, and ban-lurker-friendly expressions, see [invalidation.md](invalidation.md).

## PROXY protocol and client.ip trust

- `-a name=addr:port,PROXY` expects every connection to start with a PROXY v1/v2 header. The sender of that header chooses `client.ip` and `server.ip`.
- Varnish has **no setting for allowed PROXY senders**. Anyone who can connect to a PROXY listener can spoof `client.ip` and bypass every `client.ip ~ acl` check. Restrict access to the listener:
  - bind to localhost (`-a localhost:8443,PROXY`, as in the packaged unit);
  - or use a UDS with permissions: `-a /run/varnish/proxy.sock,PROXY,user=varnish,group=haproxy,mode=660`;
  - or firewall the port so only the load balancer can reach it.
- The Docker image listens for PROXY on `:8443` on all container interfaces. Do not publish 8443 beyond your load balancer.
- `X-Forwarded-For`: before `vcl_recv`, Varnish appends `client.ip` to any incoming value. The left-most entries are client-controlled. If your backend trusts only the last hop, do nothing. To drop client-supplied values:

```vcl-snippet
sub vcl_recv {
    set req.http.X-Forwarded-For = client.ip;   # discard client-supplied XFF
}
```

- PROXY v2 TLVs (SSL, ALPN, SNI from the terminator) are read with `vmod proxy`. Native TLS: see [tls-http2.md](tls-http2.md).

## Hide debug and origin headers

```vcl-snippet
sub vcl_deliver {
    unset resp.http.Via;
    unset resp.http.X-Varnish;
    unset resp.http.Server;         # origin server banner
    unset resp.http.X-Powered-By;
}
```

- Keep `X-Varnish` internally if you need it. An ACL-gated debug header (e.g. `if (client.ip ~ debuggers) { set resp.http.X-Cache = ...; }`) gives the same information safely. [vcl-cookbook.md](vcl-cookbook.md) has a hit/miss header recipe.
- Error pages: the built-in `vcl_synth` / `vcl_backend_error` bodies include the XID and "Varnish Cache server". Override them for public sites ([vcl-cookbook.md](vcl-cookbook.md)).

## Shared memory and log readers

- The workdir (`/var/lib/varnish/varnishd`) holds the VSM: full request and response headers, including `Cookie` and `Authorization`. It also holds `_.secret`. Anyone who can read it can read traffic and use the CLI.
- Give log shippers (`varnishncsa`, `varnish-otel`) the `varnishlog` user or group, not root. If you share the workdir with a sidecar container, you also share the secret.
- Mask sensitive headers at the export layer, not in VCL. See [logging.md](logging.md) and [otel.md](otel.md).

## Keep up to date

Source: <https://www.varnish.org/security/> (check it for advisories newer than this file).

| Advisory | Affects | Fixed in |
|---|---|---|
| VSV00020: workspace overflow in VCL string methods | up to and including 9.0.3 | 9.0.4, 9.1.0 |
| VSV00019: HTTP/2 parsing (CVE-2026-50052) | up to 9.0.2 | 9.0.3, 9.1.0 |

- Floor: **9.1.0**, or 9.0.4 on the 9.0 series. Check the running binary with `varnishd -V`. If you cannot upgrade and an HTTP/2 advisory applies, remove `-p feature=+http2` as the mitigation.
- Upgrade the extra VMOD packages and `varnish-otel` in the same transaction as `varnish`.

Further reading: <https://www.varnish.org/security/>, <https://github.com/varnish/varnish/blob/varnish-9.1.0/doc/sphinx/users-guide/run_security.rst>, <https://github.com/varnish/varnish/blob/varnish-9.1.0/doc/sphinx/reference/varnishd.rst>.

## Rarely needed

- **Reverse CLI (`-M host:port`)**: `varnishd` connects out to a management server. It uses the same secret challenge and still sends plain text.
- **HTTP/2 abuse limits** (active whenever HTTP/2 is enabled): `h2_rapid_reset` (1 s), `h2_rapid_reset_limit` (100), `h2_rapid_reset_period` (60 s), `h2_max_concurrent_streams` (100). Per session from VCL: `vmod h2` `h2.rapid_reset_limit(...)`. See [tls-http2.md](tls-http2.md#http2).
- **Built-in HTTP/1 strictness** in 9.1: conflicting duplicate `Content-Length` and `Transfer-Encoding` on HTTP/1.0 are refused. `feature +validate_headers` is on by default. Do not turn it off.
- **TLS hardening knobs**: `tls-protos`, `ciphers`, `ciphersuites` and `sni-nomatch-abort` in the `-A` file; parameter `tls_handshake_timeout` (8 s). Backend TLS verifies the certificate chain by default, but not the hostname (`.ssl_verify_host = 1` to turn on). See [tls-http2.md](tls-http2.md).
- **Docker entrypoint**: environment values are passed as single arguments, so `VARNISH_SIZE` cannot inject extra flags.

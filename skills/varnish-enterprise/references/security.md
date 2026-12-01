# Securing a Varnish Enterprise 6.0 instance

Hardening checklist for `varnishd` on Enterprise 6.0: who can reach the management CLI, which parameters they can change, what VCL can run, who may purge or ban, which client addresses to trust, and how to keep the license, keys and logs private (checked on 6.0.18r8).
Read this when exposing Varnish to the internet, giving someone CLI or VCL access, adding PURGE/BAN, putting a TLS terminator or load balancer in front, or checking whether a release is affected by an advisory.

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
- [Secrets on disk: license, keys, shared memory](#secrets-on-disk-license-keys-shared-memory)
- [Keep up to date](#keep-up-to-date)
- [Rarely needed](#rarely-needed)

## Threat model in one table

| Authority | Who | Can do | Control |
|---|---|---|---|
| Command line | root / whoever writes the unit | everything | file permissions on the unit and drop-ins |
| CLI (`varnishadm`) | holders of the secret | load VCL, change parameters, load certificates and licenses, stop the child, `ban` | `-T`, `-S`, `-r` |
| VCL | VCL authors (via CLI or files) | any request logic; native code only via inline C or VMODs | `vcc_allow_inline_c`, `vcc_unsafe_path`, `vmod_path`, `-r` |
| HTTP clients | the internet | whatever your VCL permits (PURGE, BAN, debug headers) | VCL ACLs, listener binding |

Most real risks are CLI access, VCL that trusts client input, and PROXY ports reachable by untrusted hosts. If everyone with CLI or VCL access is equally trusted, only the HTTP-facing items apply.

## Hardening checklist

1. CLI on localhost only (the package uses `-T localhost:6082 -S /etc/varnish/secret`). Never `-S none` on a reachable `-T`.
2. `-r cc_command,vcc_allow_inline_c,vcc_unsafe_path,vmod_path,vcl_path,allow_exec` so CLI users cannot escalate to running arbitrary code. The package locks only `vcc_allow_inline_c` and `allow_exec`.
3. Inline C off (default). VMODs only from Varnish Software packages.
4. Start `varnishd` as root so the jail drops privileges (the package unit does).
5. Restrict PURGE, BAN and `ykey` purges with an ACL on `client.ip`.
6. Bind PROXY listeners to localhost or a UDS; firewall them otherwise.
7. Remove `Via`, `X-Varnish` and origin banners from public responses if you need to hide them; replace the built-in error page.
8. License, TLS keys and the CLI secret readable by root only ([below](#secrets-on-disk-license-keys-shared-memory)).
9. Run at least **6.0.16r12** (current: 6.0.18r8; `varnishd -V`). Upgrade `varnish-plus-vmods-extra`, `varnish-otel` and add-ons with it.

## Management CLI: -T, -S and the secret file

- Package unit: `-T localhost:6082 -S /etc/varnish/secret`. The postinst creates the secret (`0600 root`) if missing, so `varnishadm` must run as root. Without `-T`, varnishd picks a random localhost port; without `-S` it writes a random `<workdir>/_.secret` (`0640`, group `varnish`): then anyone in group `varnish` is a CLI admin.
- The protocol is plain text, protected only by a challenge-response on the shared secret. Remote access: SSH (`ssh host sudo varnishadm …`) or a VPN, never a public `-T`.
- Rotate the secret by rewriting the file: it is read at each authentication. It must exist at startup.

```sh
sudo sh -c 'head -c 32 /dev/urandom > /etc/varnish/secret' && sudo chmod 0600 /etc/varnish/secret
sudo varnishadm ping                                          # finds -T and -S through the workdir
sudo varnishadm -T localhost:6082 -S /etc/varnish/secret ping # explicit (not together with -n)
```

- No per-command permissions exist. To give an operator limited access, wrap `varnishadm` behind an SSH `ForceCommand` or sudoers rule.
- `syslog_cli_traffic` (on) logs every CLI command to syslog. Keep it for audit.

## Lock dangerous parameters with -r

A CLI user who can change these can run arbitrary code as the Varnish user:

| Parameter | Default | Risk |
|---|---|---|
| `cc_command` | `exec gcc … -o %o %s` | any program runs at the next `vcl.load` |
| `vcc_allow_inline_c` | off | `C{ … }C` in VCL |
| `vcc_unsafe_path` | **on** | absolute paths in `include`/`import … from`, `vcl.load /abs/file.vcl` |
| `vmod_path` | `/usr/lib/varnish-plus/vmods` | load a rogue `.so` |
| `vcl_path` | `/etc/varnish:/usr/share/varnish-plus/vcl` | where relative VCL names resolve |
| `allow_exec` | off | deprecated execution of files and functions; locked by the package |

Make them read-only (drop-in `ExecStart`, [getting-started.md](getting-started.md#ports-mse4-and-parameters-the-drop-in)):

```
-r cc_command,vcc_allow_inline_c,vcc_unsafe_path,vmod_path,vcl_path,allow_exec
```

- Then `varnishadm param.set cc_command …` fails: `Command failed with error code 107` / `parameter "cc_command" is protected.`
- **Order matters**: put every `-p` before the `-r`. A `-p` on a parameter already protected by an earlier `-r` stops varnishd at startup with `parameter "…" is protected.`
- 9.x names `vcc_feature`, `cc_warnings` do not exist on 6.0: a `-r` or `-p` with them fails.

**Stricter: turn off `vcc_unsafe_path`.** With `-p vcc_unsafe_path=off` (before the `-r`), VCL cannot use absolute `include`/`import … from`, and `vcl.load` refuses absolute file names (`VCL filename '/etc/varnish/default.vcl' is unsafe.`). The boot `-f /etc/varnish/default.vcl` still works, but plain `varnishreload` fails because it passes the absolute path. Load by name relative to `vcl_path`:

```sh
sudo varnishadm vcl.load v2 default.vcl     # resolved via vcl_path (/etc/varnish first)
sudo varnishreload default.vcl              # works; plain `varnishreload` fails under vcc_unsafe_path=off
```

Then set the drop-in's `ExecReload=` to `/usr/sbin/varnishreload default.vcl`. `include "cluster.vcl";` and `include "otel.vcl";` are relative, so they keep working.

## Inline C and VMODs

- Inline C is off unless `vcc_allow_inline_c` is on. Keep it off and locked.
- Every VMOD is native code in the worker. Install VMODs from the Varnish Software repositories or build them from reviewed source; keep `vmod_path` read-only to admins.
- Licensed VMODs are a feature gate, not a security boundary: the license decides what compiles, not who may load it.
- With inline C off, `vcc_unsafe_path` off, and `vmod_path`/`cc_command` locked, a VCL author can only use the installed VMODs.
- `vcc_err_unref` (off) only affects strictness (unused objects compile silently); turn it on if you want 9.x-style errors, it is not a security setting.

## Jail: privilege separation

`-j` selects how `varnishd` drops root after binding ports.

| Jail | Effect |
|---|---|
| `linux` (default when started as root on Linux) | `unix` plus Linux extras (logs an Info line when the workdir is not on tmpfs) |
| `unix[,user=varnish,workuser=vcache,ccgroup=<grp>]` | manager runs as `varnish`, worker as `vcache` |
| `none` | no privilege drop: tests only |

- With the package layout: manager process user `varnish`, child `vcache`; startup log `Platform: …,-jlinux,…`.
- Privileges are dropped only when started as root. The Docker image runs as uid 100 from the start (`-jnone`): manager and worker share one unprivileged user ([docker.md](docker.md)).
- The package creates `varnish`, `vcache` and `varnishlog` (group `varnish`).

## Protect PURGE and BAN with an ACL

Any method that invalidates must check `client.ip` against an ACL:

```vcl
vcl 4.1;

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
            ban("obj.http.x-url ~ " + req.url);
            return (synth(200, "Ban added"));
        }
        return (purge);
    }
}

sub vcl_backend_response {
    set beresp.http.x-url = bereq.url;      # for lurker-friendly bans
}

sub vcl_deliver {
    unset resp.http.x-url;
}
```

- `ban()` is a built-in statement on 6.0 (`std.ban()` does not exist). It is gated by `feature +vcl_ban` (on by default); with `-vcl_ban` the request fails with `VCL_Error ban(): Feature flag vcl_ban is off` and a 503. Turn it off to forbid bans from VCL entirely.
- The ban expression contains client input used as a regex: only ACL members can send it, but validate it anyway. A bare unresolvable hostname in an ACL fails the VCL compile on 6.0; wrap it in parentheses to ignore it.
- `ykey` tag purges need the same ACL. Patterns: [invalidation.md](invalidation.md). In a cluster, invalidate on every node ([cluster.md](cluster.md)).

Prove the ACL refuses outsiders (here the ACL excludes the test client, so PURGE must be refused and the object must survive):

```vtc
varnishtest "PURGE from outside the ACL is refused and purges nothing"

server s1 {
	rxreq
	txresp -hdr "Cache-Control: max-age=60" -body "v1"
} -start

varnish v1 -vcl+backend {
	acl purgers {
		"192.0.2.0"/24;
	}
	sub vcl_recv {
		if (req.method == "PURGE") {
			if (client.ip !~ purgers) {
				return (synth(405, "Not allowed"));
			}
			return (purge);
		}
	}
} -start

client c1 {
	txreq -url /a
	rxresp
	txreq -req PURGE -url /a
	rxresp
	expect resp.status == 405
	txreq -url /a
	rxresp
	expect resp.body == "v1"
} -run

varnish v1 -expect cache_hit == 1
varnish v1 -expect n_purges == 0
```

## PROXY protocol and client.ip trust

- `-a addr:port,PROXY` expects every connection to start with a PROXY v1/v2 header, whose sender chooses `client.ip` and `server.ip`.
- There is **no allow-list for PROXY senders**. Anyone who can connect to a PROXY listener can spoof `client.ip` and pass every `client.ip ~ acl` check. Restrict the listener:
  - localhost (`-a localhost:8443,proxy`, as in the package unit);
  - a UDS with permissions: `-a /run/varnish/proxy.sock,PROXY,user=varnish,group=haproxy,mode=660`;
  - or a firewall rule that admits only the load balancer.
- The Docker image listens for PROXY on `:8443` on all container interfaces: do not publish it beyond your load balancer.
- Never authorise on `X-Forwarded-For`. Before `vcl_recv`, Varnish appends `client.ip` to any incoming value (verified: client sends `1.2.3.4`, backend receives `1.2.3.4, 127.0.0.1`), so the left-most entries are client-controlled. To drop client-supplied values:

```vcl-snippet
sub vcl_recv {
    set req.http.X-Forwarded-For = client.ip;   # discard client-supplied XFF
}
```

- PROXY v2 TLVs (TLS version, SNI, client cert CN) are read with `vmod proxy`; native TLS: [tls-http2.md](tls-http2.md).

## Hide debug and origin headers

```vcl-snippet
sub vcl_deliver {
    unset resp.http.Via;
    unset resp.http.X-Varnish;
    unset resp.http.Server;         # origin server banner
    unset resp.http.X-Powered-By;
}
```

- Keep `X-Varnish` internally if you need it; an ACL-gated debug header (`if (client.ip ~ debuggers) { … }`) is safer than leaving it public. Debug headers such as `X-Cluster-Trace` ([cluster.md](cluster.md)) should only be honoured from trusted addresses.
- The built-in `vcl_synth` page prints the XID and "Varnish cache server". Override `vcl_synth` and `vcl_backend_error` for public sites ([vcl-cookbook.md](vcl-cookbook.md)).

## Secrets on disk: license, keys, shared memory

| File | Recommended | Notes |
|---|---|---|
| `/etc/varnish/varnish-enterprise.lic` | `root:root 0600` | Read as root at startup and on `license.load`. It is a credential for your account: never bake it into images or commit it; mount it from a secret store |
| `/etc/varnish/certs/*.pem` (client TLS keys) | `root:root 0600`, dir `0700` | Package default. The manager reads them as root |
| `/etc/varnish/secret` | `root:root 0600` | CLI secret |
| Backend mTLS certs (`-z`, `backend.cert.load`) | `root:root 0600` | |
| Workdir `/var/lib/varnish/<host>/` | group `varnish` | Holds the shared-memory log: full request and response headers, including `Cookie` and `Authorization` |

### Shared memory and log readers

- Log shippers (`varnishncsa`, `varnish-otel`, `varnishlog-json`) need group `varnish` (user `varnishlog`), not root. Sharing the workdir with a sidecar also shares `_.secret` if you use the default secret.
- `varnishgather` archives include all VCL under `/etc/varnish`: review VCL for embedded tokens (cluster token, API keys) before uploading one ([varnishgather.md](varnishgather.md)).
- Mask sensitive headers at the export layer, not in VCL ([logging.md](logging.md), [otel.md](otel.md)).

## Keep up to date

Advisories: <https://docs.varnish-software.com/security/> (check for entries newer than this file). Enterprise releases: <https://docs.varnish-software.com/varnish-enterprise/changelog/>.

| Advisory | Affects Enterprise | Fixed in |
|---|---|---|
| VSV00018: HTTP/1 absolute URL parsing (CVE-2026-34475) | up to 6.0.16r11 | 6.0.16r12 |
| VEV00003: denial of service in shared VCL deployments (CVE-2026-40395) | 6.0.9r5 – 6.0.16r11 | 6.0.16r12 |
| VEV00002: workspace overflow in HTTP/2 sessions (CVE-2026-40394) | 6.0.14r1 – 6.0.16r10 | 6.0.16r11 |
| VSV00019: HTTP/2 parsing (CVE-2026-50052) | main bug before 6.0.16r4 | 6.0.16r4 |
| VSV00017: HTTP/2 "Made You Reset" (CVE-2025-8671) | up to 6.0.14r4 | 6.0.14r5 |
| VSV00016: HTTP/1 request smuggling (CVE-2025-47905) | up to 6.0.13r13 | 6.0.13r14 |
| VEV00001: MSE4 range requests (CVE-2025-30347) | 6.0.13r2 – 6.0.13r12 | 6.0.13r13 |
| VSV00015: HTTP/1 client-side desync (CVE-2025-30346) | up to 6.0.13r9 | 6.0.13r10 |

- Not affected: VSV00020 (Cache string-method workspace overflow) and CVE-2026-40396 (Cache 9.0 HTTP/1 lingering sessions). Do not apply Cache-only advice to Enterprise.
- Floor: **6.0.16r12**. Check the running binary with `varnishd -V`. If an HTTP/2 advisory applies and you cannot upgrade, remove `+http2` from `feature` as the mitigation.
- Upgrade `varnish-plus` with its companion packages in one transaction (`varnish-plus-vmods-extra`, `varnish-otel`, add-ons).

## Rarely needed

- **Reverse CLI (`-M host:port`)**: varnishd connects out to a management server; same secret challenge, still plain text.
- **HTTP/2 abuse limits** (active with `+http2`): `h2_rapid_reset` (1 s), `h2_rapid_reset_limit` (100), `h2_rapid_reset_period` (60 s), `h2_max_concurrent_streams` (100); per session from VCL with `vmod h2` ([tls-http2.md](tls-http2.md#http2)).
- **Header validation**: `feature` bits `+validate_client_responses` and `+validate_backend_requests` are on by default; leave them on.
- **TLS hardening**: `tls-protos`, `ciphers`, `ciphersuites`, `sni-nomatch-abort` in the `-A` file, `tls_handshake_timeout` (8 s). Backend TLS verifies the chain by default but not the hostname: set `.tls_verify_host = true` ([tls-http2.md](tls-http2.md#backend-tls)).
- **WAF** (`varnish-plus-waf`, ModSecurity rules): see [add-ons.md](add-ons.md).
- **Bot and abuse control**: `vsthrottle` rate limits (in the trial license), `ratelimit` in `varnish-plus-vmods-extra` ([vmod-catalog.md](vmod-catalog.md)).
- **Docker entrypoint**: environment values are passed as single arguments, so `VARNISH_SIZE` cannot inject flags.

Further reading: <https://docs.varnish-software.com/security/>, <https://docs.varnish-software.com/varnish-enterprise/features/core-ssl/>.

# Getting started with Varnish Enterprise 6.0

Install Varnish Enterprise 6.0 from packages, load the license, switch storage to MSE4, point it at a backend, reload VCL and confirm it is caching (checked on 6.0.18r8 packages for Debian trixie and EL9).
Read this when someone has no Varnish Enterprise yet, has just installed it, asks "where do I start?", or has a fresh install that does not answer.

## Contents
- [What Varnish Enterprise is](#what-varnish-enterprise-is)
- [Install from the public repository](#install-from-the-public-repository)
- [Load the license](#load-the-license)
- [Files, users and the systemd unit](#files-users-and-the-systemd-unit)
- [Ports, MSE4 and parameters: the drop-in](#ports-mse4-and-parameters-the-drop-in)
- [First VCL](#first-vcl)
- [Reload VCL without losing the cache](#reload-vcl-without-losing-the-cache)
- [Sanity checks](#sanity-checks)
- [Next steps](#next-steps)
- [Rarely needed](#rarely-needed)

## What Varnish Enterprise is

- Varnish Cache 6.0 plus what Varnish Software adds: the MSE4 storage engine and its memory governor, in-process TLS, about 60 VMODs in the base package (`udo`, `ykey`, `headerplus`, `nodes`…, 9 more in `varnish-plus-vmods-extra`), `cluster.vcl` for several nodes, `varnish-otel` with traces. Same `varnishd`, same VCL 4.1, same tools.
- It is the **6.0** state machine: no 7.x/9.x hook subs, different defaults and names. Read [vcl-fsm.md](vcl-fsm.md) before porting Cache VCL.
- **A license gates it.** Without one the process starts but never opens its client ports; with a license that lacks a feature, that VMOD or storage is refused ([architecture.md](architecture.md#license-gating)).

## Install from the public repository

Packages come from packagecloud. The **public** repository `varnishplus/60-enterprise` needs no token and is the recommended path; its packages need a license file on the server ([next section](#load-the-license)).

Debian / Ubuntu:

```sh
curl -s https://packagecloud.io/install/repositories/varnishplus/60-enterprise/script.deb.sh | sudo bash
sudo apt-get install varnish-plus
```

RHEL / Alma / Rocky (EPEL provides dependencies):

```sh
curl -s https://packagecloud.io/install/repositories/varnishplus/60-enterprise/script.rpm.sh | sudo bash
sudo dnf install epel-release
sudo dnf install varnish-plus
```

- The script writes `/etc/apt/sources.list.d/varnishplus_60-enterprise.list` (or a `.repo` file) with a signing key. Manual steps: <https://packages.varnish-software.com/varnishplus/60-enterprise/install>.
- Check the version: `varnishd -V` prints `varnishd (varnish-plus-6.0.18r8 revision …)`. Quote it in any support request.
- Supported distributions: <https://docs.varnish-software.com/packages/>. x86_64 and arm64.
- Accounts that already use a packagecloud token install from the token-enabled `varnishplus/60` repository instead; those packages need no license file ([docs](https://docs.varnish-software.com/varnish-enterprise/installation/); apt errors: [troubleshooting docs](https://docs.varnish-software.com/varnish-enterprise/troubleshooting/)).

**Extra VMODs.** `kv`, `ratelimit` and the other VMODs with third-party library dependencies are not in `varnish-plus`. Install them when your VCL imports them, from the same repository:

```sh
sudo apt-get install varnish-plus-vmods-extra     # or: sudo dnf install varnish-plus-vmods-extra (EL9: enable CRB first)
```

Upgrade `varnish-plus`, `varnish-plus-vmods-extra` and `varnish-otel` together.

**Docker**: `varnish/varnish-enterprise:6.0.18r8`. It ships a trial license that refuses MSE4 and most VMODs, so mount yours. See [docker.md](docker.md); the rest of this page is about package installs.

## Load the license

The package installs a **trial license** at `/etc/varnish/varnish-enterprise.lic` (`varnishadm license.show` shows `"company": "trial"`). It opens the listeners and allows TLS and a few VMODs (`header`, `var`, `str`, `xkey`, `vsthrottle`…), but not MSE4, `udo`, `ykey`, `headerplus`, `nodes`, `cluster.vcl` and most of what you bought Enterprise for. Replace it with yours:

```sh
sudo install -m 0600 -o root -g root mycompany.lic /etc/varnish/varnish-enterprise.lic
sudo varnishadm license.load -t /etc/varnish/varnish-enterprise.lic   # test: prints the status, applies nothing
sudo varnishadm license.load /etc/varnish/varnish-enterprise.lic      # load it, no restart
sudo varnishadm license.status          # {"status": "valid", "enforce": true}
sudo varnishadm license.show            # company, features, add-ons, expiration
sudo varnishstat -1 -f LICENSE.expiry   # seconds left; 0 = no expiry date, or no license loaded
```

- `root:root 0600` works: varnishd reads the file as root at startup and on `license.load`. The file is a credential for your account; keep it out of world-readable places and images.
- Other ways to point at the file: `VARNISH_LICENSE=/path` in the environment, or `-L /path` on the command line. An explicit path that cannot be read is **fatal at startup**; a missing file at the default path is not (silent closed ports).
- The file is a dpkg conffile: on upgrades, keep your installed version when prompted.
- Watch expiry: alert on `LICENSE.expiry` ([metrics.md](metrics.md)); `license_early_warn` (30 days) adds a daily log warning.
- Licensed VMODs are checked at **VCL compile time**: `VMOD udo is not available with the loaded Varnish Enterprise license.` Compile-check new VCL on a host with the production license ([vcl-reference.md](vcl-reference.md#validate-vcl)).

Docs: <https://docs.varnish-software.com/varnish-enterprise/installation/license-management/>.

## Files, users and the systemd unit

| Path | What |
|---|---|
| `/etc/varnish/default.vcl` | VCL loaded at boot (`-f`); a `vcl 4.0` template with `backend default` at `127.0.0.1:8080` |
| `/etc/varnish/varnish-enterprise.lic` | License (auto-discovered) |
| `/etc/varnish/secret` | CLI secret (`-S`), created at install, root-only (`0600`) |
| `/etc/varnish/tls.cfg`, `/etc/varnish/certs/` | Example TLS config and certificate dir (root-only); see [tls-http2.md](tls-http2.md) |
| `/usr/sbin/varnishd`, `/usr/sbin/varnishreload` | Daemon and the reload script |
| `/usr/lib/varnish-plus/vmods/` | VMODs (`vmod_path`) |
| `/usr/share/varnish-plus/vcl/` | Shipped VCL found by `include` without a path (`cluster.vcl`, `otel.vcl`…) |
| `/var/lib/varnish/<hostname>/` | Default working dir (`-n`): shared memory, compiled VCL |
| `/usr/lib/systemd/system/varnish.service` | The unit (same file on Debian and EL). Do not edit it; use a drop-in |
| `varnishncsa.service`, `varnishlog-errors.service` | Optional: access log, and a log of every 5xx transaction to `/var/log/varnish/varnishlog-errors.log` |

Users: `varnish` (manager), `vcache` (worker), `varnishlog` (log readers), all in group `varnish`. `gcc` is a dependency because VCL is compiled to C at load time: do not remove it.

The shipped `varnish.service` runs (abridged; it also sets `LimitNOFILE=131072`, `LimitMEMLOCK=100M`, `TimeoutStartSec=720`, `Type=forking`):

```
ExecStart=/usr/sbin/varnishd -a :6081 -a localhost:8443,proxy -T localhost:6082 \
    -S /etc/varnish/secret -p feature=+http2 -r vcc_allow_inline_c -r allow_exec \
    -f /etc/varnish/default.vcl -s malloc,256m
ExecReload=/usr/sbin/varnishreload
```

- Listens on **6081**, not 80, plus a localhost PROXY port for a TLS terminator.
- **Storage is `malloc,256m`**: no MSE4, no memory governor. Change it ([next section](#ports-mse4-and-parameters-the-drop-in)).
- CLI on `localhost:6082` with `/etc/varnish/secret`: run `varnishadm` as root (it finds `-T`/`-S` through the shared memory).
- HTTP/2 on; inline C and `allow_exec` locked with `-r` ([security.md](security.md)).

## Ports, MSE4 and parameters: the drop-in

Override `ExecStart` in a drop-in: clear it first, then give the full line.

```sh
sudo systemctl edit varnish
```

```ini
[Service]
ExecStart=
ExecStart=/usr/sbin/varnishd -a :80 -a localhost:8443,proxy -T localhost:6082 \
    -S /etc/varnish/secret -p feature=+http2 -p memory_target=6g \
    -r vcc_allow_inline_c -r allow_exec \
    -f /etc/varnish/default.vcl -s mse4
```

```sh
sudo systemctl restart varnish      # -a, -s and startup parameters need a restart (memory-only cache is emptied)
sudo varnishadm storage.list        # storage.s0 = mse4, storage.Transient = mse4_transient
sudo varnishstat -1 -f GOV.g_mem_target   # the memory target in bytes
systemd-delta | grep varnish        # active overrides
```

- `-s mse4` is the memory cache for most sites: one `-s`, no config file. `memory_target` caps the **whole process** memory (not only objects); default `80%` of the host RAM. Give an absolute value when Varnish shares the host or runs in a container. Requires a license with MSE4 / memory governor, else: `Insufficient license for memory governor.` and varnishd does not start.
- Cache bigger than RAM, or kept across restarts: persisted MSE4 (`-s mse4,/etc/varnish/mse4.conf` after `mkfs.mse4`): [mse4.md](mse4.md).
- Keep `Type=forking` from the unit: no `-F` in the drop-in.
- Put every `-p` **before** the `-r` options: a `-p` on a parameter that an earlier `-r` protected makes varnishd exit (`parameter "…" is protected`).
- Add a `-p` only when [parameters.md](parameters.md) ties it to a symptom you measured. `varnishadm param.set` changes are lost at restart; copy them here. Check with `varnishadm param.show changed`.
- `systemctl edit` writes `/etc/systemd/system/varnish.service.d/override.conf` and reloads systemd; after a hand edit run `sudo systemctl daemon-reload`. Escape `%` as `%%` inside unit files.

## First VCL

Edit `/etc/varnish/default.vcl` so it points at your origin:

```vcl
vcl 4.1;

backend default {
    .host = "127.0.0.1";     # your origin: IP or hostname (resolved once, at VCL load)
    .port = "8080";
    .probe = {               # optional: mark the backend sick if it stops answering
        .url = "/";
        .interval = 5s;
        .timeout = 2s;
        .window = 5;
        .threshold = 3;
    }
}

sub vcl_recv {
    # Only add logic here when the built-in behaviour is not enough.
    # Without a return(), the built-in VCL still runs after this sub.
}
```

What you get without writing more:
- The 6.0 built-in VCL caches GET/HEAD responses; it passes requests with `Authorization` or `Cookie`, and does not cache responses with `Set-Cookie`. Unknown request methods are **piped**.
- TTL from `Cache-Control`/`Expires`, else `default_ttl` (120 s).
- Backend down or wrong: every request returns `503 Backend fetch failed`. On a fresh install this is the usual first error (nothing listens on 127.0.0.1:8080).

Before writing your own subroutines read [vcl-fsm.md](vcl-fsm.md). Recipes: [vcl-cookbook.md](vcl-cookbook.md). Backends, directors, backend TLS, DNS: [backends.md](backends.md). Several Varnish nodes: [cluster.md](cluster.md).

## Reload VCL without losing the cache

```sh
sudo systemctl reload varnish          # runs varnishreload: compile the -f file under a new name, then switch
```

`varnishreload` compiles under the name `reload_<date>_<time>_<pid>`; on a compile error the old VCL keeps serving and the error is printed. `-m 3` keeps at most 3 old reload VCLs, `-w 10` waits 10 s between load and use so probes warm up, `-n` selects the instance.

Manual equivalent (to load another file):

```sh
sudo varnishadm vcl.load v2 /etc/varnish/default.vcl   # compile; errors here leave the active VCL untouched
sudo varnishadm vcl.use v2
sudo varnishadm vcl.list
sudo varnishadm vcl.discard boot                       # free old VCLs once cold
```

Offline check before deploying: `varnishd -C -f file.vcl > /dev/null 2>&1 && echo OK` on a host with the production license (judge by the exit code; the generated C goes to stderr). Restart only for `-a`, `-s`, `-j` and startup parameters.

## Sanity checks

```sh
sudo varnishadm license.status          # "valid": first check when the port does not answer
sudo varnishadm status                  # Child in state running
sudo varnishadm backend.list            # boot.default  probe  Healthy (no probe) / Healthy 5/5 / Sick
for i in 1 2; do curl -sI http://localhost/ | grep -Ei 'x-varnish|age|via'; echo; done   # 2nd should hit
```

| Header | Miss / pass | Hit |
|---|---|---|
| `X-Varnish` | one id: `X-Varnish: 32770` | two ids: `X-Varnish: 32773 32771` |
| `Age` | `0` | seconds in cache |
| `Via` | `1.1 varnish (Varnish/6.0)` | same |

**Port does not answer but `varnishadm status` says running**: license first (`license.status`, `journalctl -u varnish | grep License`), then `-a` and the firewall ([troubleshooting.md](troubleshooting.md)).

Second request not a hit:

```sh
sudo varnishlog -g request -q 'ReqURL eq "/"' -i ReqURL,VCL_call,VCL_return,RespStatus,TTL,Hit,HitMiss,HitPass
```

Without `-d` it waits for new traffic (run curl in another shell); `-d` dumps what is in memory. Usual causes: cookies, `Set-Cookie`, `Cache-Control: private/no-store`, `Vary` ([caching-policy.md](caching-policy.md)). Counters: `sudo varnishstat -1 -f MAIN.cache_hit -f MAIN.cache_miss -f MAIN.client_req`.

## Next steps

| Goal | Read |
|---|---|
| Request flow before editing VCL | [vcl-fsm.md](vcl-fsm.md) |
| Storage sizing, persisted cache | [mse4.md](mse4.md) |
| What to cache and how long | [caching-policy.md](caching-policy.md) |
| Purge, ban, tag invalidation (`ykey`) | [invalidation.md](invalidation.md) |
| Backends, directors, DNS | [backends.md](backends.md) |
| Several nodes | [cluster.md](cluster.md) |
| HTTPS listener, backend TLS, HTTP/2 | [tls-http2.md](tls-http2.md) |
| Logs, counters, OpenTelemetry | [logging.md](logging.md), [metrics.md](metrics.md), [otel.md](otel.md) |
| 503s, low hit rate, crashes | [troubleshooting.md](troubleshooting.md) |
| Test VCL changes | [testing.md](testing.md) |
| Lock down CLI, purge ACLs | [security.md](security.md) |
| VHA, Broadcaster, WAF | [add-ons.md](add-ons.md) |

## Rarely needed

- **Host settings from the install docs**: `vm.max_map_count=262144` (`/etc/sysctl.d/`), otherwise allocations fail and the child panics under load ([parameters.md](parameters.md)); Transparent Huge Pages set to `madvise`; the workdir `/var/lib/varnish` on tmpfs (at least 3 × `vsl_space`, so 240 MB by default). Docs: <https://docs.varnish-software.com/varnish-enterprise/installation/>.
- **SELinux** (EL): VCL `include` or VMOD files outside the standard paths are denied; check `ausearch --context varnish`.
- **Run by hand for tests** (no systemd): `varnishd -n /tmp/wd -a 127.0.0.1:6081 -f $PWD/t.vcl -s mse4 -p memory_target=1g -j none`, then `varnishadm -n /tmp/wd ping`. `-j none` skips the privilege drop; never in production ([security.md](security.md)).
- **No VCL file**: `varnishd -b 127.0.0.1:8080 …` instead of `-f`.
- **Several VCLs or TLS certificates at startup**: a CLI command file with `-I` (to load certificates: `socket.close`, `start`, `tls.cert.load …`, `tls.cert.commit`, `socket.open`; [tls-http2.md](tls-http2.md#option-b--a-https-and-cli-loaded-certificates)).
- **`exit_no_license`**: `-p exit_no_license=on` makes a missing license fatal at startup instead of silent.
- **Package versions**: `apt-cache policy varnish-plus` / `dnf --showduplicates list varnish-plus`; pin with `apt-get install varnish-plus=6.0.18r8-1~trixie`.

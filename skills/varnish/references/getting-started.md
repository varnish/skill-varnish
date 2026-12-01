# Getting started with Varnish Cache 9

Install Varnish Cache 9.x, point it at a backend, load and reload VCL, and confirm it is caching.
Read this when someone has no Varnish yet, has just installed it, or asks "where do I start?".
Everything here applies to Varnish Cache 9.0+ (current release 9.1.0).

## Contents
- [What Varnish is](#what-varnish-is)
- [Install: packages or Docker](#install-packages-or-docker)
- [Files, users and the systemd unit](#files-users-and-the-systemd-unit)
- [Change ports, cache size or parameters](#change-ports-cache-size-or-parameters)
- [First VCL](#first-vcl)
- [Reload VCL without losing the cache](#reload-vcl-without-losing-the-cache)
- [Sanity checks](#sanity-checks)
- [Next steps](#next-steps)
- [Rarely needed](#rarely-needed)

## What Varnish is

- A reverse HTTP proxy that caches responses in memory and serves them to clients. It sits in front of one or more origin servers ("backends").
- Request handling is programmed in VCL. VCL is compiled to C and loaded into the running process, so you can change it without a restart or losing the cache.
- One `varnishd` process. Logs and counters go to shared memory, and you read them with `varnishlog`, `varnishstat` and `varnishncsa`. You control the process with `varnishadm`.

## Install: packages or Docker

Use the community package repository at `packages.varnish-software.com`. Distribution packages (Debian, Ubuntu, EPEL) are often older than 9.x. Register the repository first, or `apt` installs the distribution's own version.

Supported targets: Debian bookworm/trixie, Ubuntu noble/questing (jammy is also present), RHEL/Alma/Rocky 9 and 10, Amazon Linux 2023. No packages are published for Alpine or Arch.

### Debian / Ubuntu

```sh
sudo apt-get install -y apt-transport-https curl gpg
sudo mkdir -p /etc/apt/keyrings
curl -Ls https://packages.varnish-software.com/varnish/varnish.pub.asc \
  | gpg --dearmor | sudo tee /etc/apt/keyrings/varnish.gpg > /dev/null
. /etc/os-release
echo "deb [signed-by=/etc/apt/keyrings/varnish.gpg] https://packages.varnish-software.com/varnish/$ID $VERSION_CODENAME main" \
  | sudo tee /etc/apt/sources.list.d/varnish.list
sudo apt-get update && sudo apt-get install varnish
```

The repository holds every version. A plain `install varnish` gets the newest release (`9.1.0-2~<codename>`). To pin a version: `apt-get install varnish=9.0.4-5~trixie`. On 9.0.x, use at least 9.0.4 because of security fixes (see [security.md](security.md#keep-up-to-date)). Check the installed version with `varnishd -V` (prints `varnishd (varnish-9.1.0 revision ...)`).

### RHEL / Alma / Rocky / Amazon Linux

```sh
sudo tee /etc/yum.repos.d/varnish.repo > /dev/null <<'EOF'
[varnish]
name=varnish
baseurl=https://packages.varnish-software.com/varnish/el/$releasever/$basearch
repo_gpgcheck=1
gpgcheck=0
enabled=1
gpgkey=https://packages.varnish-software.com/varnish/varnish.pub.asc
sslverify=1
sslcacert=/etc/pki/tls/certs/ca-bundle.crt
EOF
sudo dnf install varnish
```

On Amazon Linux, replace `el` with `amazonlinux` in `baseurl`. Before you install extra VMOD packages, run `sudo dnf install epel-release`. `vmod-digest` is not built for EL10 or Amazon Linux 2023.

### Extra VMOD packages

The same repository has `varnish-modules` (xkey, vsthrottle, header, str, var, ...), `vmod-querystring`, `vmod-reqwest`, `vmod-redis`, `vmod-geoip2`, `varnish-otel` and others. Each one is built against one exact Varnish version, so upgrade them together with `varnish`. See [vmods.md](vmods.md).

### Docker

The official image is `varnish` on Docker Hub. It includes the extra VMODs and `varnish-otel`, and enables HTTP/2.

```sh
docker run --rm -p 8080:80 --ulimit memlock=-1:-1 --tmpfs /var/lib/varnish/varnishd:exec \
  -e VARNISH_BACKEND_HOST=https://example.com/ varnish:9.1
```

To use your own VCL, mount it at `/etc/varnish/default.vcl`. See [docker.md](docker.md) for ports, environment variables, reloads and the toolbox pattern (run `varnishd -C`, `varnishtest` and `varnishlog -r` without installing anything). The rest of this page covers package installs. The commands are the same inside a container when prefixed with `docker exec <container>`.

## Files, users and the systemd unit

| Path | What |
|---|---|
| `/etc/varnish/default.vcl` | VCL loaded at boot (`-f`). The shipped file only has `backend default { .host = "127.0.0.1"; .port = "8080"; }` |
| `/usr/sbin/varnishd`, `/usr/sbin/varnishreload` | Daemon and the reload script |
| `/usr/lib/varnish/vmods/` | VMOD `.so` files (`vmod_path`) |
| `/var/lib/varnish/varnishd/` | Default working dir (`-n`): shared memory (VSM), compiled VCL, `_.secret` |
| `/lib/systemd/system/varnish.service` (Debian), `/usr/lib/systemd/system/` (RHEL) | Unit. Do not edit it; use a drop-in |
| `varnishncsa.service` | Optional access log to `/var/log/varnish/varnishncsa.log` |

Users created by the package: `varnish` (manager), `vcache` (worker process), `varnishlog` (log readers). All are in group `varnish`. `gcc` is a hard dependency because VCL is compiled at load time, so do not remove it.

The shipped unit runs:

```
ExecStart=/usr/sbin/varnishd -a :80 -a localhost:8443,PROXY -f /etc/varnish/default.vcl \
    -P %t/%N/varnishd.pid -p feature=+http2 -s malloc,256m
ExecReload=/usr/sbin/varnishreload
```

- Varnish listens on port 80 (some older install pages still say 6081) and on a localhost-only PROXY port for a TLS terminator.
- Cache: 256 MB in memory. Usually too small; see below.
- No `-T`/`-S` flags. `varnishd` puts a random secret in the working dir and opens the management CLI on a random localhost port. `varnishadm` (as root or a `varnish` group member) finds both automatically.
- No TLS listener. Native TLS is in [tls-http2.md](tls-http2.md).

## Change ports, cache size or parameters

Use a drop-in. Clear `ExecStart` first, then copy the full shipped line and modify it:

```sh
sudo systemctl edit varnish
```

```ini
[Service]
ExecStart=
ExecStart=/usr/sbin/varnishd -a :80 -a localhost:8443,PROXY -f /etc/varnish/default.vcl \
    -P %t/%N/varnishd.pid -p feature=+http2 -s malloc,2g
```

```sh
sudo systemctl restart varnish     # listeners, -s and startup params need a restart (the cache is emptied)
systemd-delta | grep varnish       # list active overrides
```

- `systemctl edit` writes `/etc/systemd/system/varnish.service.d/override.conf` and reloads systemd. If you edit the file by hand, run `sudo systemctl daemon-reload` afterwards.
- Sizing `-s malloc,<size>`: this limits object storage only. Per-object overhead, thread workspaces and transient storage come on top, so keep the value well below the RAM available to Varnish. See [parameters.md](parameters.md) and [architecture.md](architecture.md).
- Add `-p` only when [parameters.md](parameters.md) ties it to a symptom you measured.
- Most `-p` parameters can also be changed live with `varnishadm param.set <name> <value>`. Those changes are lost on restart, so add them to the drop-in to keep them.
- Escape `%` as `%%` inside unit files, for example in `varnishncsa -F` formats.

## First VCL

Before changing VCL beyond this, read [vcl-fsm.md](vcl-fsm.md) (state machine, legal returns).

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
- The built-in VCL caches GET/HEAD responses. It does not cache requests with `Authorization` or `Cookie`, or responses with `Set-Cookie`.
- The TTL comes from `Cache-Control`/`Expires`. If those headers are absent, `default_ttl` (120 s) applies.
- If the backend is down or wrong, every request returns `503 Backend fetch failed`. On a fresh install this is the usual first error: nothing listens on 127.0.0.1:8080.

Before writing your own subroutines, read [vcl-fsm.md](vcl-fsm.md) for which sub runs when, how `return()` works, and when the built-in VCL applies. Recipes are in [vcl-cookbook.md](vcl-cookbook.md). For backend options (TLS, timeouts, directors) see [backends.md](backends.md).

## Reload VCL without losing the cache

Reloading keeps the cache and existing connections. Prefer it to a restart.

```sh
sudo systemctl reload varnish          # = varnishreload: load the -f file under a new name, then switch to it
```

`varnishreload` compiles the active VCL file under the name `reload_<date>_<time>_<pid>` and makes it active. If compilation fails, the old VCL stays active and the error is printed. Useful flags: `-m 3` keeps at most 3 old reload VCLs (otherwise they pile up), and `-w 10` waits 10 s between load and use so probes can warm up.

Manual equivalent (needed when you load a different file):

```sh
sudo varnishadm vcl.load v2 /etc/varnish/default.vcl   # compiles; reports errors, active VCL untouched
sudo varnishadm vcl.use v2                             # atomic switch for new requests
sudo varnishadm vcl.list                               # active / available, warm / cold
sudo varnishadm vcl.discard boot                       # free old VCLs once cold
```

- The VCL loaded at startup is named `boot`.
- A failed `vcl.load` is a safe syntax check. Offline alternative: `varnishd -C -f "$PWD/file.vcl" >/dev/null 2>&1 && echo OK` (absolute path: `varnishd` changes directory, so a relative one is not found). In 9.1 the generated C goes to stderr, so do not judge the result by output, only by the exit code.
- Restart only when you change listeners, storage or startup flags. A restart empties the cache.

## Sanity checks

Run these after every install or config change:

```sh
sudo varnishadm ping                    # PONG <epoch> 1.0       -> management CLI works
sudo varnishadm status                  # Child in state running -> worker is up
sudo varnishadm backend.list            # Health column: healthy / sick / probe not configured
for i in 1 2; do curl -sI http://localhost/ | grep -Ei 'x-varnish|age|via'; echo; done   # 2nd should hit
```

How to read the headers:

| Header | Miss / pass | Hit |
|---|---|---|
| `X-Varnish` | one id: `X-Varnish: 10` | two ids: `X-Varnish: 32770 3` (this request + the one that stored the object) |
| `Age` | `0` | seconds the object has been cached (can still be `0` within the first second) |
| `Via` | `1.1 <hostname> (Varnish/9.1)` | same |

If the second request is not a hit, find out why with one command:

```sh
sudo varnishlog -g request -q 'ReqURL eq "/"' -i ReqURL,VCL_call,VCL_return,RespStatus,TTL,Hit,HitMiss,HitPass
```

Without `-d` it waits for new traffic, so run the curl in another shell. `-d` dumps what is already in memory and exits. Typical causes are cookies, `Set-Cookie`, `Cache-Control: private/no-store`, or `Vary`. See [caching-policy.md](caching-policy.md).

Hit-rate counters: `varnishstat -1 -f MAIN.cache_hit -f MAIN.cache_miss -f MAIN.client_req`.

## Next steps

| Goal | Read |
|---|---|
| Understand the request flow before editing VCL | [vcl-fsm.md](vcl-fsm.md) |
| Decide what to cache and for how long | [caching-policy.md](caching-policy.md) |
| Copy-paste recipes (cookies, redirects, normalization) | [vcl-cookbook.md](vcl-cookbook.md) |
| Purge or ban content | [invalidation.md](invalidation.md) |
| Multiple backends, health checks, directors | [backends.md](backends.md) |
| HTTPS listener, backend TLS, HTTP/2 | [tls-http2.md](tls-http2.md) |
| Read logs (`varnishlog`, `varnishncsa`, VSL queries) | [logging.md](logging.md) |
| Counters and what to alert on | [metrics.md](metrics.md) |
| Export logs and metrics to OpenTelemetry (recommended) | [otel.md](otel.md) |
| 503s, low hit rate, crashes | [troubleshooting.md](troubleshooting.md) |
| Test VCL changes before deploying | [testing.md](testing.md) |
| Lock down the CLI, purge ACLs, jail | [security.md](security.md) |
| Running in containers | [docker.md](docker.md) |

Further reading: <https://www.varnish.org/docs/install-guide/install-debian-ubuntu/>, <https://www.varnish.org/docs/install-guide/install-rhel-compatible/>, <https://www.varnish.org/docs/tutorials/configuring-varnish-systemd-services/>.

## Rarely needed

- **Run by hand (no systemd), for tests only** (`-j none` skips the privilege drop; never use it in production, see [security.md](security.md#jail-privilege-separation)):
  `varnishd -n /tmp/wd -a 127.0.0.1:6081 -f $PWD/t.vcl -s malloc,64m -j none -p feature=+http2`, then `varnishadm -n /tmp/wd ping`. Without `-F`, `varnishd` daemonizes. Stop it with `varnishadm -n /tmp/wd stop` and then kill the manager PID (`-P pidfile` helps).
- **No VCL file at all:** `varnishd -b 127.0.0.1:8080 ...` (`-b` instead of `-f`).
- **Load several VCLs at startup, or labels:** use a CLI command file with `-I` (one command per line, newline-terminated). See "CLI Command File" in <https://github.com/varnish/varnish/blob/varnish-9.1.0/doc/sphinx/reference/varnishd.rst>.
- **Package versions:** `X.Y.Z-R`, where R is the package revision. List the available versions with `apt-cache policy varnish` or `dnf --showduplicates list varnish`.
- **Working dir on tmpfs:** the Linux jail logs an Info line if `/var/lib/varnish` is not on tmpfs. It still works, but tmpfs avoids disk I/O for shared memory. If you mount one, it must allow `exec`, because compiled VCL `.so` files live there.
- **Hostname backends:** `.host` names are resolved when the VCL loads. Reload the VCL to pick up DNS changes. A name that resolves to more than one IPv4 or more than one IPv6 address fails to compile ("resolves to too many addresses"). Use one IP per backend and group them in a director ([backends.md](backends.md)).

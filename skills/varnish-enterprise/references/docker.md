# Varnish Enterprise in Docker: image, license and toolbox

Run Varnish Enterprise 6.0 from the `varnish/varnish-enterprise` image with your own license and VCL, configure it with environment variables, inspect a running container, and use the image as a toolbox (`varnishd -C`, `varnishtest`, `varnishlog -r`) without installing anything (checked on 6.0.18r8).
Read this when someone runs Enterprise in Docker or Compose, asks which env vars the image honours, gets "not available with the loaded Varnish Enterprise license" in a container, or needs Enterprise tools on a machine without Varnish.

## Contents
- [Image and tags](#image-and-tags)
- [The bundled trial license: mount yours](#the-bundled-trial-license-mount-yours)
- [Run it](#run-it)
- [Environment variables](#environment-variables)
- [MSE4 in a container](#mse4-in-a-container)
- [Your own VCL and reloads](#your-own-vcl-and-reloads)
- [Docker Compose](#docker-compose)
- [Logs, stats and CLI in a running container](#logs-stats-and-cli-in-a-running-container)
- [Toolbox (no local install)](#toolbox-no-local-install)
- [Pitfalls](#pitfalls)
- [Rarely needed](#rarely-needed)

## Image and tags

Image: [hub.docker.com/r/varnish/varnish-enterprise](https://hub.docker.com/r/varnish/varnish-enterprise). Debian 13 (trixie) base, packages from the public `varnishplus/60-enterprise` repository.

| Tag | Content |
|---|---|
| `6.0.18r8` | Exact release. Pin this in production. |
| `6.0.18r8-1` | Rebuild of the same release (base image refresh) |
| `6.0.18`, `6.0`, `6`, `latest` | Moving tags: newest release of that line |

What is in the image:

- Runs as user `varnish` (**uid 100, gid 102**), not root. Exposes 80 (HTTP) and 8443 (PROXY protocol). Working directory `/etc/varnish`.
- Tools: `varnishd`, `varnishadm`, `varnishlog`, `varnishlog-json`, `varnishncsa`, `varnishstat`, `varnishtop`, `varnishhist`, `varnishtest`, `varnishscoreboard`, `varnishreload`, `varnishgather`, `varnish-otel`, `mkfs.mse4`, `broadcaster`, `openssl`, `bash`. **No `curl`, no `ps`.**
- The VMODs of the `varnish-plus` package. `kv` and `ratelimit` are not there: they ship in `varnish-plus-vmods-extra` (derived image below).
- A **trial license** at `/etc/varnish/varnish-enterprise.lic` ([next section](#the-bundled-trial-license-mount-yours)).
- `/etc/varnish/default.vcl` points at `127.0.0.1:8080`, so the bare image answers `503 Backend fetch failed`.

Package installs, license handling and first VCL are in [getting-started.md](getting-started.md); this page is only about containers.

## The bundled trial license: mount yours

The license in the image lets varnishd start and open its listeners, and allows only a short list of features: client and backend TLS plus the VMODs `accept`, `bodyaccess`, `goto`, `header`, `saintmode`, `str`, `tcp`, `var`, `vsthrottle`, `xkey` (plus unlicensed ones such as `std` and `directors`). Everything else that makes Enterprise worth running is refused:

| You use | With the trial license |
|---|---|
| `-s mse4` / `VARNISH_STORAGE_BACKEND=mse4` | varnishd exits: `Insufficient license for memory governor.` then `License does not satisfy currently loaded feature set.` |
| `import udo;` (or `nodes`, `activedns`, `headerplus`, `kvstore`, `accounting`, `mse4`, `tls`, `ykey`…) | VCL does not compile: `VMOD udo is not available with the loaded Varnish Enterprise license.` |
| `include "cluster.vcl";` | Same compile error (it imports `udo`, `kvstore`, `headerplus`, `accounting`) |

Mount your own license over it (read-only, readable by uid 100):

```sh
chgrp 102 varnish-enterprise.lic && chmod 0640 varnish-enterprise.lic   # gid 102: the container user must read it
# (chmod 0644 also works, but leaves the license readable by every user of the host)
docker run … -v "$PWD/varnish-enterprise.lic:/etc/varnish/varnish-enterprise.lic:ro" …
```

Check it inside the container: `docker exec <c> varnishadm license.show` (features, expiry) and `license.status`. An **unreadable** file at the default path is not an error: varnishd logs `License: missing`, starts, and never opens the `-a` ports ([architecture.md](architecture.md#license-gating)). `-e VARNISH_LICENSE=/run/secrets/varnish.lic` works too; an unreadable explicit path is fatal at startup instead, which is easier to spot.

## Run it

```sh
docker run -d --name varnish -p 8080:80 \
    --ulimit memlock=-1:-1 \
    --tmpfs /var/lib/varnish:exec,uid=100,gid=102 \
    -v "$PWD/varnish-enterprise.lic:/etc/varnish/varnish-enterprise.lic:ro" \
    -v "$PWD/default.vcl:/etc/varnish/default.vcl:ro" \
    -e VARNISH_STORAGE_BACKEND=mse4 -e VARNISH_SIZE=6g \
    varnish/varnish-enterprise:6.0.18r8
```

The entrypoint builds this command line:

```text
varnishd -F -f "${VARNISH_VCL_FILE:-/etc/varnish/default.vcl}" \
    -a "http=:${VARNISH_HTTP_PORT:-80},HTTP" \
    -a "proxy=:${VARNISH_PROXY_PORT:-8443},PROXY" \
    -p feature=+http2 \
    -s <malloc,SIZE | mse4 | mse4,MSE4_CONFIG> \
    [-p memory_target=$VARNISH_SIZE when storage is mse4] \
    <your args>
```

- HTTP/2 is already on. Do not add it again.
- Arguments after the image name that **all start with `-`** are appended to `varnishd`: `… varnish/varnish-enterprise:6.0.18r8 -p default_ttl=300 -p thread_pool_stack=96k`.
- A first argument without `-` replaces varnishd: `docker run --rm varnish/varnish-enterprise:6.0.18r8 varnishd -V`. That is how the [toolbox](#toolbox-no-local-install) works.
- `--ulimit memlock=-1:-1` removes `Warning: mlock() of VSM failed` from `docker logs` (harmless, but the log can be swapped out). On Kubernetes grant `CAP_IPC_LOCK`.
- `--tmpfs /var/lib/varnish:exec,uid=100,gid=102` keeps the workdir (shared-memory log, compiled VCL) in RAM. Without `uid=100` the tmpfs is root-owned and varnishd exits: `Cannot create working directory '/var/lib/varnish/<id>/': Permission denied`. It must allow `exec`.
- Without `VARNISH_STORAGE_BACKEND=mse4` you get `malloc,100M` and no memory governor: fine for a demo, wrong for production.

## Environment variables

Read by the entrypoint:

| Variable | Default | Effect |
|---|---|---|
| `VARNISH_STORAGE_BACKEND` | `malloc` | `malloc` or `mse4`; anything else exits with `Invalid VARNISH_STORAGE_BACKEND`. `mse4` needs your license |
| `VARNISH_SIZE` | empty | `malloc`: store size (empty = `100M`). `mse4`: passed as `-p memory_target=` (empty = parameter default `80%` of the **host** RAM) |
| `MSE4_CONFIG` | `/etc/varnish/mse4.conf` | If that file exists: run `mkfs.mse4 … configure` then `-s mse4,<file>` (persisted MSE4). The image ships no such file |
| `MSE4_CACHE_FORCE_PRESERVE` | `0` | `0`: `mkfs.mse4 -f` (wipes the stores if their format changed). `1`: never force; keep the data |
| `VARNISH_VCL_FILE` | `/etc/varnish/default.vcl` | VCL loaded at start (`-f`) |
| `VARNISH_HTTP_PORT` | `80` | Port of the `http` listener |
| `VARNISH_PROXY_PORT` | `8443` | Port of the `proxy` listener (PROXY protocol) |
| `VSM_NOPID` | `1` | Lets readers in another PID namespace (sidecars) attach to the shared memory |

Read by varnishd itself: `VARNISH_LICENSE` (license path). Some pages give the proxy port as 8444 or name the image `varnish/enterprise`; the entrypoint is authoritative (8443, `varnish/varnish-enterprise`). Values are quoted, so they cannot inject extra flags: use arguments for that.

## MSE4 in a container

- **Memory only**: `-e VARNISH_STORAGE_BACKEND=mse4 -e VARNISH_SIZE=6g`. Always give an **absolute** size below the container memory limit: a percentage (and the 80% default) is computed from the host's RAM, not the cgroup limit, and the child gets OOM-killed. Check with `docker exec varnish varnishstat -1 -f GOV.g_mem_target`.
- **Persisted**: mount the config at `/etc/varnish/mse4.conf` and a volume for the data paths it names, set `MSE4_CACHE_FORCE_PRESERVE=1` once the layout is stable. Book and store layout: [mse4.md](mse4.md#persisted-mse4-books-and-stores).
- `varnishadm storage.list` shows `storage.s0 = mse4` and `storage.Transient = mse4_transient`; the `SMA.*` counters do not exist with MSE4.

## Your own VCL and reloads

Three ways to ship VCL:

1. Bind-mount one file at `/etc/varnish/default.vcl` (read-only).
2. Bind-mount a directory and point at the main file: `-v "$PWD/vcl:/etc/varnish/site:ro" -e VARNISH_VCL_FILE=/etc/varnish/site/default.vcl`. Prefer this when you edit on the host: editors replace the file (new inode) and a single-file bind mount keeps showing the old one.
3. Bake it in: `FROM varnish/varnish-enterprise:6.0.18r8` + `COPY default.vcl /etc/varnish/`. Best for production images (mount the license at run time, never bake it in).

Reload without restarting (keeps the cache):

```sh
docker exec varnish varnishd -C -f /etc/varnish/default.vcl -n /tmp/vcc-check >/dev/null 2>&1 && echo OK   # compile-check first
docker exec varnish varnishreload                  # recompile the -f file and switch to it
docker exec varnish varnishreload /etc/varnish/site/other.vcl
docker exec varnish varnishadm vcl.list            # reload_YYYYMMDD_HHMMSS_NNN is active
```

The reload compiles with the license loaded in the container, so a licensed VMOD missing from your license fails here, and the old VCL keeps serving. Hostnames in `.host` are resolved when the VCL loads: a Compose service that is not up yet fails the load; order with `depends_on` or use `activedns` + `udo` ([backends.md](backends.md)).

## Docker Compose

```yaml
services:
  varnish:
    image: varnish/varnish-enterprise:6.0.18r8
    ports:
      - "8080:80"
    volumes:
      - ./varnish-enterprise.lic:/etc/varnish/varnish-enterprise.lic:ro
      - ./vcl:/etc/varnish/site:ro
    environment:
      VARNISH_VCL_FILE: /etc/varnish/site/default.vcl
      VARNISH_STORAGE_BACKEND: mse4
      VARNISH_SIZE: 2g
    tmpfs:
      - /var/lib/varnish:exec,uid=100,gid=102
    ulimits:
      memlock: -1
    mem_limit: 3g
    depends_on:
      - app
  app:
    image: nginx
```

With `./vcl/default.vcl` containing `backend default { .host = "app"; .port = "80"; }`. Reload after editing: `docker compose exec varnish varnishreload`. Several nodes sharing one cache: [cluster.md](cluster.md).

## Logs, stats and CLI in a running container

`docker logs` shows varnishd's own messages (license status, VCL errors, child restarts, panics), never requests. Requests and counters live in shared memory; read them with `docker exec`:

```sh
docker exec varnish varnishadm license.status                       # first check when the port does not answer
docker exec varnish varnishlog -g request -q 'RespStatus >= 500'     # live, filtered
docker exec varnish varnishlog -d -g request | head -50              # dump what is in memory
docker exec varnish varnishncsa
docker exec -it varnish varnishstat
docker exec varnish varnishstat -1 -f MAIN.cache_hit -f MAIN.cache_miss -f LICENSE.expiry
docker exec varnish varnishadm backend.list
docker exec varnish varnishscoreboard                                # what each thread does right now
```

- The default workdir is `/var/lib/varnish/<container hostname>`, so `docker exec` tools need no `-n`. `docker run --rm … varnishadm` against another container does **not** work (new hostname, empty workdir).
- Sidecar readers (`varnishncsa`, `varnish-otel`): start varnishd with a fixed `-n /var/lib/varnish/vsm` (an appended argument), share `/var/lib/varnish` as a volume, and give every tool the same `-n` (`OTEL_VARNISH_WORKDIR` for the exporter). Verified: `varnishstat -n /var/lib/varnish/vsm` in a second container reads the counters. `varnishadm` from the sidecar does not connect (CLI is on the first container's localhost). See [otel.md](otel.md).
- Query syntax: [logging.md](logging.md). Counters: [metrics.md](metrics.md). Gathering a diagnostic archive in a container: [varnishgather.md](varnishgather.md).

## Toolbox (no local install)

The image doubles as a toolbox: mount a directory read-only (world-readable, the image runs as uid 100) and name the tool.

### Validate VCL (`varnishd -C`) with your license

`varnishd -C` checks the VCL **against the loaded license**: with the bundled trial license any licensed VMOD fails. Mount your license the same way as for a server. Exit 0 means it compiles; the generated C goes to stderr, the error message ends stderr.

```sh docker-test
set -eu
img=varnish/varnish-enterprise:6.0.18r8
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
cat > "$d/site.vcl" <<'EOF'
vcl 4.1;
import udo;
backend b1 { .host = "127.0.0.1"; .port = "8080"; }
sub vcl_init {
    new dir = udo.director(hash);
    dir.add_backend(b1);
}
sub vcl_recv {
    set req.backend_hint = dir.backend();
}
EOF
chmod -R a+rX "$d"
# 1. the image's trial license: the licensed VMOD is refused
if docker run --rm -v "$d:/work:ro" "$img" varnishd -C -f /work/site.vcl 2> "$d/err"; then
    echo "compiled with the trial license?"; exit 1
fi
grep "not available with the loaded Varnish Enterprise license" "$d/err"
# 2. your license (LICENSE_FILE=/path/to/varnish-enterprise.lic) mounted at the default path
if [ -z "${LICENSE_FILE:-}" ]; then
    echo "step 2 skipped: set LICENSE_FILE to your license"; exit 0
fi
cp "$LICENSE_FILE" "$d/varnish-enterprise.lic"
chmod a+r "$d/varnish-enterprise.lic"
docker run --rm -v "$d:/work:ro" \
    -v "$d/varnish-enterprise.lic:/etc/varnish/varnish-enterprise.lic:ro" \
    "$img" varnishd -C -f /work/site.vcl 2> /dev/null
echo "site.vcl: OK with your license"
```

`-e VARNISH_LICENSE=/work/your.lic` or `varnishd -L /work/your.lic -C …` work as well. A syntax error prints `('/work/site.vcl' Line N Pos M)` in the last lines of stderr. VCL that uses `kv` or `ratelimit` needs the [derived image](#rarely-needed) with `varnish-plus-vmods-extra`. More on compile checks: [vcl-reference.md](vcl-reference.md#validate-vcl).

### Run VTC tests (`varnishtest`)

`varnishtest` gives each `varnishd` it starts a test license bundled in the package when `VARNISH_LICENSE` is unset, so licensed VMODs load in tests without your license. A passing test therefore does not prove your license covers the VCL: run the `-C` check above for that. Writing tests: [testing.md](testing.md).

```sh docker-test
set -eu
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
cat > "$d/hit.vtc" <<'EOF'
varnishtest "second request is a cache hit"
server s1 {
	rxreq
	txresp -hdr "Cache-Control: max-age=60" -body "hello"
} -start
varnish v1 -vcl+backend {} -start
client c1 {
	txreq -url /a
	rxresp
	txreq -url /a
	rxresp
	expect resp.body == "hello"
} -run
varnish v1 -expect cache_hit == 1
EOF
chmod -R a+rX "$d"
docker run --rm -v "$d:/work:ro" varnish/varnish-enterprise:6.0.18r8 varnishtest -q /work/hit.vtc
echo "hit.vtc: passed"
```

Suite: `docker run --rm -v "$PWD/tests:/work:ro" varnish/varnish-enterprise:6.0.18r8 sh -c 'varnishtest -q -j 4 -k /work/*.vtc'`.

### Read a binary log file (`varnishlog -r`)

Capture with `varnishlog -w` in the running container, copy the file out, replay it anywhere. The image has no `curl`; this example sends its request with bash's `/dev/tcp`.

```sh docker-test
set -eu
img=varnish/varnish-enterprise:6.0.18r8
d=$(mktemp -d)
c=skill-ve-vsl-$$
cleanup() { docker rm -f "$c" > /dev/null 2>&1 || true; rm -rf "$d"; }
trap cleanup EXIT
# bare image: trial license, default VCL with no backend running => 503
docker run -d --name "$c" "$img" > /dev/null
req='exec 3<>/dev/tcp/127.0.0.1/80 && printf "GET /missing HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n" >&3 && head -n 1 <&3'
ready=0
for _ in $(seq 30); do
    if docker exec "$c" bash -c "$req" 2> /dev/null | grep -q 503; then ready=1; break; fi
    sleep 1
done
[ "$ready" = 1 ] || { echo "varnishd not answering"; exit 1; }
seen=0
for _ in $(seq 20); do
    if docker exec "$c" varnishlog -d -g request -q 'RespStatus == 503' -i ReqURL | grep -q /missing; then seen=1; break; fi
    sleep 0.5
done
[ "$seen" = 1 ] || { echo "503 transaction not logged"; exit 1; }
# -d: dump what is in shared memory, then exit; -w: write binary records
docker exec "$c" varnishlog -d -g request -w /tmp/requests.vsl
docker cp "$c:/tmp/requests.vsl" "$d/requests.vsl" > /dev/null
chmod -R a+rX "$d"
docker run --rm -v "$d:/work:ro" "$img" \
    varnishlog -r /work/requests.vsl -g request -q 'RespStatus == 503' \
    -i ReqURL,RespStatus,FetchError > "$d/out.txt"
cat "$d/out.txt"
grep -q 'FetchError.*Connection refused' "$d/out.txt"
```

`varnishlog -w` without `-d` records until stopped (`timeout 60 varnishlog -w …`). `varnishncsa -r` and `varnishlog-json -r` read the same file.

## Pitfalls

| Symptom | Cause / fix |
|---|---|
| Container runs, port does not answer, log says `License: missing` | Mounted license unreadable by uid 100 (or wrong path). `chmod a+r`, check `varnishadm license.status`. |
| Exits with `Insufficient license for memory governor.` | `mse4` storage with the trial license. Mount yours. |
| `VMOD <name> is not available with the loaded Varnish Enterprise license.` | Trial license, or your license lacks that VMOD (`license.show`). |
| Exits with `Cannot create working directory … Permission denied` | tmpfs over `/var/lib/varnish` without `uid=100,gid=102`. |
| Child OOM-killed under load | MSE4 with a percentage `memory_target` taken from host RAM. Absolute `VARNISH_SIZE` below the limit. |
| `Could not load VMOD kv` | `kv`/`ratelimit` are in `varnish-plus-vmods-extra`, not in the image. |
| Edited VCL on the host, reload loads the old one | Single-file bind mount; mount a directory + `VARNISH_VCL_FILE`. |
| Toolbox: `Cannot read -f file` / `Permission denied` | Files not readable by uid 100: `chmod -R a+rX dir` (`:z` on SELinux hosts). |
| Cache much smaller than expected | Default storage is `malloc,100M`. |

## Rarely needed

- **`kv`, `ratelimit` and the other extra VMODs**: derive an image.

  ```dockerfile
  FROM varnish/varnish-enterprise:6.0.18r8
  USER root
  RUN apt-get update && apt-get install -y --no-install-recommends varnish-plus-vmods-extra \
      && rm -rf /var/lib/apt/lists/*
  USER varnish
  ```

- **Own C VMODs**: the image ships `install-vmod` and `VMOD_DEPS` (build dependencies) for a derived image.
- **TLS**: add `-a tls=:4443,https` or `-A /etc/varnish/tls/tls.conf` after the image name and mount the certificates readable by uid 100; ports ≥ 1024 avoid runtime restrictions. See [tls-http2.md](tls-http2.md).
- **Full control**: `docker run varnish/varnish-enterprise:6.0.18r8 varnishd -F -a :8080 -b app:80 -s mse4 -p memory_target=2g` bypasses the entrypoint (add `-p feature=+http2` yourself).
- **Introspection without a daemon**: `docker run --rm varnish/varnish-enterprise:6.0.18r8 varnishd -x parameter` (all parameters with defaults), `-x builtin` (built-in VCL), `-x vsl` (log tags).
- **Kubernetes**: the Helm chart is documented at <https://docs.varnish-software.com/varnish-helm/>; mount the license from a Secret at the same path.

Further reading: [Docker Hub: varnish/varnish-enterprise](https://hub.docker.com/r/varnish/varnish-enterprise), <https://docs.varnish-software.com/varnish-enterprise/installation/license-management/>.

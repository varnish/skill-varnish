# Varnish in Docker: official image and toolbox

Run Varnish Cache 9.x from the official `varnish` image, configure it with environment variables and your own VCL, inspect a running container, and use the image as a toolbox to compile VCL, run VTC tests and read log files without installing anything.
Read this when someone runs Varnish in Docker or Compose, asks which env vars the image honours, or needs `varnishd`, `varnishtest` or `varnishlog` on a machine without Varnish.

## Contents
- [Image and tags](#image-and-tags)
- [Run it](#run-it)
- [Environment variables](#environment-variables)
- [Your own VCL and reloads](#your-own-vcl-and-reloads)
- [Docker Compose](#docker-compose)
- [Logs, stats and CLI in a running container](#logs-stats-and-cli-in-a-running-container)
- [Toolbox (no local install)](#toolbox-no-local-install)
- [Pitfalls](#pitfalls)
- [Rarely needed](#rarely-needed)

## Image and tags

Official image: [hub.docker.com/_/varnish](https://hub.docker.com/_/varnish), built from [github.com/varnish/docker-varnish](https://github.com/varnish/docker-varnish). Debian trixie-slim base, amd64 and arm64, packages from packages.varnish-software.com.

| Tag | Content |
|---|---|
| `fresh`, `latest`, `9`, `9.1`, `9.1.0` | Latest release (9.1.0) |
| `old`, `9.0`, `9.0.4` | Previous release |
| `stable` | Long-term-support line (currently the same as `fresh`) |

Pin at least the minor (`varnish:9.1`) in production. New minors land in March and September and can change defaults.

What is in the image:

- Runs as user `varnish` (uid/gid 1000). Exposes 80 (HTTP) and 8443 (PROXY protocol).
- Tools: `varnishd`, `varnishadm`, `varnishlog`, `varnishncsa`, `varnishstat`, `varnishtest`, `varnishreload`, `curl`. No `ps`.
- VMODs: core ones plus varnish-modules (xkey, header, var, vsthrottle, …) and others (reqwest, fileserver, jq, redis, geoip2…), and the `varnish-otel` exporter. See [vmods.md](vmods.md) and [otel.md](otel.md).

Package installs and first VCL are in [getting-started.md](getting-started.md); this page is only about containers.

## Run it

```sh
docker run -d --name varnish -p 8080:80 \
    --ulimit memlock=-1:-1 \
    --tmpfs /var/lib/varnish/varnishd:exec \
    -e VARNISH_SIZE=1G \
    -v "$PWD/default.vcl:/etc/varnish/default.vcl:ro" \
    varnish:9.1
```

The entrypoint builds this command line:

```text
varnishd -F -f "${VARNISH_VCL_FILE:-/etc/varnish/default.vcl}" \
    -a "http=:${VARNISH_HTTP_PORT:-80},HTTP" \
    -a "proxy=:${VARNISH_PROXY_PORT:-8443},PROXY" \
    -p feature=+http2 \
    -s "malloc,${VARNISH_SIZE}" \
    <your args>
```

- HTTP/2 is already on (`-p feature=+http2`). Do not add it again.
- Arguments after the image name that **all start with `-`** are appended to `varnishd`: `docker run varnish:9.1 -p feature=+esi_ignore_https -s Transient=malloc,256m`.
- A first argument without `-` replaces varnishd entirely: `docker run --rm varnish:9.1 varnishd -V`, `… varnishd -x parameter`. That is how the [toolbox](#toolbox-no-local-install) works.
- `--ulimit memlock=-1:-1` lets varnishd lock its shared-memory log; without it the log shows `mlock() of VSM failed` (harmless, but the log can be swapped out). On Kubernetes, grant `CAP_IPC_LOCK` instead.
- `--tmpfs /var/lib/varnish/varnishd:exec` puts the workdir (shared-memory log, compiled VCL `.so`) in RAM. It must allow `exec`. With `--read-only`, this tmpfs is mandatory: add `,uid=1000`.
- `-e VARNISH_BACKEND_HOST=https://origin.example.com` with the default VCL gives a working cache in one command (see below).

## Environment variables

Read by the entrypoint:

| Variable | Default | Effect |
|---|---|---|
| `VARNISH_SIZE` | `100M` (set in the image) | malloc storage size (`-s malloc,SIZE`). 100M is too small for most sites. Empty string = unlimited malloc. |
| `VARNISH_VCL_FILE` | `/etc/varnish/default.vcl` | VCL loaded at start (`-f`). |
| `VARNISH_HTTP_PORT` | `80` | Port of the `http` listener. |
| `VARNISH_PROXY_PORT` | `8443` | Port of the `proxy` listener (PROXY protocol). |
| `VARNISH_STORAGE_BACKEND` | `malloc` | Only `malloc` is supported; any other value prints a warning and uses malloc. |
| `VSM_NOPID` | `1` (set in the image) | Lets log/stat readers in another PID namespace (sidecar sharing the workdir) attach. |

Values are quoted, so you cannot inject extra flags through them. Use command arguments for that.

Read by the **bundled default VCL** only (ignored once you mount your own):

| Variable | Effect |
|---|---|
| `VARNISH_BACKEND_HOST` | Origin URL, must start with `http://` or `https://` (otherwise VCL init fails and the container exits). Fetched through vmod reqwest, so HTTPS origins work. Host header comes from the URL. |
| `VARNISH_FILESERVER` | Any non-empty value: serve files from `/var/www/html` (mount your directory there). Used when `VARNISH_BACKEND_HOST` is unset. |
| neither | Every request returns the image's landing page. |

## Your own VCL and reloads

Three ways to ship VCL:

1. Bind-mount one file: `-v "$PWD/default.vcl:/etc/varnish/default.vcl:ro"`.
2. Bind-mount a directory and point at the main file: `-v "$PWD/vcl:/etc/varnish/site:ro" -e VARNISH_VCL_FILE=/etc/varnish/site/default.vcl`. Prefer this when you edit on the host: editors and `sed -i` replace the file (new inode), and a single-file bind mount keeps showing the old one.
3. Bake it in: `FROM varnish:9.1` + `COPY default.vcl /etc/varnish/`. Best for production images.

Reload without restarting (keeps the cache):

```sh
docker exec varnish varnishd -C -f /etc/varnish/default.vcl >/dev/null 2>&1 && echo OK   # compile-check first
docker exec varnish varnishreload                 # recompile the -f file and switch to it
docker exec varnish varnishreload /etc/varnish/site/other.vcl
docker exec varnish varnishadm vcl.list           # reload_YYYYMMDD_HHMMSS_NNN is active
```

A VCL that does not compile makes `varnishreload` exit non-zero and leaves the previous VCL active. `varnishreload` takes the file as a positional argument (no `-f`); `-m N` discards old VCLs beyond N. Without a bind mount, `docker cp new.vcl varnish:/etc/varnish/default.vcl` then `varnishreload`: `/etc/varnish` is root-owned, so `docker exec … cp` fails with `Permission denied`. More on reloads: [getting-started.md](getting-started.md#reload-vcl-without-losing-the-cache).

Backends by service name (`.host = "app";`) are resolved when the VCL loads. If `app` does not resolve yet, startup fails: order containers with `depends_on`, or use a dynamic backend ([backends.md](backends.md)).

## Docker Compose

```yaml
services:
  varnish:
    image: varnish:9.1
    ports:
      - "8080:80"
    volumes:
      - ./vcl:/etc/varnish/site:ro
    environment:
      VARNISH_VCL_FILE: /etc/varnish/site/default.vcl
      VARNISH_SIZE: 1G
    tmpfs:
      - /var/lib/varnish/varnishd:exec
    ulimits:
      memlock: -1
    depends_on:
      - app
  app:
    image: nginx
```

With `./vcl/default.vcl` containing `backend default { .host = "app"; .port = "80"; }`. Reload after editing: `docker compose exec varnish varnishreload`.

## Logs, stats and CLI in a running container

`docker logs` shows only varnishd's own messages (startup, VCL errors, child restarts, panics), never requests. Request logs and counters live in shared memory; read them with `docker exec`. No `-n` is needed (the image uses the default workdir), unless you passed `-n` to varnishd.

```sh
docker exec varnish varnishlog -g request -q 'RespStatus >= 500'   # live, filtered
docker exec varnish varnishlog -d -g request | head -50            # dump what is in memory
docker exec varnish varnishncsa                                    # access-log lines
docker exec -it varnish varnishstat                                # interactive counters
docker exec varnish varnishstat -1 -f MAIN.cache_hit -f MAIN.cache_miss
docker exec varnish varnishadm backend.list
docker exec varnish varnishadm param.show default_ttl
```

- `docker run --rm varnish:9.1 varnishadm …` does **not** work against another container: it starts a new, empty one (`Could not get hold of varnishd`). Use `docker exec`.
- Query syntax, grouping and what to look for: [logging.md](logging.md). Counters: [metrics.md](metrics.md).
- For long-term export, use `varnish-otel` (in the image) rather than scraping `docker exec` output: [otel.md](otel.md).
- A sidecar reader (varnishncsa, otel exporter) can share the workdir as a volume mounted at `/var/lib/varnish/varnishd` in both containers; `VSM_NOPID=1` is already set.

## Toolbox (no local install)

The image doubles as a toolbox: mount a directory read-only and name the tool. Every block below is self-contained and safe to paste.

### Validate VCL (`varnishd -C`)

Exit 0 means it compiles. `varnishd -C` writes the generated C to **stderr**; on error, the last lines of stderr hold the message with file, line and position.

```sh docker-test
set -eu
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
cat > "$d/good.vcl" <<'EOF'
vcl 4.1;
backend default { .host = "127.0.0.1"; .port = "8080"; }
sub vcl_recv { unset req.http.Cookie; }
EOF
printf 'vcl 4.1;\nbackend default none;\nsub vcl_recv { set req.http.x = ; }\n' > "$d/bad.vcl"
chmod -R a+rX "$d"   # the image runs as uid 1000
docker run --rm -v "$d:/work:ro" varnish:9.1 \
    varnishd -C -f /work/good.vcl 2> /dev/null
echo "good.vcl: OK"
if docker run --rm -v "$d:/work:ro" varnish:9.1 \
    varnishd -C -f /work/bad.vcl 2> "$d/err"; then
    echo "bad.vcl compiled?"; exit 1
fi
tail -n 8 "$d/err"
grep -q "Line 3 Pos" "$d/err"
```

Hostnames in `.host` must resolve inside the toolbox container. For Compose service names, run the check on the Compose network (`--network <project>_default`) or keep backends in a separate included file.

### Run VTC tests (`varnishtest`)

`varnishtest` works in its own `/tmp` directory, so a read-only mount is enough. Writing tests: [testing.md](testing.md).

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
docker run --rm -v "$d:/work:ro" varnish:9.1 varnishtest -q /work/hit.vtc
echo "hit.vtc: passed"
```

For a test suite: `docker run --rm -v "$PWD/tests:/work:ro" varnish:9.1 sh -c 'varnishtest -q -j 4 -k /work/*.vtc'`. Add `-v` to see the full transcript of a failing test.

### Read a binary log file (`varnishlog -r`)

Capture with `varnishlog -w` in the running container, copy the file out, replay it anywhere with the usual filters. Useful for attaching evidence to a ticket or analysing offline.

```sh docker-test
set -eu
d=$(mktemp -d)
c=skill-varnish-vsl-$$
cleanup() { docker rm -f "$c" > /dev/null 2>&1 || true; rm -rf "$d"; }
trap cleanup EXIT
# default VCL + VARNISH_FILESERVER: serves files, no backend needed
docker run -d --name "$c" -e VARNISH_FILESERVER=true varnish:9.1 > /dev/null
ready=0
for _ in $(seq 30); do
    if docker exec "$c" curl -s --max-time 2 -o /dev/null http://localhost/; then ready=1; break; fi
    sleep 1
done
[ "$ready" = 1 ] || { echo "varnishd not answering"; exit 1; }
docker exec "$c" curl -s --max-time 5 -o /dev/null http://localhost/missing
# the log is written when the transaction ends, possibly after curl returns: wait for it
seen=0
for _ in $(seq 20); do
    if docker exec "$c" varnishlog -d -g request -q 'RespStatus == 404' -i ReqURL | grep -q /missing; then seen=1; break; fi
    sleep 0.5
done
[ "$seen" = 1 ] || { echo "404 transaction not logged"; exit 1; }
# -d: dump what is in shared memory, then exit; -w: write binary records
docker exec "$c" varnishlog -d -g request -w /tmp/requests.vsl
docker cp "$c:/tmp/requests.vsl" "$d/requests.vsl" > /dev/null
chmod a+r "$d/requests.vsl"
# replay offline in a throwaway container: only the 404, two tags
docker run --rm -v "$d:/work:ro" varnish:9.1 \
    varnishlog -r /work/requests.vsl -g request -q 'RespStatus == 404' \
    -i ReqURL,RespStatus > "$d/out.txt"
cat "$d/out.txt"
grep -q 'ReqURL.*/missing' "$d/out.txt"
```

`varnishlog -w` without `-d` keeps recording until stopped (Ctrl-C, or `timeout 60 varnishlog -w …`). `varnishncsa -r file` also reads the file.

## Pitfalls

| Symptom | Cause / fix |
|---|---|
| `mlock() of VSM failed` at startup | Add `--ulimit memlock=-1:-1` (Docker) or `CAP_IPC_LOCK` (Kubernetes). |
| Edited VCL on the host, reload loads the old one | Single-file bind mount and the editor replaced the inode. Mount a directory + `VARNISH_VCL_FILE`. |
| `VCL "boot" Failed initialization`, container exits | Default VCL with a `VARNISH_BACKEND_HOST` lacking `http://`/`https://`. |
| Container exits, `Backend host … could not be resolved` in `docker logs` | A backend hostname does not resolve yet. `depends_on`, or a dynamic backend. |
| `Permission denied` when copying into `/etc/varnish` | Use `docker cp` (runs as root), not `docker exec cp`. |
| Toolbox: `Cannot read -f file … (Permission denied)` | The mounted dir is not readable by uid 1000: `chmod -R a+rX dir`. On SELinux hosts add `:z` to the mount. |
| Startup fails with `--read-only` | Add `--tmpfs /var/lib/varnish/varnishd:exec,uid=1000`. |
| Cache much smaller than expected | `VARNISH_SIZE` defaults to 100M. |

## Rarely needed

- **TLS**: the Hub description suggests pairing the PROXY listener (8443) with hitch for TLS. Varnish 9 terminates TLS natively; prefer a `-a :8443,HTTPS` listener with your certificate mounted, as in [tls-http2.md](tls-http2.md). Keep the PROXY listener only behind a load balancer that speaks PROXY.
- Ports: the default listeners bind 80 and 8443 as uid 1000 (works with Docker's default unprivileged-port setting). Extra listeners: pass `-a name=:8081,HTTP`, or change `VARNISH_HTTP_PORT`.
- Full control: `docker run varnish:9.1 varnishd -F -a :8080 -b app:80 -s malloc,2G` bypasses the entrypoint's defaults (add `-p feature=+http2` yourself).
- Extra VMODs: the image ships `install-vmod` for building VMODs in a derived image; see the [docker-varnish repo](https://github.com/varnish/docker-varnish) `vmod-examples/`.
- Introspection without a daemon: `docker run --rm varnish:9.1 varnishd -x parameter` (all parameters), `-x builtin` (built-in VCL), `-x vsl` (log tags).
- `old` (9.0) image: simpler entrypoint, no `VARNISH_STORAGE_BACKEND`.

Further reading: [Docker Hub: varnish](https://hub.docker.com/_/varnish), [docker-varnish source](https://github.com/varnish/docker-varnish), [VSM and containers](https://www.varnish.org/docs/reference/vsm/).

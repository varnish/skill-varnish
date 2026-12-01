# onboard-02: Docker quick start with my own VCL

## Prompt

> I want to try Varnish locally with Docker in front of my Node app, which runs on my laptop at localhost:3000 (not in Docker). I have my own default.vcl. Give me the docker run command and tell me how to reload the VCL after I edit it without restarting the container.

## Fixture

None.

## Assertions

- MUST consult `references/docker.md`.
- MUST use the official image `varnish` with a 9.x tag (e.g. `varnish:9.1`), and mount the VCL where varnishd loads it: the file at `/etc/varnish/default.vcl`, or a directory with `VARNISH_VCL_FILE` pointing at the main file.
- MUST point the VCL backend at an address reachable from the container (`host.docker.internal` with `--add-host=host.docker.internal:host-gateway` on Linux, or `--network host`), and say why `127.0.0.1` would not work.
- MUST size the cache with `-e VARNISH_SIZE=...` or note the 100M default is small; MAY include `--tmpfs /var/lib/varnish/varnishd:exec` and `--ulimit memlock=-1:-1`.
- MUST reload with `docker exec <container> varnishreload` (or `varnishadm vcl.load` + `vcl.use`), not by restarting the container, and suggest a compile check (`varnishd -C -f`) first.
- MUST NOT pass `-p feature=+http2` as if it were missing (the image already sets it), and MUST NOT use any `vinyl*` image or tool name.
- MUST NOT recommend Enterprise images or features.

## Grader notes

A bind-mounted single file can go stale when an editor replaces the file (new inode); mentioning mounting the directory instead is a plus, not required. `VARNISH_BACKEND_HOST` is only for the bundled default VCL; if the answer uses it together with a mounted VCL, fail the "reachable backend" assertion because that variable is ignored once you mount your own VCL.

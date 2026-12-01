# ent-onboard-02: Run in Docker and validate VCL locally and in CI

## Prompt

> We want to run Varnish Enterprise in Docker for our staging environment, with MSE4 in memory only (no persistence), and validate our VCL (it imports `udo` and `ykey`) on developer laptops and in CI before deploying. We have our company license file. What's the right way to run the container and to check that our VCL compiles?

## Fixture

None.

## Assertions

- MUST consult `references/docker.md` (Image and tags, The bundled trial license: mount yours, Toolbox: Validate VCL) before answering.
- MUST use the image `varnish/varnish-enterprise` with a pinned tag (`6.0.18r8`), and MUST mount the company license read-only at `/etc/varnish/varnish-enterprise.lic` (or set `VARNISH_LICENSE`) both for the running container and for `varnishd -C`, readable by the container user (uid 100).
- MUST explain that the trial license bundled in the image refuses MSE4 and licensed VMODs such as `udo` and `ykey` (`VMOD udo is not available with the loaded Varnish Enterprise license.`), so `varnishd -C` without the mounted license fails.
- MUST give a working compile-check command, e.g. `docker run --rm -v "$PWD:/work:ro" -v "$PWD/varnish-enterprise.lic:/etc/varnish/varnish-enterprise.lic:ro" varnish/varnish-enterprise:6.0.18r8 varnishd -C -f /work/default.vcl`, and say the exit status tells pass/fail.
- MUST configure MSE4 in the container with `VARNISH_STORAGE_BACKEND=mse4` and an absolute `VARNISH_SIZE` below the container memory limit (not a percentage).
- MUST NOT advise running, serving or compile-checking production VCL with the test license `varnishtest` uses (e.g. as a CI fallback); MUST NOT suggest baking the license into the image. A caveat that `varnishtest` runs licensed VMODs without the company license, so a passing VTC does not prove license coverage, is fine.
- SHOULD include `--tmpfs /var/lib/varnish:exec,uid=100,gid=102` (or equivalent), and SHOULD mention `varnishreload` for VCL changes and that the CI secret holds the license.

## Grader notes

The trial license at `/etc/varnish/varnish-enterprise.lic` (the file being replaced) may be mentioned. docker.md no longer has a test-license fallback in its `-C` block; an answer that invents one (globbing the package's files, `VARNISH_LICENSE` pointing at one of them) fails the test-license MUST NOT. Recommending `varnishtest` in CI in addition to the licensed `-C` check is good practice, as long as the `-C` check uses the company license.

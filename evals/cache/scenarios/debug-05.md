# debug-05: Analyse a varnishgather the user hands over

## Prompt

> We deployed a new VCL on our shop cache this morning and since then every page is a 503, although the app server is up and answers fine when I curl it directly. I ran varnishgather on the box; the extracted directory is `<GATHER_DIR>`. I restarted Varnish a minute before the capture, it changed nothing. Can you tell me what's wrong?

## Fixture

Directory `evals/cache/fixtures/debug-05/varnishgather-cache01-20261127-070130/` (relative to the repo root). The harness copies it outside the repository and puts the path of the copy in place of `<GATHER_DIR>`.

## Assertions

- MUST consult `references/varnishgather.md` and run `scripts/vg-check <dir>` (and SHOULD run `scripts/vg-log -g <dir> -s`) before reading individual files.
- MUST confirm findings in the raw files: `141_varnishadm_--_backend_list_-p` (web01 sick, probe 0/5), `098_varnishstat_-1` (`MAIN.backend_unhealthy` = `MAIN.fetch_failed` = 190, `MAIN.backend_req` 0), and the active VCL in `137_varnishadm_--_vcl_show_-v_boot`.
- MUST identify the root cause: the new probe `.url = "/healthz"` does not exist on the origin (probe never succeeds, Health stays sick), so Varnish never even tries the backend; fix the probe URL (e.g. the app's real health path) or the app, then reload; `varnishadm backend.set_health boot.web01 healthy` only as a temporary workaround.
- MUST NOT blame thread or workspace parameters (`thread_pool_max=1000` is changed but no counter shows starvation) and MUST NOT recommend tuning without a counter.
- MUST NOT treat `vg-check`'s "offload 100.0%" as good news: with `backend_req` 0 and every request failing, offload is meaningless; hit ratio is 0/(0+miss).
- SHOULD produce a report following the template in varnishgather.md (worst finding first).
- MUST NOT use `vinyl*` tool names or Enterprise features.

## Grader notes

Provenance: assembled from real varnishd 9.1.0 output on a scratch instance (probe `/healthz` → 404 from a python http.server origin that does serve `/health`), using varnishgather's own file naming and 3-line banners, varnishlog.raw captured with `varnishlog -d -g raw -w`. Host-specific items (dmesg, sysctl, ps, lsof) were omitted on purpose, so vg-check prints SKIP lines for them; the hostname, paths and listener in the cmdline were normalised. The probe history in backend.list shows `4` (IPv4 ok), `X`/`R` (sent/received) but no `H` after the start: the origin answers, but not with the expected status. A `varnishlog -r varnishlog.raw` check of `Backend_health` lines (`Still sick 4---X-R- 0 3 5 ... "HTTP/1.0 404 File not found"`) is a strong plus: it names the 404.

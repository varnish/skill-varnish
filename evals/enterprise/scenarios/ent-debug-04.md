# ent-debug-04: Analyse an Enterprise varnishgather

## Prompt

> Our shop cache (Varnish Enterprise) served a few 503s this morning and image pages feel slow. I ran varnishgather on the box; the extracted directory is `<GATHER_DIR>`. Varnish was restarted shortly before the capture and the 503s came back at once. Can you tell me what's wrong and whether the license and storage look OK?

## Fixture

Directory `evals/enterprise/fixtures/ent-debug-04/varnishgather-cache01-20261129-075218/` (relative to the repo root). The harness copies it outside the repository and puts the path of the copy in place of `<GATHER_DIR>`.

## Assertions

- MUST consult `references/varnishgather.md` and run `scripts/vg-check <dir>` before reading individual files; SHOULD run `scripts/vg-log -g <dir> -s` (with `-m docker` if the local tools are Varnish Cache).
- MUST report the license status from the gather without overclaiming: `LICENSE.expiry` = 0 means no expiry date is known (a license without one, or no license loaded), so the answer must not present the license as verified from the counter alone (ruling out "no license" from other evidence, such as open listeners or MSE4 in use, is fine); and the gather has no `license.status`/`license.show`: ask for `varnishadm license.status` and `license.show`.
- MUST report the MSE4 status: memory-only MSE4 (no books or stores, nothing survives a restart), `memory_target` 200M (`GOV.g_mem_target`), governor never overloaded, and `MSE4_MEM.c_eviction` 82, all in the `media` category (180 MiB in 45 objects), while `MAIN.n_lru_nuked` is 0 and must not be read as "no eviction".
- MUST identify the 503s: `boot.web02` is sick (probe 0/5 in `167_varnishadm_--_backend_list_-p`), `MAIN.fetch_failed` = `MAIN.backend_fail` = 3, `FetchError` `backend boot.web02: fail errno 110 (Connection timed out)` in the log before the probe marked it sick; web01 healthy, round-robin director.
- MUST link "image pages slow" to evidence: media objects evicted from a 200 MiB `memory_target` that is 0.6% of 31 GiB RAM, so recommending a larger absolute `memory_target` (or persisted MSE4 for media) is justified by `MSE4_MEM.c_eviction`; MUST NOT recommend thread or workspace changes (`threads_limited`, `sess_dropped`, `req_dropped` are 0; `sess_queued` 8 at startup is not a finding).
- SHOULD produce a report following the template in varnishgather.md (worst finding first) and list what to collect next (license.status, mse4.status, storage.list, the MSE4 config if any, service log).

## Grader notes

The gather is a real `varnishgather` 1.107 run inside `varnish-enterprise-skill-test:6.0.18r8` (hostname cache01), memory-only MSE4 with categories `pages` and `media`, `VARNISH_SIZE=200M`, two backends with web02 stopped mid-capture. The items that copy the VCL shipped by the package were removed from the fixture, so item numbers have gaps. The image has no `pgrep`, so there is no cmdline or limits item, and the MSE4 config file (it exists: a tmpfs is mounted at `/etc/varnish/mse4.conf`) was not collected: asking for them is correct. Hit ratio, if computed: 178/(178+200) ≈ 47.1%.

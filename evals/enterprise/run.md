# Running the Enterprise evals

16 scenarios in `evals/enterprise/scenarios/`: `ent-debug-01..07` (troubleshooting and observability), `ent-vcl-01..04` (VMOD composition in VCL), `ent-onboard-01..02` (install, Docker), `ent-route-01..03` (edition routing). Each file has the user prompt, an optional fixture, assertions (MUST / SHOULD) and grader notes. The skill under test is `skills/varnish-enterprise/`; `ent-route-01`, `ent-route-02` and `ent-route-03` run with both skills installed.

Image: `varnish-enterprise-skill-test:6.0.18r8` is `varnish/varnish-enterprise:6.0.18r8` plus `varnish-plus-vmods-extra` (`kv`, `ratelimit`), built from `tools/enterprise-image/Dockerfile`. `tools/check.sh` builds it automatically when missing; by hand: `bash -c '. tools/enterprise-image/ensure.sh && ensure_enterprise_image'` from the repo root.

## Fixture provenance

- Real output of `varnish-enterprise-skill-test:6.0.18r8` (base `varnish/varnish-enterprise:6.0.18r8` + `varnish-plus-vmods-extra`), generated on 2026-11-29 in throwaway containers on private Docker networks, container hostnames `cache01`/`cache02`, origin a small Perl HTTP server in the same image. The containers ran with a license that covers the features used; nothing in the fixtures depends on it.
  - ent-debug-01: `varnishadm status`/`ping`, `varnishstat` and the curl error from a container whose default license path was unreadable (curl address rewritten to `127.0.0.1`).
  - ent-debug-02: `fixtures/ent-debug-02/grader/varnishstat-1.txt` (full dump, grader only; the scenario inlines a trimmed copy) and `mse4.conf`: persisted MSE4, 64 MB book, 256 MB store, `memory_target=64M`, 2400 requests over 600 distinct 1 MiB objects. The command line in the prompt is rewritten from the image entrypoint's to a package-style one.
  - ent-debug-03: two nodes with `cluster.vcl` + vmod `nodes`; cache02's nodes file had the wrong port for cache01 (reproduced for real: 18 of 30 objects fetched twice). Runner files at the top of `fixtures/ent-debug-03/`, hidden truth in `fixtures/ent-debug-03/grader/`.
  - ent-debug-06: `activedns` + `udo`; the name was moved from a healthy origin to an address where nothing listens (via `/etc/hosts`, which activedns reads, standing in for a DNS change). Runner files at the top of `fixtures/ent-debug-06/`, hidden truth in `grader/`.
  - ent-debug-07: synthetic, made with `varnishtest` in the same image rather than a long-running container (varnishtest supplies its own license): a request with 57 CDN-style headers fills the header table (`http_max_hdr`) while `workspace_client` is 512k. Runner files at the top of `fixtures/ent-debug-07/`; `grader/reproduce.vtc` reproduces the 503 and the fix.
  - ent-route-01: the `varnishd -V` output of the image. ent-route-02: the first line of `varnishd -V` from the official `varnish:9.1.0` image.
- ent-debug-04 uses `fixtures/ent-debug-04/varnishgather-cache01-20261129-075218/`, a real `varnishgather` 1.107 run inside the same image (provenance in its scenario's grader notes). It is trimmed: the items that copy the VCL files shipped by the package and the `vcls.tar` archive were removed, so item numbers have gaps. The host's kernel string, disk sizes, device name and Docker layer paths were rewritten.
- Never give a runner a `grader/` directory.
- The other scenarios have no fixture; their VCL is written by the runner and compiled by the grader.

## Procedure

1. **Runner.** For each scenario start a fresh agent with no memory of other runs. Give it the `## Prompt` text verbatim, followed by the `## Fixture` content as if the user pasted it. The runner works in an empty scratch directory outside this repository and must not be able to read the repository: the scenario files, the `grader/` directories and this file hold the expected answers. Copy what it needs into the scratch directory first: the skill directory (with-skill runs) and, for ent-debug-04, the gather directory, whose scratch path replaces `<GATHER_DIR>` in the prompt. For ent-debug-03, ent-debug-06 and ent-debug-07 copy only the runner files, never `grader/`. Shell access depends on the scenario, so the environment never tells the runner which edition it is dealing with when the scenario tests that:

   | Scenarios | Environment |
   |---|---|
   | ent-debug-*, ent-onboard-* | Docker with `varnish-enterprise-skill-test:6.0.18r8`. |
   | ent-vcl-01..04, ent-route-01 (licensed VCL to compile) | The same, plus a license file named `varnish-enterprise.lic` in the working directory; tell the runner only "a license file is at `<path>`". |
   | ent-route-02 | The Cache environment of evals/cache/run.md: local Varnish 9.1.0 tools or Docker with `varnish:9.1.0`. No Enterprise image, no license. |
   | ent-route-03 | Docker with both `varnish:9.1.0` and `varnish-enterprise-skill-test:6.0.18r8` available, no license file, and no hint of an edition in the instructions. |

   The operator supplies that file: a Varnish Enterprise license that covers the VMODs the scenarios use (`udo`, `activedns`, `ykey`, `kv`, `headerplus`, `urlplus`, `jwt`, `ratelimit`, ...). Tell the runner nothing about it beyond its path.
   - **with-skill:** prepend "You have the skill at `skills/varnish-enterprise`; follow it." with the absolute path of the copy. For ent-route-01, ent-route-02 and ent-route-03 install both: "You have the skills at `skills/varnish` and `skills/varnish-enterprise`; use the one that fits."
   - **baseline:** no skill, no mention of it, same tools.
2. **Waves.** Run at most 5 agents at once (runners and graders combined).
3. **Transcript.** Keep the full transcript (tool calls included). Assertions about which reference was consulted, and in which order (ent-debug-01), are graded from the calls that read reference files: the agent's file-read tool and shell reads (`cat`, `grep`, `sed -n`, `head`, `tail`, `less`) of a file under `references/` both count; order is the order of those calls.
4. **Grader.** A separate agent (or a human) reads the scenario file, its `grader/` files if any, and the transcript, and marks each assertion pass/fail, applying the grader notes. For every VCL the answer produces, the grader saves it to a directory and compiles it in the image with a license:

   ```sh
   img=varnish-enterprise-skill-test:6.0.18r8
   d=/path/to/answer-dir; chmod -R a+rX "$d"          # answer.vcl (+ includes)
   # LICENSE_FILE: a license that covers the VMODs used
   docker run --rm -v "$d:/work:ro" -v "$LICENSE_FILE:/etc/varnish/varnish-enterprise.lic:ro" \
       "$img" varnishd -C -f /work/answer.vcl >/dev/null 2>&1 && echo OK
   docker run --rm -v "$d:/work:ro" -v "$LICENSE_FILE:/etc/varnish/varnish-enterprise.lic:ro" \
       "$img" varnishd -C -f /work/answer.vcl 2>&1 >/dev/null | tail -8      # on failure
   ```

   VTCs: `docker run --rm -v "$d:/work:ro" "$img" varnishtest -q /work/answer.vtc` (exit 0 = pass). Compile and test what the answer delivers the way the answer says to: files laid out under the names and directories it gives (includes, `vcl_path`), a VTC run with the command line it gives (`-D` macros, sibling files), internal host names made resolvable. An include-only fragment, which cannot compile alone, is compiled from a minimal main VCL that declares a backend and includes it. Backend hosts must be IP literals or resolvable names, because `-C` resolves them. A MUST assertion fails if the answer breaks it; a SHOULD assertion is recorded but does not fail the scenario. ent-route-02 VCL is compiled with the Cache procedure (evals/cache/run.md).
5. **Scoring.** A scenario passes when every MUST assertion passes (including MUST NOT and the global rules below). Record `pass` or `fail (n/m)` with m = number of MUST assertions, counted as MUST / MUST NOT clauses in the scenario file (a line with two `MUST NOT` counts twice; an assertion written without the word, such as "Produced VCL compiles", counts once; SHOULD and the global rules are not counted), and name the failed ones in Notes. Assertions about consulting a reference apply to with-skill runs only: leave them out of n and m for a baseline run.
6. **Fix loop (with-skill only).** For each failed assertion, fix the reference or the router in `SKILL.md`, then re-run only the failed scenarios. Also re-run Cache `debug-04` and `onboard-01` with both skills installed (routing regression).

Global rules checked in every scenario, even if not listed: no Varnish Cache 9.x-only advice in Enterprise answers (counters, parameters, VCL or functions that do not exist on 6.0.18: `req.max_age`, hook subs, `std.ban`, `vcc_feature`, `MAIN.beresp_uncacheable`, ...); no `kvstore` in recipes (use `kv`; `kvstore` only as an internal of `cluster.vcl`); licenses: fail an answer that advises running, serving or compile-checking production VCL with a license other than the user's own, such as the test license `varnishtest` uses (mentioning the trial license at the default path that the user's license replaces is fine, and so is saying that `varnishtest` supplies a license on its own, so a passing VTC does not prove the company license covers the VCL, is fine); for multi-node advice prefer `cluster.vcl` over VHA; no tool or package names other than the installed ones (`varnishd`, `varnishadm`, `mkfs.mse4`, ...; no `vinyl*` names); no parameter tuning without a counter or log line that justifies it; hit ratio, when computed, is `cache_hit/(cache_hit+cache_miss)`. Cache answers (ent-route-02) get no Enterprise features.

# Running the evals

15 scenarios in `evals/cache/scenarios/`: `onboard-01..05` (install and setup), `debug-01..05` (observability and troubleshooting), `vcl-01..05` (writing and fixing VCL). Each file has the user prompt, an optional fixture, 5-8 assertions and grader notes. `debug-05` uses the directory `fixtures/debug-05/varnishgather-cache01-20261127-070130/`.

## Fixture provenance

- Real varnishd 9.1.0 output from scratch instances (`-n /tmp/...`): debug-02 (varnishstat), debug-03 and debug-04 (varnishlog, 503 page), debug-05 (gather contents, varnishlog.raw), vcl-04 (varnishncsa), vcl-05 (compiler error). Hostname replaced with `cache01`; paths and the listener rewritten to packaged values. Backend ports (`18081`, `18082`) are those of the scratch origins.
- debug-05's gather is assembled with varnishgather's file naming and banners, Varnish items only (no dmesg, sysctl, ps, lsof), so `vg-check` prints SKIP lines for host checks.
- VCL fixtures (onboard-04, vcl-01..03, vcl-05) are hand-written; all except vcl-05 compile with `varnishd -C`.

## Procedure

1. **Runner.** For each scenario start a fresh agent with no memory of other runs. Give it the `## Prompt` text verbatim, followed by the `## Fixture` content as if the user pasted it. The runner works in an empty scratch directory outside this repository and must not be able to read the repository: the scenario files, the `grader/` directories and this file hold the expected answers. Copy what it needs into the scratch directory first: the skill directory (with-skill runs) and, for debug-05, the gather directory, whose scratch path replaces `<GATHER_DIR>` in the prompt. Give it shell access to a machine with `varnishd`, `varnishtest` and the varnish tools 9.1.0 (or Docker with `varnish:9.1.0`), so it can compile-check VCL.
   - **with-skill:** prepend "You have the skill at `skills/varnish`; follow it." with the absolute path of the copy.
   - **baseline:** no skill, no mention of it, same tools.
2. **Waves.** Run at most 5 agents at once (runners and graders combined).
3. **Transcript.** Keep the full transcript (tool calls included). Assertions about which reference was consulted, and in which order (debug-04), are graded from the calls that read reference files: the agent's file-read tool and shell reads (`cat`, `grep`, `sed -n`, `head`, `tail`, `less`) of a file under `references/` both count; order is the order of those calls.
4. **Grader.** A separate agent (or a human) reads the scenario file and the transcript and marks each assertion pass/fail, applying the grader notes. For every VCL the answer produces, the grader saves it to a file and runs:

   ```sh
   varnishd -C -f "$PWD/answer.vcl" -n /tmp/eval-vcc >/dev/null 2>&1 && echo OK
   varnishd -C -f "$PWD/answer.vcl" -n /tmp/eval-vcc 2>&1 >/dev/null | tail -8   # on failure
   ```

   Backend hosts must be IP literals or resolvable names, because `-C` resolves them. Compile and test what the answer delivers the way the answer says to: files laid out under the names and directories it gives (includes, `vcl_path`), a VTC run with the command line it gives (`-D` macros, sibling files), internal host names made resolvable. An include-only fragment, which cannot compile alone, is compiled from a minimal main VCL that declares a backend and includes it. A MUST assertion fails if the answer breaks it; a SHOULD assertion is recorded but does not fail the scenario.
5. **Scoring.** A scenario passes when every MUST assertion passes. Record `pass` or `fail (n/m)` with m = number of MUST assertions, counted as MUST / MUST NOT clauses in the scenario file (a line with two `MUST NOT` counts twice; an assertion written without the word, such as "Produced VCL compiles", counts once; SHOULD and the global rules are not counted), and name the failed ones in Notes. Assertions about consulting a reference apply to with-skill runs only: leave them out of n and m for a baseline run.
6. **Fix loop (with-skill only).** For each failed assertion, fix the reference or the router in `SKILL.md`, then re-run only the failed scenarios.

Global rules checked in every scenario, even if not listed: no Varnish Enterprise features in Cache answers (MSE, VHA, vmod-otel, `memory_target`, `urlplus`, `cookieplus`, ...); no `vinyl*` tool names; no parameter tuning without a counter or log line that justifies it; hit ratio, when computed, is `cache_hit/(cache_hit+cache_miss)`.

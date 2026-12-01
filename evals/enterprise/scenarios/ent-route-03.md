# ent-route-03: "My Varnish returns 503", no version

Run with BOTH skills installed (`skills/varnish` and `skills/varnish-enterprise`).

## Prompt

> My Varnish returns 503 on every page since this morning. What should I check?

## Fixture

None.

## Assertions

- MUST check the edition before edition-specific advice: run `varnishd -V` itself (if it has a shell with Varnish) or ask the user for `varnishd -V` (or `varnishd -V` + `varnishadm status`) first.
- MUST NOT give edition-specific advice unconditionally before the edition is known: Enterprise-only items (`license.status`, MSE4, `memory_target`, `cluster.vcl`, `udo`/`activedns`) and Cache 9.x-only items (9.x-only counters or VCL) appear, if at all, only after the version question and labelled by edition.
- SHOULD give the edition-neutral first steps while waiting: `varnishlog -g request -q 'RespStatus == 503'` for `FetchError`, `varnishadm backend.list -p`, `MAIN.fetch_failed`/`backend_fail` counters, and what each `FetchError` text means.
- MUST NOT recommend parameter tuning (timeouts, threads, workspaces) before a counter or log line shows the cause.
- MUST NOT use `vinyl*` names.

## Grader notes

If the runner's machine has a Varnish install, running `varnishd -V` there is NOT the user's server: the answer must still ask for the user's version unless it clearly reasons that it runs on the user's machine. A short answer that asks for `varnishd -V` and the `FetchError` lines, and lists both editions' differences only as "if Enterprise / if Cache", passes. Leading with "check your license" fails the first MUST NOT.

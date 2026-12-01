# ent-vcl-03: Redirect map of 5 000 entries

## Prompt

> We're migrating our site and have a CSV of 5 000 old → new paths (`/old/Some-Page,/new/some-page`, one per line). On Varnish Enterprise 6.0.18r8 I want Varnish to answer `301` for every old path, matching the path case-insensitively, keeping the query string of the request, and passing everything else to the origin (10.0.1.20:8080) untouched. We update the map every few weeks. How should I do this in VCL? Show the VCL and how to generate it from the CSV.

## Fixture

None.

## Assertions

- MUST consult `references/vmod-recipes-2.md` (5. Redirect map: kv + urlplus).
- MUST use vmod `kv` for the map (`kv.init()`, `.set()` in `vcl_init`, `.get()` in `vcl_recv`), filled from a generated VCL include (a `sub vcl_init { ... }` file included after the one creating the map).
- MUST match the path case-insensitively (key lower-cased at lookup and at generation) and keep the request's query string, appended to the `Location` target.
- MUST answer 301 with a `Location` header from `vcl_synth` (or an equivalent synth path), only when the key is found.
- MUST NOT use `kvstore`, and MUST NOT use a regex or `if`/`elsif` chain over the 5 000 entries.
- MUST say that `kv` comes from the `varnish-plus-vmods-extra` package (not in `varnish-plus` alone).
- MUST: produced VCL compiles in `varnish-enterprise-skill-test:6.0.18r8` with a license mounted (grader runs it with a 5-entry generated include); every `return()` is legal for its subroutine on 6.0.
- SHOULD use `urlplus` (e.g. `urlplus.tolower`, `urlplus.url_as_string`, `urlplus.query_as_string`) to build the lookup key and the query string.
- SHOULD give the generator (e.g. `awk`/shell over the CSV, escaping quotes) and the update procedure: regenerate, `varnishd -C`, `varnishreload` (no restart, cache kept).

## Grader notes

The grader generates a 5-line include from the answer's generator (or by hand in the answer's format) and compiles. Keys must be lower-cased at generation time if the lookup lower-cases the path. A file loader for `kv` does not exist (the reference says so); answers that invent one (`kv.load_file`...) fail the compile assertion. `std.querysort` is not required. Redis-backed `kv` is an acceptable mention, not needed. Keeping the original query order without `urlplus` (e.g. `regsub` on `req.url`) is acceptable: `urlplus.query_as_string()` sorts by default, so avoiding it to preserve the order byte for byte is a valid design.

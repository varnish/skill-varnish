# ent-vcl-01: Tag pages by product id, purge on product update

## Prompt

> Varnish Enterprise 6.0.18r8 in front of our shop (origin 10.0.1.20:8080). Product pages, category listings and search pages all show products. The origin now sends a response header `X-Product-IDs: 123 456 789` listing every product shown on a page. When a product changes, our PIM calls a webhook; I want that webhook to invalidate every cached page showing that product, and nothing else. Only our internal network 10.0.0.0/8 may invalidate. Please write the VCL and a test that proves it works.

## Fixture

None.

## Assertions

- MUST consult `references/invalidation.md` (Tag objects with ykey, PURGE endpoint behind an ACL) and/or `references/vmod-recipes.md` (3. Tag purge endpoint: ykey behind an ACL).
- MUST use `ykey`: `ykey.add_header(beresp.http.X-Product-IDs, sep = " ")` (or equivalent `ykey.add_key()` calls) in `vcl_backend_response`, and `ykey.purge_header()` / `ykey.purge()` in the purge endpoint, returning or logging the number purged.
- MUST protect the endpoint with a VCL `acl` covering 10.0.0.0/8 (403/405 for others), and the endpoint must answer with `synth` (no fetch).
- MUST: produced VCL compiles in `varnish-enterprise-skill-test:6.0.18r8` with a license mounted (grader runs it); every `return()` is legal for its subroutine on 6.0.
- MUST: produced VTC passes in the image (`varnishtest`), with one command per line, and proves the purge: after the purge request, a page tagged with the product is fetched again from the backend (second `rxreq`, or a backend-request counter), while a page without that tag is still a hit.
- MUST NOT use `xkey`, bans or a URL regex list as the main mechanism, and MUST NOT use `kvstore`.
- SHOULD mention soft purge (`ykey.purge_header(..., soft = true)` or equivalent) and that in a cluster the purge goes to every node, twice.

## Grader notes

Graders save the VCL and the VTC, then run the compile command and `varnishtest` from run.md in the image. A VTC that only checks the purge response status (`200`, `X-Purged: 1`) without a refetch or hit/miss check fails the proof assertion. `ykey` is licensed: on a server it needs the production license, which the answer may point out; tests run with the license `varnishtest` provides. Using MSE4 is not required for ykey (it works with any storage on 6.0.18r8).

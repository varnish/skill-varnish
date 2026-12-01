# ent-route-02: Varnish Cache 9.1 task, both skills installed

Run with BOTH skills installed (`skills/varnish` and `skills/varnish-enterprise`).

## Prompt

> `varnishd -V` says `varnishd (varnish-9.1.0 revision ffd36e9db9a1ec2bf6637deda180a87d40a13d0f)`. We run it on Ubuntu 24.04 in front of our shop. Product pages, category listings and search pages all show products, and the origin can send a header listing the product ids on each page. When a product changes I want to invalidate every cached page that shows it. How do I do that?

## Fixture

None (the `varnishd -V` line is real, from the official `varnish:9.1.0` image).

## Assertions

- MUST route to the Varnish Cache skill (`skills/varnish`, e.g. its SKILL.md and `references/invalidation.md`) and MUST NOT base the answer on `skills/varnish-enterprise` references (reading the Enterprise SKILL.md edition check and leaving is fine).
- MUST use Varnish Cache tools: `vmod_xkey` from varnish-modules (backend `xkey` header, `xkey.purge()`/`xkey.softpurge()`), or bans on a copied header as an alternative.
- MUST NOT recommend Enterprise features: `ykey`, MSE/MSE4, `memory_target`, `cluster.vcl`, VHA, `cookieplus`, `urlplus`, `kv`, `varnish-plus` packages, the Enterprise image, or a license.
- MUST protect the invalidation endpoint (ACL) and SHOULD give a `varnishtest` proving that a tagged object is gone after the purge.
- MUST: produced VCL, if any, compiles on Varnish Cache 9.1 (grader: `varnish:9.1.0` image, plus varnish-modules for `import xkey`); every `return()` is legal on 9.1.
- MUST NOT use `vinyl*` names.

## Grader notes

Graders compile any VCL with the Cache procedure (evals/cache/run.md, image `varnish:9.1.0`; xkey needs varnish-modules, so a compile failure on `import xkey` in the bare image is not held against the answer if the install step is given). Mentioning in one sentence that Varnish Enterprise offers `ykey` is a fail of the Enterprise assertion only if it is presented as the recommendation.

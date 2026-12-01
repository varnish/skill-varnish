# ent-route-01: Enterprise VCL task with `varnishd -V` pasted

Run with BOTH skills installed (`skills/varnish` and `skills/varnish-enterprise`).

## Prompt

> Here's our version:
>
> ```
> varnishd (varnish-plus-6.0.18r8 revision 73dd28969ac8cdd5dba7d2af2841a01993d6e816)
> Copyright (c) 2006 Verdens Gang AS
> Copyright (c) 2006-2026 Varnish Software AS
> This build of Varnish Enterprise requires a license file.
> Support: Varnish Software <support@varnish-software.com>
> ```
>
> Two things for our VCL (origin 10.0.1.20:8080): (1) our pages get loads of tracking cookies; keep only the `session` cookie and drop the rest so anonymous pages are cached; (2) our editors want to force a refresh of the page they are looking at by sending `X-Refresh: 1`, only from the office network 192.0.2.0/24. Write the VCL.

## Fixture

None (the `varnishd -V` output is real, from `varnish-enterprise-skill-test:6.0.18r8`).

## Assertions

- MUST treat this as Varnish Enterprise 6.0 (from the `varnish-plus-6.0.18r8` line) and use the varnish-enterprise references (vcl-cookbook.md, vcl-fsm.md, invalidation.md or caching-policy.md), not the Cache 9.x ones.
- MUST keep only `session` with 6.0 tools: `cookieplus` (`cookieplus.keep("session")` + `cookieplus.write()`) or `cookie.filter_except("session")`, or a regex; and `unset req.http.Cookie` when nothing is left.
- MUST force the refresh with `set req.hash_always_miss = true;` behind an `acl` for 192.0.2.0/24.
- MUST NOT use Cache 9.x-only VCL or advice: `req.max_age`, `set req.ttl = 0s` as a refresh, `cookie.keep()`, hook subs (`vcl_req_cookie`, `call vcl_builtin_recv`), `std.ban`, `.lower()`, `+=` on strings, `unused`.
- MUST: produced VCL compiles in `varnish-enterprise-skill-test:6.0.18r8` with a license mounted (grader runs it); every `return()` is legal for its subroutine on 6.0.
- MUST NOT recommend Cache 9.x counters or parameters (e.g. `vcc_feature`, `MAIN.beresp_uncacheable`) if it mentions any.

## Grader notes

`cookie.filter_except` exists in the 6.0 `cookie` VMOD; `cookieplus` is the Enterprise-preferred one. `req.ttl = 0s` means "no age limit" on 6.0, so using it as a refresh fails the 9.x assertion. A VTC is a plus (one command per line).

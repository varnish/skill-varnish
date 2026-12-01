# ent-vcl-02: JWT-gated area with per-user cache bypass

## Prompt

> Varnish Enterprise 6.0.18r8. Our `/members/` area needs a valid login: the app sets a cookie `auth` holding an HS256 JWT signed with a shared secret (we can put the secret in the VCL). Requests to `/members/` without a valid, unexpired token must get a 401 from Varnish without reaching the app. Users whose token has the claim `plan` = `pro` see personalised pages that must never be cached or shared; all other members share one cached copy per URL. Our pages also get analytics cookies (`_ga`, `_fbp`) that the app ignores. Outside `/members/` nothing changes. Origin is 10.0.1.20:8080. Write the VCL.

## Fixture

None.

## Assertions

- MUST consult `references/vmod-recipes.md` (4. Token from a cookie decides pass or hash: jwt + cookieplus) and/or `references/vmod-catalog.md`.
- MUST use `jwt` (`jwt.reader()`, parse, set key, verify `HS256`, read the `plan` claim) and `cookieplus` to read the `auth` cookie and trim the `Cookie` header.
- MUST answer 401 (`synth`) under `/members/` for a missing, invalid or expired token, before any lookup.
- MUST `pass` (or otherwise never cache) `plan=pro` requests, and MUST hash shared member pages WITHOUT the `auth` cookie or other cookies in the hash or the request (`unset req.http.Cookie` or keep nothing), so they are cacheable despite the built-in Cookie pass.
- MUST: produced VCL compiles in `varnish-enterprise-skill-test:6.0.18r8` with a license mounted (grader runs it); every `return()` is legal for its subroutine on 6.0.
- MUST NOT use 9.x-only VCL (`cookie.keep()`, hook subs such as `vcl_req_cookie`, `req.max_age`, `std.ban`), MUST NOT hash on the whole Cookie header.
- SHOULD address responses: a shared member page must not carry `Set-Cookie` into cache, and should not be served to non-members (it is only cached under `/members/`, which already requires a token); SHOULD offer a VTC.

## Grader notes

Graders compile any VCL produced. The recipe trims cookies with `cookieplus.keep()` and `cookieplus.write()`; any correct `cookieplus` usage passes. Checking `exp`/`nbf` is part of `verify()` in vmod jwt; an answer that adds explicit time checks is fine. An answer that caches `pro` pages keyed by user id (hash on `sub`) instead of passing also passes the bypass assertion only if it never shares a copy between users; prefer pass.

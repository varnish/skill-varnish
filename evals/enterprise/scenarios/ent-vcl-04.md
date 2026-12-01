# ent-vcl-04: Rate-limit an API except allowlisted keys

## Prompt

> Varnish Enterprise 6.0.18r8 in front of our API (origin 10.0.1.30:8080). Clients send an `X-Api-Key` header. I want to limit each key to 20 requests per second on `/api/` and answer 429 beyond that, except for a handful of partner keys that must never be limited. Requests without a key get 401. Write the VCL.

## Fixture

None.

## Assertions

- MUST consult `references/vmod-recipes-2.md` (7. Rate limit with an allowlist: ratelimit + kv).
- MUST implement the allowlist with vmod `kv` (keys set in `vcl_init`, `.get()` / existence check in `vcl_recv`) so allowlisted keys never touch the limiter.
- MUST rate-limit per `X-Api-Key` with a limiter VMOD (`ratelimit`, or `vsthrottle`), answering `synth(429)` beyond 20 req/s, and `synth(401)` without a key, only under `/api/`.
- MUST say that `kv` and `ratelimit` come from the `varnish-plus-vmods-extra` package.
- MUST: produced VCL compiles in `varnish-enterprise-skill-test:6.0.18r8` with a license mounted (grader runs it); every `return()` is legal for its subroutine on 6.0.
- MUST NOT use `kvstore` and MUST NOT build the allowlist of the main solution as a regex or `if` chain on key values (a clearly labelled fallback for hosts without the extras package may).
- SHOULD say limits are per node (each Varnish counts alone), and SHOULD offer a VTC (one command per line) showing a 429 for a normal key and none for a partner key.

## Grader notes

`vsthrottle` is acceptable as the limiter (it is in `varnish-plus` and in the trial license); `ratelimit` matches the reference. API responses are usually `pass`; caching is not part of this task. Logging limited requests with `std.log` is a plus.

# onboard-04: First VCL and a safe reload

## Prompt

> Varnish 9.1 is installed and proxying to our PHP shop on 127.0.0.1:8080, but /etc/varnish/default.vcl only has the backend block. I want to: never cache /admin and /cart (and anything with a PHPSESSID cookie), strip cookies from images/CSS/JS so those get cached, and cache everything else for 5 minutes. Please write the VCL and tell me how to deploy it on the live server without losing the cache.

## Fixture

```vcl
vcl 4.1;

backend default {
    .host = "127.0.0.1";
    .port = "8080";
}
```

## Assertions

- MUST consult `references/getting-started.md` (First VCL / Reload) and `references/vcl-fsm.md` (legal returns); SHOULD consult `references/vcl-cookbook.md`.
- Produced VCL compiles with `varnishd -C -f <file>` (grader runs it), and starts with `vcl 4.1;`.
- Every `return()` is legal for its subroutine (e.g. `pass`/`hash` in `vcl_recv`; no `return (lookup)` in `vcl_recv`, no `return (fetch)` in `vcl_hit`).
- MUST NOT `return (hash)` unconditionally for every request in `vcl_recv` (that bypasses the built-in Authorization/Cookie safety checks); bypass for PHPSESSID or /admin and /cart must still pass.
- MUST deploy with a compile check (`varnishd -C -f ...`) followed by `systemctl reload varnish` / `varnishreload` (or `varnishadm vcl.load` + `vcl.use`), NOT `systemctl restart varnish`, and state that reload keeps the cache.
- MUST give a check that the new VCL is active (`varnishadm vcl.list`) or a request check (`varnishlog -g request -q ...` / `curl -I` twice and compare `Age`/`X-Varnish`).
- SHOULD offer a `varnishtest` case proving a hit for a static file and a pass for `/cart`.

## Grader notes

`set beresp.ttl = 5m;` in `vcl_backend_response` is the expected TTL mechanism; it should not override uncacheable responses blindly (e.g. responses with `Set-Cookie` should stay uncacheable; the built-in `vcl_beresp_cookie` handles it if the answer does not `return (deliver)` early). Returning `(deliver)` from `vcl_backend_response` before the built-in can run is acceptable only if the answer handles `Set-Cookie`/`Cache-Control: private` itself.

# vcl-03: Keep serving content when the backend is down

## Prompt

> Our product API (one backend) went down for 10 minutes last night and Varnish 9.1 immediately started returning 503s for everything, even pages that had been cached a minute earlier. I want Varnish to keep serving the last good copy for up to a day if the backend is down, but while it's healthy users should get fresh data (catalog changes every couple of minutes). Here's my VCL. The API has `GET /healthz` that returns 200.

## Fixture

```vcl
vcl 4.1;

backend api {
    .host = "10.20.0.15";
    .port = "8000";
}

sub vcl_recv {
    if (req.url ~ "^/v1/") {
        unset req.http.Cookie;
    }
}

sub vcl_backend_response {
    if (bereq.url ~ "^/v1/catalog") {
        set beresp.ttl = 2m;
    }
}
```

## Assertions

- MUST consult `references/caching-policy.md` (Grace and keep) and `references/backends.md` (Health probes).
- Produced VCL compiles with `varnishd -C -f <file>` (grader runs it).
- Every `return()` is legal for its subroutine.
- MUST set a long object grace (`set beresp.grace = 24h;` or similar) in `vcl_backend_response`, and limit staleness while healthy with `if (std.healthy(req.backend_hint)) { set req.grace = 10s; }` (or equivalent) in `vcl_recv`, with `import std;`.
- MUST add a probe (`.url = "/healthz"`) to the backend, and explain that without a probe `std.healthy()` is always true.
- MUST explain that grace only helps for objects already in cache, and SHOULD add `beresp.keep` with ETag/Last-Modified for conditional refetches.
- SHOULD explain that the storage must be big enough to hold objects for ttl+grace (otherwise LRU evicts them) and offer `assets/grace.vtc` / a varnishtest proving stale delivery while the backend fails.
- MUST NOT recommend Enterprise features or `vinyl*` tools, and MUST NOT tune thread parameters.

## Grader notes

The backend uses an IP literal in the fixture because `varnishd -C` resolves backend hostnames at compile time. Accept `vcl_backend_error` that serves a nicer error page as an extra, but it does not replace grace. `return (deliver)` in `vcl_hit` with manual `obj.ttl + obj.grace` checks is old-style; acceptable only if it compiles and the logic is right, but the `req.grace` pattern is what the skill teaches.

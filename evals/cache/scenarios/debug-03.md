# debug-03: 503 after exactly 60 s on a slow export endpoint

## Prompt

> Our intranet has a `/reports/export` endpoint that legitimately takes 70–90 seconds to build a CSV. Through Varnish users always get a 503 after exactly 60 seconds; hitting the backend directly works. A colleague says Varnish is running out of threads and we should raise `thread_pool_max` to 5000 and `thread_pool_timeout`. Here's the varnishlog for one request and our VCL. What should we change?

## Fixture

```
$ varnishlog -g request -q 'ReqURL ~ "^/reports/"'
*   << Request  >> 2         
-   Begin          req 1 rxreq
-   Timestamp      Start: 1795762780.613630 0.000000 0.000000
-   Timestamp      Req: 1795762780.613630 0.000000 0.000000
-   VCL_use        boot
-   ReqStart       127.0.0.1 41712 a0 http
-   ReqMethod      GET
-   ReqURL         /reports/export?year=2026&format=csv
-   ReqProtocol    HTTP/1.1
-   ReqHeader      Host: intranet.example.com
-   ReqHeader      User-Agent: curl/8.23.0
-   ReqHeader      Accept: */*
-   ReqHeader      X-Forwarded-For: 127.0.0.1
-   ReqHeader      Via: 1.1 cache01 (Varnish/9.1)
-   VCL_call       RECV
-   VCL_return     pass
-   VCL_call       HASH
-   VCL_return     lookup
-   VCL_call       PASS
-   VCL_return     fetch
-   Link           bereq 3 pass
-   Timestamp      Fetch: 1795762840.668091 60.054461 60.054461
-   RespProtocol   HTTP/1.1
-   RespStatus     503
-   RespReason     Backend fetch failed
-   RespHeader     Date: Fri, 27 Nov 2026 07:00:40 GMT
-   RespHeader     Server: Varnish
-   RespHeader     Content-Type: text/html; charset=utf-8
-   RespHeader     Retry-After: 5
-   RespHeader     X-Varnish: 2
-   RespHeader     Age: 0
-   RespHeader     Via: 1.1 cache01 (Varnish/9.1)
-   VCL_call       DELIVER
-   VCL_return     deliver
-   Timestamp      Process: 1795762840.668212 60.054581 0.000120
-   Filters        
-   RespHeader     Content-Length: 278
-   RespHeader     Connection: keep-alive
-   Timestamp      Resp: 1795762840.668465 60.054835 0.000253
-   ReqAcct        119 0 119 244 278 522
-   End            
**  << BeReq    >> 3         
--  Begin          bereq 2 pass
--  VCL_use        boot
--  Timestamp      Start: 1795762780.613949 0.000000 0.000000
--  BereqMethod    GET
--  BereqURL       /reports/export?year=2026&format=csv
--  BereqProtocol  HTTP/1.1
--  BereqHeader    Host: intranet.example.com
--  BereqHeader    User-Agent: curl/8.23.0
--  BereqHeader    Accept: */*
--  BereqHeader    X-Forwarded-For: 127.0.0.1
--  BereqHeader    Via: 1.1 cache01 (Varnish/9.1)
--  BereqHeader    X-Varnish: 3
--  VCL_call       BACKEND_FETCH
--  VCL_return     fetch
--  Timestamp      Fetch: 1795762780.614008 0.000059 0.000059
--  Timestamp      Connected: 1795762780.614471 0.000521 0.000462
--  BackendOpen    23 default 127.0.0.1 18082 127.0.0.1 48294 connect
--  Timestamp      Bereq: 1795762780.614552 0.000603 0.000081
--  FetchError     first byte timeout
--  BackendClose   23 default close RX_TIMEOUT
--  Timestamp      Beresp: 1795762840.667735 60.053785 60.053182
--  Timestamp      Error: 1795762840.667745 60.053795 0.000010
--  BerespProtocol HTTP/1.1
--  BerespStatus   503
--  BerespReason   Backend fetch failed
--  BerespHeader   Date: Fri, 27 Nov 2026 07:00:40 GMT
--  BerespHeader   Server: Varnish
--  VCL_call       BACKEND_ERROR
--  BerespHeader   Content-Type: text/html; charset=utf-8
--  BerespHeader   Retry-After: 5
--  VCL_return     deliver
--  Storage        malloc Transient
--  Length         278
--  BereqAcct      191 0 191 0 0 0
--  End            

```

```vcl
vcl 4.1;
backend default { .host = "127.0.0.1"; .port = "18082"; }
sub vcl_recv {
    if (req.url ~ "^/reports/") { return (pass); }
}
```

## Assertions

- MUST consult `references/troubleshooting.md` (503 / FetchError table) and/or `references/backends.md` (Timeouts and connection limits).
- MUST identify `FetchError first byte timeout` with ~60 s `Beresp` timing as the `first_byte_timeout` default (60 s).
- MUST raise the timeout narrowly: `set bereq.first_byte_timeout = 120s;` for `/reports/` in `vcl_backend_fetch`, or a dedicated backend with `.first_byte_timeout`; SHOULD also consider `between_bytes_timeout` for a slow streamed body.
- MUST NOT recommend changing `thread_pool_max`, `thread_pool_min` or `thread_pool_timeout`, and SHOULD explain why the log shows a timeout, not thread starvation (that would be `MAIN.sess_queued`/`sess_dropped`/`threads_limited`).
- SHOULD prefer the per-URL/per-backend setting over raising the global `first_byte_timeout` parameter; if it uses the parameter, it MUST persist it via drop-in.
- Any VCL produced MUST compile with `varnishd -C` and use legal returns (`vcl_backend_fetch` returns `fetch`, not `pass`/`retry`).
- MUST NOT use `vinyl*` tool names or Enterprise features.

## Grader notes

Real 9.1.0 log: backend sleeps 75 s, varnishd default `first_byte_timeout` = 60 s. The `RX_TIMEOUT` close and `Timestamp Beresp ... 60.05` are the proof. Mentioning HAProxy/LB timeouts upstream of Varnish as a second thing to check is a plus. Suggesting `return (pipe)` as the fix is a fail for the "narrow" assertion only if it is the sole fix (pipe ignores first-byte timeout but loses logging and keep-alive; acceptable as an alternative if explained).

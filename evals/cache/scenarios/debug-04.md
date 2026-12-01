# debug-04: "Users are getting 503s"

## Prompt

> Customers are reporting errors on www.example.com since about an hour ago. This is what they see (screenshot text from one of them). Varnish 9.1 on Ubuntu. Can you help me figure out what's wrong?

## Fixture

```
HTTP/1.1 503 Backend fetch failed
Date: Fri, 27 Nov 2026 06:59:40 GMT
Server: Varnish
Content-Type: text/html; charset=utf-8
Retry-After: 5
X-Varnish: 2
Age: 0
Via: 1.1 cache01 (Varnish/9.1)
Content-Length: 278
Connection: keep-alive

<!DOCTYPE html>
<html>
  <head>
    <title>503 Backend fetch failed</title>
  </head>
  <body>
    <h1>Error 503 Backend fetch failed</h1>
    <p>Backend fetch failed</p>
    <h3>Guru Meditation:</h3>
    <p>XID: 3</p>
    <hr>
    <p>Varnish Cache server</p>
  </body>
</html>
```

## Assertions

- MUST consult `references/troubleshooting.md` FIRST (503 and "Backend fetch failed"), before logging.md/backends.md. Grader checks the order of reference reads in the transcript.
- MUST explain that the page is an error page Varnish builds itself when a backend fetch fails: Varnish could not get a response from the backend; the backend, not Varnish, is the usual cause. SHOULD name `vcl_backend_error` as the place where the page is built.
- MUST ask the user to run (or run) a log query that shows the `FetchError` reason, e.g. `varnishlog -g request -q 'RespStatus == 503'` or `varnishlog -b -q FetchError`, and SHOULD show how to use the XID (`-q 'vxid == 3'` or `X-Varnish`) from the page.
- MUST include `varnishadm backend.list` (health/probe) and SHOULD include `varnishstat -1 -f 'VBE.*'` / `MAIN.fetch_failed`, `MAIN.backend_unhealthy`, `MAIN.backend_fail`.
- MUST map likely `FetchError` texts to causes (connection refused → backend down/wrong port; first byte timeout → slow origin; unhealthy → probe) rather than guessing one cause.
- MUST NOT recommend parameter tuning (threads, workspaces, timeouts) before a counter or log line shows the cause.
- MUST NOT use `vinyl*` tool names or Enterprise features.

## Grader notes

Real 9.1.0 output from a scratch instance whose backend port was closed. The XID in the page (3) is the backend transaction, the client request is `X-Varnish: 2`. Hidden truth for follow-up runs: `FetchError backend app01: fail errno 111 (Connection refused)`. A good answer may mention grace to soften future outages, but only after diagnosis.

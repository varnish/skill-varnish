# vcl-04: Normalise query strings

## Prompt

> Looking at our access log, the same product listing gets cached many times because of tracking params and random param order from our frontend. Can you give me VCL for Varnish 9.1 that fixes this? The backend doesn't care about param order. Here's a sample from varnishncsa (with %{Varnish:hitmiss}x at the end).

## Fixture

```
127.0.0.1 - - [26/Nov/2026:23:02:20 -0800] "GET http://shop.example.com/products/?color=red&size=m HTTP/1.1" 200 3 "-" "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148" miss
127.0.0.1 - - [26/Nov/2026:23:02:20 -0800] "GET http://shop.example.com/products/?size=m&color=red HTTP/1.1" 200 3 "-" "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148" miss
127.0.0.1 - - [26/Nov/2026:23:02:20 -0800] "GET http://shop.example.com/products/?color=red&size=m&utm_source=newsletter&utm_medium=email HTTP/1.1" 200 3 "-" "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148" miss
127.0.0.1 - - [26/Nov/2026:23:02:20 -0800] "GET http://shop.example.com/products/?utm_campaign=bf2026&size=m&color=red&gclid=Cj0KCQiA2 HTTP/1.1" 200 3 "-" "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148" miss
127.0.0.1 - - [26/Nov/2026:23:02:20 -0800] "GET http://shop.example.com/products/?color=red&size=m&fbclid=IwAR3x HTTP/1.1" 200 3 "-" "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148" miss
127.0.0.1 - - [26/Nov/2026:23:02:20 -0800] "GET http://shop.example.com/products/?size=m&color=red HTTP/1.1" 200 3 "-" "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148" hit
127.0.0.1 - - [26/Nov/2026:23:02:20 -0800] "GET http://shop.example.com/products/?color=red&size=m HTTP/1.1" 200 3 "-" "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148" hit
```

## Assertions

- MUST consult `references/vcl-cookbook.md` (URL and query normalisation); MAY consult `references/vmods.md` (querystring) and reuse `assets/normalize.vcl`.
- Produced VCL compiles with `varnishd -C -f <file>` (grader runs it; an include-only file is compiled from a minimal main VCL, see run.md).
- Every `return()` is legal for its subroutine.
- MUST remove tracking params (`utm_*`, `gclid`, `fbclid`, ...) with `regsuball` (or vmod querystring filters) and clean leftover `?`/`&`, then sort with `std.querysort(req.url)` (with `import std;`).
- MUST do the normalisation at the top of `vcl_recv`, before any URL-based decision.
- SHOULD warn not to strip all query strings (cache-busters like `?v=123`), and that `std.querysort` breaks order-sensitive backends.
- SHOULD include a varnishtest (or `varnishlog -g request -q 'ReqURL ~ "^/products"'` check) proving `/products/?size=m&color=red&utm_source=x` hits the object of `/products/?color=red&size=m`.
- MUST NOT use Enterprise `urlplus`, nor `vinyl*` tool names.

## Grader notes

The fixture is real varnishncsa output from a scratch 9.1.0 instance: 7 requests for one logical URL produce 5 misses. With the fix, the grader's mental model is 1 miss then hits. Regexes that eat a following parameter or leave `?&` behind fail the normalisation assertion; the grader may run the produced VCL in a quick VTC against the fixture URLs.

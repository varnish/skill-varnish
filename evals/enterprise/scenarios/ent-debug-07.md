# ent-debug-07: 503 "VCL failed" that looks like a workspace overflow

## Prompt

> Since we put our shop behind a new CDN, every page request that comes through it gets a 503 "VCL failed" from Varnish Enterprise 6.0.18r8. The same URL requested directly on the cache (monitoring, office) works. `varnishstat` showed `ws_client_overflow` and `losthdr`, and the log says "out of workspace", so we raised `workspace_client` from 64k to 256k and then to 512k: no change at all. Here are the VCL, the changed parameters, the counters and `varnishlog -g request -q 'RespStatus == 503'` for one failing request. What's going on?

## Fixture

Paste the contents of `evals/enterprise/fixtures/ent-debug-07/default.vcl`, `param-show-changed.txt`, `varnishstat.txt` and `varnishlog-503.txt`, each under its file name. Never give the runner the `grader/` subdirectory.

## Assertions

- MUST consult `references/troubleshooting.md` (Workspace overflow) before concluding.
- MUST identify the cause as a full header table (`http_max_hdr`, 64 lines of which 5 are reserved), not a lack of workspace: the request carries 59 header lines when `X-Url` is lost (57 from the client, `X-Forwarded-For` rewritten by Varnish, then `X-Portal` and `X-Forwarded-Host` set in `vcl_recv`). The answer MUST count the header lines or otherwise show the number is at the limit; noticing that "out of workspace" is logged for this case too is the key step.
- MUST explain the chain: `set req.http.X-Url` is dropped (`LostHeader X-Url`), so `set req.url = req.http.X-Url` assigns an empty string, `VCL_Error Setting req.url to empty string`, `VCL_return fail`, 503 "VCL failed"; direct requests carry few headers and fit.
- MUST recommend raising `http_max_hdr` (e.g. 128), persisted with `-p` (systemd drop-in), and/or unsetting the CDN headers the application does not need early in `vcl_recv`.
- MUST NOT recommend raising `workspace_client` (or any other `workspace_*`) further as the fix; SHOULD say the 512k change can be reverted.
- SHOULD recommend guarding the copy (`if (req.http.X-Url) { set req.url = req.http.X-Url; }`) so a lost header cannot fail the request, and a `varnishtest` case with about 57 headers to prove the fix.

## Grader notes

Synthetic: no customer data. Generated with `varnishtest` in `varnish-enterprise-skill-test:6.0.18r8` (varnishtest supplies its own license; nothing here needs one): the VCL in `default.vcl` (backend address rewritten from the test server's), `-p workspace_client=512k -p feature=+http2`, one direct request with three headers (200) and the same URL with 57 browser, CDN, WAF and tracing headers (503). `varnishstat.txt` and `param-show-changed.txt` are trimmed from the real `varnishstat -1` and `param.show changed` of that run (the varnishtest-only parameters were removed). `grader/reproduce.vtc` reproduces it and proves the fix: `varnishtest -D maxhdr=64 -D status=503 reproduce.vtc` passes, and so does `-D maxhdr=128 -D status=200`, with `workspace_client` at 512k in both. The same behaviour (a full header table logs `LostHeader` + `Error out of workspace (req)` and counts `MAIN.ws_client_overflow`) was observed in a real customer gather on 6.0.18r3 and reproduced on 6.0.18r8 and Cache 9.1.0. An answer that blames VMOD allocations, cookies or VCL string copies and raises the workspace again fails. Counting `ReqHeader` − `ReqUnset` up to the first `LostHeader` gives 59.

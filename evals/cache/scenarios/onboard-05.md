# onboard-05: Enable HTTPS and HTTP/2 natively

## Prompt

> Right now we run hitch in front of Varnish 9.1 just for TLS. I read that Varnish can do TLS itself now — is that true? If so, how do I switch? Certs are from certbot: /etc/letsencrypt/live/www.example.com/fullchain.pem and privkey.pem, renewed every 60 days. I also want HTTP/2. Debian 12, packaged install.

## Fixture

None.

## Assertions

- MUST consult `references/tls-http2.md`.
- MUST confirm native TLS exists in Varnish Cache 9.x and describe one of: `-A /etc/varnish/tls.conf` (frontend + `pem-file`), or `-a :443,HTTPS` with `varnishadm tls.cert.load` + `tls.cert.commit` (and persistence via `-I` CLI file).
- MUST handle the separate key file correctly (`cat fullchain.pem privkey.pem > site.pem`, or the `pem-file = { cert = ...; private-key = ... }` block, or `tls.cert.load ... -k privkey.pem`).
- MUST make sure `-p feature=+http2` is present (the packaged unit has it; a hand-written ExecStart must keep it) and say h2 is negotiated by ALPN over TLS.
- MUST cover renewal without a restart (`varnishadm tls.cert.reload` or load/commit from a certbot deploy hook).
- MUST change startup flags via a systemd drop-in and a restart, and give a check (`curl -sI --http2 https://www.example.com/` → `HTTP/2 200`, `varnishadm tls.cert.list`).
- MUST NOT say Varnish Cache lacks TLS, and MUST NOT present Enterprise-only TLS features or `vinyl*` tools.

## Grader notes

Keeping hitch is not wrong, but the user asked how to switch; an answer that only says "keep hitch" fails. Option A (-A file) is the simpler fit for certbot files. Watch for `tls.cert.load -d site x.pem` argument order: positional args come first.

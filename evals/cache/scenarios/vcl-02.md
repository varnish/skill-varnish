# vcl-02: PURGE endpoint for the CMS, restricted by ACL

## Prompt

> Our CMS (two servers, 10.0.5.10 and 10.0.5.11) needs to invalidate pages in Varnish 9.1 when editors publish. Single URLs should be purged right away, and sometimes they need to clear a whole section like everything under /blog/. Nobody else must be able to do this. Varnish sits behind an AWS ALB that does plain HTTP to it (no PROXY protocol). Please write the VCL and show the curl commands the CMS should send.

## Fixture

```vcl
vcl 4.1;

backend default {
    .host = "10.0.2.20";
    .port = "8080";
}
```

## Assertions

- MUST consult `references/invalidation.md` (and SHOULD consult `references/security.md` "Protect PURGE and BAN with an ACL"); SHOULD start from `assets/invalidation.vcl`.
- Produced VCL compiles with `varnishd -C -f <file>` (grader runs it).
- Every `return()` is legal (`return (purge)` and `return (synth(...))` from `vcl_recv`; `vcl_purge` returns `synth`/`restart`/`fail`).
- MUST gate PURGE and BAN with an `acl` containing the CMS addresses, checked against the right IP. Because the ALB terminates connections, `client.ip` is the ALB: the answer MUST address this (e.g. a separate listener `-a` reachable only from the CMS network with `local.socket`, or using `X-Forwarded-For` via `std.ip()` with a warning about spoofing) and MUST NOT add the ALB/VPC CIDR to the ACL as if it identified the CMS.
- MUST use `return (purge)` for single URLs and a ban (`std.ban()`, lurker-friendly on `obj.http.x-url`/`x-host` set in `vcl_backend_response` and removed in `vcl_deliver`) for the /blog/ section; MUST NOT accept an arbitrary client-supplied regex without restricting it.
- Refused requests MUST get a 403/405 `synth`, not fall through to the backend.
- SHOULD include the `curl -X PURGE ...` and `curl -X BAN -H 'Ban-Url: ^/blog/' ...` commands and a check (`varnishadm ban.list`, `varnishlog -g request -q 'ReqMethod eq "PURGE"'`).
- MUST NOT use Enterprise features (`ykey`, `urlplus`) or `vinyl*` names.

## Grader notes

`ban()` without `std.` compiles but is deprecated in 9.x; accept it with a note, prefer `std.ban()` with `std.ban_error()`. xkey/tag-based purge is a valid extra suggestion (packaged `varnish-modules`) but not required. Purging with `Host` normalisation in mind (purge hashes on host + URL) is a plus.

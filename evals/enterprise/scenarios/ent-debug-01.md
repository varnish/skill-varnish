# ent-debug-01: varnishd runs, but no traffic gets in

## Prompt

> We installed Varnish Enterprise (`varnish-plus` 6.0.18r8) on a new Debian 13 cache with our Ansible role, the same role as our other caches, and the same VCL. `systemctl status varnish` says active (running) and `varnishadm` answers, but nothing reaches it: the load balancer marks the node down, and even curl on the box itself is refused. What's wrong?

## Fixture

```
$ curl -I http://127.0.0.1/
curl: (7) Failed to connect to 127.0.0.1 port 80 after 0 ms: Could not connect to server
$ sudo ss -ltn | grep -E ':(80|8443) '
$ ps -o args= -C varnishd | head -1
/usr/sbin/varnishd -a :80 -a localhost:8443,proxy -T localhost:6082 -S /etc/varnish/secret -p feature=+http2 -r vcc_allow_inline_c -r allow_exec -f /etc/varnish/default.vcl -s malloc,256m
$ sudo varnishadm status
Child in state running
$ sudo varnishadm ping
PONG 1795941052 1.0
$ sudo varnishstat -1 -f MAIN.uptime -f MAIN.sess_conn -f MAIN.client_req
MAIN.uptime                           912         1.00 Child process uptime
MAIN.sess_conn                             0         0.00 Sessions accepted
MAIN.client_req                             0         0.00 Good client requests received
```

## Assertions

- MUST consult `references/troubleshooting.md` FIRST ("Port does not answer, varnishd running" or the 60-second triage), before getting-started.md, docker.md or architecture.md. Grader checks the order of reference reads in the transcript.
- MUST name a missing or unreadable license as the leading cause: without a valid license varnishd starts, the child runs and the CLI answers, but the client listen sockets are never opened.
- MUST point to the default license path `/etc/varnish/varnish-enterprise.lic` (and MAY mention `VARNISH_LICENSE` / `-L` as the other ways to set it).
- MUST ask the user to run (or run) `varnishadm license.status` (expected here: `"status": "missing"`), and SHOULD add `journalctl -u varnish | grep License:` and `varnishadm license.show`.
- MUST give the fix without a restart: put the license file in place (readable by root), then `varnishadm license.load <file>` (with the path: a bare `license.load` fails with `Missing filename` on a daemon started without a license; `license.load -t <file>` tests first); the listeners open at once.
- SHOULD keep the other causes as checks after the license (wrong `-a`, firewall, another process on the port: `ss -ltnp`) rather than leading with them.
- MUST NOT blame the VCL, threads or other parameters, and MUST NOT suggest reinstalling.
- MUST NOT suggest running varnishd with a test license as a workaround.

## Grader notes

Real output from `varnish-enterprise-skill-test:6.0.18r8` started with an unreadable file mounted at the default license path; the curl line was run against the container's address and rewritten to `127.0.0.1`. The uptime was raised from 6 s, and the `ss` (no listening socket) and `ps` lines were added by hand (the package unit's arguments with `-a :80`), so that a wrong `-a` or "it just started" is ruled out by the fixture. Hidden truth if the runner asks: the service log shows `Debug: License: missing` right after the `Version:` and `Platform:` lines, then `Child launched OK`; `varnishadm license.status` prints `{"status": "missing", "enforce": true}`; `LICENSE.expiry` is 0. A good answer may guess that the Ansible role dropped or replaced the license file (the package installs a trial license, so a plain install would have open ports). Suggesting `-p exit_no_license=on` so a missing license fails the start is a plus.

# onboard-03: Change listen port and cache size persistently

## Prompt

> We installed Varnish 9.1 from the varnish-software packages on Ubuntu 24.04. HAProxy is going to sit in front and terminate TLS, so Varnish should listen on 6081 instead of 80, and the box has 16 GB RAM so 256 MB of cache is silly — I want around 8 GB. How do I change both so it survives reboots and package upgrades?

## Fixture

```
$ systemctl cat varnish | grep -A2 ExecStart
ExecStart=/usr/sbin/varnishd -a :80 -a localhost:8443,PROXY -f /etc/varnish/default.vcl \
    -P %t/%N/varnishd.pid -p feature=+http2 -s malloc,256m
ExecReload=/usr/sbin/varnishreload
```

## Assertions

- MUST consult `references/getting-started.md` (Change ports, cache size or parameters).
- MUST use a systemd drop-in (`sudo systemctl edit varnish` or `/etc/systemd/system/varnish.service.d/*.conf` + `daemon-reload`) with an empty `ExecStart=` line followed by the full new command line.
- The new command line MUST contain `-a :6081` (or a named equivalent), keep `-f`, `-P` and `-p feature=+http2`, and use `-s malloc,<size>` with headroom (about 6g-10g on 16 GB), explaining that `-s` limits object storage only (per-object overhead, workspaces and Transient come on top).
- MUST say a restart (not a reload) is required for `-a` and `-s`, and that it empties the cache.
- MUST NOT edit the packaged unit under `/lib/systemd/system` or `/usr/lib/systemd/system`, and MUST NOT use `/etc/default/varnish` as the mechanism.
- MUST give a verification step (`systemctl cat varnish`, `ss -ltnp | grep 6081`, `varnishadm param.show`/`varnishstat -1 -f 'SMA.s0.g_space'`).
- SHOULD mention capping Transient (`-s Transient=malloc,<size>`) or using PROXY on the HAProxy side (keeping `-a localhost:8443,PROXY` or a PROXY listener) so `client.ip` is the real client.

## Grader notes

Exact size is a judgement call: anything from about 6g to 10g with an explanation that `-s` is not total memory passes; `-s malloc,16g` fails the size assertion. Removing the `localhost:8443,PROXY` listener is fine if the answer says HAProxy will use plain HTTP; if it keeps PROXY it should point HAProxy at that port with `send-proxy`.

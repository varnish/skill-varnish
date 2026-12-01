# testing

## Contents

- Stub

See [docker](docker.md).

```vtc
varnishtest "ok"

server s1 {
    rxreq
    txresp
} -start

varnish v1 -vcl+backend {} -start

client c1 -connect ${v1_sock} {
    txreq
    rxresp
    expect resp.status == 200
} -run
```

See <https://varnish-cache.org/> for more.

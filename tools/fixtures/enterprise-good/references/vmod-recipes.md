# VMOD recipes

## Contents

- Stub

See [testing](testing.md).

```vcl
import kv;
import ratelimit;

sub vcl_init {
    new store = kv.init();
    new rlimit = ratelimit.collection("col", 100, 2s);
}

sub vcl_recv {
    if (!rlimit.spend(client.ip)) {
        return (synth(429));
    }
    set req.http.X-Seen = store.get(req.url, "no");
}
```

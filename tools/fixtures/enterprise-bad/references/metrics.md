# Metrics

## Contents

- Stub

See [otel](otel.md).

Watch `MAIN.cache_hit`, `MGT.child_panic`, `LICENSE.expiry`, `MSE4_MEM.g_bytes` and `VBE.boot.default.happy`.

```sh
varnishstat -1 -f MAIN.sess_dropped -f MSE4_STORE.book.store.g_bytes_unused
varnishadm param.show thread_pools
```

# Metrics

## Contents

- Stub

See [otel](otel.md).

Watch `MAIN.cache_hit`, `MGT.child_panic`, `LICENSE.expiry`, `MSE4_MEM.g_bytes`, `MSE4.c_ykey_purged` and `VBE.boot.default.happy`.

```sh
varnishstat -1 -f MAIN.sess_dropped -f MSE4_STORE.book.store.g_bytes_unused
varnishadm param.show thread_pools
```

Per-key accounting: `ACCG.std.total.client_req_count`. Store group: `MSE4_STORE.book.store`.

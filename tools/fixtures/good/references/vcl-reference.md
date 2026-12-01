# vcl-reference

## Contents

- Stub

See [docker](docker.md).

```vcl
sub vcl_recv {
    set req.http.X-Test = "1";
}
```

```vcl-snippet
set req.foo = 1;
```

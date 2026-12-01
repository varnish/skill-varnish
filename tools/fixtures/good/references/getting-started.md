# Getting started

## Contents

- Stub

See [docker](docker.md).

Indented and tilde fences are recognised:

~~~vcl
sub vcl_recv { set req.http.X-T = "2"; }
~~~

```sh
curl http://backend:8080/
```

# Bad vcl

## Contents

```vcl
sub vcl_recv { set req.foo = 1; }
```

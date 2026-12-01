# Licensed VMOD

## Contents

- Stub

Compiles only when the checker has a license that covers `udo`.

```vcl
import udo;

sub vcl_init {
    new d = udo.director();
}
```

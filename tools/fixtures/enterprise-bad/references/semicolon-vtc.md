# Semicolon VTC

## Contents

- Stub

6.0 varnishtest rejects ';'-separated commands.

```vtc
varnishtest "semicolons"

server s1 { rxreq; txresp } -start

varnish v1 -vcl+backend {} -start

client c1 -connect ${v1_sock} { txreq; rxresp } -run
```

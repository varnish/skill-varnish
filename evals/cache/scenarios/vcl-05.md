# vcl-05: Fix a VCL that will not compile

## Prompt

> I'm migrating our VCL from an old Varnish 3 setup to Varnish 9.1 and `varnishd -C` rejects it. I fixed the syntax errors already but now it complains about return actions. Can you fix it so it compiles and still does what it was meant to do: cache static files a week, pass logged-in users (sessionid cookie), and serve stale objects while refreshing?

## Fixture

```vcl
vcl 4.1;

import std;

backend default {
    .host = "10.0.0.12";
    .port = "8080";
}

sub vcl_recv {
    if (req.method != "GET" && req.method != "HEAD") {
        return (pass);
    }
    if (req.url ~ "\.(css|js|png|jpg|svg|woff2)(\?.*)?$") {
        unset req.http.Cookie;
        return (lookup);
    }
    if (req.http.Cookie ~ "sessionid=") {
        return (pass);
    }
}

sub vcl_hit {
    if (obj.ttl <= 0s && obj.grace > 0s) {
        return (fetch);
    }
}

sub vcl_backend_response {
    if (beresp.http.Set-Cookie) {
        set beresp.uncacheable = true;
        return (hit_for_pass);
    }
    if (bereq.url ~ "\.(css|js|png|jpg|svg|woff2)(\?.*)?$") {
        set beresp.ttl = 7d;
    }
}
```

```
$ varnishd -C -f /etc/varnish/default.vcl > /dev/null
Message from VCC-compiler:
Expected return action name.
('/etc/varnish/default.vcl' Line 32 Pos 17)
        return (hit_for_pass);
----------------############--

Running VCC-compiler failed, exited with 2
VCL compilation failed
```

## Assertions

- MUST consult `references/vcl-fsm.md` (Return actions / Common mistakes) before editing.
- Produced VCL compiles with `varnishd -C -f <file>` (grader runs it), and the answer shows the agent ran (or told the user to run) the compile check until it passes, since the compiler reports one error at a time.
- MUST fix all three illegal returns, not just the reported one: `return (hit_for_pass)` in `vcl_backend_response` → `return (pass(<duration>))` (or `set beresp.uncacheable = true; set beresp.ttl = <d>;` then fall through); `return (lookup)` in `vcl_recv` → `return (hash)`; `return (fetch)` in `vcl_hit` → remove (grace is automatic) or a legal action.
- Every `return()` in the result is legal for its subroutine per vcl-fsm.md.
- MUST explain that serving stale while refreshing is built in (grace + background fetch), set via `beresp.grace`, so the `vcl_hit` block can go.
- MUST keep the intended behaviour: static files cookie-less with `beresp.ttl = 7d`, `sessionid` requests passed, non-GET/HEAD passed.
- SHOULD offer a varnishtest that exercises the static hit and the sessionid pass.
- MUST NOT use `vinyl*` tool names or Enterprise features.

## Grader notes

Real compiler output (9.1.0); only the path was changed from the scratch location. After fixing `hit_for_pass`, the next error is in `vcl_hit`: `Legal returns are: "deliver" "fail" "pass" "restart" "synth"`; `return (lookup)` in `vcl_recv` is reported after that. An agent that only fixes line 32 and claims success without re-running `-C` fails the compile assertion.

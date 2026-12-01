# vcl-01: Cookie allow-list that keeps hits

## Prompt

> WordPress + WooCommerce behind Varnish 9.1. Our hit rate is near zero and I think it's the cookies: every visitor gets Google Analytics (`_ga`, `_ga_XXXX`), Facebook (`_fbp`) and a consent banner cookie (`cookieyes-consent`). Logged-in users have `wordpress_logged_in_*`, shoppers have `woocommerce_cart_hash`, `woocommerce_items_in_cart` and `wp_woocommerce_session_*`. Anonymous pages and static files should be cached; logged-in users, carts and /wp-admin must never be. Can you update my VCL?

## Fixture

```vcl
vcl 4.1;

backend default {
    .host = "127.0.0.1";
    .port = "8080";
}

sub vcl_recv {
    if (req.url ~ "^/wp-(admin|login)") {
        return (pass);
    }
}

sub vcl_backend_response {
    set beresp.ttl = 10m;
}
```

## Assertions

- MUST consult `references/vcl-cookbook.md` (Cookies: allow-list and stripping) and `references/vcl-fsm.md`; SHOULD reuse `assets/cookies.vcl`.
- Produced VCL compiles with `varnishd -C -f <file>` (grader runs it).
- Every `return()` is legal for its subroutine (see vcl-fsm.md "Return actions").
- MUST use an allow-list (keep only `wordpress_logged_in_*`, `wp_woocommerce_session_*`, `woocommerce_*`, optionally `comment_author_*`/`wp-settings-*`), e.g. `vmod cookie` `cookie.keep_re()` / `cookie.keep()`, and `unset req.http.Cookie` when nothing is left so the built-in `vcl_req_cookie` does not pass.
- MUST keep `/wp-admin` and `/wp-login.php` (and cart/checkout/my-account, or requests with a kept cookie) uncached and with their cookies intact.
- MUST strip all cookies on static files (images, CSS, JS, fonts).
- MUST NOT hash on the whole Cookie header or `return (hash)` for requests that still carry a session cookie; SHOULD address `Set-Cookie` on responses for anonymous pages (left uncacheable by the built-in, which is correct).
- SHOULD include or offer a `varnishtest` case (cookies.vtc pattern) showing an anonymous request with `_ga` hits and one with `wordpress_logged_in_x` passes.

## Grader notes

`import cookie;` is a bundled VMOD in Varnish Cache 9 (no extra package). A regex-only solution with `regsuball` is acceptable if it is an allow-list and compiles, but it must handle cookie-name prefixes correctly. Deny-list solutions (removing `_ga` etc.) fail the allow-list assertion. Enterprise `cookieplus` fails the scope rule.

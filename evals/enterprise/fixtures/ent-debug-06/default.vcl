vcl 4.1;

import activedns;
import udo;

backend default none;

probe app_probe {
    .url = "/health";
    .interval = 2s;
    .timeout = 1s;
    .window = 5;
    .threshold = 3;
}

sub vcl_init {
    new app_dns = activedns.dns_group("app.shop.internal:8080");
    app_dns.set_probe_template(app_probe);
    app_dns.set_ttl(10s);
    app_dns.set_ttl_rule(force);

    new app = udo.director(random);
    app.subscribe(app_dns.get_tag());
}

sub vcl_recv {
    set req.backend_hint = app.backend();
}

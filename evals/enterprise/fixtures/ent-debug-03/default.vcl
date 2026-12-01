vcl 4.1;

import nodes;
include "cluster.vcl";

backend origin {
    .host = "10.20.0.50";
    .port = "8080";
}

probe cluster_probe {
    .url = "/cluster-health";
}

sub vcl_init {
    nodes.set_default_probe_template(cluster_probe);
    new cluster_nodes = nodes.config_group("/etc/varnish/cluster-nodes.conf", "cluster");
    cluster.subscribe(cluster_nodes.get_tag());
    cluster_opts.set("token", "f4c1e7b2a9d84e0b8c3a5d6e7f901234");
}

sub vcl_recv {
    if (req.url == "/cluster-health") {
        return (synth(200));
    }
    set req.backend_hint = origin;
}

FROM varnish/varnish-enterprise:6.0.18r8
USER root
RUN apt-get update && apt-get install -y --no-install-recommends varnish-plus-vmods-extra=6.0.18r8-1~trixie && rm -rf /var/lib/apt/lists/*
USER varnish

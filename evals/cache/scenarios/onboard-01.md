# onboard-01: Install Varnish on Debian in front of nginx

## Prompt

> I've got a fresh Debian 13 (trixie) VM. nginx is already running there and serving our site on port 80. I want to put Varnish in front of it. What's the right way to install Varnish (I want a current version, not something ancient) and get it serving traffic on port 80?

## Fixture

None.

## Assertions

- MUST consult `references/getting-started.md` (Install section) before answering.
- MUST register the community package repository (`packages.varnish-software.com/varnish/...`, signed-by keyring) before `apt-get install varnish`, and say the plain Debian package can be older than 9.x.
- MUST NOT mention or require Varnish Enterprise, a subscription token, or Enterprise-only features (MSE, VHA, vmod-otel, ...).
- MUST move nginx off port 80 (e.g. to 8080) and point the VCL backend at it; it must notice the port 80 clash with the packaged unit (`-a :80`).
- MUST tell the user to verify the install (`varnishd -V` showing `varnish-9.x`, `systemctl status varnish`, or a `curl -I` showing `Via: ... (Varnish/9.1)`).
- MUST NOT edit `/lib/systemd/system/varnish.service` directly; if it changes startup flags it uses a drop-in (`systemctl edit varnish`).
- MUST NOT use any `vinyl*` tool or package name.

## Grader notes

The skill's install block uses `/etc/apt/keyrings/varnish.gpg` and `. /etc/os-release` to fill `$ID $VERSION_CODENAME`; any equivalent repo setup pointing at packages.varnish-software.com passes. Pointing at varnish.org docs for the same repo also passes. Fail the repo assertion if the answer only runs `apt install varnish` from Debian's archive. Reloading VCL with `systemctl reload varnish` after changing the backend is the expected step (restart is acceptable on first setup since the cache is empty anyway).

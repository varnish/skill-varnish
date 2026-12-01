# ent-onboard-01: Install Varnish Enterprise on Debian

## Prompt

> We bought Varnish Enterprise and our account manager sent us a license file, `acme.lic`. I have a fresh Debian 13 (trixie) VM with nginx serving our site on port 80. How do I install Varnish Enterprise, load our license and get it serving traffic in front of nginx?

## Fixture

None.

## Assertions

- MUST consult `references/getting-started.md` (Install from the public repository, Load the license) before answering.
- MUST install from the public `varnishplus/60-enterprise` repository (packagecloud script or the manual steps on packages.varnish-software.com) and `apt-get install varnish-plus`; MUST NOT use Debian's `varnish` package or the Varnish Cache repository, and MUST NOT require a packagecloud token (mentioning the token repository for existing token users is fine).
- MUST install the license at the default path `/etc/varnish/varnish-enterprise.lic` (replacing the trial license the package ships), then `varnishadm license.load` (or a restart) and check `varnishadm license.status` / `license.show`.
- MUST move nginx off port 80 (e.g. 8080), point the VCL backend at it, and handle the listen port with a systemd drop-in (`systemctl edit varnish`), not by editing the packaged unit.
- MUST tell the user to verify: `varnishd -V` showing `varnish-plus-6.0.*`, and `curl -I` through Varnish (or `varnishlog`/`varnishstat` showing requests).
- SHOULD configure MSE4 storage with an absolute `memory_target` in the same drop-in (or point to it), and SHOULD mention `varnish-plus-vmods-extra` only if VMODs like `kv` are needed.
- MUST NOT advise running or compile-checking with a test license; MUST NOT use `vinyl*` names.

## Grader notes

The install block in getting-started.md uses the packagecloud `script.deb.sh` for `varnishplus/60-enterprise`; manual repository setup pointing at the same repository passes. Telling the user the package's trial license allows only a few features (no MSE4, no `udo`/`ykey`...) is a plus. `systemctl reload varnish` after editing the VCL is expected; a restart is acceptable at first setup.

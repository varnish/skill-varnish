# skill-varnish

Two [Agent Skills](https://agentskills.io) that teach AI coding agents to work
with Varnish: `varnish` for **Varnish Cache 9.0 and later**, and
`varnish-enterprise` for **Varnish Enterprise 6.0** (`varnish-plus-6.0.*`).
Each skill opens with an edition check (`varnishd -V`) and hands over to its
sibling when the server runs the other edition.

## The `varnish` skill (Varnish Cache 9.0+)

Install and configure `varnishd`, write and test VCL, read logs and counters,
export them with `varnish-otel`, and troubleshoot 503s, low hit rates and
crashes.

## The `varnish-enterprise` skill (Varnish Enterprise 6.0)

The same kind of help for servers running Varnish Enterprise 6.0
(`varnish-plus`): license, MSE4 storage and the memory governor, `cluster.vcl`
for several nodes, Enterprise VMODs (`udo`, `activedns`, `ykey`, `kv`,
`headerplus`, `urlplus`, `jwt`…), and `varnish-otel` with traces. Its VCL and
VTC examples are checked in the `varnish/varnish-enterprise:6.0.18r8` image.
Compiling them yourself needs your Varnish Enterprise license.

## Who it is for

- **New Varnish admins** who want an agent to walk them through a first setup.
- **Operators** debugging a live instance or a `varnishgather` archive.
- **Developers** writing VCL who want it grounded in the VCL state machine and
  proven with `varnishtest`.

The agent loads only `SKILL.md`, a short router, and then reads the one or two
references its task needs (21 topics in `varnish`, 25 in `varnish-enterprise`).

## What is inside

```
skills/varnish/
  SKILL.md       router: scope, golden rules, "if the task is... read..."
  references/    21 topic references (VCL, caching, logging, metrics, ...)
  assets/        VCL starters and varnishtest (VTC) files to copy
  scripts/       vg-check and vg-log for varnishgather archives
skills/varnish-enterprise/
  SKILL.md       same layout, for Varnish Enterprise 6.0
  references/    25 topic references (adds MSE4, cluster, VMOD catalog and recipes, add-ons)
  assets/        VCL starter and VTC files
  scripts/       vg-check and vg-log, Enterprise versions
evals/cache/     scenarios and fixtures for the varnish skill
evals/enterprise/  scenarios and fixtures for the varnish-enterprise skill
evals/triggering/  prompts that check when the skills load
tools/           check.sh and the tests that keep the skills correct (see Contributing)
```

Every VCL example compiles and every VTC block passes `varnishtest`, on
Varnish Cache 9.1.0 for `varnish` and in the Varnish Enterprise 6.0.18r8 image
for `varnish-enterprise`; `tools/check.sh` enforces this.

## Install

### Any agent: `npx skills`

```sh
npx skills add varnish/skill-varnish
```

The [`skills`](https://github.com/vercel-labs/skills) CLI finds both skills,
asks which ones to install and for which agents (Claude Code, Codex, Cursor
and others), and copies them to the right place. Add `--skill varnish` or
`--skill varnish-enterprise` to pick one without the prompt.

### Claude Code: plugin marketplace

```
/plugin marketplace add varnish/skill-varnish
/plugin install varnish@skill-varnish
```

The plugin installs both skills.

### Claude Code: manual copy

```sh
git clone https://github.com/varnish/skill-varnish.git
mkdir -p ~/.claude/skills
cp -r skill-varnish/skills/varnish ~/.claude/skills/varnish
cp -r skill-varnish/skills/varnish-enterprise ~/.claude/skills/varnish-enterprise
```

Copy only the skill that matches your servers, or both. Use
`.claude/skills/<name>` inside a project instead to scope it to that project.
Claude Code picks a skill up automatically when a task mentions
Varnish, VCL, varnishlog and similar (`varnish-enterprise` also on MSE4,
license, `cluster.vcl`, Enterprise VMOD names...).

### Other agents

Both skills use the standard Agent Skills layout (a directory with `SKILL.md`
and YAML frontmatter). Copy `skills/varnish`, `skills/varnish-enterprise` or
both to wherever your agent loads skills from. Agents without skill support can
be pointed at `skills/<name>/SKILL.md` directly.

## Scope

- `varnish`: Varnish Cache 9.0+, features released up to 9.1.0. Not covered:
  Varnish Enterprise and its features (see `varnish-enterprise`), unreleased
  features, and upgrades from older versions.
- `varnish-enterprise`: Varnish Enterprise 6.0 (`varnish-plus-6.0.*`). Not
  covered: Varnish Controller, MSE3 (beyond "migrate to MSE4"), Varnish Cache
  9.x features.
- Commands use the installed tool names (`varnishd`, `varnishadm`,
  `varnishlog`, ...).

Optional tools the skills can use: a local Varnish install, or Docker with the
official [`varnish`](https://hub.docker.com/_/varnish) image or the
[`varnish/varnish-enterprise`](https://hub.docker.com/r/varnish/varnish-enterprise)
image (mount your license) when Varnish is not installed.

## Contributing

Run the checks before sending a change:

```sh
tools/check.sh                      # both skills, with link checks (online)
tools/check.sh --offline [PATH...]  # no network: no URL checks, no docker-test blocks
tools/check.sh --edition cache|enterprise PATH  # force the edition
tools/check.sh skills/varnish       # the Varnish Cache skill only
tools/test-scripts.sh               # vg-check and vg-log regression tests
tools/test-check.sh                 # check.sh itself, against the trees in tools/fixtures
```

With no `PATH`, `check.sh` checks `skills/varnish` and
`skills/varnish-enterprise`. The edition is inferred from the path unless
`--edition` is given. It checks:

- the shape and length of `SKILL.md` and of each reference;
- every `vcl` block (compiled with `varnishd -C`) and every `vtc` block (run
  with `varnishtest`);
- relative links, anchors and public URLs;
- shared blocks (`<!-- shared:<id> -->`), which must stay identical in both
  skills;
- counter and parameter names, against
  `tools/names/<edition>-{counters,params}.txt` (generated by
  `tools/gen-names.sh`), in the references and in `scripts/`;
- that nothing published names a license file other than the user's own.

It prints one `FAIL` line per problem, then a summary of what ran and what was
skipped, and exits 0 when there is no failure.

Requirements: bash 4+, awk, sed, curl, GNU `timeout` and `xargs`, `varnishd`
and `varnishtest` 9.x for the Cache skill, and Docker for `docker-test` blocks
and for everything Enterprise. Enterprise VCL and VTC run in a local image,
`varnish-enterprise-skill-test:6.0.18r8` (the 6.0 image plus
`varnish-plus-vmods-extra`), which the checker builds from
`tools/enterprise-image/Dockerfile` on first use.

Enterprise VCL imports licensed VMODs, so compiling it needs a Varnish
Enterprise license that covers them:

```sh
ENTERPRISE_LICENSE=/path/to/varnish-enterprise.lic tools/check.sh
tools/check.sh --skip-licensed      # no license: skip the Enterprise VCL compile checks
```

Keep references short and opinionated: the common case first, niche material
under `## Rarely needed`.

## Licence

BSD-2-Clause. See [LICENSE](LICENSE).

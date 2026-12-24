# Running the triggering evals

The scenarios in `evals/cache/` and `evals/enterprise/` tell the runner which skill to use, so they test the content of the skills, not whether an agent loads them. These prompts test the `description` lines in `SKILL.md`. Run them when a description changes.

## Prompts

| Id | Prompt | Expected skill |
|---|---|---|
| rust-01 | My Rust project's `cargo test` fails with "Unable to find libvmod_foo.so ... Have you built your vmod first?". What's wrong? | `varnish` |
| rust-02 | In my crate, `#[varnish::vmod]` rejects a function that returns a HashMap. Which return types can I use? | `varnish` |
| go-01 | I want to read cache hit counters from my Go service with github.com/varnish/varnish-go/stat. Show me how. | `varnish` or `varnish-enterprise` |
| go-02 | How do I use varnish-go's vtest package in Go tests that run against varnish-plus? | `varnish-enterprise` |
| neg-01 | `cargo test` fails in my axum app with "address already in use". What should I look at? | none |
| neg-02 | Write a small Go HTTP client with retries and exponential backoff. | none |

## Procedure

1. Copy `skills/` to `.claude/skills/` in an empty directory outside this repository, so both skills are installed. Make a second directory with the old descriptions to compare against.
2. Run each prompt at least 3 times per directory, in a fresh session without user-level skills or hooks:

   ```sh
   claude -p "$prompt" --setting-sources project --strict-mcp-config \
       --no-session-persistence --max-turns 3 \
       --disallowedTools Write Edit Task \
       --output-format stream-json --verbose </dev/null
   ```

3. A run passes when the `Skill` tool calls in the output name the expected skill, or when there are none for the `neg-*` prompts. Triggering varies between runs: record passes out of runs, and add runs when the results are mixed.

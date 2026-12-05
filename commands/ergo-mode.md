---
description: Switch the default azergo mode (hybrid = Claude plans, Ergo executes; ergo = everything on Ergo)
argument-hint: "hybrid|ergo [opusplan|opus|sonnet|default] [claude|bedrock|anthropic]"
---

Set the default mode in `~/.azergo/config.json` from `$ARGUMENTS`:

- The first word is `mode`: `hybrid` or `ergo`.
- The optional second word (hybrid only) is `mainModel`: `opusplan` (Opus in plan mode, Sonnet
  otherwise; the default), `opus`, `sonnet`, or `default` (whatever the user picks with `/model`).
- The optional third word (hybrid only) is `plannerProvider`: `claude` (the default: Opus / Sonnet on
  the user's own Claude sign-in), `bedrock` (Claude on Bedrock) or `anthropic` (API key via LiteLLM).

Read the file, change only those keys, and keep valid JSON. Create the file with just those keys if
it does not exist. Then tell the user the change applies to the next `claude-ergo` launch. The
current session keeps its backend. If they chose hybrid with the Bedrock planner and
`opusModel`/`sonnetModel` are empty, tell them to re-run `/azergo:ergo-setup` so it discovers the
Claude inference profiles.

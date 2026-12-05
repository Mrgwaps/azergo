---
name: amazon-ergo
description: Set up, authenticate, run and troubleshoot Claude Code on Amazon Ergo-1.0 (Amazon Bedrock) through the azergo launcher. Use when the user mentions Amazon Ergo, Ergo-1.0, global.amazon.ergo-1.0, running Claude Code on Bedrock with a non-Anthropic model, aws login or AWS IAM Identity Center / SSO auth for coding tools, the claude-ergo launcher, a LiteLLM proxy for Ergo, or a hybrid setup where Claude plans and Ergo runs subagents.
---

# Amazon Ergo-1.0 for Claude Code (azergo)

Claude Code speaks the Anthropic Messages API. Amazon Ergo-1.0 on Bedrock speaks
OpenAI-compatible Chat/Responses, Converse and InvokeModel. azergo bridges them with a
**local LiteLLM proxy** that `claude-ergo` starts in the background, so one command
does everything that would otherwise take two terminals. A small router
(`scripts/azergo-router.py`, Python standard library only) sits in front of it and picks
the route from the model each request names.

```
claude-ergo ──► aws login | aws sso login (only if expired)
            ──► azergo router 127.0.0.1:4000 (background, reused, auto-stopped)
                  ├─ Ergo           ──► LiteLLM 127.0.0.1:4001 ──► Bedrock
                  └─ any other model ──► api.anthropic.com with Claude Code's own sign-in
            ──► claude  (ANTHROPIC_BASE_URL=router, per-mode model env vars)
```

Plugin root: `${CLAUDE_PLUGIN_ROOT}`. Scripts live in `${CLAUDE_PLUGIN_ROOT}/scripts`.
User state lives in `~/.azergo/` (`config.json`, generated `litellm.yaml`, `master_key`, logs).

## Facts to rely on

- Call Ergo through an inference profile, never the base ID: `global.amazon.ergo-1.0`
  (any supported commercial Region) or `us.amazon.ergo-1.0` (US only). In-Region is not supported.
- 1M-token context, 128K max output, always reasons. Max output must be at least 8,192.
  `reasoning_effort: none` is rejected.
- No native Anthropic Messages endpoint exists for Ergo, so the proxy is required.

## Modes

| Mode | Main loop | Plan mode | Subagents (Task tool) | Background/Haiku tasks |
|---|---|---|---|---|
| `ergo` | Ergo | Ergo | Ergo | Ergo |
| `hybrid` (default) | `mainModel` (default `opusplan`: Sonnet) | Opus | **Ergo** | **Ergo** |

Where hybrid's Opus / Sonnet run is `plannerProvider`:

- `claude` (default): the user's own Claude account. The launcher sets no auth token, so
  Claude Code uses its normal sign-in (Pro/Max/Team/Enterprise subscription, or the user's
  `ANTHROPIC_API_KEY`), and the router passes those requests to Anthropic untouched. Usage
  counts against that Claude account. Nothing about Claude is needed on AWS.
- `bedrock`: Claude on Bedrock with the same AWS credentials (`opusModel` / `sonnetModel`
  are inference profile IDs; the account needs Anthropic model access and its use-case form).
- `anthropic`: Anthropic's API through LiteLLM with `ANTHROPIC_API_KEY`.

Hybrid always sets `CLAUDE_CODE_SUBAGENT_MODEL` and `ANTHROPIC_DEFAULT_HAIKU_MODEL` to Ergo.
The local key travels in the `x-azergo-key` header (`ANTHROPIC_CUSTOM_HEADERS`). In hybrid
mode, give large execution work to subagents (for example the bundled `ergo-executor`
agent) so it runs on Ergo.

## Sign-in methods (`authMethod`, auto-detected from the profile)

- `login` (default): `aws login` with the user's normal AWS console sign-in. It needs no AWS
  Organization or IAM Identity Center, so it suits personal and free-tier accounts, and it
  needs AWS CLI 2.32+. LiteLLM gets the credentials through a helper profile
  `<profile>-azergo-creds` whose `credential_process` runs `aws configure export-credentials`.
- `sso`: IAM Identity Center (`aws sso login`). Needs an AWS Organization.
- `profile`: any other profile the user refreshes themselves; the launcher only checks it.
- `keyfile`: an IAM access key and secret kept in a file (`accessKeyFile`). A helper profile
  `<profile>-azergo-keyfile` runs `aws-keyfile-creds` as its `credential_process`, which reads the file on every call, so
  the key is never copied. It uses SigV4 (Converse), so it works where an SCP denies `bedrock:CallWithBearerToken`.
- `apikey`: an Amazon Bedrock API key. It comes from `AWS_BEARER_TOKEN_BEDROCK` or from `apiKeyFile` (the first
  `ABSK...`/`bedrock-api-key-...` token in the file), is read at proxy start, and is never copied or given to Claude
  Code. Ergo uses the OpenAI-compatible endpoint. An API key cannot list models, so hybrid needs explicit model IDs.
  A 401 `not authorized ... bedrock:InvokeModel` means the IAM user behind the key lacks a Bedrock policy.

## Auth backends

- `converse` (default): LiteLLM signs Bedrock Converse calls with SigV4 using the AWS
  profile (`aws_profile_name`). Credentials refresh automatically.
- `openai`: the documented OpenAI-compatible path (`/openai/v1`). The launcher mints a
  **short-term** Bedrock API key from the profile (`aws-bedrock-token-generator`) and
  restarts the proxy when the key is older than 50 minutes. No long-term key is stored.

## Doing things for the user

- First-time setup: run `${CLAUDE_PLUGIN_ROOT}/scripts/azergo-setup.ps1` on Windows or
  `azergo-setup.sh` on macOS/Linux. It uses `aws login` by default. With `-AuthMethod sso`
  (`--auth sso`) it prompts for the SSO start URL, the Identity Center region, the account ID
  and the role. It needs a browser sign-in, so ask
  the user to run it in their own terminal when you can't answer its prompts. Pass every
  value as a flag to run it non-interactively.
- Status, start, stop and logs: `claude-ergo status|start|stop|logs`. End-to-end test:
  `claude-ergo doctor`, which sends a tiny request through the proxy to Ergo. With the
  `claude` planner it also checks the route to Anthropic and whether Claude Code is signed
  in (only Claude Code holds that sign-in, so doctor can't make a real Opus call). With the
  `bedrock` planner it sends a request to Opus.
- Router debugging: set `AZERGO_ROUTER_DEBUG=1` before `claude-ergo restart`; the log then
  shows each request's method, path and route (never headers or bodies).
- Change mode for one run: `claude-ergo --mode ergo`. Change it permanently: edit `mode` in
  `~/.azergo/config.json`.
- The running Claude Code session cannot switch its own backend. Tell the user to exit and
  start again with `claude-ergo`.
- Never ask for, print, or commit AWS secrets, the proxy `master_key`, or Bedrock API keys.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `Token has expired` / `UnrecognizedClientException` | `claude-ergo login` |
| 401 `bedrock:CallWithBearerToken` with `explicit deny in a service control policy` | the AWS Organization blocks API keys; switch to `keyfile`, `login` or `sso` |
| `Invalid choice ... login` from the AWS CLI | AWS CLI is older than 2.32; update it |
| 403 for an IAM user after `aws login` | attach `iam/ergo-permission-set-policy.json` to that IAM user or role |
| 400 `in-region isn't supported` | use `global.` / `us.` profile (`ergoModel` in config) |
| 400 `model identifier is invalid` | unsupported Region or no model access; try `--region us-west-2` |
| 403 `AccessDeniedException` | permission set is missing the policy in `iam/ergo-permission-set-policy.json` |
| 429 `ThrottlingException` | quota; retry, or request a Service Quotas increase |
| empty reply, `max_tokens` stop | raise output limit to ≥ 8192 |
| proxy auth error | `~/.azergo/master_key` changed while sessions were open; `claude-ergo restart` |
| launcher seems ignored | `~/.claude/settings.json` `env` sets `ANTHROPIC_MODEL`/`CLAUDE_CODE_USE_BEDROCK`; remove them |
| proxy won't start | `claude-ergo logs`; first run downloads LiteLLM via `uv` and can take a minute |
| `Not logged in · Please run /login` in hybrid mode | the `claude` planner uses the user's Claude account: `claude auth login` |
| Bedrock: `Model use case details have not been submitted` / use-case API denied by an SCP | the account can't unlock Claude on Bedrock; use the default `claude` planner |
| `[claude-code:unrecognized_model]` line on stderr | a notice that Claude Code doesn't know the Ergo name; harmless |

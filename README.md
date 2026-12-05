<p align="center">
  <img src="assets/hero.png" alt="azergo v1.4.0: a local router sends subagents to Amazon Ergo-1.0 and planning to Claude Opus and Sonnet on your own Claude plan" width="100%">
</p>

<p align="center">
  <b>Run Claude Code on Amazon Ergo-1.0 with one command.</b><br>
  Sign in with your AWS console login (or IAM Identity Center) · a background proxy you never have to manage · a hybrid mode where Claude plans and Ergo executes.
</p>

<p align="center">
  <img alt="Claude Code plugin" src="https://img.shields.io/badge/Claude%20Code-plugin-D97757">
  <img alt="Amazon Bedrock" src="https://img.shields.io/badge/Amazon%20Bedrock-Ergo--1.0-FF9900">
  <img alt="Auth" src="https://img.shields.io/badge/auth-IAM%20Identity%20Center-232F3E">
  <img alt="License" src="https://img.shields.io/badge/license-MIT-blue">
</p>

---

## Why

Amazon's [coding tools guide for Ergo-1.0](https://docs.aws.amazon.com/bedrock/latest/userguide/model-card-amazon-ergo-1-0-coding-tools.html)
runs Claude Code through a local LiteLLM proxy. That setup takes **two terminals** (one for the
proxy, one for Claude) and a **long-term Bedrock API key** in your environment. azergo removes both:

| | AWS guide | azergo |
|---|---|---|
| Terminals | 2 (proxy + client) | **1**: `claude-ergo` starts the proxy in the background, reuses it across sessions, and stops it when the last session exits |
| Auth | long-term `AWS_BEARER_TOKEN_BEDROCK` | **`aws login`** (your normal console sign-in; no Organization or paid plan) or **IAM Identity Center**: short-lived credentials that refresh automatically, re-login when expired |
| Proxy key | fixed `sk-ergo-local` | random per-install key, owner-only file permissions, bound to `127.0.0.1` |
| Models | everything on Ergo | `ergo` mode **or** `hybrid`: Claude Opus/Sonnet plan **on your own Claude account**, Ergo runs subagents and background tasks |
| OS | bash | Windows (PowerShell/cmd) **and** macOS/Linux (bash) |

## How it works

```
 claude-ergo
   ├─ aws login | aws sso login               (only when the session expired)
   ├─ azergo router  127.0.0.1:4000            (background, hidden, reused, auto-stopped)
   │     ├─ global.amazon.ergo-1.0  ──► LiteLLM 127.0.0.1:4001 ──► Bedrock Converse (SigV4, your profile)
   │     └─ claude-opus / sonnet    ──► api.anthropic.com, unchanged, on your own Claude sign-in   [hybrid]
   └─ claude                                   (ANTHROPIC_BASE_URL → router, per-mode model env)
```

The router picks the route from the model each request names. Ergo requests must carry the
launcher's local key; Claude requests go to Anthropic exactly as Claude Code sent them, with your
subscription sign-in (or your own `ANTHROPIC_API_KEY`). The router never stores or logs them.

## Quick start

**Prerequisites:** [Claude Code](https://code.claude.com/docs), [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html),
[uv](https://docs.astral.sh/uv/getting-started/installation/). The setup script installs the AWS CLI and uv on Windows if they are missing.
No AWS admin setup is needed for the default `aws login` path. You only need AWS CLI 2.32+ and Bedrock access for your console identity ([details](docs/aws-login.md)). Teams on AWS Organizations can use [IAM Identity Center](docs/iam-identity-center.md) instead.

### 1. Install the plugin

```text
/plugin marketplace add Mrgwaps/azergo
/plugin install azergo@azergo
```

Or clone the repo, or unzip the release, and use the scripts directly.

### 2. Run setup once

**Windows (PowerShell)**
```powershell
git clone https://github.com/Mrgwaps/azergo.git
cd azergo
.\scripts\azergo-setup.ps1
```

**macOS / Linux**
```bash
git clone https://github.com/Mrgwaps/azergo.git
cd azergo && ./scripts/azergo-setup.sh
```

By default the setup script adds an `azergo` profile to `~/.aws/config` and runs `aws login`. A browser opens on the
normal AWS console sign-in page, where you approve the request. With `-AuthMethod sso` (`--auth sso`) it asks for your
SSO start URL, Identity Center region, account ID and permission set instead. It then checks that
Ergo is visible and puts `claude-ergo` on your PATH. Hybrid mode needs nothing on AWS for Claude: Opus and
Sonnet use the Claude account you already sign in to Claude Code with.
Inside Claude Code you can run `/azergo:ergo-setup` instead.

Already have a profile (`aws login`, SSO or anything else)? Use `.\scripts\azergo-setup.ps1 -UseExistingProfile -Profile my-profile`.

**IAM access key kept in a file?** For example, a file on a NAS that holds an IAM user's access key ID and secret. azergo's `keyfile` sign-in reads the file every time AWS needs credentials, through a `credential_process` helper (`scripts/aws-keyfile-creds`). The key is never copied to the machine, the proxy config, or Claude Code:

```powershell
.\scripts\azergo-setup.ps1 -AuthMethod keyfile -AccessKeyFile \\nas\share\aws_keys.txt -Mode ergo
```

The file can hold other text too: the first `AKIA...`/`ASIA...` ID and the 40-character secret on its own line are used. It also works where an organization policy blocks Bedrock API keys (see Troubleshooting). Prefer `aws login` where you can, because access keys are long-lived.

**Amazon Bedrock API key instead?** Keep the key in a text file. azergo reads it each time the proxy starts, never copies it, and never passes it to Claude Code:

```powershell
.\scripts\azergo-setup.ps1 -AuthMethod apikey -ApiKeyFile D:\secrets\bedrock_key.txt -Mode ergo
```

The file can hold other text too: the first `ABSK...` or `bedrock-api-key-...` token is used, and `AWS_BEARER_TOKEN_BEDROCK` also works. The IAM user behind the key needs [`iam/ergo-permission-set-policy.json`](iam/ergo-permission-set-policy.json).

### 3. Code

```bash
claude-ergo                 # hybrid (default): Claude plans on your Claude account, Ergo runs subagents
claude-ergo --mode ergo     # everything on Ergo (1M-token context)
claude-ergo doctor          # end-to-end smoke test
```

Arguments the launcher doesn't recognise go to `claude`, for example `claude-ergo -p "explain this repo"` or `claude-ergo -- --resume`.

## Hybrid mode

| Role | Model |
|---|---|
| Plan mode | Claude **Opus**, on your Claude account |
| Main loop | Claude **Sonnet** (`mainModel: opusplan`), or Opus/Sonnet throughout, or `default` for your own `/model` choice |
| Subagents (Task tool) | **Amazon Ergo-1.0** (`CLAUDE_CODE_SUBAGENT_MODEL`) |
| Background / Haiku-class tasks | **Amazon Ergo-1.0** |

Claude does the reasoning-heavy planning and review. The token-heavy execution goes to Ergo, which costs
$1 / $3 per million tokens. The plugin ships an `ergo-executor` subagent built for running a planned
step end to end.

By default (`plannerProvider: claude`) Opus and Sonnet run on **your own Claude account**: the
Pro/Max/Team/Enterprise subscription you sign in to Claude Code with, or your own `ANTHROPIC_API_KEY`.
Their usage counts against that account just like a normal Claude Code session; only Ergo is billed
through AWS. If Claude Code isn't signed in yet, it asks you on first launch (or run `claude auth login`).

Other planners, for accounts that want everything on AWS:

| `plannerProvider` | Opus / Sonnet run on |
|---|---|
| `claude` (default) | your Claude sign-in, straight to Anthropic |
| `bedrock` | Claude on Bedrock with the same AWS credentials (set `opusModel` / `sonnetModel` to inference profile IDs; needs Anthropic model access on the account) |
| `anthropic` | Anthropic's API through LiteLLM, using `ANTHROPIC_API_KEY` from the launcher's environment |

Pick one per run with `--planner`, or save it with `azergo-setup -PlannerProvider` (`--planner` on macOS/Linux).

## Commands and options

| Command | What it does |
|---|---|
| `claude-ergo [run]` | sign in if needed → start/reuse the proxy → launch Claude Code |
| `claude-ergo start` / `stop` / `restart` | manage the background proxy yourself |
| `claude-ergo status` | sign-in method and session, proxy, mode, sessions |
| `claude-ergo login` | sign in again (`aws login` or `aws sso login`) |
| `claude-ergo logs` | tail the proxy logs |
| `claude-ergo doctor` | send a test request to Ergo, check the route to Anthropic and your Claude sign-in (or test the Bedrock planner) |

| Flag | Default | |
|---|---|---|
| `--mode ergo\|hybrid` | `hybrid` | model routing |
| `--planner claude\|bedrock\|anthropic` | `claude` | where hybrid mode's Opus / Sonnet run |
| `--profile NAME` | `azergo` | AWS CLI profile |
| `--auth auto\|login\|sso\|profile\|keyfile\|apikey` | `auto` | how to sign in; `auto` reads it from config.json / the profile |
| `--access-key-file PATH` | | use the IAM access key in PATH (implies `--auth keyfile`) |
| `--api-key-file PATH` | | use the Bedrock API key in PATH (implies `--auth apikey`) |
| `--region R` | `us-west-2` | Bedrock runtime region |
| `--backend converse\|openai` | `converse` | `converse`: SigV4 with auto-refreshing credentials. `openai`: the documented `/openai/v1` endpoint with a short-term key minted from the profile, re-minted every 50 minutes |
| `--port N` | `4000` | local proxy port |
| `--keep-proxy` | off | keep the proxy running after Claude exits |

The saved defaults live in `~/.azergo/config.json`.

### Slash commands (plugin)

`/azergo:ergo-setup` · `/azergo:ergo-status` · `/azergo:ergo-doctor` · `/azergo:ergo-mode hybrid|ergo`

The `amazon-ergo` skill gives Claude the setup, model facts and the troubleshooting table, so you can
just ask it things like *"why is Ergo returning 403?"*.

## Security notes

- No long-term AWS keys are needed. With `aws login` or SSO, credentials are short-lived and refresh automatically.
- With `keyfile`, the access key stays in your own file. The helper prints it only to the AWS SDK/CLI that asked (the standard `credential_process` contract), and it never reaches Claude Code.
- With a Bedrock API key, the key stays in your own file. It is read at proxy start, passed only to the proxy process through its environment (never on a command line), and removed from Claude Code's environment. Prefer `aws login` where you can, because API keys are long-lived.
- The router listens on `127.0.0.1` only, and Ergo requests need a random local key. The key is in
  `~/.azergo/master_key` (owner-only) and reaches Claude Code in the `x-azergo-key` header
  (`ANTHROPIC_CUSTOM_HEADERS`), plus `ANTHROPIC_AUTH_TOKEN` in ergo mode. The router removes it before
  anything goes to Anthropic.
- Your Claude sign-in is only ever sent to Anthropic. The router removes it from Ergo requests
  before they reach LiteLLM, and it never stores or logs headers.
- `AWS_BEARER_TOKEN_BEDROCK` is removed from the Claude Code process environment.
- Least-privilege IAM policy: [`iam/ergo-permission-set-policy.json`](iam/ergo-permission-set-policy.json).

## Troubleshooting

| Symptom | Fix |
|---|---|
| `Token has expired` | `claude-ergo login` |
| 400 `in-region isn't supported` | use the `global.` or `us.` inference profile |
| 403 `AccessDeniedException` | attach the IAM policy to your permission set or IAM user |
| 401 `not authorized to perform: bedrock:CallWithBearerToken ... explicit deny in a service control policy` | your AWS Organization blocks Bedrock API keys; nothing in the account can change that. Use `keyfile`, `aws login` or SSO instead |
| 429 `ThrottlingException` | Bedrock quota; retry or request an increase |
| launcher settings ignored | remove `ANTHROPIC_MODEL` / `CLAUDE_CODE_USE_BEDROCK` from the `env` block of `~/.claude/settings.json` |
| proxy won't start | `claude-ergo logs`. The first run downloads LiteLLM and can take a minute or two |

## Repo layout

```
.claude-plugin/   plugin.json, marketplace.json
skills/amazon-ergo/SKILL.md
commands/         ergo-setup, ergo-status, ergo-doctor, ergo-mode
agents/           ergo-executor (execution subagent for hybrid mode)
scripts/          claude-ergo(.ps1|.cmd), azergo-setup(.ps1|.sh), aws-keyfile-creds(.ps1), azergo-router.py
tests/            router tests: python -m unittest discover -s tests
iam/              permission-set policy
docs/             aws login guide, IAM Identity Center admin guide
assets/           hero image (hero.html is its source)
```

## License

MIT © mrgwaps. Amazon, AWS, Amazon Bedrock and Amazon Ergo are trademarks of Amazon.com, Inc. or its
affiliates. Claude is a trademark of Anthropic, PBC. This is an independent community project, not
affiliated with or endorsed by either company.

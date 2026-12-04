---
description: Set up Amazon Ergo-1.0 for Claude Code (aws login or IAM Identity Center profile, Bedrock checks, claude-ergo launcher)
argument-hint: "[--auth login|sso] [--mode hybrid|ergo] [--profile NAME] [--region REGION] [--use-existing-profile]"
---

Help the user set up azergo. Use the `amazon-ergo` skill for background.

1. Pick the sign-in method:
   - **login** (default): `aws login` with their normal AWS console sign-in. It needs no AWS
     Organization or IAM Identity Center and works on personal and free-tier accounts. It needs
     AWS CLI 2.32+. See `${CLAUDE_PLUGIN_ROOT}/docs/aws-login.md`.
   - **sso**: IAM Identity Center. Only if they already have it. Ask for the start URL, the
     Identity Center region, the AWS account ID and the permission set name. See
     `${CLAUDE_PLUGIN_ROOT}/docs/iam-identity-center.md`.
   - **keyfile**: an IAM access key and secret kept in a text file (for example on a NAS). Ask
     for the file path, never for the key itself. Add `-AuthMethod keyfile -AccessKeyFile <path>`
     (Windows) or `--auth keyfile --access-key-file <path>` (macOS/Linux). Use this when API keys
     fail with an SCP explicit deny on `bedrock:CallWithBearerToken`.
   - **apikey**: an Amazon Bedrock API key kept in a text file. Ask for the file path, never
     for the key itself. Add `-AuthMethod apikey -ApiKeyFile <path>` (Windows) or
     `--auth apikey --api-key-file <path>` (macOS/Linux). Hybrid mode then needs explicit
     `-OpusModel`/`-SonnetModel`, because an API key cannot list models.
   - With `--use-existing-profile`, the script detects the method from the profile.
2. Run the setup script non-interactively, with the Bedrock region (default `us-west-2`) and
   the mode:
   - Windows, login: `powershell -NoProfile -ExecutionPolicy Bypass -File "${CLAUDE_PLUGIN_ROOT}/scripts/azergo-setup.ps1" -AuthMethod login -Profile <p> -Region <region> -Mode <mode>`
   - Windows, sso: add `-AuthMethod sso -SsoStartUrl <url> -SsoRegion <r> -AccountId <id> -RoleName <role>`
   - macOS/Linux: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/azergo-setup.sh" --auth login --profile <p> --region <region> --mode <mode>`
     (for sso add `--auth sso --sso-start-url <url> --sso-region <r> --account-id <id> --role-name <role>`)
   Pass any extra `$ARGUMENTS` through. The sign-in opens the user's browser; tell them to
   approve it there.
3. Report what the script found (signed-in identity, Ergo visibility, hybrid models), then tell
   them to open a new terminal and run `claude-ergo`, or `claude-ergo doctor` for a smoke test.

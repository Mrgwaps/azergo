---
description: Set up Amazon Ergo-1.0 for Claude Code (IAM Identity Center profile, Bedrock checks, claude-ergo launcher)
argument-hint: "[--mode hybrid|ergo] [--profile NAME] [--region REGION] [--use-existing-profile]"
---

Help the user set up azergo. Use the `amazon-ergo` skill for background.

1. Ask for anything missing that the setup script needs, unless they pass `--use-existing-profile`:
   the IAM Identity Center start URL, the Identity Center region, the AWS account ID, the
   permission set name, and the Bedrock region (default `us-west-2`). If they have no
   Identity Center yet, point them to `${CLAUDE_PLUGIN_ROOT}/docs/iam-identity-center.md`.
2. Run the setup script non-interactively with every value as a flag:
   - Windows: `powershell -NoProfile -ExecutionPolicy Bypass -File "${CLAUDE_PLUGIN_ROOT}/scripts/azergo-setup.ps1" -Profile <p> -SsoStartUrl <url> -SsoRegion <r> -AccountId <id> -RoleName <role> -Region <region> -Mode <mode> $ARGUMENTS`
   - macOS/Linux: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/azergo-setup.sh" --profile <p> --sso-start-url <url> --sso-region <r> --account-id <id> --role-name <role> --region <region> --mode <mode> $ARGUMENTS`
   `aws sso login` opens the user's browser. Tell them to finish the sign-in there.
3. Report what the script found (signed-in identity, Ergo visibility, hybrid models), then tell
   them to open a new terminal and run `claude-ergo`, or `claude-ergo doctor` for a smoke test.

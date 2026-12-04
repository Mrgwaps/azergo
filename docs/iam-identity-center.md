# IAM Identity Center setup (admin, one time)

> **Optional.** IAM Identity Center needs an AWS Organization. On a personal or free-tier account,
> use the default [`aws login`](aws-login.md) path instead: it needs none of this.

azergo signs in with **AWS IAM Identity Center** (formerly AWS SSO) instead of a long-term
Bedrock API key. Users get short-lived, auto-refreshing credentials, and nothing secret is
stored in the repo or in shell profiles.

## 1. Enable IAM Identity Center

AWS console → **IAM Identity Center** → **Enable** (choose the organization instance if you use
AWS Organizations). Note the **AWS access portal URL** (`https://d-xxxxxxxxxx.awsapps.com/start`)
and the **Identity Center region**. Users need both during `azergo-setup`.

## 2. Create a permission set

IAM Identity Center → **Permission sets** → **Create permission set** → *Custom*:

- Name: `BedrockErgoUser`
- Session duration: 8–12 hours is comfortable for long coding sessions
- Inline policy: paste [`iam/ergo-permission-set-policy.json`](../iam/ergo-permission-set-policy.json)

| Statement | Needed for |
|---|---|
| `InvokeAmazonErgo` | every mode |
| `InvokeClaudeForHybridPlanning` | `hybrid` mode with `plannerProvider: bedrock` |
| `ShortTermBedrockApiKey` | `backend: openai` only (short-term key minted from the profile) |
| `DiscoverInferenceProfiles` | `azergo-setup` checks and model discovery |

Remove the statements you don't need.

## 3. Assign users

IAM Identity Center → **AWS accounts** → pick the account → **Assign users or groups** →
select the users and the `BedrockErgoUser` permission set.

## 4. Model access

In the Bedrock console for the account, make sure **Amazon Ergo-1.0** (and, for hybrid mode,
the Anthropic Claude models) are available. Ergo is called through the `global.amazon.ergo-1.0`
or `us.amazon.ergo-1.0` inference profile. In-Region inference is not supported.

## 5. Each user

```powershell
.\scripts\azergo-setup.ps1        # Windows
```
```bash
./scripts/azergo-setup.sh         # macOS / Linux
```

The setup script writes this to `~/.aws/config`:

```ini
[sso-session azergo]
sso_start_url = https://d-xxxxxxxxxx.awsapps.com/start
sso_region = us-east-1
sso_registration_scopes = sso:account:access

[profile azergo]
sso_session = azergo
sso_account_id = 123456789012
sso_role_name = BedrockErgoUser
region = us-west-2
output = json
```

Then `aws sso login --profile azergo` opens the browser once. `claude-ergo` runs that sign-in
again by itself when the session expires.

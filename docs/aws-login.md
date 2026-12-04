# Sign in with `aws login` (the default)

`aws login` gives the AWS CLI short-lived credentials from the **same sign-in you use for the
AWS Management Console**. It needs no AWS Organization, no IAM Identity Center and no paid plan,
and nothing long-lived is stored. It is the easiest way to run azergo on a personal or free-tier
account.

## Requirements

- AWS CLI **2.32 or newer** (`aws --version`). Update on Windows with `winget upgrade -e --id Amazon.AWSCLI`.
- A console identity (root, IAM user, or a federated role) that may call Amazon Bedrock. For an
  IAM user or role, attach [`iam/ergo-permission-set-policy.json`](../iam/ergo-permission-set-policy.json)
  as an inline policy. The same policy is used for IAM Identity Center permission sets.
- Amazon Ergo-1.0 available in your Region (Bedrock console → **Model catalog**). For hybrid
  mode, the Anthropic Claude models must be enabled too.

## Setup

```powershell
.\scripts\azergo-setup.ps1                 # Windows; aws login is the default
```
```bash
./scripts/azergo-setup.sh                  # macOS / Linux
```

The setup script adds `[profile azergo]` (Region and output only) to `~/.aws/config` and runs
`aws login --profile azergo`. A browser opens on the console sign-in page; approve the request
there and the CLI writes `login_session` into the profile.

## How azergo uses it

- `claude-ergo` sees `login_session` in the profile and signs in with `aws login` again when the
  session has expired.
- LiteLLM (Python/boto3) gets the credentials through a small helper profile that azergo adds
  and keeps up to date:

  ```ini
  [profile azergo-azergo-creds]
  credential_process = "C:\Program Files\Amazon\AWSCLIV2\aws.exe" configure export-credentials --profile azergo --format process
  region = us-west-2
  ```

  The AWS CLI keeps renewing the temporary credentials from its refresh token, and boto3 asks
  for fresh ones before they expire. This works with any boto3 version, so it doesn't depend on
  whether LiteLLM's boto3 understands `login_session`.

## Switching methods

| Method | When | Flag |
|---|---|---|
| `login` | personal or free-tier accounts; you already sign in to the console | default |
| `sso` | organizations that use IAM Identity Center ([guide](iam-identity-center.md)) | `-AuthMethod sso` / `--auth sso` |
| `profile` | any other profile you refresh yourself (for example `credential_process` or SAML tools) | `-AuthMethod profile` / `--auth profile` |
| `keyfile` | an IAM access key + secret kept in a file (for example on a NAS); also works where an SCP blocks API keys | `-AuthMethod keyfile -AccessKeyFile PATH` / `--access-key-file PATH` |
| `apikey` | an Amazon Bedrock API key kept in a file (or `AWS_BEARER_TOKEN_BEDROCK`) | `-AuthMethod apikey -ApiKeyFile PATH` / `--api-key-file PATH` |

`claude-ergo` detects the method from the profile (`authMethod: auto`). You can force one for a
single run with `claude-ergo --auth login`.

#!/usr/bin/env bash
# azergo-setup.sh - one-time setup on macOS/Linux: AWS CLI profile (aws login by default, or IAM Identity Center), Bedrock checks,
# hybrid model discovery, and installing `claude-ergo` into ~/.local/bin.
#
#   ./azergo-setup.sh [--auth login|sso|profile|keyfile|apikey] [--access-key-file PATH] [--api-key-file PATH] [--profile azergo] [--sso-start-url URL] [--sso-region us-east-1]
#                     [--account-id 123456789012] [--role-name BedrockErgoUser] [--region us-west-2]
#                     [--mode hybrid|ergo] [--backend converse|openai] [--planner claude|bedrock|anthropic]
#                     [--main-model opusplan|opus|sonnet] [--use-existing-profile]
set -euo pipefail
AUTH=login PROFILE=azergo REGION=us-west-2 MODE=hybrid BACKEND=converse PLANNER=claude MAIN=opusplan
START_URL="" SSO_REGION="" ACCOUNT="" ROLE="" EXISTING=false OPUS="" SONNET="" API_KEY_FILE="" ACCESS_KEY_FILE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) PROFILE="$2"; shift 2;;         --sso-start-url) START_URL="$2"; shift 2;;
    --sso-region) SSO_REGION="$2"; shift 2;;   --account-id) ACCOUNT="$2"; shift 2;;
    --role-name) ROLE="$2"; shift 2;;          --region) REGION="$2"; shift 2;;
    --mode) MODE="$2"; shift 2;;               --backend) BACKEND="$2"; shift 2;;
    --planner) PLANNER="$2"; shift 2;;         --main-model) MAIN="$2"; shift 2;;
    --opus-model) OPUS="$2"; shift 2;;         --sonnet-model) SONNET="$2"; shift 2;;
    --auth) AUTH="$2"; AUTH_SET=1; shift 2;;
    --api-key-file) API_KEY_FILE="$2"; [[ -n "${AUTH_SET:-}" ]] || AUTH=apikey; shift 2;;
    --access-key-file) ACCESS_KEY_FILE="$2"; [[ -n "${AUTH_SET:-}" ]] || AUTH=keyfile; shift 2;;
    --use-existing-profile) EXISTING=true; shift;;
    *) echo "unknown option $1" >&2; exit 2;;
  esac
done
say() { printf '\033[36m[azergo]\033[0m %s\n' "$*"; }
ask() { local v="$2"; [[ -n "$v" ]] && { echo "$v"; return; }; read -r -p "$1${3:+ [$3]}: " v; echo "${v:-$3}"; }
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[[ "$AUTH" == apikey ]] || command -v aws >/dev/null || { echo "Install AWS CLI v2 first: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"; exit 1; }
command -v uv  >/dev/null || { say "Installing uv..."; curl -LsSf https://astral.sh/uv/install.sh | sh; }
command -v python3 >/dev/null || { echo "python3 is required"; exit 1; }

if [[ "$EXISTING" == true && -z "${AUTH_SET:-}" ]]; then
  sect="$(awk -v h="[profile $PROFILE]" '/^[[:space:]]*\[/{i=($0==h);next} i' ~/.aws/config 2>/dev/null || true)"
  if grep -q '^login_session' <<<"$sect"; then AUTH=login
  elif grep -qE '^sso_(session|start_url)' <<<"$sect"; then AUTH=sso
  else AUTH=profile; fi
fi
if [[ "$AUTH" == login && "$EXISTING" != true ]]; then
  # aws login (console credentials) needs AWS CLI 2.32+. No Organization / Identity Center required.
  v="$(aws --version 2>&1 | sed -n 's#^aws-cli/\([0-9]*\)\.\([0-9]*\).*#\1 \2#p')"
  read -r maj min <<<"${v:-0 0}"
  (( maj > 2 || (maj == 2 && min >= 32) )) || { echo "aws login needs AWS CLI 2.32+; please update the AWS CLI."; exit 1; }
  if ! awk -v h="[profile $PROFILE]" '/^[[:space:]]*\[/{i=($0==h)} i && /^login_session/{f=1} END{exit !f}' ~/.aws/config 2>/dev/null; then
    mkdir -p ~/.aws
    python3 - ~/.aws/config "$PROFILE" "$REGION" <<'PY'
import sys, re, os
path, prof, reg = sys.argv[1:]
src = open(path).read().splitlines() if os.path.exists(path) else []
out, skip = [], False
for l in src:
    if re.match(r"\s*\[", l): skip = l.strip() == f"[profile {prof}]"
    if not skip: out.append(l)
while out and not out[-1].strip(): out.pop()
out += ["", f"[profile {prof}]", f"region = {reg}", "output = json"]
open(path, "w").write("\n".join(out).lstrip("\n") + "\n")
PY
    say "Prepared [profile $PROFILE] for console sign-in (aws login)"
  fi
elif [[ "$AUTH" == sso && "$EXISTING" != true ]]; then
  START_URL="$(ask 'SSO start URL' "$START_URL")"
  SSO_REGION="$(ask 'IAM Identity Center region' "$SSO_REGION" us-east-1)"
  ACCOUNT="$(ask 'AWS account ID' "$ACCOUNT")"
  ROLE="$(ask 'Permission set / role name' "$ROLE" BedrockErgoUser)"
  mkdir -p ~/.aws
  python3 - ~/.aws/config "$PROFILE" "$START_URL" "$SSO_REGION" "$ACCOUNT" "$ROLE" "$REGION" <<'PY'
import sys, re, os
path, prof, url, sreg, acct, role, reg = sys.argv[1:]
src = open(path).read().splitlines() if os.path.exists(path) else []
heads = {f"[sso-session {prof}]", f"[profile {prof}]"}
out, skip = [], False
for l in src:
    if re.match(r"\s*\[", l): skip = l.strip() in heads
    if not skip: out.append(l)
while out and not out[-1].strip(): out.pop()
out += ["", f"[sso-session {prof}]", f"sso_start_url = {url}", f"sso_region = {sreg}",
        "sso_registration_scopes = sso:account:access", "",
        f"[profile {prof}]", f"sso_session = {prof}", f"sso_account_id = {acct}",
        f"sso_role_name = {role}", f"region = {reg}", "output = json"]
open(path, "w").write("\n".join(out).lstrip("\n") + "\n")
PY
  say "Wrote [profile $PROFILE] to ~/.aws/config"
fi

if [[ "$AUTH" == keyfile ]]; then
  ACCESS_KEY_FILE="$(ask 'Path to the text file holding the IAM access key and secret' "$ACCESS_KEY_FILE")"
  CREDS="$(bash "$DIR/aws-keyfile-creds" "$ACCESS_KEY_FILE")" || { echo "Could not read an access key from $ACCESS_KEY_FILE"; exit 1; }
  say "Found an IAM access key in the file (it stays there; azergo reads it on every use)."
  # Check the key in a subshell only; the credentials never leave it.
  (
    eval "$(python3 -c 'import json,sys,shlex; c=json.loads(sys.argv[1]); print("export AWS_ACCESS_KEY_ID=%s AWS_SECRET_ACCESS_KEY=%s" % (shlex.quote(c["AccessKeyId"]), shlex.quote(c["SecretAccessKey"]))); print("export AWS_SESSION_TOKEN=%s" % shlex.quote(c["SessionToken"]) if "SessionToken" in c else "")' "$CREDS")"
    unset AWS_PROFILE
    arn="$(aws sts get-caller-identity --query Arn --output text 2>/dev/null)" || { echo "AWS rejected the access key in $ACCESS_KEY_FILE"; exit 1; }
    say "Key belongs to $arn"
    if out="$(aws bedrock-runtime converse --model-id global.amazon.ergo-1.0 --region "$REGION" \
          --messages '[{"role":"user","content":[{"text":"Reply with exactly: OK"}]}]' --inference-config maxTokens=8192 \
          --query 'output.message.content[?text].text | [0]' --output text 2>&1)"; then say "Amazon Ergo-1.0 answered: $out"
    else say "Test call to Ergo failed: $(cut -c1-300 <<<"$out")"; fi
  )
  unset CREDS
elif [[ "$AUTH" == apikey ]]; then
  API_KEY_FILE="$(ask 'Path to the text file holding your Bedrock API key' "$API_KEY_FILE")"
  [[ -f "$API_KEY_FILE" ]] || { echo "API key file not found: $API_KEY_FILE"; exit 1; }
  KEY="$(grep -oE 'ABSK[A-Za-z0-9+/=]{20,}|bedrock-api-key-[A-Za-z0-9+/=%._-]{20,}' "$API_KEY_FILE" | head -n1 || true)"
  [[ -n "$KEY" ]] || { echo "No Bedrock API key (ABSK... or bedrock-api-key-...) found in $API_KEY_FILE"; exit 1; }
  say "Found a Bedrock API key in the file (it stays there; azergo reads it each time the proxy starts)."
  # The key goes to curl through a process substitution, not the command line.
  if R="$(curl -sS -m 180 "https://bedrock-runtime.${REGION}.amazonaws.com/openai/v1/chat/completions" \
          -H @<(printf 'Authorization: Bearer %s\n' "$KEY") -H 'content-type: application/json' \
          -d '{"model":"global.amazon.ergo-1.0","max_completion_tokens":8192,"messages":[{"role":"user","content":"Reply with exactly: OK"}]}')"; then
    if grep -q '"choices"' <<<"$R"; then say "Amazon Ergo-1.0 answered."; else
      say "Test call to Ergo failed: $(cut -c1-300 <<<"$R")"
      grep -q 'not authorized' <<<"$R" && say "Attach iam/ergo-permission-set-policy.json (or AmazonBedrockLimitedAccess) to the IAM user behind this key."
    fi
  fi
  unset KEY
  [[ "$MODE" != hybrid || "$PLANNER" != bedrock || ( -n "$OPUS" && -n "$SONNET" ) ]] || \
    say "Hybrid mode with an API key cannot list models; pass --opus-model and --sonnet-model, or use --mode ergo."
elif ! aws sts get-caller-identity --profile "$PROFILE" >/dev/null 2>&1; then
  case "$AUTH" in
    login) aws login --profile "$PROFILE" --region "$REGION";;
    sso)   aws sso login --profile "$PROFILE";;
    *)     echo "Profile '$PROFILE' has no valid credentials; refresh them or use --auth login"; exit 1;;
  esac
fi
if [[ "$AUTH" != apikey && "$AUTH" != keyfile ]]; then
say "Signed in as $(aws sts get-caller-identity --profile "$PROFILE" --query Arn --output text)"
aws bedrock get-inference-profile --inference-profile-identifier global.amazon.ergo-1.0 --profile "$PROFILE" --region "$REGION" >/dev/null 2>&1 \
  && say "Amazon Ergo-1.0 is visible in this account." || say "Could not read global.amazon.ergo-1.0 in $REGION (check model access / IAM policy)."

if [[ "$MODE" == hybrid && "$PLANNER" == bedrock && ( -z "$OPUS" || -z "$SONNET" ) ]]; then
  IDS="$(aws bedrock list-inference-profiles --profile "$PROFILE" --region "$REGION" --type-equals SYSTEM_DEFINED \
          --query 'inferenceProfileSummaries[].inferenceProfileId' --output text 2>/dev/null | tr '\t' '\n')"
  pick() { for s in global. us. ""; do r="$(grep "^${s}.*anthropic\.claude-$1-" <<<"$IDS" | sort -r | head -n1 || true)"; [[ -n "$r" ]] && { echo "$r"; return; }; done; }
  [[ -n "$OPUS" ]] || OPUS="$(pick opus)"; [[ -n "$SONNET" ]] || SONNET="$(pick sonnet)"
  say "Opus -> ${OPUS:-not found}   Sonnet -> ${SONNET:-not found}"
fi
fi

mkdir -p ~/.azergo && chmod 700 ~/.azergo
python3 - ~/.azergo/config.json "$API_KEY_FILE" "$ACCESS_KEY_FILE" <<PY
import json, os, sys
p, keyfile, accessfile = sys.argv[1], sys.argv[2], sys.argv[3]
c = json.load(open(p)) if os.path.exists(p) else {}
c.update(profile="$PROFILE", authMethod="$AUTH", region="$REGION", mode="$MODE", backend="$BACKEND", plannerProvider="$PLANNER", mainModel="$MAIN")
if "$OPUS": c["opusModel"] = "$OPUS"
if "$SONNET": c["sonnetModel"] = "$SONNET"
if "$AUTH" == "apikey": c["apiKeyFile"] = keyfile
else: c.pop("apiKeyFile", None)
if "$AUTH" == "keyfile": c["accessKeyFile"] = accessfile
else: c.pop("accessKeyFile", None)
json.dump(c, open(p, "w"), indent=2)
PY
mkdir -p ~/.local/bin
install -m 755 "$DIR/claude-ergo" ~/.local/bin/claude-ergo
install -m 755 "$DIR/aws-keyfile-creds" ~/.local/bin/aws-keyfile-creds
install -m 644 "$DIR/azergo-router.py" ~/.local/bin/azergo-router.py
say "Installed ~/.local/bin/claude-ergo. Run: claude-ergo   (or: claude-ergo doctor)"
if [[ "$MODE" == hybrid && "$PLANNER" == claude ]]; then
  say "Hybrid mode runs Opus / Sonnet on your own Claude account: sign in when Claude Code asks (or run: claude auth login)."
fi

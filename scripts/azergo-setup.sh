#!/usr/bin/env bash
# azergo-setup.sh - one-time setup on macOS/Linux: IAM Identity Center profile, Bedrock checks,
# hybrid model discovery, and installing `claude-ergo` into ~/.local/bin.
#
#   ./azergo-setup.sh [--profile azergo] [--sso-start-url URL] [--sso-region us-east-1]
#                     [--account-id 123456789012] [--role-name BedrockErgoUser] [--region us-west-2]
#                     [--mode hybrid|ergo] [--backend converse|openai] [--planner bedrock|anthropic]
#                     [--main-model opusplan|opus|sonnet] [--use-existing-profile]
set -euo pipefail
PROFILE=azergo REGION=us-west-2 MODE=hybrid BACKEND=converse PLANNER=bedrock MAIN=opusplan
START_URL="" SSO_REGION="" ACCOUNT="" ROLE="" EXISTING=false OPUS="" SONNET=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) PROFILE="$2"; shift 2;;         --sso-start-url) START_URL="$2"; shift 2;;
    --sso-region) SSO_REGION="$2"; shift 2;;   --account-id) ACCOUNT="$2"; shift 2;;
    --role-name) ROLE="$2"; shift 2;;          --region) REGION="$2"; shift 2;;
    --mode) MODE="$2"; shift 2;;               --backend) BACKEND="$2"; shift 2;;
    --planner) PLANNER="$2"; shift 2;;         --main-model) MAIN="$2"; shift 2;;
    --opus-model) OPUS="$2"; shift 2;;         --sonnet-model) SONNET="$2"; shift 2;;
    --use-existing-profile) EXISTING=true; shift;;
    *) echo "unknown option $1" >&2; exit 2;;
  esac
done
say() { printf '\033[36m[azergo]\033[0m %s\n' "$*"; }
ask() { local v="$2"; [[ -n "$v" ]] && { echo "$v"; return; }; read -r -p "$1${3:+ [$3]}: " v; echo "${v:-$3}"; }
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

command -v aws >/dev/null || { echo "Install AWS CLI v2 first: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"; exit 1; }
command -v uv  >/dev/null || { say "Installing uv..."; curl -LsSf https://astral.sh/uv/install.sh | sh; }
command -v python3 >/dev/null || { echo "python3 is required"; exit 1; }

if [[ "$EXISTING" != true ]]; then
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

aws sts get-caller-identity --profile "$PROFILE" >/dev/null 2>&1 || aws sso login --profile "$PROFILE"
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

mkdir -p ~/.azergo && chmod 700 ~/.azergo
python3 - ~/.azergo/config.json <<PY
import json, os, sys
p = sys.argv[1]
c = json.load(open(p)) if os.path.exists(p) else {}
c.update(profile="$PROFILE", region="$REGION", mode="$MODE", backend="$BACKEND", plannerProvider="$PLANNER", mainModel="$MAIN")
if "$OPUS": c["opusModel"] = "$OPUS"
if "$SONNET": c["sonnetModel"] = "$SONNET"
json.dump(c, open(p, "w"), indent=2)
PY
mkdir -p ~/.local/bin
install -m 755 "$DIR/claude-ergo" ~/.local/bin/claude-ergo
say "Installed ~/.local/bin/claude-ergo. Run: claude-ergo   (or: claude-ergo doctor)"

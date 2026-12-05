<#
.SYNOPSIS
  One-time setup for azergo: AWS CLI profile (console sign-in via `aws login`, or IAM Identity Center), Bedrock checks,
  and installing the `claude-ergo` launcher on your PATH. In hybrid mode (the default) Opus and Sonnet run on your own
  Claude account (the sign-in Claude Code already uses), and only Ergo goes through AWS.

.EXAMPLE
  # Default: sign in with your normal AWS console login (aws login). No Organization or Identity Center needed.
  .\azergo-setup.ps1

.EXAMPLE
  # IAM access key + secret kept in a file (read on every use, never copied). Works where an SCP blocks API keys.
  .\azergo-setup.ps1 -AuthMethod keyfile -AccessKeyFile \\server\share\aws_keys.txt -Mode ergo

.EXAMPLE
  # Amazon Bedrock API key kept in a file (read each time the proxy starts, never copied)
  .\azergo-setup.ps1 -AuthMethod apikey -ApiKeyFile \\server\share\bedrock_key.txt -Mode ergo

.EXAMPLE
  # IAM Identity Center instead (prompts for anything missing)
  .\azergo-setup.ps1 -AuthMethod sso

.EXAMPLE
  # Non-interactive
  .\azergo-setup.ps1 -AuthMethod sso -SsoStartUrl https://d-1234567890.awsapps.com/start -SsoRegion us-east-1 `
      -AccountId 123456789012 -RoleName BedrockErgoUser -Region us-west-2 -Mode hybrid

.EXAMPLE
  # Reuse a profile you already configured with `aws configure sso`
  .\azergo-setup.ps1 -UseExistingProfile -Profile my-sso-profile
#>
[CmdletBinding()]
param(
    [Alias('Profile')][string]$AwsProfile = 'azergo',
    [ValidateSet('login', 'sso', 'profile', 'keyfile', 'apikey')][string]$AuthMethod = 'login',
    [string]$ApiKeyFile,
    [string]$AccessKeyFile,
    [string]$SsoStartUrl,
    [string]$SsoRegion,
    [string]$AccountId,
    [string]$RoleName,
    [string]$Region = 'us-west-2',
    [ValidateSet('ergo', 'hybrid')][string]$Mode = 'hybrid',
    [ValidateSet('converse', 'openai')][string]$Backend = 'converse',
    [ValidateSet('claude', 'bedrock', 'anthropic')][string]$PlannerProvider = 'claude',
    [ValidateSet('opusplan', 'opus', 'sonnet', 'default')][string]$MainModel = 'opusplan',
    [string]$OpusModel,
    [string]$SonnetModel,
    [int]$Port = 4000,
    [switch]$UseExistingProfile,
    [switch]$SkipLogin,
    [switch]$NoPath
)

$ErrorActionPreference = 'Continue'   # aws.exe writes to stderr; failures are checked via $LASTEXITCODE
$AzHome = Join-Path $HOME '.azergo'
$BinDir = Join-Path $AzHome 'bin'
$ConfigPath = Join-Path $AzHome 'config.json'
$AwsConfig = if ($env:AWS_CONFIG_FILE) { $env:AWS_CONFIG_FILE } else { Join-Path $HOME '.aws\config' }
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

function Say([string]$m, [string]$c = 'Cyan') { Write-Host "[azergo] $m" -ForegroundColor $c }
function Ask([string]$prompt, [string]$current, [string]$default = '') {
    if ($current) { return $current }
    $suffix = if ($default) { " [$default]" } else { '' }
    $v = Read-Host "$prompt$suffix"
    if (-not $v) { $v = $default }
    if (-not $v) { throw "$prompt is required." }
    return $v.Trim()
}

function Get-AwsExe {
    $c = Get-Command aws -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $p = 'C:\Program Files\Amazon\AWSCLIV2\aws.exe'
    if (Test-Path $p) { return $p }
    Say 'AWS CLI v2 not found - installing with winget...' 'Yellow'
    winget install -e --id Amazon.AWSCLI --accept-package-agreements --accept-source-agreements --silent
    if (Test-Path $p) { return $p }
    throw 'AWS CLI install failed. Install it manually and re-run.'
}

function Set-IniSection([string]$path, [string]$header, [string[]]$lines) {
    # Replace (or append) one [section] in an AWS-style INI file, leaving the rest untouched.
    $dir = Split-Path $path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $src = if (Test-Path $path) { @(Get-Content $path) } else { @() }
    $out = New-Object System.Collections.Generic.List[string]
    $skip = $false
    foreach ($l in $src) {
        if ($l -match '^\s*\[') { $skip = ($l.Trim() -eq $header) }
        if (-not $skip) { $out.Add($l) }
    }
    while ($out.Count -and -not $out[$out.Count - 1].Trim()) { $out.RemoveAt($out.Count - 1) }
    if ($out.Count) { $out.Add('') }
    $out.Add($header); foreach ($l in $lines) { $out.Add($l) }
    Set-Content -Path $path -Value $out -Encoding ascii
}

# ---- 1. prerequisites ----
$aws = Get-AwsExe
if (-not (Get-Command uv -ErrorAction SilentlyContinue) -and -not (Test-Path (Join-Path $HOME '.local\bin\uv.exe'))) {
    Say 'Installing uv (runs the LiteLLM proxy)...' 'Yellow'
    powershell -NoProfile -ExecutionPolicy Bypass -c 'irm https://astral.sh/uv/install.ps1 | iex'
}
if (-not (Get-Command claude -ErrorAction SilentlyContinue)) {
    Say 'Claude Code CLI not on PATH. Install it with:  irm https://claude.ai/install.ps1 | iex' 'Yellow'
}

function Get-ProfileSettings([string]$name) {
    $h = @{}
    if (-not (Test-Path $AwsConfig)) { return $h }
    $in = $false
    foreach ($l in Get-Content $AwsConfig) {
        if ($l -match '^\s*\[') { $in = ($l.Trim() -eq "[profile $name]"); continue }
        if ($in -and $l -match '^\s*([A-Za-z0-9_]+)\s*=\s*(.*)$') { $h[$Matches[1]] = $Matches[2].Trim() }
    }
    return $h
}

if ($ApiKeyFile -and -not $PSBoundParameters.ContainsKey('AuthMethod')) { $AuthMethod = 'apikey' }
if ($AccessKeyFile -and -not $PSBoundParameters.ContainsKey('AuthMethod')) { $AuthMethod = 'keyfile' }
if ($UseExistingProfile -and -not $PSBoundParameters.ContainsKey('AuthMethod') -and $AuthMethod -ne 'apikey') {
    # Detect how the existing profile signs in.
    $s = Get-ProfileSettings $AwsProfile
    $AuthMethod = if ($s.ContainsKey('login_session')) { 'login' } elseif ($s.ContainsKey('sso_session') -or $s.ContainsKey('sso_start_url')) { 'sso' } else { 'profile' }
}

# ---- 2. AWS profile ----
if ($AuthMethod -eq 'login') {
    # aws login: AWS Management Console credentials, no Organization / Identity Center needed.
    $ver = (& $aws --version 2>&1 | Out-String)
    if ($ver -match 'aws-cli/(\d+)\.(\d+)' -and ([int]$Matches[1] -lt 2 -or ([int]$Matches[1] -eq 2 -and [int]$Matches[2] -lt 32))) {
        throw "aws login needs AWS CLI 2.32 or newer (found $($Matches[0])). Update: winget upgrade -e --id Amazon.AWSCLI"
    }
    if (-not $UseExistingProfile) {
        $s = Get-ProfileSettings $AwsProfile
        if (-not $s.ContainsKey('login_session')) {
            Set-IniSection $AwsConfig "[profile $AwsProfile]" @("region = $Region", 'output = json')
            Say "Prepared [profile $AwsProfile] in $AwsConfig for console sign-in (aws login)." 'Green'
        }
    }
} elseif ($AuthMethod -eq 'sso' -and -not $UseExistingProfile) {
    Say "Configuring AWS profile '$AwsProfile' for IAM Identity Center."
    $SsoStartUrl = Ask 'SSO start URL (e.g. https://d-xxxxxxxxxx.awsapps.com/start)' $SsoStartUrl
    $SsoRegion = Ask 'IAM Identity Center region' $SsoRegion 'us-east-1'
    $AccountId = Ask 'AWS account ID' $AccountId
    $RoleName = Ask 'Permission set / role name' $RoleName 'BedrockErgoUser'
    Set-IniSection $AwsConfig "[sso-session $AwsProfile]" @(
        "sso_start_url = $SsoStartUrl",
        "sso_region = $SsoRegion",
        'sso_registration_scopes = sso:account:access')
    Set-IniSection $AwsConfig "[profile $AwsProfile]" @(
        "sso_session = $AwsProfile",
        "sso_account_id = $AccountId",
        "sso_role_name = $RoleName",
        "region = $Region",
        'output = json')
    Say "Wrote [profile $AwsProfile] and [sso-session $AwsProfile] to $AwsConfig" 'Green'
}

# ---- 3. sign in + checks ----
if ($AuthMethod -eq 'apikey') {
    if (-not $ApiKeyFile) { $ApiKeyFile = Ask 'Path to the text file holding your Bedrock API key' $ApiKeyFile }
    if (-not (Test-Path -LiteralPath $ApiKeyFile)) { throw "API key file not found: $ApiKeyFile" }
    $m = [regex]::Match((Get-Content -LiteralPath $ApiKeyFile -Raw), '(ABSK[A-Za-z0-9+/=]{20,}|bedrock-api-key-[A-Za-z0-9+/=%._-]{20,})')
    if (-not $m.Success) { throw "No Bedrock API key (ABSK... or bedrock-api-key-...) found in $ApiKeyFile" }
    Say 'Found a Bedrock API key in the file (it stays there; azergo reads it each time the proxy starts).' 'Green'
    if (-not $SkipLogin) {
        $body = @{ model = 'global.amazon.ergo-1.0'; max_completion_tokens = 8192; messages = @(@{ role = 'user'; content = 'Reply with exactly: OK' }) } | ConvertTo-Json -Depth 5
        try {
            $r = Invoke-RestMethod -Method Post -Uri "https://bedrock-runtime.$Region.amazonaws.com/openai/v1/chat/completions" -Headers @{ Authorization = "Bearer $($m.Value)" } -Body $body -ContentType 'application/json' -TimeoutSec 180
            Say "Amazon Ergo-1.0 answered: $($r.choices[0].message.content)" 'Green'
        } catch {
            $detail = if ($_.ErrorDetails) { $_.ErrorDetails.Message } else { $_.Exception.Message }
            Say "Test call to Ergo failed: $detail" 'Yellow'
            if ($detail -match 'not authorized') { Say 'The IAM user behind this key needs Bedrock permissions: attach iam/ergo-permission-set-policy.json (or AmazonBedrockLimitedAccess) to it.' 'Yellow' }
        }
    }
    if ($Mode -eq 'hybrid' -and $PlannerProvider -eq 'bedrock' -and (-not $OpusModel -or -not $SonnetModel)) {
        Say 'Hybrid mode with an API key cannot list models; pass -OpusModel and -SonnetModel (Bedrock inference profile IDs), or use -Mode ergo.' 'Yellow'
    }
}
if ($AuthMethod -eq 'keyfile') {
    if (-not $AccessKeyFile) { $AccessKeyFile = Ask 'Path to the text file holding the IAM access key and secret' $AccessKeyFile }
    $helper = Join-Path $ScriptDir 'aws-keyfile-creds.ps1'
    $json = powershell.exe -NoProfile -ExecutionPolicy Bypass -File $helper $AccessKeyFile
    if ($LASTEXITCODE -ne 0) { throw "Could not read an access key from $AccessKeyFile." }
    Say 'Found an IAM access key in the file (it stays there; azergo reads it on every use).' 'Green'
    if (-not $SkipLogin) {
        # Check the key in this process only; the environment variables are removed again below.
        $c = $json | ConvertFrom-Json
        $env:AWS_ACCESS_KEY_ID = $c.AccessKeyId; $env:AWS_SECRET_ACCESS_KEY = $c.SecretAccessKey
        if ($c.PSObject.Properties['SessionToken']) { $env:AWS_SESSION_TOKEN = $c.SessionToken }
        $json = $null; $c = $null
        $savedProfile = $env:AWS_PROFILE; Remove-Item Env:AWS_PROFILE -ErrorAction SilentlyContinue
        try {
            $arn = & $aws sts get-caller-identity --query Arn --output text 2>$null
            if ($LASTEXITCODE -ne 0) { throw "AWS rejected the access key in $AccessKeyFile." }
            Say "Key belongs to $arn" 'Green'
            $msgFile = [IO.Path]::GetTempFileName()
            Set-Content $msgFile '[{"role":"user","content":[{"text":"Reply with exactly: OK"}]}]' -Encoding ascii
            $r = & $aws bedrock-runtime converse --model-id global.amazon.ergo-1.0 --region $Region --messages "file://$msgFile" --inference-config maxTokens=8192 --query 'output.message.content[?text].text | [0]' --output text 2>&1
            $ok = ($LASTEXITCODE -eq 0); Remove-Item $msgFile -ErrorAction SilentlyContinue
            if ($ok) { Say "Amazon Ergo-1.0 answered: $r" 'Green' }
            else { Say "Test call to Ergo failed: $(($r | Out-String).Trim())" 'Yellow'; Say 'Attach iam/ergo-permission-set-policy.json (or AmazonBedrockLimitedAccess) to the IAM user behind this key.' 'Yellow' }
        } finally {
            Remove-Item Env:AWS_ACCESS_KEY_ID, Env:AWS_SECRET_ACCESS_KEY, Env:AWS_SESSION_TOKEN -ErrorAction SilentlyContinue
            if ($savedProfile) { $env:AWS_PROFILE = $savedProfile }
        }
    }
    if ($Mode -eq 'hybrid' -and $PlannerProvider -eq 'bedrock' -and (-not $OpusModel -or -not $SonnetModel)) {
        Say 'Hybrid mode: pass -OpusModel and -SonnetModel (Bedrock inference profile IDs), or use -Mode ergo.' 'Yellow'
    }
}
if (-not $SkipLogin -and $AuthMethod -notin @('apikey', 'keyfile')) {
    & $aws sts get-caller-identity --profile $AwsProfile 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        switch ($AuthMethod) {
            'login' { Say 'Opening browser: sign in with your AWS console login...'; & $aws login --profile $AwsProfile --region $Region }
            'sso'   { Say 'Opening browser for IAM Identity Center sign-in...'; & $aws sso login --profile $AwsProfile }
            default { throw "Profile '$AwsProfile' has no valid credentials. Refresh them, or re-run with -AuthMethod login." }
        }
    }
    $idJson = & $aws sts get-caller-identity --profile $AwsProfile --output json
    if ($LASTEXITCODE -ne 0) { throw "Sign-in for profile '$AwsProfile' failed. Check [profile $AwsProfile] in $AwsConfig and try again." }
    $id = $idJson | ConvertFrom-Json
    Say "Signed in as $($id.Arn)" 'Green'

    & $aws bedrock get-inference-profile --inference-profile-identifier global.amazon.ergo-1.0 --profile $AwsProfile --region $Region --output json 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { Say 'Amazon Ergo-1.0 inference profile is visible in this account.' 'Green' }
    else { Say "Could not read global.amazon.ergo-1.0 in $Region. Check model access and the IAM policy in iam/ (continuing)." 'Yellow' }

    if ($Mode -eq 'hybrid' -and $PlannerProvider -eq 'bedrock' -and (-not $OpusModel -or -not $SonnetModel)) {
        Say 'Discovering Claude inference profiles on Bedrock for hybrid mode...'
        $ids = @(& $aws bedrock list-inference-profiles --profile $AwsProfile --region $Region --type-equals SYSTEM_DEFINED `
                    --query 'inferenceProfileSummaries[].inferenceProfileId' --output json 2>$null | ConvertFrom-Json)
        function Pick([string]$family) {
            foreach ($scope in @('global.', 'us.', '')) {
                $m = @($ids | Where-Object { $_ -like "$scope*anthropic.claude-$family-*" } | Sort-Object -Descending)
                if ($m.Count) { return $m[0] }
            }
            return $null
        }
        if (-not $OpusModel) { $OpusModel = Pick 'opus' }
        if (-not $SonnetModel) { $SonnetModel = Pick 'sonnet' }
        Say "Opus   -> $OpusModel"; Say "Sonnet -> $SonnetModel"
        if (-not $OpusModel -or -not $SonnetModel) { Say 'No Claude inference profiles found. Enable Anthropic models in Bedrock, or use -PlannerProvider anthropic.' 'Yellow' }
    }
}

# ---- 4. azergo config ----
if (-not (Test-Path $AzHome)) { New-Item -ItemType Directory -Path $AzHome | Out-Null }
$cfg = [ordered]@{}
if (Test-Path $ConfigPath) { (Get-Content $ConfigPath -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $cfg[$_.Name] = $_.Value } }
$cfg.profile = $AwsProfile
$cfg.authMethod = $AuthMethod
if ($AuthMethod -eq 'apikey') { $cfg.apiKeyFile = $ApiKeyFile } elseif ($cfg.Contains('apiKeyFile')) { $cfg.Remove('apiKeyFile') }
if ($AuthMethod -eq 'keyfile') { $cfg.accessKeyFile = $AccessKeyFile } elseif ($cfg.Contains('accessKeyFile')) { $cfg.Remove('accessKeyFile') }
# Explicit flags win; otherwise keep what an earlier setup saved, else use the default.
$opts = [ordered]@{ region = 'Region'; mode = 'Mode'; backend = 'Backend'; plannerProvider = 'PlannerProvider'; mainModel = 'MainModel'; port = 'Port' }
foreach ($k in $opts.Keys) {
    if ($PSBoundParameters.ContainsKey($opts[$k]) -or -not $cfg.Contains($k)) { $cfg[$k] = (Get-Variable $opts[$k] -ValueOnly) }
}
if ($OpusModel) { $cfg.opusModel = $OpusModel }
if ($SonnetModel) { $cfg.sonnetModel = $SonnetModel }
$cfg | ConvertTo-Json | Set-Content -Path $ConfigPath -Encoding utf8
Say "Saved $ConfigPath" 'Green'
if ($PlannerProvider -eq 'anthropic' -and -not $env:ANTHROPIC_API_KEY) {
    Say 'Planner provider "anthropic" reads ANTHROPIC_API_KEY from your environment when the proxy starts. Set it as a user environment variable.' 'Yellow'
}

# ---- 5. install launcher ----
if (-not (Test-Path $BinDir)) { New-Item -ItemType Directory -Path $BinDir | Out-Null }
Copy-Item (Join-Path $ScriptDir 'claude-ergo.ps1') $BinDir -Force
Copy-Item (Join-Path $ScriptDir 'claude-ergo.cmd') $BinDir -Force
Copy-Item (Join-Path $ScriptDir 'aws-keyfile-creds.ps1') $BinDir -Force
Copy-Item (Join-Path $ScriptDir 'azergo-router.py') $BinDir -Force
if (-not $NoPath) {
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    if (($userPath -split ';') -notcontains $BinDir) {
        [Environment]::SetEnvironmentVariable('Path', ($userPath.TrimEnd(';') + ";$BinDir"), 'User')
        Say "Added $BinDir to your user PATH (open a new terminal to pick it up)." 'Green'
    }
}
$other = if ($cfg.mode -eq 'hybrid') { 'ergo' } else { 'hybrid' }
Say "Done. Start Claude Code on Ergo with:  claude-ergo                ($($cfg.mode) mode, $AuthMethod auth)" 'Green'
Say "                                     claude-ergo --mode $other  (one run in $other mode)" 'Green'
Say 'Smoke test:                          claude-ergo doctor' 'Green'
if ($cfg.mode -eq 'hybrid' -and $cfg.plannerProvider -eq 'claude') {
    Say 'Hybrid mode runs Opus / Sonnet on your own Claude account: sign in when Claude Code asks (or run: claude auth login).' 'Green'
}


# claude-ergo.ps1 - one-command launcher for Claude Code on Amazon Ergo-1.0 (Amazon Bedrock)
#
# Starts (or reuses) a LiteLLM proxy in the background, authenticated with your
# AWS IAM Identity Center (SSO) profile, then launches Claude Code pointed at it.
# The proxy stops by itself when the last claude-ergo session exits.
#
# Usage:
#   claude-ergo [run] [launcher options] [--] [claude arguments]
#   claude-ergo start|stop|restart|status|login|logs|doctor|config [launcher options]
#
# Launcher options (override ~/.azergo/config.json for this run):
#   --mode ergo|hybrid       ergo: everything on Ergo. hybrid: Claude plans, Ergo executes subagents.
#   --profile NAME           AWS CLI profile (IAM Identity Center / SSO). Default: azergo
#   --region REGION          Bedrock runtime region. Default: us-west-2
#   --backend converse|openai  converse: SigV4 with auto-refreshing SSO creds (default).
#                              openai: OpenAI-compatible endpoint with a short-term key minted from the profile.
#   --port N                 Local proxy port. Default: 4000
#   --keep-proxy             Leave the proxy running after Claude exits.
#   --no-login               Skip the AWS SSO session check (CI, or credentials from env vars).
#   --no-login               Skip the AWS SSO session check (CI / credentials from env).
#
# Anything the launcher does not recognise is passed through to `claude`.
# Use `--` to pass everything after it verbatim.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$AzHome      = Join-Path $HOME '.azergo'
$ConfigPath  = Join-Path $AzHome 'config.json'
$KeyPath     = Join-Path $AzHome 'master_key'
$YamlPath    = Join-Path $AzHome 'litellm.yaml'
$StatePath   = Join-Path $AzHome 'proxy.json'
$SessionsDir = Join-Path $AzHome 'sessions'
$LogDir      = Join-Path $AzHome 'logs'
$OutLog      = Join-Path $LogDir 'proxy.out.log'
$ErrLog      = Join-Path $LogDir 'proxy.err.log'

$Defaults = [ordered]@{
    profile         = 'azergo'
    region          = 'us-west-2'
    mode            = 'hybrid'
    backend         = 'converse'
    port            = 4000
    ergoModel       = 'global.amazon.ergo-1.0'
    reasoningEffort = 'medium'
    plannerProvider = 'bedrock'          # bedrock | anthropic
    opusName        = 'claude-opus-5-5'  # model name Claude Code sees for Opus
    sonnetName      = 'claude-sonnet-5-5'
    opusModel       = ''                 # Bedrock inference profile ID for Opus (hybrid + bedrock planner)
    sonnetModel     = ''                 # Bedrock inference profile ID for Sonnet
    mainModel       = 'opusplan'         # hybrid main-loop model: opusplan | opus | sonnet
    keepProxy       = $false
    healthTimeout   = 300
}

function Write-Az([string]$msg, [string]$color = 'Cyan') { Write-Host "[azergo] $msg" -ForegroundColor $color }
function Fail([string]$msg) { Write-Host "[azergo] $msg" -ForegroundColor Red; exit 1 }

function Initialize-Home {
    foreach ($d in @($AzHome, $SessionsDir, $LogDir)) {
        if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
}

function Protect-File([string]$path) {
    # Owner-only access for files that hold the proxy key.
    try { icacls $path /inheritance:r /grant:r "$($env:USERNAME):(F)" 2>$null | Out-Null } catch { }
}

function Get-Config {
    $cfg = [ordered]@{}
    foreach ($k in $Defaults.Keys) { $cfg[$k] = $Defaults[$k] }
    if (Test-Path $ConfigPath) {
        $j = Get-Content $ConfigPath -Raw | ConvertFrom-Json
        foreach ($p in $j.PSObject.Properties) { $cfg[$p.Name] = $p.Value }
    }
    foreach ($k in @('profile', 'region', 'mode', 'backend', 'port')) {
        $v = [Environment]::GetEnvironmentVariable("AZERGO_$($k.ToUpper())")
        if ($v) { $cfg[$k] = $v }
    }
    return $cfg
}

function Get-AwsExe {
    $c = Get-Command aws -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $p = 'C:\Program Files\Amazon\AWSCLIV2\aws.exe'
    if (Test-Path $p) { return $p }
    Fail 'AWS CLI v2 not found. Install it: winget install -e --id Amazon.AWSCLI'
}

function Get-UvExe {
    $c = Get-Command uv -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $p = Join-Path $HOME '.local\bin\uv.exe'
    if (Test-Path $p) { return $p }
    Fail 'uv not found. Install it: powershell -ExecutionPolicy Bypass -c "irm https://astral.sh/uv/install.ps1 | iex"'
}

function Test-AwsSession($cfg) {
    $ErrorActionPreference = 'Continue'   # native stderr must not throw under PS 5.1
    $aws = Get-AwsExe
    & $aws sts get-caller-identity --profile $cfg.profile --output json 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Invoke-Login($cfg, [switch]$Force) {
    $ErrorActionPreference = 'Continue'
    if ($script:NoLogin -and -not $Force) { return }
    if (-not $Force -and (Test-AwsSession $cfg)) { return }
    $aws = Get-AwsExe
    Write-Az "Signing in to IAM Identity Center for profile '$($cfg.profile)' (a browser window will open)..."
    & $aws sso login --profile $cfg.profile
    if ($LASTEXITCODE -ne 0 -or -not (Test-AwsSession $cfg)) {
        Fail "AWS sign-in failed for profile '$($cfg.profile)'. Run azergo-setup first, or check ~/.aws/config."
    }
    Write-Az 'AWS session OK.' 'Green'
}

function Get-MasterKey {
    if (-not (Test-Path $KeyPath)) {
        $bytes = New-Object byte[] 24
        [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $key = 'sk-azergo-' + (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
        Set-Content -Path $KeyPath -Value $key -NoNewline -Encoding ascii
        Protect-File $KeyPath
    }
    return (Get-Content $KeyPath -Raw).Trim()
}

function Get-ErgoEntry($cfg) {
    if ($cfg.backend -eq 'openai') {
        return @"
  - model_name: $($cfg.ergoModel)
    litellm_params:
      model: openai/$($cfg.ergoModel)
      api_base: https://bedrock-runtime.$($cfg.region).amazonaws.com/openai/v1
      api_key: os.environ/AWS_BEARER_TOKEN_BEDROCK
      extra_body:
        reasoning:
          effort: $($cfg.reasoningEffort)
"@
    }
    return @"
  - model_name: $($cfg.ergoModel)
    litellm_params:
      model: bedrock/converse/$($cfg.ergoModel)
      aws_profile_name: $($cfg.profile)
      aws_region_name: $($cfg.region)
"@
}

function Get-PlannerEntry($cfg, [string]$name, [string]$bedrockId) {
    if ($cfg.plannerProvider -eq 'anthropic') {
        return @"
  - model_name: $name
    litellm_params:
      model: anthropic/$name
      api_key: os.environ/ANTHROPIC_API_KEY
"@
    }
    if (-not $bedrockId) { Fail "Hybrid mode needs a Bedrock inference profile ID for '$name'. Run azergo-setup, or set opusModel/sonnetModel in $ConfigPath." }
    return @"
  - model_name: $name
    litellm_params:
      model: bedrock/$bedrockId
      aws_profile_name: $($cfg.profile)
      aws_region_name: $($cfg.region)
"@
}

function New-LiteLLMConfig($cfg, [string]$masterKey) {
    $entries = @(Get-ErgoEntry $cfg)
    if ($cfg.mode -eq 'hybrid') {
        $entries += Get-PlannerEntry $cfg $cfg.opusName $cfg.opusModel
        $entries += Get-PlannerEntry $cfg $cfg.sonnetName $cfg.sonnetModel
    }
    $yaml = "# Generated by claude-ergo. Edit ~/.azergo/config.json instead of this file.`nmodel_list:`n" +
            ($entries -join "`n") + "`n" + @"
litellm_settings:
  drop_params: true
general_settings:
  master_key: $masterKey
"@
    Set-Content -Path $YamlPath -Value $yaml -Encoding utf8
    Protect-File $YamlPath
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($yaml + "|" + $cfg.profile + "|" + $cfg.backend)) | ForEach-Object { $_.ToString('x2') }) -join ''
    return $hash
}

function Test-Health([int]$port) {
    try {
        $r = Invoke-WebRequest -Uri "http://127.0.0.1:$port/health/liveliness" -UseBasicParsing -TimeoutSec 2
        return ($r.StatusCode -eq 200)
    } catch { return $false }
}

function Get-State {
    if (Test-Path $StatePath) { return (Get-Content $StatePath -Raw | ConvertFrom-Json) }
    return $null
}

function Test-PidAlive([int]$procId) {
    return [bool](Get-Process -Id $procId -ErrorAction SilentlyContinue)
}

function Stop-Proxy([switch]$Quiet) {
    $ErrorActionPreference = 'Continue'
    $st = Get-State
    if ($st -and $st.pid -and (Test-PidAlive $st.pid)) {
        & taskkill /PID $st.pid /T /F 2>$null | Out-Null
        if (-not $Quiet) { Write-Az "Proxy stopped (pid $($st.pid))." }
    } elseif (-not $Quiet) { Write-Az 'No managed proxy running.' }
    Remove-Item $StatePath -ErrorAction SilentlyContinue
}

function Get-ShortTermKey($cfg) {
    $ErrorActionPreference = 'Continue'
    # Mint a short-term Bedrock API key from the SSO profile (no static key on disk).
    $uv = Get-UvExe
    $old = $env:AWS_PROFILE; $env:AWS_PROFILE = $cfg.profile
    try {
        $code = "from aws_bedrock_token_generator import provide_token; print(provide_token(region='$($cfg.region)'))"
        $tok = & $uv run --quiet --no-project --with aws-bedrock-token-generator python -c $code
        if ($LASTEXITCODE -ne 0 -or -not $tok) { Fail 'Could not mint a short-term Bedrock key from the SSO profile.' }
        return ($tok | Select-Object -Last 1).Trim()
    } finally { $env:AWS_PROFILE = $old }
}

function Start-Proxy($cfg) {
    Initialize-Home
    $port = [int]$cfg.port
    $hash = New-LiteLLMConfig $cfg (Get-MasterKey)
    $st = Get-State
    $healthy = Test-Health $port

    if ($healthy) {
        $tokenStale = $false
        if ($st -and $cfg.backend -eq 'openai' -and $st.PSObject.Properties['mintedAt'] -and $st.mintedAt) {
            $tokenStale = ((Get-Date) - [datetime]$st.mintedAt).TotalMinutes -gt 50
        }
        if ($st -and $st.hash -eq $hash -and -not $tokenStale) { Write-Az "Reusing proxy on 127.0.0.1:$port."; return }
        if ($st -and (Test-PidAlive $st.pid)) { Write-Az 'Proxy config changed; restarting proxy...'; Stop-Proxy -Quiet; Start-Sleep 1 }
        else { Fail "Port $port is in use by a process claude-ergo does not manage. Use --port to pick another." }
    } elseif ($st) { Remove-Item $StatePath -ErrorAction SilentlyContinue }

    $uv = Get-UvExe
    $saved = @{}
    $envs = @{ AWS_PROFILE = $cfg.profile; AWS_REGION = $cfg.region; AWS_DEFAULT_REGION = $cfg.region; PYTHONIOENCODING = 'utf-8'; PYTHONUTF8 = '1' }
    $minted = $null
    if ($cfg.backend -eq 'openai') { $envs['AWS_BEARER_TOKEN_BEDROCK'] = Get-ShortTermKey $cfg; $minted = (Get-Date).ToString('o') }
    foreach ($k in $envs.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $envs[$k]) }
    try {
        $argLine = "tool run --from ""litellm[proxy]"" litellm --config ""$YamlPath"" --host 127.0.0.1 --port $port"
        Write-Az "Starting LiteLLM proxy in the background on 127.0.0.1:$port (first run downloads LiteLLM)..."
        $p = Start-Process -FilePath $uv -ArgumentList $argLine -WindowStyle Hidden -PassThru `
                -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog
    } finally {
        foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
    }
    @{ pid = $p.Id; port = $port; hash = $hash; mode = $cfg.mode; backend = $cfg.backend; profile = $cfg.profile; started = (Get-Date).ToString('o'); mintedAt = $minted } |
        ConvertTo-Json | Set-Content -Path $StatePath -Encoding utf8

    $deadline = (Get-Date).AddSeconds([int]$cfg.healthTimeout)
    while ((Get-Date) -lt $deadline) {
        if (Test-Health $port) { Write-Az "Proxy ready (pid $($p.Id))." 'Green'; return }
        if ($p.HasExited) { break }
        Start-Sleep -Milliseconds 750
    }
    Write-Az 'Proxy failed to start. Last log lines:' 'Red'
    if (Test-Path $ErrLog) { Get-Content $ErrLog -Tail 25 | ForEach-Object { Write-Host "  $_" } }
    Stop-Proxy -Quiet
    exit 1
}

function Register-Session {
    Set-Content -Path (Join-Path $SessionsDir "$PID") -Value (Get-Date).ToString('o')
}

function Unregister-Session($cfg) {
    Remove-Item (Join-Path $SessionsDir "$PID") -ErrorAction SilentlyContinue
    $alive = 0
    foreach ($f in Get-ChildItem $SessionsDir -File -ErrorAction SilentlyContinue) {
        $n = 0
        if ([int]::TryParse($f.Name, [ref]$n) -and (Test-PidAlive $n)) { $alive++ } else { Remove-Item $f.FullName -ErrorAction SilentlyContinue }
    }
    if ($alive -eq 0 -and -not [bool]$cfg.keepProxy) { Stop-Proxy -Quiet; Write-Az 'Last session closed; proxy stopped.' }
}

function Set-ClaudeEnv($cfg) {
    $ergo = $cfg.ergoModel
    $env:ANTHROPIC_BASE_URL = "http://127.0.0.1:$($cfg.port)"
    $env:ANTHROPIC_AUTH_TOKEN = Get-MasterKey
    foreach ($k in @('CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX', 'ANTHROPIC_API_KEY', 'AWS_BEARER_TOKEN_BEDROCK')) {
        Remove-Item "Env:$k" -ErrorAction SilentlyContinue
    }
    $env:CLAUDE_CODE_SUBAGENT_MODEL = $ergo
    $env:ANTHROPIC_DEFAULT_HAIKU_MODEL = $ergo
    if ($cfg.mode -eq 'hybrid') {
        $env:ANTHROPIC_DEFAULT_OPUS_MODEL = $cfg.opusName
        $env:ANTHROPIC_DEFAULT_SONNET_MODEL = $cfg.sonnetName
        $env:ANTHROPIC_MODEL = $cfg.mainModel
        Remove-Item Env:CLAUDE_CODE_MAX_CONTEXT_TOKENS -ErrorAction SilentlyContinue
    } else {
        $env:ANTHROPIC_MODEL = $ergo
        $env:ANTHROPIC_DEFAULT_OPUS_MODEL = $ergo
        $env:ANTHROPIC_DEFAULT_SONNET_MODEL = $ergo
        $env:CLAUDE_CODE_MAX_CONTEXT_TOKENS = '1048568'
    }
    $env:AZERGO_ACTIVE = $cfg.mode
}

function Test-UserSettingsOverride {
    $s = Join-Path $HOME '.claude\settings.json'
    if (-not (Test-Path $s)) { return }
    try {
        $j = Get-Content $s -Raw | ConvertFrom-Json
        if ($j.PSObject.Properties['env']) {
            $bad = @($j.env.PSObject.Properties.Name | Where-Object { $_ -in @('CLAUDE_CODE_USE_BEDROCK', 'ANTHROPIC_MODEL', 'ANTHROPIC_BASE_URL', 'ANTHROPIC_AUTH_TOKEN', 'CLAUDE_CODE_SUBAGENT_MODEL') })
            if ($bad.Count) { Write-Az "Warning: ~/.claude/settings.json sets $($bad -join ', ') in its env block, which overrides this launcher." 'Yellow' }
        }
    } catch { }
}

function Show-Status($cfg) {
    $st = Get-State
    Write-Host "Config      : $ConfigPath"
    Write-Host "Mode        : $($cfg.mode)   backend: $($cfg.backend)   profile: $($cfg.profile)   region: $($cfg.region)"
    Write-Host "Ergo model  : $($cfg.ergoModel)"
    if ($cfg.mode -eq 'hybrid') { Write-Host "Planner     : $($cfg.plannerProvider)  opus=$($cfg.opusModel) sonnet=$($cfg.sonnetModel)  main=$($cfg.mainModel)" }
    $aws = if (Test-AwsSession $cfg) { 'signed in' } else { 'NOT signed in (run: claude-ergo login)' }
    Write-Host "AWS session : $aws"
    $h = Test-Health ([int]$cfg.port)
    if ($h -and $st) { Write-Host "Proxy       : running pid $($st.pid) on 127.0.0.1:$($st.port) ($($st.mode)/$($st.backend))" }
    elseif ($h) { Write-Host "Proxy       : port $($cfg.port) answers but is not managed by claude-ergo" }
    else { Write-Host 'Proxy       : stopped' }
    $n = @(Get-ChildItem $SessionsDir -File -ErrorAction SilentlyContinue).Count
    Write-Host "Sessions    : $n"
}

function Invoke-Doctor($cfg) {
    Invoke-Login $cfg
    Start-Proxy $cfg
    $models = @($cfg.ergoModel)
    if ($cfg.mode -eq 'hybrid') { $models += $cfg.opusName }
    foreach ($m in $models) {
        $body = @{ model = $m; max_tokens = 8192; messages = @(@{ role = 'user'; content = 'Reply with exactly: OK' }) } | ConvertTo-Json -Depth 5
        try {
            $r = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$($cfg.port)/v1/messages" -Body $body -ContentType 'application/json' `
                    -Headers @{ 'x-api-key' = (Get-MasterKey); 'anthropic-version' = '2023-06-01' } -TimeoutSec 180
            $text = ($r.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join ' '
            Write-Az "$m -> $text" 'Green'
        } catch {
            Write-Az "$m -> FAILED: $($_.Exception.Message)" 'Red'
            if ($_.ErrorDetails) { Write-Host "  $($_.ErrorDetails.Message)" }
        }
    }
}

# ---------------- argument parsing ----------------
$script:NoLogin = [bool]$env:AZERGO_NO_LOGIN
$action = 'run'
$claudeArgs = New-Object System.Collections.Generic.List[string]
$overrides = @{}
$actions = @('run', 'start', 'stop', 'restart', 'status', 'login', 'logs', 'doctor', 'config')
$i = 0
$rest = @($args)
if ($rest.Count -gt 0 -and $actions -contains [string]$rest[0]) { $action = [string]$rest[0]; $i = 1 }
while ($i -lt $rest.Count) {
    $a = [string]$rest[$i]
    switch -Exact ($a) {
        '--'           { for ($j = $i + 1; $j -lt $rest.Count; $j++) { $claudeArgs.Add([string]$rest[$j]) }; $i = $rest.Count; continue }
        '--mode'       { $overrides.mode = [string]$rest[$i + 1]; $i += 2; continue }
        '--profile'    { $overrides.profile = [string]$rest[$i + 1]; $i += 2; continue }
        '--region'     { $overrides.region = [string]$rest[$i + 1]; $i += 2; continue }
        '--backend'    { $overrides.backend = [string]$rest[$i + 1]; $i += 2; continue }
        '--port'       { $overrides.port = [int]$rest[$i + 1]; $i += 2; continue }
        '--keep-proxy' { $overrides.keepProxy = $true; $i += 1; continue }
        '--no-login'   { $script:NoLogin = $true; $i += 1; continue }
        default        { $claudeArgs.Add($a); $i += 1 }
    }
}

Initialize-Home
$cfg = Get-Config
foreach ($k in $overrides.Keys) { $cfg[$k] = $overrides[$k] }
if ($cfg.mode -notin @('ergo', 'hybrid')) { Fail "Unknown mode '$($cfg.mode)'. Use ergo or hybrid." }
if ($cfg.backend -notin @('converse', 'openai')) { Fail "Unknown backend '$($cfg.backend)'. Use converse or openai." }

switch ($action) {
    'login'   { Invoke-Login $cfg -Force; break }
    'start'   { Invoke-Login $cfg; Start-Proxy $cfg; break }
    'stop'    { Stop-Proxy; break }
    'restart' { Stop-Proxy -Quiet; Invoke-Login $cfg; Start-Proxy $cfg; break }
    'status'  { Show-Status $cfg; break }
    'logs'    { if (Test-Path $ErrLog) { Get-Content $ErrLog -Tail 60 } ; if (Test-Path $OutLog) { Get-Content $OutLog -Tail 20 }; break }
    'doctor'  { Invoke-Doctor $cfg; break }
    'config'  { $cfg | ConvertTo-Json; break }
    'run' {
        $claude = Get-Command claude -ErrorAction SilentlyContinue
        if (-not $claude) { Fail 'Claude Code CLI not found. Install it: irm https://claude.ai/install.ps1 | iex' }
        Test-UserSettingsOverride
        Invoke-Login $cfg
        Start-Proxy $cfg
        Register-Session
        Set-ClaudeEnv $cfg
        $label = if ($cfg.mode -eq 'hybrid') { "hybrid: $($cfg.mainModel) plans, $($cfg.ergoModel) runs subagents" } else { "all requests -> $($cfg.ergoModel)" }
        Write-Az "Launching Claude Code ($label)" 'Green'
        $code = 0
        try { & $claude.Source @claudeArgs; $code = $LASTEXITCODE }
        finally { Unregister-Session $cfg }
        exit $code
    }
}


# claude-ergo.ps1 - one-command launcher for Claude Code on Amazon Ergo-1.0 (Amazon Bedrock)
#
# Starts (or reuses) a small local router in the background, then launches Claude Code pointed at it.
# The router sends Ergo requests to a LiteLLM proxy signed in with your AWS credentials, and Claude
# (Opus / Sonnet) requests straight to Anthropic on your own Claude account.
# The proxy stops by itself when the last claude-ergo session exits.
#
# Usage:
#   claude-ergo [run] [launcher options] [--] [claude arguments]
#   claude-ergo start|stop|restart|status|login|logs|doctor|config [launcher options]
#
# Launcher options (override ~/.azergo/config.json for this run):
#   --mode ergo|hybrid       ergo: everything on Ergo. hybrid: Claude plans, Ergo executes subagents.
#   --planner claude|bedrock|anthropic  Where hybrid mode's Opus / Sonnet run. claude (default): your
#                            own Claude sign-in (subscription or ANTHROPIC_API_KEY), sent straight to
#                            Anthropic. bedrock: Claude on Bedrock. anthropic: API key through LiteLLM.
#   --profile NAME           AWS CLI profile (IAM Identity Center or aws login). Default: azergo
#   --region REGION          Bedrock runtime region. Default: us-west-2
#   --backend converse|openai  converse: SigV4 with auto-refreshing SSO creds (default).
#                              openai: OpenAI-compatible endpoint with a short-term key minted from the profile.
#   --port N                 Local proxy port. Default: 4000
#   --keep-proxy             Leave the proxy running after Claude exits.
#   --auth auto|login|sso|profile|keyfile|apikey  How to sign in. login: AWS Management Console
#                            sign-in (aws login). sso: IAM Identity Center (aws sso login). profile: any
#                            other profile you refresh yourself. keyfile: IAM access key kept in a file.
#                            apikey: Amazon Bedrock API key. auto (default) reads config.json / ~/.aws/config.
#   --access-key-file PATH   Use the IAM access key + secret in PATH (implies --auth keyfile).
#   --api-key-file PATH      Use the Bedrock API key in PATH (implies --auth apikey).
#   --no-login               Skip the AWS sign-in check (CI, or credentials from env vars).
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
    authMethod      = 'auto'             # auto | login | sso | profile | apikey
    apiKeyFile      = ''                 # apikey: file holding the Bedrock API key (read at proxy start, never copied)
    accessKeyFile   = ''                 # keyfile: file holding an IAM access key + secret (read on every use, never copied)
    region          = 'us-west-2'
    mode            = 'hybrid'
    backend         = 'converse'
    port            = 4000
    ergoModel       = 'global.amazon.ergo-1.0'
    reasoningEffort = 'medium'
    plannerProvider = 'claude'           # claude: your own Claude sign-in (subscription or API key), sent
                                         #   straight to Anthropic. bedrock: Claude on Bedrock. anthropic: API key via LiteLLM.
    opusName        = 'claude-opus-5-5'  # model name Claude Code sees for Opus (bedrock / anthropic planners)
    sonnetName      = 'claude-sonnet-5-5'
    opusModel       = ''                 # Bedrock inference profile ID for Opus (hybrid + bedrock planner)
    sonnetModel     = ''                 # Bedrock inference profile ID for Sonnet
    mainModel       = 'opusplan'         # hybrid main-loop model: opusplan | opus | sonnet | default (your /model choice)
    anthropicUrl    = 'https://api.anthropic.com'   # where the router sends Claude requests (claude planner)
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
    $p = if ($cfg.authMethod -eq 'keyfile') { Get-SdkProfile $cfg } else { $cfg.profile }
    & $aws sts get-caller-identity --profile $p --output json 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Get-BedrockApiKey($cfg) {
    # Long-term or short-term Bedrock API key: from AWS_BEARER_TOKEN_BEDROCK, or read from
    # apiKeyFile at proxy start (the first ABSK... / bedrock-api-key-... token in the file).
    # The key is only ever handed to the proxy process; it is never written anywhere.
    if ($script:EnvApiKey) { return $script:EnvApiKey }
    $file = [string]$cfg.apiKeyFile
    if (-not $file) { Fail 'authMethod apikey needs AWS_BEARER_TOKEN_BEDROCK in the environment or apiKeyFile in ~/.azergo/config.json.' }
    if (-not (Test-Path -LiteralPath $file)) { Fail "Bedrock API key file not found: $file" }
    $m = [regex]::Match((Get-Content -LiteralPath $file -Raw), '(ABSK[A-Za-z0-9+/=]{20,}|bedrock-api-key-[A-Za-z0-9+/=%._-]{20,})')
    if (-not $m.Success) { Fail "No Bedrock API key (ABSK... or bedrock-api-key-...) found in $file" }
    return $m.Value
}

function Get-KeyPrint([string]$key) {
    if (-not $key) { return '' }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    return (($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($key)) | Select-Object -First 8 | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Invoke-Login($cfg, [switch]$Force) {
    $ErrorActionPreference = 'Continue'
    if ($cfg.authMethod -eq 'apikey') { [void](Get-BedrockApiKey $cfg); return }   # nothing to sign in to
    if ($cfg.authMethod -eq 'keyfile') {
        if ($script:NoLogin -and -not $Force) { return }
        if (-not (Test-AwsSession $cfg)) { Fail "AWS rejected the access key in $($cfg.accessKeyFile), or the file could not be read. Check the file, and that the key is active in IAM." }
        return
    }
    if ($script:NoLogin -and -not $Force) { return }
    if (-not $Force -and (Test-AwsSession $cfg)) { return }
    $aws = Get-AwsExe
    switch ($cfg.authMethod) {
        'sso' {
            Write-Az "Signing in to IAM Identity Center for profile '$($cfg.profile)' (a browser window will open)..."
            & $aws sso login --profile $cfg.profile
        }
        'login' {
            Write-Az "Signing in with your AWS console login for profile '$($cfg.profile)' (a browser window will open)..."
            & $aws login --profile $cfg.profile --region $cfg.region
        }
        default {
            Fail "Credentials for profile '$($cfg.profile)' are missing or expired. Refresh them, or set authMethod to sso or login (azergo-setup -AuthMethod login)."
        }
    }
    if ($LASTEXITCODE -ne 0 -or -not (Test-AwsSession $cfg)) {
        Fail "AWS sign-in failed for profile '$($cfg.profile)'. Run azergo-setup first, or check ~/.aws/config."
    }
    Write-Az 'AWS session OK.' 'Green'
}

function Get-AwsConfigPath {
    if ($env:AWS_CONFIG_FILE) { return $env:AWS_CONFIG_FILE }
    return (Join-Path $HOME '.aws\config')
}

function Get-ProfileSettings([string]$name) {
    # Keys of [profile NAME] (or [default]) in the AWS config file.
    $h = @{}
    $path = Get-AwsConfigPath
    if (-not (Test-Path $path)) { return $h }
    $header = if ($name -eq 'default') { '[default]' } else { "[profile $name]" }
    $in = $false
    foreach ($l in Get-Content $path) {
        if ($l -match '^\s*\[') { $in = ($l.Trim() -eq $header); continue }
        if ($in -and $l -match '^\s*([A-Za-z0-9_]+)\s*=\s*(.*)$') { $h[$Matches[1]] = $Matches[2].Trim() }
    }
    return $h
}

function Resolve-AuthMethod($cfg) {
    $m = [string]$cfg.authMethod
    if ($m -in @('sso', 'login', 'profile', 'apikey', 'keyfile')) { return $m }
    if ($m -and $m -ne 'auto') { Fail "Unknown auth method '$m'. Use auto, sso, login, profile, keyfile or apikey." }
    if ($cfg.accessKeyFile) { return 'keyfile' }
    if ($cfg.apiKeyFile) { return 'apikey' }
    $s = Get-ProfileSettings $cfg.profile
    if ($s.ContainsKey('login_session')) { return 'login' }
    if ($s.ContainsKey('sso_session') -or $s.ContainsKey('sso_start_url')) { return 'sso' }
    return 'profile'
}

function Set-IniSection([string]$path, [string]$header, [string[]]$lines) {
    # Replace (or append) one [section] in an AWS-style INI file, leaving the rest untouched.
    $dir = Split-Path $path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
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

function Format-CredArg([string]$path) {
    # credential_process lines are parsed differently by boto3 (strips quotes) and by the AWS
    # credential loader LiteLLM uses for Claude models (keeps them). Leave a path unquoted when it
    # has no spaces, else try its 8.3 short form, and only quote as a last resort.
    if ($path -notmatch '\s') { return $path }
    try {
        $fso = New-Object -ComObject Scripting.FileSystemObject
        $short = if (Test-Path -LiteralPath $path -PathType Container) { $fso.GetFolder($path).ShortPath } else { $fso.GetFile($path).ShortPath }
        if ($short -and $short -notmatch '\s') { return $short }
    } catch { }
    return "`"$path`""
}

function Get-SdkProfile($cfg) {
    # The profile LiteLLM (boto3) signs Bedrock calls with. SSO and plain profiles are used
    # as they are. Console sign-in (aws login) credentials are handed over through a helper
    # profile whose credential_process asks the AWS CLI for them, so boto3 refreshes them
    # whatever its version, and the CLI keeps renewing them from its refresh token.
    # Access keys kept in a file (keyfile) go through a helper profile whose credential_process
    # runs aws-keyfile-creds.ps1, which reads the file on every call: the key is never copied.
    if ($cfg.authMethod -eq 'apikey') { return '' }
    if ($cfg.authMethod -eq 'keyfile') {
        $file = [string]$cfg.accessKeyFile
        if (-not $file) { Fail 'authMethod keyfile needs accessKeyFile in ~/.azergo/config.json (or --access-key-file PATH).' }
        $helper = Join-Path $PSScriptRoot 'aws-keyfile-creds.ps1'
        if (-not (Test-Path -LiteralPath $helper)) { Fail "Missing helper $helper. Re-run azergo-setup to reinstall the launcher." }
        $name = "$($cfg.profile)-azergo-keyfile"
        $want = @(
            "credential_process = powershell.exe -NoProfile -ExecutionPolicy Bypass -File $(Format-CredArg $helper) $(Format-CredArg $file)",
            "region = $($cfg.region)")
    } elseif ($cfg.authMethod -ne 'login') {
        return $cfg.profile
    } else {
        $name = "$($cfg.profile)-azergo-creds"
        $want = @(
            "credential_process = $(Format-CredArg (Get-AwsExe)) configure export-credentials --profile $($cfg.profile) --format process",
            "region = $($cfg.region)")
    }
    $have = Get-ProfileSettings $name
    if ($have['credential_process'] -ne ($want[0] -replace '^credential_process = ', '') -or $have['region'] -ne $cfg.region) {
        Set-IniSection (Get-AwsConfigPath) "[profile $name]" $want
    }
    return $name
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
    if ($cfg.backend -eq 'openai' -or $cfg.authMethod -eq 'apikey') {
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
      aws_profile_name: $($cfg.sdkProfile)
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
    if ($cfg.authMethod -eq 'apikey') {
        return @"
  - model_name: $name
    litellm_params:
      model: bedrock/$bedrockId
      api_key: os.environ/AWS_BEARER_TOKEN_BEDROCK
      aws_region_name: $($cfg.region)
"@
    }
    return @"
  - model_name: $name
    litellm_params:
      model: bedrock/$bedrockId
      aws_profile_name: $($cfg.sdkProfile)
      aws_region_name: $($cfg.region)
"@
}

function Test-ClaudePlanner($cfg) { return ($cfg.mode -eq 'hybrid' -and $cfg.plannerProvider -eq 'claude') }

function Get-LocalModels($cfg) {
    # Model names the local proxy serves. Every other model goes to Anthropic with Claude Code's own sign-in.
    $m = @($cfg.ergoModel)
    if ($cfg.mode -eq 'hybrid' -and -not (Test-ClaudePlanner $cfg)) { $m += @($cfg.opusName, $cfg.sonnetName) }
    return $m
}

function New-LiteLLMConfig($cfg, [string]$masterKey) {
    $entries = @(Get-ErgoEntry $cfg)
    if ($cfg.mode -eq 'hybrid' -and -not (Test-ClaudePlanner $cfg)) {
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
    # The key fingerprint makes a changed Bedrock API key restart the proxy; the key itself is never written.
    $routerFile = Join-Path $PSScriptRoot 'azergo-router.py'
    $routerVer = if (Test-Path -LiteralPath $routerFile) { (Get-FileHash -LiteralPath $routerFile -Algorithm SHA256).Hash } else { '' }
    $routerSig = "router|$routerVer|" + ((Get-LocalModels $cfg) -join ',') + "|" + $cfg.anthropicUrl
    $hash = ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($yaml + "|" + $cfg.profile + "|" + $cfg.backend + "|" + $cfg.authMethod + "|" + $script:ApiKeyPrint + "|" + $routerSig)) | ForEach-Object { $_.ToString('x2') }) -join ''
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
    $old = $env:AWS_PROFILE; $env:AWS_PROFILE = $cfg.sdkProfile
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
    $cfg.sdkProfile = Get-SdkProfile $cfg
    $apiKey = $null
    if ($cfg.authMethod -eq 'apikey') { $apiKey = Get-BedrockApiKey $cfg }
    $script:ApiKeyPrint = Get-KeyPrint $apiKey
    $hash = New-LiteLLMConfig $cfg (Get-MasterKey)
    $st = Get-State
    $healthy = Test-Health $port

    if ($healthy) {
        $tokenStale = $false
        if ($st -and $cfg.backend -eq 'openai' -and $cfg.authMethod -ne 'apikey' -and $st.PSObject.Properties['mintedAt'] -and $st.mintedAt) {
            $tokenStale = ((Get-Date) - [datetime]$st.mintedAt).TotalMinutes -gt 50
        }
        if ($st -and $st.hash -eq $hash -and -not $tokenStale) { Write-Az "Reusing proxy on 127.0.0.1:$port."; return }
        if ($st -and (Test-PidAlive $st.pid)) { Write-Az 'Proxy config changed; restarting proxy...'; Stop-Proxy -Quiet; Start-Sleep 1 }
        else { Fail "Port $port is in use by a process claude-ergo does not manage. Use --port to pick another." }
    } elseif ($st) { Remove-Item $StatePath -ErrorAction SilentlyContinue }

    $uv = Get-UvExe
    $saved = @{}
    $envs = @{ AWS_PROFILE = $cfg.sdkProfile; AWS_REGION = $cfg.region; AWS_DEFAULT_REGION = $cfg.region; PYTHONIOENCODING = 'utf-8'; PYTHONUTF8 = '1' }
    $minted = $null
    if ($apiKey) { $envs['AWS_BEARER_TOKEN_BEDROCK'] = $apiKey }
    elseif ($cfg.backend -eq 'openai') { $envs['AWS_BEARER_TOKEN_BEDROCK'] = Get-ShortTermKey $cfg; $minted = (Get-Date).ToString('o') }
    foreach ($k in $envs.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $envs[$k]) }
    # Start-Process without -Redirect* goes through ShellExecute, which hands the proxy none of
    # our handles. With redirection it would inherit them, and a caller reading our output through
    # a pipe (Claude Code's Bash tool, `claude-ergo doctor | ...`) would wait until the proxy exits.
    # The environment (AWS_PROFILE / AWS_BEARER_TOKEN_BEDROCK) is still inherited; cmd.exe writes the logs.
    # Claude Code talks to azergo-router on $port. The router starts LiteLLM on $port+1 as its child,
    # sends local models (Ergo, Bedrock Claude) there and every other model straight to Anthropic.
    $router = Join-Path $PSScriptRoot 'azergo-router.py'
    if (-not (Test-Path -LiteralPath $router)) { Fail "Missing $router. Re-run azergo-setup to reinstall the launcher." }
    $up = $port + 1
    $local = (Get-LocalModels $cfg) -join ','
    try {
        $cmdLine = "/d /s /c """"$uv"" run --no-project --quiet python ""$router"" --port $port --upstream-port $up --key-file ""$KeyPath"" --local-models ""$local"" --anthropic-url ""$($cfg.anthropicUrl)"" -- ""$uv"" tool run --from ""litellm[proxy]"" litellm --config ""$YamlPath"" --host 127.0.0.1 --port $up 1>""$OutLog"" 2>""$ErrLog"""""
        Write-Az "Starting the proxy in the background on 127.0.0.1:$port (first run downloads LiteLLM)..."
        $p = Start-Process -FilePath "$env:SystemRoot\System32\cmd.exe" -ArgumentList $cmdLine -WindowStyle Hidden -PassThru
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
    $key = Get-MasterKey
    $env:ANTHROPIC_BASE_URL = "http://127.0.0.1:$($cfg.port)"
    foreach ($k in @('CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX', 'CLAUDE_CODE_USE_FOUNDRY', 'AWS_BEARER_TOKEN_BEDROCK')) {
        Remove-Item "Env:$k" -ErrorAction SilentlyContinue
    }
    # The local key rides in its own header, so it never replaces your Claude sign-in.
    $custom = @("x-azergo-key: $key")
    if ($env:ANTHROPIC_CUSTOM_HEADERS) { $custom += @($env:ANTHROPIC_CUSTOM_HEADERS -split "`n" | Where-Object { $_ -and $_ -notmatch '^\s*x-azergo-key\s*:' }) }
    $env:ANTHROPIC_CUSTOM_HEADERS = $custom -join "`n"
    $env:CLAUDE_CODE_SUBAGENT_MODEL = $ergo
    $env:ANTHROPIC_DEFAULT_HAIKU_MODEL = $ergo
    if (Test-ClaudePlanner $cfg) {
        # Opus / Sonnet run on your own Claude account (subscription sign-in or your ANTHROPIC_API_KEY);
        # the router passes those requests to Anthropic untouched. Only drop a token a parent claude-ergo set.
        if ($env:ANTHROPIC_AUTH_TOKEN -eq $key) { Remove-Item Env:ANTHROPIC_AUTH_TOKEN -ErrorAction SilentlyContinue }
        foreach ($k in @('ANTHROPIC_DEFAULT_OPUS_MODEL', 'ANTHROPIC_DEFAULT_SONNET_MODEL', 'CLAUDE_CODE_MAX_CONTEXT_TOKENS')) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue }
        if ($cfg.mainModel -and $cfg.mainModel -ne 'default') { $env:ANTHROPIC_MODEL = $cfg.mainModel } else { Remove-Item Env:ANTHROPIC_MODEL -ErrorAction SilentlyContinue }
        $env:AZERGO_ACTIVE = $cfg.mode
        return
    }
    $env:ANTHROPIC_AUTH_TOKEN = $key
    Remove-Item Env:ANTHROPIC_API_KEY -ErrorAction SilentlyContinue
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
    Write-Host "Auth        : $($cfg.authMethod)"
    Write-Host "Ergo model  : $($cfg.ergoModel)"
    if (Test-ClaudePlanner $cfg) {
        Write-Host "Planner     : your Claude account (Opus / Sonnet straight to Anthropic)  main=$($cfg.mainModel)"
        Write-Host "Claude login: $(Get-ClaudeLoginText)"
    } elseif ($cfg.mode -eq 'hybrid') { Write-Host "Planner     : $($cfg.plannerProvider)  opus=$($cfg.opusModel) sonnet=$($cfg.sonnetModel)  main=$($cfg.mainModel)" }
    if ($cfg.authMethod -eq 'apikey') {
        $src = if ($script:EnvApiKey) { 'AWS_BEARER_TOKEN_BEDROCK env var' } else { [string]$cfg.apiKeyFile }
        $found = if ($script:EnvApiKey -or ($cfg.apiKeyFile -and (Test-Path -LiteralPath $cfg.apiKeyFile))) { 'found' } else { 'NOT FOUND' }
        Write-Host "API key     : $found ($src)"
    } else {
        $aws = if (Test-AwsSession $cfg) { 'signed in' } else { 'NOT signed in (run: claude-ergo login)' }
        Write-Host "AWS session : $aws"
        if ($cfg.authMethod -eq 'keyfile') { Write-Host "Key file    : $($cfg.accessKeyFile)" }
    }
    $h = Test-Health ([int]$cfg.port)
    if ($h -and $st) { Write-Host "Proxy       : running pid $($st.pid) on 127.0.0.1:$($st.port) ($($st.mode)/$($st.backend))" }
    elseif ($h) { Write-Host "Proxy       : port $($cfg.port) answers but is not managed by claude-ergo" }
    else { Write-Host 'Proxy       : stopped' }
    $n = @(Get-ChildItem $SessionsDir -File -ErrorAction SilentlyContinue).Count
    Write-Host "Sessions    : $n"
}

function Get-ClaudeLogin {
    # What `claude auth status` reports: $null when the CLI is missing or says nothing usable.
    $ErrorActionPreference = 'Continue'
    $c = Get-Command claude -ErrorAction SilentlyContinue
    if (-not $c) { return $null }
    try { return ((& $c.Source auth status 2>$null) -join "`n" | ConvertFrom-Json) } catch { return $null }
}

function Get-ClaudeLoginText {
    if ($env:ANTHROPIC_API_KEY) { return 'ANTHROPIC_API_KEY (your own key)' }
    $s = Get-ClaudeLogin
    if (-not $s) { return 'unknown (Claude Code CLI not found)' }
    if ($s.loggedIn) { return "signed in ($($s.authMethod))" }
    return 'NOT signed in. Claude Code asks you to sign in on first launch (or run: claude auth login)'
}

function Invoke-Doctor($cfg) {
    Invoke-Login $cfg
    Start-Proxy $cfg
    if (Test-ClaudePlanner $cfg) {
        # Planner requests go to Anthropic with Claude Code's own sign-in, which only Claude Code holds.
        # Check that the router reaches Anthropic and that Claude Code is signed in.
        Write-Az "Claude account: $(Get-ClaudeLoginText)"
        $body = @{ model = 'claude-sonnet-4-6'; max_tokens = 1; messages = @(@{ role = 'user'; content = 'hi' }) } | ConvertTo-Json -Depth 5
        try {
            Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$($cfg.port)/v1/messages" -Body $body -ContentType 'application/json' `
                -Headers @{ 'anthropic-version' = '2023-06-01' } -TimeoutSec 30 | Out-Null
            Write-Az 'Router -> Anthropic: reachable' 'Green'
        } catch {
            $code = 0; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
            if ($code -eq 401) { Write-Az 'Router -> Anthropic: reachable (Claude Code supplies your sign-in)' 'Green' }
            else { Write-Az "Router -> Anthropic: FAILED: $($_.Exception.Message)" 'Red' }
        }
    }
    $models = @($cfg.ergoModel)
    if ($cfg.mode -eq 'hybrid' -and -not (Test-ClaudePlanner $cfg)) { $models += $cfg.opusName }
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
$script:EnvApiKey = $env:AWS_BEARER_TOKEN_BEDROCK   # captured before it is removed from Claude Code's environment
$script:ApiKeyPrint = ''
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
        '--planner'    { $overrides.plannerProvider = [string]$rest[$i + 1]; $i += 2; continue }
        '--auth'       { $overrides.authMethod = [string]$rest[$i + 1]; $i += 2; continue }
        '--api-key-file' { $overrides.apiKeyFile = [string]$rest[$i + 1]; $overrides.authMethod = 'apikey'; $i += 2; continue }
        '--access-key-file' { $overrides.accessKeyFile = [string]$rest[$i + 1]; $overrides.authMethod = 'keyfile'; $i += 2; continue }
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
$cfg.authMethod = Resolve-AuthMethod $cfg
if ($cfg.backend -notin @('converse', 'openai')) { Fail "Unknown backend '$($cfg.backend)'. Use converse or openai." }
if ($cfg.plannerProvider -notin @('claude', 'bedrock', 'anthropic')) { Fail "Unknown plannerProvider '$($cfg.plannerProvider)'. Use claude, bedrock or anthropic." }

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
        if ((Test-ClaudePlanner $cfg) -and -not $env:ANTHROPIC_API_KEY) {
            $s = Get-ClaudeLogin
            if ($s -and -not $s.loggedIn) { Write-Az 'Opus / Sonnet run on your Claude account, and Claude Code is not signed in yet. Sign in when it asks (or run: claude auth login).' 'Yellow' }
        }
        Invoke-Login $cfg
        Start-Proxy $cfg
        Register-Session
        Set-ClaudeEnv $cfg
        $label = if (Test-ClaudePlanner $cfg) { "hybrid: $($cfg.mainModel) on your Claude account plans, $($cfg.ergoModel) runs subagents" }
                 elseif ($cfg.mode -eq 'hybrid') { "hybrid: $($cfg.mainModel) plans, $($cfg.ergoModel) runs subagents" } else { "all requests -> $($cfg.ergoModel)" }
        Write-Az "Launching Claude Code ($label)" 'Green'
        $code = 0
        try { & $claude.Source @claudeArgs; $code = $LASTEXITCODE }
        finally { Unregister-Session $cfg }
        exit $code
    }
}


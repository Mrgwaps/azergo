# aws-keyfile-creds.ps1 - AWS credential_process helper used by azergo's `keyfile` sign-in.
#
# Reads an IAM access key id (AKIA.../ASIA...) and its 40-character secret from a text file
# (for example a file on a NAS) and prints them in the credential_process JSON format.
# The key stays in that file: nothing is cached, copied or logged. A session token, if the
# file holds one (a line of 100+ base64 characters), is passed through too.
#
#   credential_process = powershell.exe -NoProfile -ExecutionPolicy Bypass -File "...\aws-keyfile-creds.ps1" "\\server\share\keys.txt"
param([Parameter(Mandatory = $true)][string]$Path)
$ErrorActionPreference = 'Stop'
try { $text = Get-Content -LiteralPath $Path -Raw }
catch { [Console]::Error.WriteLine("azergo: cannot read access key file: $Path"); exit 1 }
$id = [regex]::Match($text, '\b(AKIA|ASIA)[A-Z0-9]{16}\b').Value
$secret = [regex]::Match($text, '(?m)^\s*(?:[A-Za-z _-]*[:=]\s*)?([A-Za-z0-9/+=]{40})\s*$').Groups[1].Value
if (-not $id -or -not $secret) {
    [Console]::Error.WriteLine("azergo: no access key id (AKIA/ASIA...) and 40-character secret found in $Path")
    exit 1
}
$out = [ordered]@{ Version = 1; AccessKeyId = $id; SecretAccessKey = $secret }
$token = [regex]::Match($text, '(?m)^\s*(?:[A-Za-z _-]*[:=]\s*)?([A-Za-z0-9/+=]{100,})\s*$').Groups[1].Value
if ($id.StartsWith('ASIA') -and $token -and -not $token.StartsWith('ABSK')) { $out.SessionToken = $token }
$out | ConvertTo-Json -Compress

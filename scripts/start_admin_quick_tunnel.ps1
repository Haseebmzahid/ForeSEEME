[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/admin_evaluation_common.ps1"
$null = Get-Command cloudflared -ErrorAction Stop
$configDirs = @('.cloudflared', '.cloudflare-warp', 'cloudflare-warp')
foreach ($dir in $configDirs) {
    $configDir = Join-Path $env:USERPROFILE $dir
    if ((Test-Path -LiteralPath (Join-Path $configDir 'config.yml')) -or
        (Test-Path -LiteralPath (Join-Path $configDir 'config.yaml'))) {
        throw 'cloudflared has an existing default configuration. Use a Quick Tunnel environment without a named tunnel configuration.'
    }
}
$origin = "http://${AdminEvaluationLoopback}:${AdminEvaluationPort}"

# Verify the expected evaluation transport before making the service public.
try {
    $null = Invoke-RestMethod -Uri "$origin/healthz" -TimeoutSec 5
    throw 'The local service accepted cleartext. Start the evaluation API before opening a tunnel.'
} catch {
    if ([int] $_.Exception.Response.StatusCode -ne 400) { throw }
}
$health = Invoke-RestMethod -Uri "$origin/healthz" -Headers @{ 'X-Forwarded-Proto' = 'https' } -TimeoutSec 5
if ($health.status -cne 'ok') { throw 'Start the local evaluation API before opening a tunnel.' }

Write-Host 'Copy the temporary HTTPS URL printed by cloudflared. The URL changes when this process restarts.'
& cloudflared tunnel --url $origin
if ($LASTEXITCODE -notin @(0, 130, -1073741510)) { throw "Quick Tunnel exited with code $LASTEXITCODE." }

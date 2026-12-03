[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/admin_evaluation_common.ps1"
$issues = [System.Collections.Generic.List[string]]::new()

try { Assert-AdminEvaluationProject } catch { $issues.Add($_.Exception.Message) }
try { Assert-AdminEvaluationPortFree } catch { $issues.Add($_.Exception.Message) }

if ($env:ADMIN_API_URL) {
    try {
        $null = Get-AdminEvaluationApiUrl $env:ADMIN_API_URL
        Write-Host 'ADMIN_API_URL environment variable is an evaluation URL. The APK still requires -ApiUrl.'
    } catch {
        Write-Host 'ADMIN_API_URL environment variable is set to another value. The evaluation APK takes only its explicit -ApiUrl.'
    }
} else {
    Write-Host 'No ADMIN_API_URL environment variable is set. Supply the tunnel URL when building the APK.'
}

if (-not (Get-Command cloudflared -ErrorAction SilentlyContinue)) {
    $issues.Add('cloudflared is missing from PATH. Install the free Cloudflare CLI.')
}
if (Get-Command gcloud -ErrorAction SilentlyContinue) {
    $billing = & gcloud billing projects describe $AdminEvaluationProject '--format=value(billingEnabled)' --quiet 2>$null
    if ($LASTEXITCODE -ne 0 -or ([string] $billing).Trim() -ine 'false') {
        $issues.Add("Could not confirm Cloud Billing is disabled for $AdminEvaluationProject. Verify the project in the Firebase console before use.")
    } else {
        Write-Host "Cloud Billing is disabled for $AdminEvaluationProject."
    }
} else {
    $issues.Add('gcloud CLI is missing from PATH.')
}

if (Get-Command python -ErrorAction SilentlyContinue) {
    Push-Location (Join-Path $AdminEvaluationRoot 'backend')
    try {
        & python -c 'import sys; import uvicorn; import app.admin_api; print(sys.version.split()[0])'
        if ($LASTEXITCODE -ne 0) {
            $issues.Add('Python backend imports failed. Activate the project environment and install backend/requirements.txt.')
        } else {
            & python -m scripts.check_admin_evaluation
            if ($LASTEXITCODE -ne 0) { $issues.Add('The Firebase ADC preflight failed. See the checks above.') }
        }
    } finally {
        Pop-Location
    }
} else {
    $issues.Add('Python is missing from PATH.')
}

if ($issues.Count) { throw ($issues -join [Environment]::NewLine) }
Write-Host "Local evaluation prerequisites passed. Port $AdminEvaluationPort is available."

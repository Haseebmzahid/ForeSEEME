[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/admin_evaluation_common.ps1"
& "$PSScriptRoot/check_admin_evaluation_prerequisites.ps1"
Assert-AdminEvaluationPortFree

Push-Location (Join-Path $AdminEvaluationRoot 'backend')
try {
    & python -m uvicorn app.admin_api:app --host $AdminEvaluationLoopback --port $AdminEvaluationPort `
        --workers 1 --proxy-headers --forwarded-allow-ips $AdminEvaluationLoopback --no-access-log
    if ($LASTEXITCODE -notin @(0, 130, -1073741510)) { throw "Admin API exited with code $LASTEXITCODE." }
} finally {
    Pop-Location
}

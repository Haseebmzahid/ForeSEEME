[CmdletBinding()]
param([Parameter(Mandatory = $true)][string] $ApiUrl)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/admin_evaluation_common.ps1"
$evaluationUrl = Get-AdminEvaluationApiUrl $ApiUrl
Assert-AdminEvaluationProject

Push-Location $AdminEvaluationRoot
try {
    & flutter build apk --debug "--dart-define=ADMIN_API_URL=$evaluationUrl"
    if ($LASTEXITCODE -ne 0) { throw "Flutter build exited with code $LASTEXITCODE." }
    $apk = Get-Item -LiteralPath 'build/app/outputs/flutter-apk/app-debug.apk'
    Write-Host "Evaluation APK: $($apk.FullName)"
    Write-Host 'Rebuild with the new -ApiUrl whenever the tunnel URL changes.'
} finally {
    Pop-Location
}

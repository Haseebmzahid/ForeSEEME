[CmdletBinding()]
param(
    [switch] $Build,
    [switch] $BuildOnly,
    [switch] $Install,
    [switch] $HostOnly,
    [switch] $Check,
    [string] $DeviceId,
    [string] $Python = 'python'
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/admin_evaluation_common.ps1"
Assert-AdminEvaluationProject
$port = 8766
$projectRoot = $AdminEvaluationRoot
$usbUrl = "https://127.0.0.1:$port"
$tls = Join-Path $env:LOCALAPPDATA 'ForeSeeMe/usb-evaluation'
$certificate = Join-Path $tls 'cert.pem'
$privateKey = Join-Path $tls 'key.pem'
$apk = Join-Path $projectRoot 'build/app/outputs/flutter-apk/foreseeme-usb-debug.apk'

function Get-UsbEvaluationDevice {
    if ($DeviceId) { return $DeviceId }
    $devices = @(adb devices | ForEach-Object {
        if ($_ -match '^([^\s]+)\s+device\s*$') { $Matches[1] }
    })
    if ($LASTEXITCODE -ne 0 -or $devices.Count -ne 1) {
        throw 'Connect one USB-debugging device or pass -DeviceId.'
    }
    return $devices[0]
}

if ($Check) {
    Push-Location (Join-Path $projectRoot 'backend')
    try {
        & $Python -m scripts.prepare_admin_usb_tls $tls --check
        if ($LASTEXITCODE -ne 0) { throw 'USB API check failed.' }
    } finally { Pop-Location }
    if (-not $HostOnly) {
        $serial = Get-UsbEvaluationDevice
        $routes = & adb -s $serial reverse --list
        if ($LASTEXITCODE -ne 0 -or -not ($routes -match "\btcp:$port tcp:$port\s*$")) {
            throw 'USB forwarding is missing. Start the USB evaluation launcher on this PC.'
        }
        $paths = & adb -s $serial shell pm path com.example.fyp_foreseeme
        $base = $paths | Where-Object { $_ -match '^package:/data/app/[a-zA-Z0-9_=/~.-]+/base\.apk$' } | Select-Object -First 1
        if ($LASTEXITCODE -ne 0 -or -not $base -or -not (Test-Path -LiteralPath $apk -PathType Leaf)) {
            throw 'ForeSeeMe is missing. Start the USB evaluation launcher with -Install.'
        }
        $deviceHashLine = & adb -s $serial shell sha256sum $base.Substring(8)
        $deviceHash = ($deviceHashLine -split '\s+')[0]
        if ($LASTEXITCODE -ne 0 -or $deviceHash -ine (Get-FileHash -LiteralPath $apk -Algorithm SHA256).Hash) {
            throw 'The installed APK differs from the USB evaluation build. Run the launcher with -Install.'
        }
        Write-Host 'The USB route and the installed evaluation APK match.'
    }
    return
}

if ($env:GOOGLE_APPLICATION_CREDENTIALS -or $env:FIREBASE_AUTH_EMULATOR_HOST -or $env:FIRESTORE_EMULATOR_HOST) {
    throw 'The USB evaluation uses the configured ForeSeeMe Google user ADC in a clean terminal.'
}
foreach ($name in 'FIREBASE_PROJECT_ID','GOOGLE_CLOUD_PROJECT','GCLOUD_PROJECT','GOOGLE_CLOUD_QUOTA_PROJECT') {
    $configured = [Environment]::GetEnvironmentVariable($name)
    if ($configured -and $configured -cne $AdminEvaluationProject) {
        throw "$name conflicts with the ForeSeeMe project."
    }
}
# The Firebase root normally returns 404 with a Date header. Windows
# PowerShell 5.1 exposes that response through the exception.
try {
    $dateResponse = Invoke-WebRequest -Uri 'https://firebase.googleapis.com/' -TimeoutSec 10 -UseBasicParsing
} catch {
    $dateResponse = $_.Exception.Response
    if (-not $dateResponse) { throw }
}
$dateHeader = $dateResponse.Headers['Date'] -join ','
if (-not $dateHeader) { throw 'Firebase did not provide a clock reference.' }
$remote = [DateTimeOffset]::Parse($dateHeader, [Globalization.CultureInfo]::InvariantCulture)
if ([Math]::Abs(([DateTimeOffset]::UtcNow - $remote).TotalSeconds) -gt 30) {
    throw 'Synchronize the Windows clock before starting the USB evaluation.'
}

Push-Location (Join-Path $projectRoot 'backend')
try {
    & $Python -m scripts.prepare_admin_usb_tls $tls
    if ($LASTEXITCODE -ne 0) { throw 'USB TLS preparation failed.' }
} finally { Pop-Location }

if ($Build -or $BuildOnly) {
    Push-Location $projectRoot
    try {
        $pin = [Convert]::ToBase64String([IO.File]::ReadAllBytes($certificate))
        & flutter build apk --debug "--dart-define=ADMIN_API_URL=$usbUrl" "--dart-define=ADMIN_USB_TLS_CERT=$pin"
        if ($LASTEXITCODE -ne 0) { throw 'USB evaluation APK build failed.' }
        Copy-Item -LiteralPath 'build/app/outputs/flutter-apk/app-debug.apk' -Destination $apk
        Write-Host "USB evaluation APK: $apk"
    } finally { Pop-Location }
}
if ($BuildOnly) { return }
if (-not $HostOnly -and -not (Test-Path -LiteralPath $apk -PathType Leaf)) {
    throw 'Build the USB evaluation APK with -Build first.'
}

if (-not $HostOnly) { $DeviceId = Get-UsbEvaluationDevice }
$env:FIREBASE_PROJECT_ID = $AdminEvaluationProject
$env:FIRESTORE_AUTH_MODE = 'adc'
$env:ADMIN_RUNTIME_MODE = 'local_evaluation'
$assetLinks = Get-Content -LiteralPath (Join-Path $projectRoot 'public/.well-known/assetlinks.json') -Raw | ConvertFrom-Json
$fingerprints = @($assetLinks | Where-Object {
    $_.target.package_name -ceq 'com.example.fyp_foreseeme'
} | ForEach-Object { $_.target.sha256_cert_fingerprints })
if ($fingerprints.Count -ne 1) { throw 'The USB evaluation requires one configured Android signer.' }
$env:ADMIN_PASSKEY_EVALUATION_CERT_SHA256 = $fingerprints[0]
Push-Location (Join-Path $projectRoot 'backend')
try {
    & $Python -m scripts.check_admin_evaluation
    if ($LASTEXITCODE -ne 0) { throw 'Firebase USB evaluation preflight failed.' }
    if (-not $HostOnly) {
        & adb -s $DeviceId reverse "tcp:$port" "tcp:$port"
        if ($LASTEXITCODE -ne 0) { throw 'Android USB port forwarding failed.' }
        if ($Build -or $Install) {
            & adb -s $DeviceId install -r -t $apk
            if ($LASTEXITCODE -ne 0) { throw 'Installing the USB evaluation APK failed.' }
        }
    }
    Write-Host 'Keep this window open during the evaluation. Keep the phone connected by USB.'
    & $Python -m uvicorn app.admin_api:app --host 127.0.0.1 --port $port --workers 1 --no-proxy-headers --no-access-log --ssl-certfile $certificate --ssl-keyfile $privateKey
    if ($LASTEXITCODE -notin @(0, 130, -1073741510)) { throw "USB Admin API exited with code $LASTEXITCODE." }
} finally { Pop-Location }

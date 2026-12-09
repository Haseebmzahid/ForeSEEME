$AdminEvaluationProject = 'foreseeme-83587'
$AdminEvaluationLoopback = '127.0.0.1'
$AdminEvaluationPort = 8000
$AdminEvaluationRoot = Split-Path -Parent $PSScriptRoot

function Get-AdminEvaluationApiUrl([string] $Url) {
    if ($Url -notmatch '\Ahttps://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.trycloudflare\.com/?\z') {
        throw 'Use the HTTPS origin printed by Cloudflare Quick Tunnel, with one hostname label before trycloudflare.com.'
    }
    return $Url.TrimEnd('/').ToLowerInvariant()
}

function Assert-AdminEvaluationPortFree {
    $listener = [System.Net.Sockets.TcpListener]::new([ipaddress]::Loopback, $AdminEvaluationPort)
    $listener.ExclusiveAddressUse = $true
    try {
        $listener.Start()
    } catch {
        throw "Cannot bind to ${AdminEvaluationLoopback}:${AdminEvaluationPort}. Stop the existing listener or check Windows port reservations."
    } finally {
        $listener.Stop()
    }
}

function Assert-AdminEvaluationProject {
    $config = Get-Content -LiteralPath (Join-Path $AdminEvaluationRoot 'firebase.json') -Raw | ConvertFrom-Json
    if ($config.flutter.platforms.android.default.projectId -cne $AdminEvaluationProject) {
        throw "Android Firebase configuration must use $AdminEvaluationProject."
    }
    $androidConfig = Get-Content -LiteralPath (Join-Path $AdminEvaluationRoot 'android/app/google-services.json') -Raw | ConvertFrom-Json
    if ($androidConfig.project_info.project_id -cne $AdminEvaluationProject -or
        'com.example.fyp_foreseeme' -cnotin $androidConfig.client.client_info.android_client_info.package_name) {
        throw 'google-services.json must match the evaluation Firebase project and Android package.'
    }
}

function Assert-AdminEvaluationClock {
    # Firebase can return 404 with a valid Date header.
    try {
        $response = Invoke-WebRequest -Uri 'https://firebase.googleapis.com/' -TimeoutSec 10 -UseBasicParsing -Headers @{'Cache-Control' = 'no-cache'}
    } catch {
        $response = $_.Exception.Response
        if (-not $response) { throw }
    }

    $remote = $response.Headers.Date
    if ($remote -isnot [DateTimeOffset]) {
        $remote = $null
        $dateHeader = $response.Headers['Date'] -join ','
        if ($dateHeader) {
            $remote = [DateTimeOffset]::Parse($dateHeader, [Globalization.CultureInfo]::InvariantCulture)
        }
    }
    if (-not $remote) { throw 'Firebase did not provide a clock reference.' }
    if ([Math]::Abs(([DateTimeOffset]::UtcNow - $remote).TotalSeconds) -gt 30) {
        throw 'Synchronize the Windows clock before starting the USB evaluation.'
    }
}

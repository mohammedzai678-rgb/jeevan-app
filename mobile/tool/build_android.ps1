[CmdletBinding()]
param(
    [ValidateSet('debug', 'release')]
    [string]$Mode = 'debug'
)

$ErrorActionPreference = 'Stop'
$mobileRoot = Split-Path -Parent $PSScriptRoot
$envPath = Join-Path $mobileRoot '.env'
if (-not (Test-Path -LiteralPath $envPath)) {
    throw 'mobile/.env is missing; add the local app configuration before building.'
}

$values = @{}
foreach ($line in Get-Content -LiteralPath $envPath) {
    if ($line -match '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
        $name = $Matches[1]
        $value = $Matches[2].Trim()
        if ($value.Length -ge 2 -and (($value.StartsWith('"') -and $value.EndsWith('"')) -or ($value.StartsWith("'") -and $value.EndsWith("'")))) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        $values[$name] = $value
    }
}

if ([string]::IsNullOrWhiteSpace($values['SUPABASE_URL']) -or [string]::IsNullOrWhiteSpace($values['SUPABASE_ANON_KEY'])) {
    throw 'SUPABASE_URL and SUPABASE_ANON_KEY must be set in the local .env file.'
}
if ($values['SUPABASE_ANON_KEY'] -match 'your_supabase|placeholder|example|replace_me') {
    throw 'SUPABASE_ANON_KEY appears to be a template value.'
}

# Only client-safe build values go into the APK. Server/service-role keys and
# provider secrets such as TOMTOM_API_KEY are deliberately excluded.
$defines = [ordered]@{
    SUPABASE_URL = $values['SUPABASE_URL']
    SUPABASE_ANON_KEY = $values['SUPABASE_ANON_KEY']
}
foreach ($name in @('API_BASE_URL', 'WEB_BASE_URL', 'GOOGLE_SERVER_CLIENT_ID')) {
    if (-not [string]::IsNullOrWhiteSpace($values[$name])) {
        $defines[$name] = $values[$name]
    }
}

$localPropertiesPath = Join-Path $mobileRoot 'android/local.properties'
$flutterSdk = $null
if (Test-Path -LiteralPath $localPropertiesPath) {
    foreach ($line in Get-Content -LiteralPath $localPropertiesPath) {
        if ($line -match '^flutter\.sdk=(.+)$') {
            $flutterSdk = $Matches[1].Replace('\\', '\')
            break
        }
    }
}
$flutterCommand = if ($flutterSdk) { Join-Path $flutterSdk 'bin/flutter.bat' } else { $null }
if (-not $flutterCommand -or -not (Test-Path -LiteralPath $flutterCommand)) {
    $flutter = Get-Command flutter.bat, flutter -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $flutter) { throw 'Flutter was not found. Set flutter.sdk in android/local.properties or add Flutter to PATH.' }
    $flutterCommand = $flutter.Source
}

$definesPath = Join-Path ([IO.Path]::GetTempPath()) ('jeevan-dart-defines-' + [guid]::NewGuid().ToString('N') + '.json')
try {
    $defines | ConvertTo-Json -Compress | Set-Content -LiteralPath $definesPath -NoNewline -Encoding UTF8
    & $flutterCommand build apk "--$Mode" --no-pub "--dart-define-from-file=$definesPath"
    if ($LASTEXITCODE -ne 0) {
        throw "Flutter Android build failed with exit code $LASTEXITCODE."
    }
} finally {
    Remove-Item -LiteralPath $definesPath -Force -ErrorAction SilentlyContinue
}

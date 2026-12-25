# Run SUDOSEND from a source checkout on Windows, or on a connected Android
# phone. First run sets the project up if that has not happened yet.
#
#   .\run.ps1                     the app, on this computer
#   .\run.ps1 android             the app, on a connected phone or emulator
#   .\run.ps1 cli -- --help       the command-line client
#   .\run.ps1 -Release            a release build instead of debug
#
# For a one-time setup only, use .\setup.ps1.

[CmdletBinding()]
param(
  [ValidateSet('desktop', 'windows', 'android', 'phone', 'cli')]
  [string]$Target = 'desktop',
  [switch]$Release,
  [switch]$Profile,
  [Parameter(ValueFromRemainingArguments = $true)]
  [string[]]$Passthrough
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

function Say  { param($m) Write-Host "> $m" -ForegroundColor Cyan }
function Die  { param($m) Write-Host "x $m" -ForegroundColor Red; exit 1 }

if (-not (Get-Command flutter -ErrorAction SilentlyContinue)) {
  Die "Flutter is not on PATH. Install it from https://docs.flutter.dev/get-started/install"
}

# The native folders are generated, not committed.
if (-not (Test-Path windows) -or -not (Test-Path android)) {
  Say "First run - setting the project up (this takes a minute)..."
  & "$PSScriptRoot\setup.ps1"
}

$mode = '--debug'
if ($Release) { $mode = '--release' }
if ($Profile) { $mode = '--profile' }

# Strip a leading '--' separator, which exists only to end PowerShell's own
# parameter parsing.
$extra = @()
if ($Passthrough) { $extra = $Passthrough | Where-Object { $_ -ne '--' } }

switch ($Target) {
  'cli' {
    Say "Starting the CLI..."
    Push-Location packages\wraith_core
    try { & dart run bin\sudosend.dart @extra } finally { Pop-Location }
  }
  { $_ -in 'android', 'phone' } {
    $devices = & flutter devices --machine | ConvertFrom-Json
    $phone = $devices | Where-Object { $_.targetPlatform -like 'android*' } | Select-Object -First 1
    if (-not $phone) {
      Die "No Android device found. Connect a phone with USB debugging on, or start an emulator, then check 'flutter devices'."
    }
    Say "Running on $($phone.id)..."
    & flutter run $mode -d $phone.id @extra
  }
  default {
    Say "Running on Windows..."
    & flutter run $mode -d windows @extra
  }
}

# One-time setup on Windows: native folders, packages, icons, tests.
#
# tool/bootstrap.sh is the single source of truth for how the project is set
# up, and CI runs it. This script used to do its own thing and skip two of
# bootstrap's steps (the androidx.core dependency, and the assertions that the
# Android manifest and the Kotlin bridge still hold the multicast permission
# and lock), so a Windows checkout could differ from what CI builds. If a bash
# is available — Git for Windows ships one — it runs bootstrap and they stay
# in step; otherwise it falls back and says which Android steps were skipped.
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

$bash = Get-Command bash -ErrorAction SilentlyContinue
if (-not $bash) {
  $gitBash = "$env:ProgramFiles\Git\bin\bash.exe"
  if (Test-Path $gitBash) { $bash = @{ Source = $gitBash } }
}

if ($bash) {
  Write-Host "Running tool/bootstrap.sh (same steps as CI)..." -ForegroundColor Cyan
  & $bash.Source "./tool/bootstrap.sh"
  if ($LASTEXITCODE -ne 0) { throw "bootstrap.sh failed with exit code $LASTEXITCODE" }
} else {
  Write-Host "No bash found - using the PowerShell fallback." -ForegroundColor Yellow
  Write-Host "Desktop builds will work; the Android build may not. Install Git for Windows" -ForegroundColor Yellow
  Write-Host "(or use WSL) and re-run this script before building the APK." -ForegroundColor Yellow

  flutter create --org com.sudosoc --project-name sudosend --platforms android,windows,linux . | Out-Null
  flutter pub get
  if (Test-Path windows/runner/main.cpp) {
    (Get-Content windows/runner/main.cpp) -replace 'L"sudosend"', 'L"SUDOSEND"' | Set-Content windows/runner/main.cpp
  }
  if (Test-Path linux/runner/my_application.cc) {
    (Get-Content linux/runner/my_application.cc) -replace '"sudosend"', '"SUDOSEND"' | Set-Content linux/runner/my_application.cc
  }
  dart run flutter_launcher_icons

  # The checks bootstrap.sh makes, so a clobbered manifest is caught here too.
  $manifest = "android/app/src/main/AndroidManifest.xml"
  $bridge = "android/app/src/main/kotlin/com/sudosoc/sudosend/Bridge.kt"
  foreach ($pair in @(@($manifest, "CHANGE_WIFI_MULTICAST_STATE"), @($bridge, "acquireMulticastLock"))) {
    if (-not (Test-Path $pair[0])) { throw "$($pair[0]) is missing - 'flutter create' may have replaced it." }
    if (-not (Select-String -Path $pair[0] -Pattern $pair[1] -Quiet)) {
      throw "$($pair[0]) no longer contains '$($pair[1])' - device discovery would silently stop working."
    }
  }
}

flutter test

Write-Host ""
Write-Host "SUDOSEND is ready."
Write-Host "  App:  .\run.ps1              (or: flutter run -d windows)"
Write-Host "  Phone: .\run.ps1 android"
Write-Host "  CLI:  .\run.ps1 cli -- --help"

# SQLite low-end stress test on Windows (25% CPU cap simulated by test budget).
$ErrorActionPreference = 'Continue'
$log = Join-Path (Get-Location) 'sqlite-low-end-stress-windows.log'
flutter test test/performance/sqlite_low_end_stress_test.dart 2>&1 | Tee-Object -FilePath $log
exit $LASTEXITCODE

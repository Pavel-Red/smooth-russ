#Requires -Version 5.1
#Requires -RunAsAdministrator

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Run this test only on an ephemeral GitHub-hosted Windows runner.'
}
Import-Module "$PSScriptRoot\SessionStore.psm1" -Force -DisableNameChecking
Import-Module "$PSScriptRoot\SessionAccounting.psm1" -Force -DisableNameChecking

$path = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) ('SmoothSessionTest-' + [guid]::NewGuid())
$state = New-SessionState -TimeZoneId UTC -DailyMinutes @(90, 90, 90, 90, 90, 90, 90)
try {
    Initialize-SessionStore -Path $path -InitialState $state
    $start = Invoke-StoredSessionAction -Path $path -Action Start -Seconds 1800 -RequestId ([guid]::NewGuid())
    if ($start.Outcome -ne 'Started') { throw 'Expected to start a timed session.' }

    $requestId = [guid]::NewGuid()
    $extend = Invoke-StoredSessionAction -Path $path -Action Extend -Seconds 60 -RequestId $requestId
    $replay = Invoke-StoredSessionAction -Path $path -Action Extend -Seconds 60 -RequestId $requestId
    if ($extend.Outcome -ne 'Extended' -or -not $replay.Replay) {
        throw 'A repeated extension was not recognized.'
    }
    $saved = Get-Content -LiteralPath (Join-Path $path 'state.json') -Raw | ConvertFrom-Json
    if ($saved.Session.Active.EndUtc - $saved.Session.Active.StartUtc -ne 1860) {
        throw 'The repeated command changed the stored deadline.'
    }

    $stop = Invoke-StoredSessionAction -Path $path -Action End -RequestId ([guid]::NewGuid())
    $saved = Get-Content -LiteralPath (Join-Path $path 'state.json') -Raw | ConvertFrom-Json
    if ($stop.Outcome -ne 'Ended' -or $saved.Session.History.Count -ne 1 -or $saved.Session.Active) {
        throw 'The ended session was not saved once.'
    }
    'Protected store checks passed.'
} finally {
    if (Test-Path -LiteralPath $path) {
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}

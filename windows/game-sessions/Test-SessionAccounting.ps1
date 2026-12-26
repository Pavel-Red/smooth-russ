#Requires -Version 5.1

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\SessionAccounting.psm1" -Force -DisableNameChecking

function Assert-Equal {
    param($Actual, $Expected, [string] $Label)
    if ($Actual -ne $Expected) {
        throw "$Label expected <$Expected>, got <$Actual>."
    }
}

function Get-Epoch([string] $Text) {
    ([DateTimeOffset]::Parse($Text, [Globalization.CultureInfo]::InvariantCulture)).ToUnixTimeSeconds()
}

$budget = @(90, 90, 90, 90, 90, 90, 90)
$start = Get-Epoch '2026-03-08T18:00:00Z'

$state = New-SessionState -TimeZoneId UTC -DailyMinutes $budget
Assert-Equal (Invoke-SessionTransition $state Start $start -Seconds 3600) 'Started' 'Start'
$sessionId = $state.Active.Id
$oldEnd = $state.Active.EndUtc
Assert-Equal $oldEnd ($start + 3600) 'Original deadline'

$saved = $state | ConvertTo-Json -Depth 10 | ConvertFrom-Json
Assert-Equal (Invoke-SessionTransition $saved Reconcile ($start + 2400)) 'Unchanged' 'Restart during session'
Assert-Equal $saved.Active.EndUtc $oldEnd 'Deadline after restart'
Assert-Equal (Invoke-SessionTransition $saved Reconcile ($start + 4000)) 'Expired' 'Restart after expiry'
Assert-Equal $saved.History[0].Seconds 3600 'Expired session charge'
Assert-Equal (Get-SessionStatus $saved ($start + 4000)).AvailableSeconds 1800 'Budget after expiry'
Assert-Equal (Invoke-SessionTransition $saved Expire ($start + 4000) -ExpectedId $sessionId -ExpectedEndUtc $oldEnd) 'Stale' 'Repeated expiry'
Assert-Equal $saved.History.Count 1 'One history entry after repeated expiry'

$early = $state | ConvertTo-Json -Depth 10 | ConvertFrom-Json
Assert-Equal (Invoke-SessionTransition $early End ($start + 1200)) 'Ended' 'Early stop'
Assert-Equal $early.History[0].Seconds 1200 'Early stop charge'
Assert-Equal (Get-SessionStatus $early ($start + 1200)).AvailableSeconds 4200 'Budget after early stop'
Assert-Equal (Get-SessionStatus $early ($start + 86400)).YesterdaySeconds 1200 'Yesterday history'
Assert-Equal (Get-SessionStatus $early ($start + 86400)).WeekSeconds 1200 'Seven-day history'

Assert-Equal (Invoke-SessionTransition $state Extend ($start + 1200) -Seconds 2700) 'Extended' 'Extension'
Assert-Equal $state.Active.EndUtc ($start + 5400) 'Extension capped by budget'
Assert-Equal (Invoke-SessionTransition $state Expire $oldEnd -ExpectedId $sessionId -ExpectedEndUtc $oldEnd) 'Stale' 'Superseded expiry'
Assert-Equal (Invoke-SessionTransition $state Expire $oldEnd -ExpectedId $sessionId -ExpectedEndUtc ($start + 5400)) 'Early' 'Future expiry'
Assert-Equal (Invoke-SessionTransition $state Unlimited ($start + 3601) -Logon 'logon-1') 'Unlimited' 'Unlimited'
Assert-Equal $state.History[0].Seconds 3601 'Unlimited must close timed spend'
Assert-Equal (Invoke-SessionTransition $state Reconcile ($start + 4000) -Logon 'logon-1') 'Unchanged' 'Same logon'
Assert-Equal (Invoke-SessionTransition $state Reconcile ($start + 4001) -Logon 'logon-2') 'UnlimitedEnded' 'New logon'
Assert-Equal (Get-SessionStatus $state ($start + 4001)).AvailableSeconds 1799 'Unlimited excluded from spend'

$midnight = New-SessionState -TimeZoneId 'Eastern Standard Time' -DailyMinutes $budget
$nearMidnight = Get-Epoch '2026-03-08T23:59:41-04:00'
$endOfDay = Get-Epoch '2026-03-09T00:00:00-04:00'
Assert-Equal (Invoke-SessionTransition $midnight Start $nearMidnight -Seconds 1800) 'Started' 'Start near midnight'
Assert-Equal $midnight.Active.EndUtc $endOfDay 'Local midnight after daylight-saving change'
$future = @(Get-FutureSessionEvents $midnight $nearMidnight)
Assert-Equal $future.Count 1 'Short session only schedules expiry'
Assert-Equal $future[0].ExpectedEndUtc $endOfDay 'Future event carries the current deadline'
Assert-Equal (Invoke-SessionTransition $midnight Reconcile $endOfDay) 'Expired' 'Midnight expiry'
Assert-Equal $midnight.History[0].Seconds 19 'Exact second accounting'
Assert-Equal (Get-SessionStatus $midnight $endOfDay).AvailableSeconds 5400 'New local day budget'

$cutoff = New-SessionState -TimeZoneId UTC -DailyMinutes @(0, 60, 60, 60, 60, 60, 60) -LatestStart '20:00'
Assert-Equal (Invoke-SessionTransition $cutoff Start $start -Seconds 900) 'BudgetExhausted' 'Sunday closed'
$late = Get-Epoch '2026-03-09T20:00:00Z'
Assert-Equal (Invoke-SessionTransition $cutoff Start $late -Seconds 900) 'PastLatestStart' 'Late start'
'Session accounting checks passed.'

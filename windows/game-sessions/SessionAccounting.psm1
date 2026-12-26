Set-StrictMode -Version Latest

function New-SessionState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $TimeZoneId,
        # Sunday through Saturday, matching System.DayOfWeek.
        [Parameter(Mandatory)]
        [ValidateCount(7, 7)]
        [ValidateRange(0, 1440)]
        [int[]] $DailyMinutes,
        [ValidatePattern('^([01][0-9]|2[0-3]):[0-5][0-9]$')]
        [string] $LatestStart
    )

    [void] [TimeZoneInfo]::FindSystemTimeZoneById($TimeZoneId)
    [pscustomobject] @{
        Version = 1
        TimeZoneId = $TimeZoneId
        DailyMinutes = $DailyMinutes.Clone()
        LatestStart = $LatestStart
        Active = $null
        UnlimitedLogon = $null
        History = @()
    }
}

function Get-FamilyTime {
    param([object] $State, [long] $Now)

    $zone = [TimeZoneInfo]::FindSystemTimeZoneById($State.TimeZoneId)
    $local = [TimeZoneInfo]::ConvertTime([DateTimeOffset]::FromUnixTimeSeconds($Now), $zone)
    $midnight = $local.Date.AddDays(1)

    # A clock change can skip midnight. Locate the first valid local second.
    if ($zone.IsInvalidTime($midnight)) {
        $upper = $midnight.AddHours(1)
        while ($zone.IsInvalidTime($upper)) {
            $upper = $upper.AddHours(1)
        }
        $low = 0L
        $high = ($upper - $midnight).Ticks / [TimeSpan]::TicksPerSecond
        while ($high - $low -gt 1) {
            $middle = [long] [Math]::Floor(($low + $high) / 2)
            if ($zone.IsInvalidTime($midnight.AddSeconds($middle))) {
                $low = $middle
            } else {
                $high = $middle
            }
        }
        $midnight = $midnight.AddSeconds($high)
    }

    $offset = $zone.GetUtcOffset($midnight)
    if ($zone.IsAmbiguousTime($midnight)) {
        $offset = $zone.GetAmbiguousTimeOffsets($midnight) | Sort-Object -Descending | Select-Object -First 1
    }
    $endOfDay = [DateTimeOffset]::new($midnight, $offset)
    [pscustomobject] @{
        Local = $local
        Day = $local.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        EndUtc = $endOfDay.ToUnixTimeSeconds()
        BudgetSeconds = [long] $State.DailyMinutes[[int] $local.DayOfWeek] * 60
    }
}

function Get-SessionStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $State,
        [Parameter(Mandatory)] [long] $Now
    )

    $time = Get-FamilyTime $State $Now
    $spent = 0L
    $yesterdaySpent = 0L
    $weekSpent = 0L
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $yesterday = $time.Local.AddDays(-1).ToString('yyyy-MM-dd', $culture)
    $weekStart = $time.Local.AddDays(-6).ToString('yyyy-MM-dd', $culture)
    foreach ($entry in $State.History) {
        if ($entry.Day -eq $time.Day) {
            $spent += $entry.Seconds
        }
        if ($entry.Day -eq $yesterday) {
            $yesterdaySpent += $entry.Seconds
        }
        if ($entry.Day -ge $weekStart -and $entry.Day -le $time.Day) {
            $weekSpent += $entry.Seconds
        }
    }

    $remaining = 0L
    $reserved = 0L
    $deadlineUtc = $null
    $mode = 'Normal'
    if ($State.Active) {
        $deadlineUtc = $State.Active.EndUtc
        $elapsed = [Math]::Max(0L, [Math]::Min($Now, $State.Active.EndUtc) - $State.Active.StartUtc)
        if ($State.Active.Day -eq $time.Day) {
            $spent += $elapsed
            $weekSpent += $elapsed
            $reserved = $State.Active.EndUtc - $State.Active.StartUtc - $elapsed
        }
        $remaining = [Math]::Max(0L, $State.Active.EndUtc - $Now)
        $mode = 'Timed'
    } elseif ($State.UnlimitedLogon) {
        $mode = 'Unlimited'
    }

    $available = [Math]::Max(0L, $time.BudgetSeconds - $spent)
    $allocatable = [Math]::Max(0L, $available - $reserved)
    $startUnavailable = $null
    if ($mode -ne 'Normal') {
        $startUnavailable = 'SessionInProgress'
    } elseif (-not $allocatable) {
        $startUnavailable = 'BudgetExhausted'
    } elseif ($State.LatestStart) {
        $cutoff = [TimeSpan]::ParseExact($State.LatestStart, 'hh\:mm', [Globalization.CultureInfo]::InvariantCulture)
        if ($time.Local.TimeOfDay -ge $cutoff) {
            $startUnavailable = 'PastLatestStart'
        }
    }

    $maxStart = 0L
    $maxExtension = 0L
    if (-not $startUnavailable) {
        $maxStart = [Math]::Min($allocatable, $time.EndUtc - $Now)
    }
    if ($remaining -gt 0) {
        $maxExtension = [Math]::Max(0L, [Math]::Min($allocatable, $time.EndUtc - $deadlineUtc))
    }

    [pscustomobject] @{
        Mode = $mode
        Day = $time.Day
        DayEndsUtc = $time.EndUtc
        BudgetSeconds = $time.BudgetSeconds
        UsedSeconds = $spent
        YesterdaySeconds = $yesterdaySpent
        WeekSeconds = $weekSpent
        AvailableSeconds = $available
        UnallocatedSeconds = $allocatable
        RemainingSeconds = $remaining
        DeadlineUtc = $deadlineUtc
        MaxStartSeconds = $maxStart
        MaxExtensionSeconds = $maxExtension
        StartUnavailable = $startUnavailable
    }
}

function Close-TimedSession {
    param([object] $State, [long] $Now, [string] $Reason)

    $active = $State.Active
    $end = [Math]::Max($active.StartUtc, [Math]::Min($active.EndUtc, $Now))
    $State.History = @($State.History) + [pscustomobject] @{
        Id = $active.Id
        Day = $active.Day
        StartUtc = $active.StartUtc
        EndUtc = $end
        Seconds = $end - $active.StartUtc
        Reason = $Reason
    }
    $State.Active = $null
}

function Invoke-SessionTransition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $State,
        [Parameter(Mandatory)]
        [ValidateSet('Start', 'Extend', 'End', 'Unlimited', 'Expire', 'Reconcile')]
        [string] $Action,
        [Parameter(Mandatory)] [long] $Now,
        [ValidateRange(0, 86400)] [long] $Seconds,
        [string] $Logon,
        [string] $ExpectedId,
        [long] $ExpectedEndUtc
    )

    # The caller binds Expire events to the session and deadline saved when scheduled.
    if ($Action -eq 'Expire') {
        if (-not $State.Active -or $State.Active.Id -ne $ExpectedId -or $State.Active.EndUtc -ne $ExpectedEndUtc) {
            return 'Stale'
        }
        if ($Now -lt $State.Active.EndUtc) {
            return 'Early'
        }
    }

    if ($State.Active -and $Now -ge $State.Active.EndUtc) {
        Close-TimedSession $State $State.Active.EndUtc 'Expired'
        return 'Expired'
    }

    switch ($Action) {
        'Start' {
            $status = Get-SessionStatus $State $Now
            if ($status.StartUnavailable) {
                return $status.StartUnavailable
            }
            $length = [Math]::Min($Seconds, $status.MaxStartSeconds)
            if ($length -le 0) { return 'NoTimeAvailable' }

            $State.Active = [pscustomobject] @{
                Id = [guid]::NewGuid().ToString()
                Day = $status.Day
                StartUtc = $Now
                EndUtc = $Now + $length
            }
            return 'Started'
        }
        'Extend' {
            if (-not $State.Active) { return 'NoTimedSession' }
            $status = Get-SessionStatus $State $Now
            $length = [Math]::Min($Seconds, $status.MaxExtensionSeconds)
            if ($length -le 0) { return 'NoTimeAvailable' }
            $State.Active.EndUtc += $length
            return 'Extended'
        }
        'End' {
            if (-not $State.Active) { return 'NoTimedSession' }
            Close-TimedSession $State $Now 'Ended'
            return 'Ended'
        }
        'Unlimited' {
            if (-not $Logon) { return 'NoInteractiveLogon' }
            if ($State.Active) {
                Close-TimedSession $State $Now 'Unlimited'
            }
            $State.UnlimitedLogon = $Logon
            return 'Unlimited'
        }
        'Reconcile' {
            if ($State.UnlimitedLogon -and $State.UnlimitedLogon -ne $Logon) {
                $State.UnlimitedLogon = $null
                return 'UnlimitedEnded'
            }
        }
    }
    return 'Unchanged'
}

function Get-FutureSessionEvents {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $State,
        [Parameter(Mandatory)] [long] $Now
    )

    if (-not $State.Active) { return }
    foreach ($seconds in @(600, 300, 60, 0)) {
        $eventUtc = $State.Active.EndUtc - $seconds
        if ($eventUtc -gt $Now) {
            [pscustomobject] @{
                Type = if ($seconds) { 'Warning' } else { 'Expire' }
                AtUtc = $eventUtc
                SecondsRemaining = $seconds
                ExpectedId = $State.Active.Id
                ExpectedEndUtc = $State.Active.EndUtc
            }
        }
    }
}

Export-ModuleMember -Function New-SessionState, Get-SessionStatus, Get-FutureSessionEvents, Invoke-SessionTransition

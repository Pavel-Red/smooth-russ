Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot\SessionAccounting.psm1"

$script:administrators = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
$script:system = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18')
$script:principals = @($script:administrators, $script:system)

function Assert-Administrator {
    $current = [System.Security.Principal.WindowsPrincipal]::new([System.Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $current.IsInRole($script:administrators) -and $current.Identity.User -ne $script:system) {
        throw 'Session state can only be written by an elevated administrator or SYSTEM.'
    }
}

function Assert-ProtectedStore {
    param([string] $Path)

    $info = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($info -isnot [System.IO.DirectoryInfo] -or $info.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
        throw 'The state directory must be a regular local directory.'
    }

    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    if (-not $acl.AreAccessRulesProtected -or $acl.GetOwner([System.Security.Principal.SecurityIdentifier]) -notin $script:principals) {
        throw 'The state directory owner or inheritance is unsafe.'
    }
    $rules = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
    if ($rules.Count -ne 2) {
        throw 'The state directory must grant access only to Administrators and SYSTEM.'
    }
    foreach ($principal in $script:principals) {
        $matching = @($rules | Where-Object IdentityReference -eq $principal)
        if ($matching.Count -ne 1 -or $matching[0].AccessControlType -ne 'Allow' -or
            $matching[0].FileSystemRights -ne 'FullControl' -or
            $matching[0].InheritanceFlags -ne 'ContainerInherit, ObjectInherit' -or
            $matching[0].PropagationFlags -ne 'None') {
            throw 'The state directory permissions do not match the protected store.'
        }
    }
}

function Enter-StoreLock {
    param([string] $Path)

    $lock = Join-Path $Path 'state.lock'
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            return [IO.File]::Open($lock, 'OpenOrCreate', 'ReadWrite', 'None')
        } catch [IO.IOException] {
            if ($deadline.Elapsed.TotalSeconds -ge 5) { throw }
            Start-Sleep -Milliseconds 50
        }
    } while ($true)
}

function Write-StoreState {
    param([string] $File, [object] $Record)

    $temp = "$File.$([guid]::NewGuid().ToString('N')).tmp"
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Record | ConvertTo-Json -Depth 20 -Compress -ErrorAction Stop))
    try {
        $stream = [IO.File]::Open($temp, 'CreateNew', 'Write', 'None')
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        } finally {
            $stream.Dispose()
        }
        if ([IO.File]::Exists($File)) {
            [IO.File]::Replace($temp, $File, [NullString]::Value)
        } else {
            [IO.File]::Move($temp, $File)
        }
    } finally {
        if ([IO.File]::Exists($temp)) {
            [IO.File]::Delete($temp)
        }
    }
}

function Initialize-SessionStore {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [object] $InitialState
    )

    Assert-Administrator
    # The installer supplies a fixed child of the system ProgramData directory.
    $parent = [Environment]::GetFolderPath('CommonApplicationData')
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path)) -ne $parent) {
        throw 'The state directory must be a direct child of ProgramData.'
    }
    if (-not [IO.Directory]::Exists($Path)) {
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $acl.SetOwner($script:administrators)
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($principal in $script:principals) {
            $rule = [Security.AccessControl.FileSystemAccessRule]::new($principal, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')
            $acl.AddAccessRule($rule)
        }
        [void] [IO.Directory]::CreateDirectory($Path, $acl)
    }
    Assert-ProtectedStore $Path

    $lock = Enter-StoreLock $Path
    try {
        $file = Join-Path $Path 'state.json'
        if (-not [IO.File]::Exists($file)) {
            Write-StoreState $file ([pscustomobject] @{ Session = $InitialState; Requests = @() })
        }
    } finally {
        $lock.Dispose()
    }
}

function Invoke-StoredSessionAction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)]
        [ValidateSet('Start', 'Extend', 'End', 'Unlimited', 'Expire', 'Reconcile')]
        [string] $Action,
        [guid] $RequestId = [guid]::Empty,
        [long] $Seconds,
        [string] $Logon,
        [string] $ExpectedId,
        [long] $ExpectedEndUtc
    )

    Assert-Administrator
    Assert-ProtectedStore $Path
    $interactive = $Action -in @('Start', 'Extend', 'End', 'Unlimited')
    if ($interactive -and $RequestId -eq [guid]::Empty) {
        throw 'Interactive actions require a request ID.'
    }

    $lock = Enter-StoreLock $Path
    try {
        $file = Join-Path $Path 'state.json'
        $record = [IO.File]::ReadAllText($file) | ConvertFrom-Json -ErrorAction Stop
        if ($record.Session.Version -ne 1) {
            throw 'Unknown session state version.'
        }
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $actionParameters = "$Action|${Seconds}|$Logon"
        if ($interactive) {
            foreach ($request in $record.Requests) {
                if ($request.Id -ne $RequestId.ToString()) { continue }
                if ($request.Parameters -ne $actionParameters) {
                    throw 'A previously recorded request ID identifies a different command.'
                }
                return [pscustomobject] @{
                    Outcome = $request.Outcome
                    Replay = $true
                    Status = Get-SessionStatus $record.Session $now
                    Events = @(Get-FutureSessionEvents $record.Session $now)
                }
            }
        }

        $outcome = Invoke-SessionTransition -State $record.Session -Action $Action -Now $now -Seconds $Seconds `
            -Logon $Logon -ExpectedId $ExpectedId -ExpectedEndUtc $ExpectedEndUtc
        if ($interactive) {
            $record.Requests = @(@($record.Requests) + [pscustomobject] @{
                Id = $RequestId.ToString()
                Parameters = $actionParameters
                Outcome = $outcome
            } | Select-Object -Last 128)
        }
        if ($interactive -or $outcome -in @('Expired', 'UnlimitedEnded')) {
            Write-StoreState $file $record
        }
        [pscustomobject] @{
            Outcome = $outcome
            Replay = $false
            Status = Get-SessionStatus $record.Session $now
            Events = @(Get-FutureSessionEvents $record.Session $now)
        }
    } finally {
        $lock.Dispose()
    }
}

Export-ModuleMember -Function Initialize-SessionStore, Invoke-StoredSessionAction

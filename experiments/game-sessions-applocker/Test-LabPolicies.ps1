#Requires -Version 5.1
#Requires -RunAsAdministrator

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($script in Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1') {
    $tokens = $null
    $errors = $null
    [void] [System.Management.Automation.Language.Parser]::ParseFile($script.FullName, [ref] $tokens, [ref] $errors)
    if ($errors.Count) {
        throw "$($script.Name): $errors"
    }
}

if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Run this enforcement test only on an ephemeral GitHub-hosted Windows runner.'
}

function Wait-ForLaunchResult {
    param([string] $Probe, [int] $ExpectedExitCode, [bool] $ShouldBlock)

    # Start the probe from a shell already running as the standard account.
    $probePath = $Probe.Replace("'", "''")
    $probeCommand = @"
if ([System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne '$($account.SID.Value)') { exit 125 }
try {
    `$probeInfo = [System.Diagnostics.ProcessStartInfo]::new('$probePath')
    `$probeInfo.UseShellExecute = `$false
    `$probeInfo.CreateNoWindow = `$true
    `$child = [System.Diagnostics.Process]::Start(`$probeInfo)
    if (-not `$child.WaitForExit(3000)) { exit 124 }
    exit `$child.ExitCode
} catch {
    `$failure = `$_.Exception
    while (`$failure.InnerException) { `$failure = `$failure.InnerException }
    if (`$failure -is [System.ComponentModel.Win32Exception]) { exit `$failure.NativeErrorCode }
    exit 123
}
"@
    $probeScript = Join-Path $workspace.FullName 'Invoke-Probe.ps1'
    Set-Content -LiteralPath $probeScript -Value $probeCommand -Encoding UTF8
    $shell = Join-Path $PSHOME 'powershell.exe'
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new($shell, "-NoLogo -NoProfile -NonInteractive -File `"$probeScript`"")
    $startInfo.WorkingDirectory = $workspace.FullName
    $startInfo.UserName = $account.Name
    $startInfo.Domain = $env:COMPUTERNAME
    $startInfo.Password = $password
    $startInfo.LoadUserProfile = $true
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        $blockedByPolicy = $false
        try {
            $process = [System.Diagnostics.Process]::Start($startInfo)
            try {
                if (-not $process.WaitForExit(10000)) {
                    throw "Probe $Probe did not exit within 10 seconds."
                }
                if ($process.ExitCode -eq 1260) {
                    $blockedByPolicy = $true
                } elseif ($process.ExitCode -ne $ExpectedExitCode) {
                    throw "Probe $Probe exited with $($process.ExitCode), expected $ExpectedExitCode."
                }
            } finally {
                $process.Dispose()
            }
        } catch {
            $failure = $_.Exception
            while ($failure.InnerException) {
                $failure = $failure.InnerException
            }
            if ($failure -isnot [System.ComponentModel.Win32Exception] -or $failure.NativeErrorCode -ne 1260) {
                throw
            }
            $blockedByPolicy = $true
        }

        if ($blockedByPolicy -eq $ShouldBlock) {
            Write-Host "Probe result: blocked=$blockedByPolicy after $($timer.ElapsedMilliseconds) ms."
            return
        }
        Start-Sleep -Milliseconds 250
    } while ($timer.Elapsed.TotalSeconds -lt 20)
    $events = Get-WinEvent -FilterHashtable @{
        LogName = 'Microsoft-Windows-AppLocker/EXE and DLL'
        StartTime = $started
        Id = 8000, 8001, 8003, 8004, 8008, 8027
    } -ErrorAction SilentlyContinue
    $events | Select-Object -First 12 TimeCreated, Id, Message | Format-List | Out-Host
    throw "Policy did not reach blocked=$ShouldBlock for $Probe."
}

function Set-LabPolicy {
    param([string] $Path)

    Set-AppLockerPolicy -XmlPolicy $Path
    & gpupdate.exe /target:computer /force /wait:30
    if ($LASTEXITCODE -ne 0) { throw "Computer policy refresh failed: $LASTEXITCODE." }
}

$workspace = New-Item -ItemType Directory -Path (Join-Path $env:PUBLIC ('smooth-lab-' + [guid]::NewGuid()))
$account = $null
try {
    $password = ConvertTo-SecureString ("aA1!" + [guid]::NewGuid().ToString()) -AsPlainText -Force
    $account = New-LocalUser -Name 'SmoothLabCI' -Password $password
    $games = @(1..2 | ForEach-Object {
        $source = Join-Path $workspace.FullName "Probe$_.cs"
        $executable = Join-Path $workspace.FullName "Probe$_.exe"
        Set-Content -LiteralPath $source -Value "static class Probe { static int Main() { return $_; } }"
        & "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:exe "/out:$executable" $source | Out-Host
        if ($LASTEXITCODE -ne 0) { throw 'Probe compilation failed.' }
        $executable
    })

    $directory = Join-Path $workspace.FullName 'policies'
    & "$PSScriptRoot\New-LabPolicies.ps1" -GameUser $account.Name -GameExe $games -OutputDirectory $directory | Out-Host
    $blocked = Join-Path $directory 'blocked.xml'
    $allowed = Join-Path $directory 'allowed.xml'
    $accountName = "$env:COMPUTERNAME\$($account.Name)"
    $otherAccount = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $otherApp = Join-Path $env:WINDIR 'explorer.exe'
    $deniedGames = @(Test-AppLockerPolicy -XmlPolicy $blocked -Path $games -User $accountName -Filter Denied)
    if ($deniedGames.Count -ne $games.Count) { throw 'Expected both games to be explicitly denied.' }
    $allowedGames = @(Test-AppLockerPolicy -XmlPolicy $allowed -Path $games -User $accountName -Filter Allowed)
    if ($allowedGames.Count -ne $games.Count) { throw 'Expected both games to be allowed after removing the deny rules.' }
    $allowedForOtherAccount = @(Test-AppLockerPolicy -XmlPolicy $blocked -Path $games -User $otherAccount -Filter Allowed)
    if ($allowedForOtherAccount.Count -ne $games.Count) { throw 'Expected both games to be allowed for the second account.' }
    $allowedExplorer = @(Test-AppLockerPolicy -XmlPolicy $blocked -Path $otherApp -User $accountName -Filter Allowed)
    if ($allowedExplorer.Count -ne 1) { throw 'Expected Explorer to remain allowed for the test account.' }

    [xml] $audit = Get-Content -LiteralPath (Join-Path $directory 'audit.xml') -Raw
    if ($audit.SelectNodes('/AppLockerPolicy/RuleCollection[@EnforcementMode="AuditOnly"]').Count -ne 2) {
        throw 'Expected audit mode for both rule collections.'
    }
    Write-Host 'AppLocker policy evaluation passed.'

    Start-Service seclogon
    Start-Service AppIDSvc
    $started = Get-Date
    try {
        Set-LabPolicy (Join-Path $directory 'audit.xml')
        Wait-ForLaunchResult $games[0] 1 $false
        Wait-ForLaunchResult $games[1] 2 $false
        Set-LabPolicy $blocked
        Wait-ForLaunchResult $games[0] 1 $true
        Wait-ForLaunchResult $games[1] 2 $true
        Set-LabPolicy $allowed
        Wait-ForLaunchResult $games[0] 1 $false
        Wait-ForLaunchResult $games[1] 2 $false
        Write-Host 'AppLocker enforcement passed with real process launches.'
    } finally {
        Set-LabPolicy (Join-Path $directory 'original-local.xml')
    }
} finally {
    if ($account) { Remove-LocalUser -SID $account.SID }
    Remove-Item -LiteralPath $workspace.FullName -Recurse -Force
}

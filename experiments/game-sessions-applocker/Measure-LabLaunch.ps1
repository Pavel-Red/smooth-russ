#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $ProbeExe,
    [Parameter(Mandatory)]
    [string] $CsvPath,
    [ValidateRange(1, 120)]
    [int] $Attempts = 30,
    [ValidateRange(100, 5000)]
    [int] $IntervalMs = 250
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$probe = Get-Item -LiteralPath $ProbeExe
if ($probe -isnot [System.IO.FileInfo] -or $probe.Extension -ne '.exe') {
    throw 'Supply the path of a benign console EXE that exits immediately.'
}
$identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [System.Security.Principal.WindowsPrincipal]::new($identity)
if ($principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this probe from the standard test account.'
}

$sessionId = (Get-Process -Id $PID).SessionId
for ($index = 1; $index -le $Attempts; $index++) {
    $result = 'Started'
    $nativeError = $null
    $exitCode = $null
    $startUtc = [datetime]::UtcNow
    try {
        $process = Start-Process -FilePath $probe.FullName -PassThru -WindowStyle Hidden
        try {
            if ($process.WaitForExit(2000)) {
                $exitCode = $process.ExitCode
            } else {
                $result = 'ProbeStillRunning'
            }
        } finally {
            $process.Dispose()
        }
    } catch {
        $failure = $_.Exception
        while ($failure.InnerException) {
            $failure = $failure.InnerException
        }
        $result = 'LaunchError'
        if ($failure -is [System.ComponentModel.Win32Exception]) {
            $nativeError = $failure.NativeErrorCode
            if ($nativeError -eq 1260) {
                $result = 'BlockedByPolicy'
            }
        }
    }

    [pscustomobject] @{
        AttemptUtc = $startUtc.ToString('o')
        CompleteUtc = [datetime]::UtcNow.ToString('o')
        UserSid = $identity.User.Value
        SessionId = $sessionId
        Attempt = $index
        Result = $result
        NativeError = $nativeError
        ExitCode = $exitCode
    } | Export-Csv -LiteralPath $CsvPath -Append -NoTypeInformation -Encoding UTF8

    if ($result -eq 'ProbeStillRunning') {
        throw 'The probe did not exit promptly. Check the process before testing again.'
    }
    if ($index -lt $Attempts) {
        Start-Sleep -Milliseconds $IntervalMs
    }
}

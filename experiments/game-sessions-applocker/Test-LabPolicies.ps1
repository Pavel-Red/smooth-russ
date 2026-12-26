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

$workspace = New-Item -ItemType Directory -Path (Join-Path $env:RUNNER_TEMP ('smooth-lab-' + [guid]::NewGuid()))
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
} finally {
    if ($account) { Remove-LocalUser -SID $account.SID }
    Remove-Item -LiteralPath $workspace.FullName -Recurse -Force
}

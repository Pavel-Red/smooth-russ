#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $GameUser,
    [Parameter(Mandatory)]
    [ValidateCount(2, 128)]
    [string[]] $GameExe,
    [string[]] $PackageName = @(),
    [Parameter(Mandatory)]
    [string] $OutputDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    throw 'Run this script in Windows PowerShell 5.1.'
}

Import-Module AppLocker
$user = Get-LocalUser -Name $GameUser
if (-not $user.Enabled) {
    throw 'The target local account is disabled.'
}
$accountName = "$env:COMPUTERNAME\$($user.Name)"
$administratorSid = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
if (Get-LocalGroupMember -SID $administratorSid | Where-Object SID -eq $user.SID) {
    throw 'Use an enabled standard local account as the target.'
}
if ((Get-CimInstance Win32_ComputerSystem).PartOfDomain) {
    throw 'Use a standalone Windows test machine.'
}

$baselineXml = Get-AppLockerPolicy -Local -Xml
[xml] $baseline = $baselineXml
[xml] $effective = Get-AppLockerPolicy -Effective -Xml
foreach ($policy in @($baseline, $effective)) {
    if ($policy.SelectNodes('/AppLockerPolicy/RuleCollection[@EnforcementMode!="NotConfigured" or *]').Count) {
        throw 'Use a clean test machine with no existing AppLocker rules or configured collections.'
    }
}

$executables = @($GameExe | ForEach-Object {
    $file = Get-Item -LiteralPath $_
    if ($file -isnot [System.IO.FileInfo] -or $file.Extension -ne '.exe') {
        throw "Expected an executable file: $_"
    }
    $file.FullName
} | Sort-Object -Unique)
if ($executables.Count -lt 2) {
    throw 'Supply at least two distinct executable files.'
}

function Add-Collection {
    param([xml] $Policy, [string] $Type)
    $collection = $Policy.CreateElement('RuleCollection')
    $collection.SetAttribute('Type', $Type)
    $collection.SetAttribute('EnforcementMode', 'AuditOnly')
    [void] $Policy.DocumentElement.AppendChild($collection)
    $collection
}

function Add-AllowRule {
    param([System.Xml.XmlElement] $Collection, [string] $ConditionXml)
    $policy = $Collection.OwnerDocument
    $fragment = $policy.CreateDocumentFragment()
    $fragment.InnerXml = $ConditionXml
    $rule = $policy.CreateElement($fragment.FirstChild.LocalName.Replace('Condition', 'Rule'))
    $rule.SetAttribute('Id', [guid]::NewGuid().ToString())
    $rule.SetAttribute('Name', "Smooth Lab allow baseline ($($Collection.GetAttribute('Type')))")
    $rule.SetAttribute('Description', '')
    $rule.SetAttribute('UserOrGroupSid', 'S-1-1-0')
    $rule.SetAttribute('Action', 'Allow')
    $conditions = $policy.CreateElement('Conditions')
    [void] $conditions.AppendChild($fragment)
    [void] $rule.AppendChild($conditions)
    [void] $Collection.AppendChild($rule)
}

function Add-DenyRule {
    param(
        [System.Xml.XmlElement] $Collection,
        [object] $FileInformation,
        [string[]] $RuleType
    )
    $type = $Collection.GetAttribute('Type')
    [xml] $generated = $FileInformation | New-AppLockerPolicy -RuleType $RuleType -User $accountName -Xml
    $rules = $generated.SelectNodes("/AppLockerPolicy/RuleCollection[@Type='$type']/*")
    if ($rules.Count -ne 1 -or $rules[0].LocalName -notin @('FilePublisherRule', 'FileHashRule')) {
        throw "Expected one publisher or hash rule for $type."
    }
    $rule = $Collection.OwnerDocument.ImportNode($rules[0], $true)
    $publisher = $rule.SelectSingleNode('Conditions/FilePublisherCondition')
    if ($publisher) {
        $product = $publisher.GetAttribute('ProductName')
        $binary = $publisher.GetAttribute('BinaryName')
        $publisherName = $publisher.GetAttribute('PublisherName')
        if (-not $product -or $product -match '[*?]' -or
            -not $publisherName -or $publisherName -match '[*?]' -or
            ($type -eq 'Exe' -and (-not $binary -or $binary -match '[*?]'))) {
            throw 'The generated publisher rule has a missing or wildcard identity field.'
        }
        $version = $publisher.SelectSingleNode('BinaryVersionRange')
        if (-not $version) {
            throw 'The generated publisher rule is missing a version range.'
        }
        $version.SetAttribute('LowSection', '*')
        $version.SetAttribute('HighSection', '*')
    }
    $rule.SetAttribute('UserOrGroupSid', $user.SID.Value)
    $rule.SetAttribute('Action', 'Deny')
    [void] $Collection.AppendChild($rule)
}

[xml] $audit = '<AppLockerPolicy Version="1" />'
$exeCollection = Add-Collection $audit 'Exe'
$appxCollection = Add-Collection $audit 'Appx'
Add-AllowRule $exeCollection '<FilePathCondition Path="*" />'
Add-AllowRule $appxCollection '<FilePublisherCondition PublisherName="*" ProductName="*" BinaryName="*"><BinaryVersionRange LowSection="*" HighSection="*" /></FilePublisherCondition>'

foreach ($executable in $executables) {
    $info = Get-AppLockerFileInformation -Path $executable
    Add-DenyRule $exeCollection $info @('Publisher', 'Hash')
}
foreach ($name in $PackageName | Sort-Object -Unique) {
    $packages = @(Get-AppxPackage -User $user.SID.Value -Name $name | Where-Object Name -eq $name)
    if ($packages.Count -ne 1) {
        throw "Expected exactly one installed package named $name for $GameUser."
    }
    $info = Get-AppLockerFileInformation -Packages $packages
    Add-DenyRule $appxCollection $info @('Publisher')
}

[xml] $enforced = $audit.OuterXml
foreach ($collection in $enforced.SelectNodes('/AppLockerPolicy/RuleCollection')) {
    $collection.SetAttribute('EnforcementMode', 'Enabled')
}
[xml] $allowed = $enforced.OuterXml
foreach ($rule in $allowed.SelectNodes('/AppLockerPolicy/RuleCollection/*[@Action="Deny"]')) {
    [void] $rule.ParentNode.RemoveChild($rule)
}

if (Test-Path -LiteralPath $OutputDirectory) {
    throw 'Choose a new output directory in the administrator profile.'
}
$output = New-Item -ItemType Directory -Path $OutputDirectory
$baseline.Save((Join-Path $output.FullName 'original-local.xml'))
$audit.Save((Join-Path $output.FullName 'audit.xml'))
$enforced.Save((Join-Path $output.FullName 'blocked.xml'))
$allowed.Save((Join-Path $output.FullName 'allowed.xml'))

[pscustomobject] @{
    User = $user.Name
    Sid = $user.SID.Value
    Executables = $executables
    Packages = $PackageName
    PolicyDirectory = $output.FullName
}

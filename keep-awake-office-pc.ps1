# Windows PowerShell 5.1, run as Administrator.
# Keeps this PC reachable while it is PLUGGED IN: no sleep, no hibernate, Wi-Fi adapter never powered down to save energy.
# The screen can still turn off. Battery behaviour is untouched. The original values are saved; -Revert puts them back.
[CmdletBinding()]
param([switch]$Revert)
$ErrorActionPreference = 'Stop'
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run Windows PowerShell as administrator.' }

$root = Join-Path $env:ProgramData 'ModernRenoSSH'
$saved = Join-Path $root 'power-before.json'
# GUIDs: SUB_SLEEP / sleep after, hibernate after; wireless adapter power saving mode (0 = maximum performance)
$settings = @(
    @{ Name = 'Sleep after';           Sub = '238c9fa8-0aad-41ed-83f4-97be242c8f20'; Id = '29f6c1db-86da-48c5-9fdb-f2b67b1f44da'; Keep = 0 },
    @{ Name = 'Hibernate after';       Sub = '238c9fa8-0aad-41ed-83f4-97be242c8f20'; Id = '9d7815a6-7ee4-497e-8888-515a05f02364'; Keep = 0 },
    @{ Name = 'Wi-Fi power saving';    Sub = '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1'; Id = '12bbebe6-58d6-4636-95bb-3217ef867c1a'; Keep = 0 }
)
# The saved-state file steers privileged changes on -Revert, so it is only trusted when SYSTEM/Administrators alone control it.
# Admin-only security descriptor, applied AT CREATION so there is no window where another user could get in.
function New-AdminAcl([switch]$Directory) {
    $acl = if ($Directory) { [Security.AccessControl.DirectorySecurity]::new() } else { [Security.AccessControl.FileSecurity]::new() }
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $id = [Security.Principal.SecurityIdentifier]::new($sid)
        $rule = if ($Directory) { [Security.AccessControl.FileSystemAccessRule]::new($id, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow') } else { [Security.AccessControl.FileSystemAccessRule]::new($id, 'FullControl', 'Allow') }
        $acl.AddAccessRule($rule)
    }
    $acl
}
function Test-TrustedAdminPath([string]$Path) {
    if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }   # no symlinks/junctions
    $trusted = @('S-1-5-18', 'S-1-5-32-544') + @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue | ForEach-Object { $_.SID.Value })
    $acl = Get-Acl -LiteralPath $Path
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted) { return $false }
    $writeMask = [int][Security.AccessControl.FileSystemRights]'WriteData,AppendData,WriteExtendedAttributes,WriteAttributes,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership' -bor 0x40000000 -bor 0x10000000 -bor 0x02000000
    foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -ne 'Allow') { continue }
        if ((([int]$rule.FileSystemRights) -band $writeMask) -ne 0 -and $rule.IdentityReference.Value -notin $trusted) { return $false }
    }
    $true
}
function Get-AcSeconds($Sub, $Id) {
    $out = powercfg /query SCHEME_CURRENT $Sub $Id 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { return $null }                      # setting does not exist on this PC
    $v = [regex]::Matches($out, '0x[0-9a-fA-F]{8}')
    if ($v.Count -lt 2) { return $null }
    [Convert]::ToInt32($v[$v.Count - 2].Value, 16)                 # second to last = current AC, last = current DC
}
function Set-AcValue($Sub, $Id, [int]$Value) {
    powercfg /setacvalueindex SCHEME_CURRENT $Sub $Id $Value
    if ($LASTEXITCODE -ne 0) { throw "powercfg could not set $Id" }
}
$wifi = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and ($_.PhysicalMediaType -match '802.11|Native 802.11' -or $_.InterfaceDescription -match 'Wireless|Wi-?Fi') })

if (-not $Revert) {
    if (Test-Path $saved) { throw "Already applied (original values saved in $saved). Run with -Revert first if you want to change it." }
    if (Test-Path -LiteralPath $root) {
        if (-not (Test-TrustedAdminPath $root)) { throw "$root can be changed by non-administrators (or is a link); refusing to continue." }
    } else {
        [void][IO.Directory]::CreateDirectory($root, (New-AdminAcl -Directory))
        if (-not (Test-TrustedAdminPath $root)) { throw "$root was not created with administrator-only permissions; refusing to continue." }
    }
    $before = [ordered]@{ Time = (Get-Date).ToString('o'); Plan = ''; Values = @(); Adapters = @() }
    $before.Plan = (powercfg /getactivescheme | Out-String).Trim()
    foreach ($s in $settings) {
        $cur = Get-AcSeconds $s.Sub $s.Id
        if ($null -eq $cur) { Write-Host "skip   $($s.Name): not available on this PC"; continue }
        $before.Values += [ordered]@{ Name = $s.Name; Sub = $s.Sub; Id = $s.Id; Ac = $cur }
    }
    foreach ($a in $wifi) {
        $pm = Get-NetAdapterPowerManagement -Name $a.Name -ErrorAction SilentlyContinue
        if ($pm) { $before.Adapters += [ordered]@{ Name = $a.Name; AllowOff = "$($pm.AllowComputerToTurnOffDevice)" } }
    }
    # saved BEFORE anything changes: CreateNew refuses an existing file, and the admin-only ACL is part of the creation
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($before | ConvertTo-Json -Depth 6))
    $fs = [IO.FileStream]::new($saved, [IO.FileMode]::CreateNew, [Security.AccessControl.FileSystemRights]'Write,ReadPermissions', [IO.FileShare]::None, 4096, [IO.FileOptions]::None, (New-AdminAcl))
    try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
    if (-not (Test-TrustedAdminPath $saved)) { Remove-Item -LiteralPath $saved -Force; throw 'Saved-values file did not get administrator-only permissions; nothing was changed.' }
    foreach ($v in $before.Values) {
        $keep = ($settings | Where-Object { $_.Id -eq $v.Id }).Keep
        Set-AcValue $v.Sub $v.Id $keep
        Write-Host ("set    {0}: {1} -> {2} (plugged in)" -f $v.Name, $v.Ac, $keep)
    }
    foreach ($a in $before.Adapters) {
        if ($a.AllowOff -eq 'Enabled') { Disable-NetAdapterPowerManagement -Name $a.Name -NoRestart -ErrorAction Stop; Write-Host "set    $($a.Name): may no longer be powered off to save energy" }
    }
    powercfg /setactive SCHEME_CURRENT
    Write-Host "`nDone. Original values saved in $saved. Undo: run this script with -Revert."
} else {
    if (-not (Test-Path $saved)) { throw 'Nothing to revert: no saved original values found.' }
    if (-not ((Test-TrustedAdminPath $root) -and (Test-TrustedAdminPath $saved))) { throw "$root or the saved file can be changed by non-administrators (or is a link); nothing was restored. Review the power settings by hand." }
    $before = Get-Content $saved -Raw | ConvertFrom-Json
    foreach ($v in @($before.Values)) {
        if ($v.Sub -notmatch '^[0-9a-f-]{36}$' -or $v.Id -notmatch '^[0-9a-f-]{36}$' -or $v.Ac -isnot [int] -and $v.Ac -isnot [long]) { throw 'Saved values are not in the expected format; nothing was restored.' }
        Set-AcValue $v.Sub $v.Id ([int]$v.Ac)
        Write-Host ("restore {0}: -> {1}" -f $v.Name, $v.Ac)
    }
    foreach ($a in @($before.Adapters)) {
        if ($a.AllowOff -eq 'Enabled' -and (Get-NetAdapter -Physical -Name "$($a.Name)" -ErrorAction SilentlyContinue)) { Enable-NetAdapterPowerManagement -Name $a.Name -NoRestart -ErrorAction Continue }
    }
    powercfg /setactive SCHEME_CURRENT
    Remove-Item -LiteralPath $saved
    Write-Host 'Original power settings restored.'
}

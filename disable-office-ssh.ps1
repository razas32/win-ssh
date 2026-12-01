# Revoke access created by enable-office-ssh.ps1. Leaves feature/files for review.
# Also puts Remote Desktop back exactly as it was before -EnableRdp (original state is saved in setup.json).
$ErrorActionPreference = 'Stop'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run Windows PowerShell as administrator.'
}

# State files steer privileged actions, so only trust them when SYSTEM/Administrators own them and nobody else can write.
function Test-TrustedAdminPath([string]$Path) {
    $trusted = @('S-1-5-18', 'S-1-5-32-544') + @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue | ForEach-Object { $_.SID.Value })
    $acl = Get-Acl -LiteralPath $Path
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted) { return $false }
    # Specific write rights plus the generic ones (GenericWrite 0x40000000, GenericAll 0x10000000, MaximumAllowed 0x02000000), in case an ACE is stored unmapped.
    $writeMask = [int][Security.AccessControl.FileSystemRights]'WriteData,AppendData,WriteExtendedAttributes,WriteAttributes,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership' -bor 0x40000000 -bor 0x10000000 -bor 0x02000000
    foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -ne 'Allow') { continue }
        if ((([int]$rule.FileSystemRights) -band $writeMask) -ne 0 -and $rule.IdentityReference.Value -notin $trusted) { return $false }
    }
    $true
}
function Get-RegInt([string]$Path, [string]$Name) {
    $p = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
    if ($p -and $null -ne $p.$Name) { [int]$p.$Name } else { $null }   # $null = value absent, restored by removing it
}
function Set-RegIntOrRemove([string]$Path, [string]$Name, $Value) {
    if ($null -eq $Value) { Remove-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue }
    else { Set-ItemProperty -LiteralPath $Path -Name $Name -Value ([int]$Value) -Type DWord }
}
function Assert-RdpState($Rdp) {
    if ($Rdp.DenyConnections -notin @($null, 0, 1) -or $Rdp.Nla -notin @($null, 0, 1) -or
        "$($Rdp.ServiceStartMode)" -notin @('Auto', 'Manual', 'Disabled') -or @($Rdp.AllowRules).Count -gt 50) {
        throw 'Saved Remote Desktop state is not in the expected format; it was not applied.'
    }
}
function Get-RdpAllowRules {
    Get-NetFirewallPortFilter | Where-Object { @($_.LocalPort) -contains '3389' } | Get-NetFirewallRule |
        Where-Object { $_.Enabled -eq 'True' -and $_.Direction -eq 'Inbound' -and $_.Action -eq 'Allow' }
}
# Put Remote Desktop back exactly as saved. Used by rollback after a failed RDP step.
function Restore-OfficeRdp($Rdp) {
    Assert-RdpState $Rdp
    $ts = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    Set-RegIntOrRemove $ts 'fDenyTSConnections' $Rdp.DenyConnections
    Set-RegIntOrRemove (Join-Path $ts 'WinStations\RDP-Tcp') 'UserAuthentication' $Rdp.Nla
    $startup = switch ("$($Rdp.ServiceStartMode)") { 'Auto' { 'Automatic' } 'Disabled' { 'Disabled' } default { 'Manual' } }
    Set-Service TermService -StartupType $startup
    Get-NetFirewallRule -Name 'ModernReno-Office-RDP-Block-TCP', 'ModernReno-Office-RDP-Block-UDP' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    foreach ($name in @($Rdp.AllowRules)) {
        $rule = Get-NetFirewallRule -Name $name -ErrorAction SilentlyContinue
        # Only rules that really are inbound port-3389 rules are ever re-enabled, whatever the state file says.
        if ($rule -and $rule.Direction -eq 'Inbound' -and @($rule | Get-NetFirewallPortFilter | Where-Object { @($_.LocalPort) -contains '3389' }).Count) {
            $rule | Enable-NetFirewallRule
        }
    }
}

$root = "$env:ProgramData\ModernRenoSSH"
$statePath = Join-Path $root 'setup.json'
if (-not (Test-Path $statePath)) {
    throw 'No office setup marker found; nothing changed.'
}
# Revocation uses fixed names only, so it never depends on the state file.
Get-Service sshd -ErrorAction SilentlyContinue | Stop-Service
Get-Service sshd -ErrorAction SilentlyContinue | Set-Service -StartupType Disabled
Get-NetFirewallRule -Name 'ModernReno-Office-SSH','OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
Write-Host 'Office SSH disabled. SSH software and setup files remain; no email or user data was removed.'

# Restoring Remote Desktop needs the saved original state, which is read only if SYSTEM/Administrators alone control it.
if (-not ((Test-TrustedAdminPath $root) -and (Test-TrustedAdminPath $statePath))) {
    Write-Host "WARNING: $root or setup.json can be changed by non-administrators. Remote Desktop settings were NOT restored; review them by hand." -ForegroundColor Yellow
    return
}
$setup = Get-Content $statePath -Raw | ConvertFrom-Json
if ($setup.Rdp) {
    Restore-OfficeRdp $setup.Rdp
    Write-Host "Remote Desktop restored to its earlier state (connections denied: $($setup.Rdp.DenyConnections), startup: $($setup.Rdp.ServiceStartMode))."
    Write-Host 'The Remote Desktop service was left running so a signed-in session is not cut off; it refuses connections if they were off before. The Modern Reno RDP block rules were removed.'
} else {
    Write-Host 'This setup did not change Remote Desktop.'
}
$setup | Add-Member -NotePropertyName Status -NotePropertyValue 'Revoked' -Force
$setup | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $statePath -Encoding UTF8

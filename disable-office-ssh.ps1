# Revoke access created by enable-office-ssh.ps1. Leaves feature/files for review.
# Also puts Remote Desktop back exactly as it was before -EnableRdp (original state is saved in setup.json).
$ErrorActionPreference = 'Stop'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run Windows PowerShell as administrator.'
}
$statePath = "$env:ProgramData\ModernRenoSSH\setup.json"
if (-not (Test-Path $statePath)) {
    throw 'No office setup marker found; nothing changed.'
}
$setup = Get-Content $statePath -Raw | ConvertFrom-Json
Get-Service sshd -ErrorAction SilentlyContinue | Stop-Service
Get-Service sshd -ErrorAction SilentlyContinue | Set-Service -StartupType Disabled
Get-NetFirewallRule -Name 'ModernReno-Office-SSH','OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
Write-Host 'Office SSH disabled. SSH software and setup files remain; no email or user data was removed.'

$rdp = $setup.Rdp
if ($rdp) {
    $tsKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    Set-ItemProperty -Path $tsKey -Name fDenyTSConnections -Value ([int]$rdp.DenyConnections) -Type DWord
    Set-ItemProperty -Path (Join-Path $tsKey 'WinStations\RDP-Tcp') -Name UserAuthentication -Value ([int]$rdp.Nla) -Type DWord
    $startup = switch ("$($rdp.ServiceStartMode)") { 'Auto' { 'Automatic' } 'Disabled' { 'Disabled' } default { 'Manual' } }
    Set-Service TermService -StartupType $startup
    foreach ($name in @($rdp.AllowRules)) {
        Get-NetFirewallRule -Name $name -ErrorAction SilentlyContinue | Enable-NetFirewallRule
    }
    Write-Host "Remote Desktop restored to its earlier state (connections denied: $($rdp.DenyConnections), startup: $startup)."
    Write-Host 'The Remote Desktop service was left running so a signed-in session is not cut off; it refuses connections if they were off before.'
} else {
    Write-Host 'This setup did not change Remote Desktop.'
}
$setup | Add-Member -NotePropertyName Status -NotePropertyValue 'Revoked' -Force
$setup | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $statePath -Encoding UTF8

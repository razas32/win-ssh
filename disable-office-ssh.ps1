# Revoke access created by enable-office-ssh.ps1. Leaves feature/files for review.
$ErrorActionPreference = 'Stop'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run Windows PowerShell as administrator.'
}
if (-not (Test-Path "$env:ProgramData\ModernRenoSSH\setup.json")) {
    throw 'No office setup marker found; nothing changed.'
}
Get-Service sshd -ErrorAction SilentlyContinue | Stop-Service
Get-Service sshd -ErrorAction SilentlyContinue | Set-Service -StartupType Disabled
Get-NetFirewallRule -Name 'ModernReno-Office-SSH','OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
Write-Host 'Office SSH disabled. SSH software and setup files remain; no email or user data was removed.'

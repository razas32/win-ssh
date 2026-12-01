# Windows PowerShell 5.1, run as Administrator. Fresh installations only.
# Key-only SSH for one existing local account, from one Mac on the office LAN.
[CmdletBinding()]
param([string]$PublicKey, [string]$MacIP, [string]$WindowsUser)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'Continue'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Open Windows PowerShell with Run as administrator, then run this again.'
}
$root = Join-Path $env:ProgramData 'ModernRenoSSH'
$config = Join-Path $env:ProgramData 'ssh\sshd_config'
if ((Get-Service sshd -ErrorAction SilentlyContinue) -or (Test-Path $config) -or (Test-Path $root)) {
    throw 'Existing SSH service/configuration or previous office setup found. Nothing changed; review it before proceeding.'
}
if (-not $WindowsUser) {
    Write-Host "Elevated session: $($identity.Name)"
    $WindowsUser = Read-Host 'Existing LOCAL Windows username to access (not an email address)'
}
$WindowsUser = $WindowsUser.Trim().ToLowerInvariant()
if ($WindowsUser -notmatch '^[a-z0-9][a-z0-9 ._-]{0,63}$') { throw 'Unsupported local username format.' }
$account = Get-LocalUser -Name $WindowsUser
if (-not $account.Enabled) { throw 'That Windows account is disabled.' }
if (-not $MacIP) { $MacIP = Read-Host "Your Mac's current office Wi-Fi IPv4 address" }
$MacIP = $MacIP.Trim()
$ip = $null
if ($MacIP -notmatch '^\d{1,3}(\.\d{1,3}){3}$' -or
    -not [Net.IPAddress]::TryParse($MacIP, [ref]$ip) -or
    $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { throw 'Enter one IPv4 address, not a subnet.' }
$bytes = $ip.GetAddressBytes()
if (-not ($bytes[0] -eq 10 -or ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) -or
    ($bytes[0] -eq 192 -and $bytes[1] -eq 168))) { throw 'Use the Mac private office LAN IP.' }
$MacIP = $ip.ToString()
if (-not $PublicKey) { $PublicKey = Read-Host 'Paste the Mac PUBLIC key (one ssh-ed25519 line)' }
$PublicKey = $PublicKey.Trim()
if ($PublicKey -notmatch '^ssh-ed25519 ([A-Za-z0-9+/]+={0,2})( [^\r\n]*)?$') {
    throw 'Expected one ssh-ed25519 PUBLIC key. Never paste a private key.'
}
$keyBytes = [Convert]::FromBase64String($Matches[1])
# An Ed25519 SSH blob is 4+11 bytes for the type, then 4+32 for the key.
$prefix = '00-00-00-0B-73-73-68-2D-65-64-32-35-35-31-39-00-00-00-20'
if ($keyBytes.Length -ne 51 -or [BitConverter]::ToString($keyBytes[0..18]) -ne $prefix) {
    throw 'Invalid Ed25519 key encoding.'
}
$PublicKey = 'ssh-ed25519 ' + [Convert]::ToBase64String($keyBytes)

# Protect setup files against editing by unprivileged local users.
function Protect-AdminFile([string]$Path, [switch]$Directory) {
    $acl = if ($Directory) { [Security.AccessControl.DirectorySecurity]::new() } else { [Security.AccessControl.FileSecurity]::new() }
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $id = [Security.Principal.SecurityIdentifier]::new($sid)
        if ($Directory) {
            $rule = [Security.AccessControl.FileSystemAccessRule]::new($id, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        } else { $rule = [Security.AccessControl.FileSystemAccessRule]::new($id, 'FullControl', 'Allow') }
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

$capability = 'OpenSSH.Server~~~~0.0.1.0'
if ((Get-WindowsCapability -Online -Name $capability).State -eq 'Installed') {
    throw 'OpenSSH feature is already installed but no service was found. Repair/review that installation first.'
}
Write-Host "Installing SSH for '$WindowsUser', allowed only from $MacIP. Windows Update may take several minutes."
Write-Host 'Windows installation progress will appear when available; it may pause while checking or downloading.'
New-Item -ItemType Directory -Path $root | Out-Null
Protect-AdminFile $root -Directory
$state = [ordered]@{ User = $WindowsUser; MacIP = $MacIP; Started = (Get-Date).ToString('o'); Status = 'Installing' }
$state | ConvertTo-Json | Set-Content (Join-Path $root 'setup.json') -Encoding UTF8
try {
    $result = Add-WindowsCapability -Online -Name $capability
    Write-Host 'Windows finished the feature-installation step. Configuring SSH access...'
    # Windows creates this broad rule during feature installation. Our rule is narrower.
    Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
    if ($result.RestartNeeded) { throw 'Windows requires a restart. No restart was performed; SSH has not been enabled.' }
    $sshDir = Join-Path $env:WINDIR 'System32\OpenSSH'
    $keyFile = Join-Path $root 'authorized_keys'
    $PublicKey | Set-Content -LiteralPath $keyFile -Encoding Ascii
    Protect-AdminFile $keyFile
    New-Item -ItemType Directory -Path (Split-Path $config) -Force | Out-Null
    # Fixed global path, with a single allowed user. No shared administrators key file.
    @"
Port 22
AddressFamily inet
PubkeyAuthentication yes
AuthenticationMethods publickey
PasswordAuthentication no
PermitEmptyPasswords no
AllowUsers "$WindowsUser@$MacIP"
AuthorizedKeysFile __PROGRAMDATA__/ModernRenoSSH/authorized_keys
AllowTcpForwarding no
AllowAgentForwarding no
PermitTunnel no
Subsystem sftp sftp-server.exe
"@ | Set-Content -LiteralPath $config -Encoding Ascii
    Protect-AdminFile $config
    & "$sshDir\ssh-keygen.exe" -A
    if ($LASTEXITCODE -ne 0) { throw 'Host-key generation failed.' }
    & "$sshDir\sshd.exe" -t -f $config
    if ($LASTEXITCODE -ne 0) { throw 'SSH configuration validation failed.' }
    New-NetFirewallRule -Name 'ModernReno-Office-SSH' -DisplayName 'Modern Reno SSH - single Mac' `
        -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 `
        -RemoteAddress $MacIP -Profile Any | Out-Null
    Set-Service sshd -StartupType Automatic
    Start-Service sshd
    $state.Status = 'Ready'
    $state | ConvertTo-Json | Set-Content (Join-Path $root 'setup.json') -Encoding UTF8
} catch {
    Get-Service sshd -ErrorAction SilentlyContinue | Stop-Service -ErrorAction SilentlyContinue
    Get-Service sshd -ErrorAction SilentlyContinue | Set-Service -StartupType Disabled -ErrorAction SilentlyContinue
    Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP','ModernReno-Office-SSH' -ErrorAction SilentlyContinue | Disable-NetFirewallRule -ErrorAction SilentlyContinue
    $state.Status = 'Failed - SSH disabled'
    $state | ConvertTo-Json | Set-Content (Join-Path $root 'setup.json') -Encoding UTF8
    throw
}
Write-Host "`nSSH ready. Windows user: $WindowsUser. Allowed Mac: $MacIP" -ForegroundColor Green
Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } |
    Select-Object InterfaceAlias, IPAddress | Format-Table
Write-Host 'Compare this host fingerprint when your Mac first connects:'
& "$sshDir\ssh-keygen.exe" -lf (Join-Path $env:ProgramData 'ssh\ssh_host_ed25519_key.pub')
Write-Host "From Mac: ssh -i /path/to/private_key -l '$WindowsUser' <PC-IP>"
Write-Host 'No reboot/logout, Tailscale, power changes, or email changes were requested.'
Write-Host 'SSH does not export Outlook or give access to browser sign-ins. Keep this PC awake.'
Write-Host 'To revoke access: run disable-office-ssh.ps1 as administrator.'

# Windows PowerShell 5.1, run as Administrator. READ-ONLY: changes nothing, starts and stops nothing.
# Explains why this office SSH setup did not start (e.g. "Failed to start service 'OpenSSH SSH Server (sshd)'").
$ErrorActionPreference = 'Continue'
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run Windows PowerShell as administrator.' }
$since = (Get-Date).AddHours(-48)
$root = Join-Path $env:ProgramData 'ModernRenoSSH'
$sshData = Join-Path $env:ProgramData 'ssh'
$config = Join-Path $sshData 'sshd_config'
$sshDir = Join-Path $env:WINDIR 'System32\OpenSSH'
Start-Transcript -Path (Join-Path $env:TEMP 'office-ssh-diagnose.txt') -Force | Out-Null
try {
    "=== $env:COMPUTERNAME  $((Get-CimInstance Win32_OperatingSystem).Caption)  $(Get-Date -Format s) ==="
    '--- saved setup (no key shown) ---'
    if (Test-Path "$root\setup.json") { Get-Content "$root\setup.json" -Raw | ConvertFrom-Json | Select-Object User, MacIP, Started, Status, Log | Format-List | Out-Host } else { 'No setup.json' }
    '--- SSH feature (Windows capability state) ---'
    Get-WindowsCapability -Online | Where-Object Name -like 'OpenSSH*' | Select-Object Name, State | Format-Table -AutoSize | Out-Host
    '--- pending restart / servicing evidence ---'
    "Last boot: $((Get-CimInstance Win32_OperatingSystem).LastBootUpTime)"
    foreach ($k in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\PackagesPending')) {
        "{0}: {1}" -f ($k -replace '.*\\Windows\\CurrentVersion\\',''), $(if (Test-Path $k) { 'PRESENT (restart/servicing pending)' } else { 'no' })
    }
    "Pending file renames: " + $(if ((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -EA SilentlyContinue).PendingFileRenameOperations) { 'YES' } else { 'no' })
    "Servicing processes running: " + $(@(Get-Process -Name dism,dismhost,TiWorker,TrustedInstaller -EA SilentlyContinue | ForEach-Object Name | Sort-Object -Unique) -join ', ')
    $dismMain = Join-Path $env:WINDIR 'Logs\DISM\dism.log'
    if (Test-Path $dismMain) { '--- Windows dism.log (last 12 lines) ---'; Get-Content $dismMain -Tail 12 }
    '--- firewall: who is in control, and are our rules enforced? ---'
    "Registered firewall product(s): " + ((Get-CimInstance -Namespace root/SecurityCenter2 -ClassName FirewallProduct -ErrorAction SilentlyContinue | ForEach-Object displayName) -join ', ')
    Get-NetFirewallRule -Name 'ModernReno-*' -PolicyStore ActiveStore -ErrorAction SilentlyContinue | ForEach-Object { "{0}: enabled={1} PrimaryStatus={2}  (OK = enforced; Inactive = not enforced)" -f $_.Name, $_.Enabled, $_.PrimaryStatus }
    '--- sshd service ---'
    Get-CimInstance Win32_Service -Filter "Name='sshd'" | Select-Object State, StartMode, StartName, ExitCode, ServiceSpecificExitCode, PathName | Format-List | Out-Host
    '--- config check as this administrator (sshd -t) ---'
    if (Test-Path "$sshDir\sshd.exe") { & "$sshDir\sshd.exe" -t -f $config 2>&1 | Out-Host; "exit code: $LASTEXITCODE" } else { 'sshd.exe is not present: the SSH server feature is not installed yet.' }
    '--- OpenSSH/Operational events (48h) ---'
    Get-WinEvent -FilterHashtable @{ LogName = 'OpenSSH/Operational'; StartTime = $since } -MaxEvents 20 -ErrorAction SilentlyContinue |
        Select-Object TimeCreated, Id, LevelDisplayName, Message | Format-List | Out-Host
    '--- Service Control Manager events about sshd (48h) ---'
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; StartTime = $since } -MaxEvents 100 -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'OpenSSH|sshd' } | Select-Object -First 10 TimeCreated, Id, Message | Format-List | Out-Host
    $sshLog = Join-Path $sshData 'logs\sshd.log'
    if (Test-Path $sshLog) { '--- sshd.log (last 25 lines) ---'; Get-Content $sshLog -Tail 25 }
    '--- anything else listening on port 22 ---'
    Get-NetTCPConnection -State Listen -LocalPort 22 -ErrorAction SilentlyContinue | Select-Object LocalAddress, LocalPort, OwningProcess | Format-Table | Out-Host
    '--- file owners and permissions (config and private host keys) ---'
    foreach ($p in @($config) + @(Get-ChildItem $sshData -Filter 'ssh_host_*_key' -ErrorAction SilentlyContinue | ForEach-Object FullName)) {
        if (Test-Path $p) { & icacls.exe $p | Out-Host }
    }
    '--- latest setup log (last 20 lines) ---'
    $latest = Get-ChildItem "$root\Logs" -Filter 'setup-*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
    if ($latest) { $latest.FullName; Get-Content $latest.FullName -Tail 20 } else { 'No setup log yet (the earlier version did not write one).' }
    "`nSaved copy of this output: $(Join-Path $env:TEMP 'office-ssh-diagnose.txt')"
} finally { Stop-Transcript | Out-Null }

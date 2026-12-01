# Windows PowerShell 5.1, run as Administrator.
# New installation or retry of this script's own office setup (including the earlier published version).
# -EnableRdp additionally turns on Windows Remote Desktop for loopback-only use through the SSH tunnel.
[CmdletBinding()]
param([string]$PublicKey, [string]$MacIP, [string]$WindowsUser, [switch]$EnableRdp)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'Continue'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Open Windows PowerShell with Run as administrator, then run this again.'
}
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

function Write-Stage([string]$Message) {
    Write-Host ("[{0:HH:mm:ss}] {1}" -f (Get-Date), $Message) -ForegroundColor Cyan
}
function Save-Json($Object, [string]$Path) { $Object | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $Path -Encoding UTF8 }
function Normalize-Text([string]$Text) { ($Text -replace "`r`n", "`n").Trim() }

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
# A rule can exist yet not be enforced: another firewall product (e.g. Norton 360) can take over from Windows Firewall.
function Get-FirewallOwners {
    $names = @(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName FirewallProduct -ErrorAction SilentlyContinue | ForEach-Object displayName)
    if ($names.Count) { $names -join ', ' } else { 'unknown' }
}
function Test-RuleEnforced([string[]]$Names) {
    $rules = @(Get-NetFirewallRule -Name $Names -PolicyStore ActiveStore -ErrorAction SilentlyContinue)
    ($rules.Count -eq $Names.Count) -and (-not @($rules | Where-Object { $_.PrimaryStatus -ne 'OK' }).Count)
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

# Without RDP forwarding is off. With RDP only the PC's own loopback RDP port may be forwarded.
function Get-OfficeConfig([string]$User, [string]$AllowedIP, [bool]$Rdp) {
    $forwarding = if ($Rdp) { "AllowTcpForwarding local`nPermitOpen 127.0.0.1:3389" } else { 'AllowTcpForwarding no' }
    @"
Port 22
AddressFamily inet
PubkeyAuthentication yes
AuthenticationMethods publickey
PasswordAuthentication no
PermitEmptyPasswords no
AllowUsers "$User@$AllowedIP"
AuthorizedKeysFile __PROGRAMDATA__/ModernRenoSSH/authorized_keys
$forwarding
AllowAgentForwarding no
PermitTunnel no
Subsystem sftp sftp-server.exe
"@
}

function Get-OfficeReadiness([string]$AllowedIP) {
    $svc = Get-CimInstance Win32_Service -Filter "Name='sshd'"
    $listeners = @(Get-NetTCPConnection -State Listen -LocalPort 22 -ErrorAction SilentlyContinue |
        Where-Object { $_.OwningProcess -eq $svc.ProcessId -and $_.LocalAddress -match '^\d+\.' })
    $rule = Get-NetFirewallRule -Name 'ModernReno-Office-SSH' -PolicyStore ActiveStore -ErrorAction SilentlyContinue
    $addresses = @(); $ports = @()
    if ($rule) {
        $addresses = @($rule | Get-NetFirewallAddressFilter | ForEach-Object { $_.RemoteAddress } |
            ForEach-Object { "$_" -replace '/(32|255\.255\.255\.255)$', '' })
        $ports = @($rule | Get-NetFirewallPortFilter)
    }
    $defaultRule = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -PolicyStore ActiveStore -ErrorAction SilentlyContinue
    @(
        [pscustomobject]@{ Check = 'SSH service running with automatic startup'; Passed = ($svc.State -eq 'Running' -and $svc.StartMode -eq 'Auto') }
        [pscustomobject]@{ Check = 'SSH process listening on IPv4 port 22'; Passed = ($svc.State -eq 'Running' -and $svc.ProcessId -gt 0 -and $listeners.Count -gt 0) }
        [pscustomobject]@{ Check = "Firewall allows only Mac $AllowedIP on TCP 22"; Passed = (
            $null -ne $rule -and $rule.Enabled -eq 'True' -and $rule.Direction -eq 'Inbound' -and $rule.Action -eq 'Allow' -and
            $addresses.Count -eq 1 -and $addresses[0] -eq $AllowedIP -and
            $ports.Count -eq 1 -and "$($ports[0].LocalPort)" -eq '22' -and "$($ports[0].Protocol)" -in @('TCP','6')) }
        [pscustomobject]@{ Check = 'Default broad installation firewall rule disabled'; Passed = (-not @($defaultRule | Where-Object Enabled -eq 'True').Count) }
    )
}

function Assert-OfficeRetry($Previous, [string]$User, [string]$AllowedIP, [string]$Key, [string]$KeyPath, [string]$ConfigPath, [string[]]$KnownConfigs) {
    if ($Previous.Status -notin @('Installing','Failed - SSH disabled','Failed','Ready','Local checks passed','Restart required')) {
        throw 'Unrecognized previous setup status; existing SSH was not changed.'
    }
    if ($Previous.User -ne $User -or $Previous.MacIP -ne $AllowedIP) {
        throw 'Retry must use the original Windows user and Mac IP. Existing SSH was not changed.'
    }
    if ($Previous.PublicKey -and $Previous.PublicKey -cne $Key) { throw 'Retry key differs from the saved setup key.' }
    if ((Test-Path $KeyPath) -and (Get-Content $KeyPath -Raw).Trim() -cne $Key) { throw 'Existing public key differs; not overwriting it.' }
    if (Test-Path $ConfigPath) {
        $current = Normalize-Text (Get-Content $ConfigPath -Raw)
        if (-not (@($KnownConfigs | ForEach-Object { Normalize-Text $_ }) -ccontains $current)) {
            throw 'Existing SSH configuration is not one written by this office script; not overwriting it.'
        }
    }
}

# Read-only facts for a failed or unwilling sshd. Nothing here changes the PC.
function Write-SshDiagnostics([string]$ConfigPath) {
    $since = (Get-Date).AddHours(-24)
    Write-Host '--- sshd service ---'
    Get-CimInstance Win32_Service -Filter "Name='sshd'" -ErrorAction SilentlyContinue |
        Select-Object State, StartMode, StartName, ExitCode, ServiceSpecificExitCode, PathName | Format-List | Out-Host
    Write-Host '--- OpenSSH/Operational events (24h) ---'
    Get-WinEvent -FilterHashtable @{ LogName = 'OpenSSH/Operational'; StartTime = $since } -MaxEvents 15 -ErrorAction SilentlyContinue |
        Select-Object TimeCreated, Id, LevelDisplayName, Message | Format-List | Out-Host
    Write-Host '--- Service Control Manager events about sshd (24h) ---'
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; StartTime = $since } -MaxEvents 60 -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'OpenSSH|sshd' } | Select-Object -First 8 TimeCreated, Id, Message | Format-List | Out-Host
    $sshData = Join-Path $env:ProgramData 'ssh'
    $sshLog = Join-Path $sshData 'logs\sshd.log'
    if (Test-Path $sshLog) { Write-Host '--- sshd.log (last 20 lines) ---'; Get-Content $sshLog -Tail 20 | Out-Host }
    Write-Host '--- who already listens on port 22 ---'
    Get-NetTCPConnection -State Listen -LocalPort 22 -ErrorAction SilentlyContinue |
        Select-Object LocalAddress, LocalPort, OwningProcess | Format-Table | Out-Host
    Write-Host '--- file permissions ---'
    foreach ($p in @($ConfigPath) + @(Get-ChildItem $sshData -Filter 'ssh_host_*_key' -ErrorAction SilentlyContinue | ForEach-Object FullName)) {
        if ($p -and (Test-Path $p)) { & icacls.exe $p | Out-Host }
    }
}

$root = Join-Path $env:ProgramData 'ModernRenoSSH'
$config = Join-Path $env:ProgramData 'ssh\sshd_config'
$keyFile = Join-Path $root 'authorized_keys'
$statePath = Join-Path $root 'setup.json'
$ownerPath = Join-Path $root 'installer.json'
$tsKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$rdpTcpKey = Join-Path $tsKey 'WinStations\RDP-Tcp'
$mutex = [Threading.Mutex]::new($false, 'Global\ModernRenoOfficeSSHSetup')
$locked = $false
$transcribing = $false
$mutating = $false
$state = $null
$report = $null
try {
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw 'Another office SSH setup is running. Leave it open; do not start a second installation.' }
    # Older versions did not use the mutex. Detect their separate PowerShell process too.
    $other = @(Get-CimInstance Win32_Process | Where-Object {
        $_.ProcessId -ne $PID -and $_.Name -in @('powershell.exe','pwsh.exe') -and
        $_.CommandLine -match '(?i)(?:[\\/]|\s|^)enable-office-ssh\.ps1(?:["\s]|$)'
    })
    if ($other.Count) { throw "Another office installer process is still running (PID $($other.ProcessId -join ', ')). Do not overlap installations." }
    # Never read or act on setup state that a non-administrator could have created or edited.
    if (Test-Path $root) {
        foreach ($p in @($root, $statePath, $ownerPath)) {
            if ((Test-Path $p) -and -not (Test-TrustedAdminPath $p)) {
                throw "$p is not owned by SYSTEM/Administrators or can be changed by other users. Nothing was read or changed; review that folder first."
            }
        }
    }
    $previous = $null
    if (Test-Path $statePath) {
        $previous = Get-Content $statePath -Raw | ConvertFrom-Json
    } elseif ((Get-Service sshd -ErrorAction SilentlyContinue) -or (Test-Path $config) -or
        ((Test-Path $root) -and (-not (Test-Path $ownerPath) -or
        (Get-Content $ownerPath -Raw | ConvertFrom-Json).Installer -ne 'ModernRenoOfficeSSH'))) {
        throw 'Existing SSH or setup files without our setup marker found. Nothing changed; review them first.'
    }
    if (-not (Test-Path $root)) { New-Item -ItemType Directory -Path $root | Out-Null }
    Protect-AdminFile $root -Directory
    if (-not (Test-Path $ownerPath)) { @{ Installer = 'ModernRenoOfficeSSH' } | ConvertTo-Json | Set-Content $ownerPath -Encoding UTF8 }
    $logs = Join-Path $root 'Logs'
    New-Item -ItemType Directory -Path $logs -Force | Out-Null
    $runId = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8)
    $logPath = Join-Path $logs "setup-$runId.log"
    $dismLog = Join-Path $logs "dism-$runId.log"
    $reportPath = Join-Path $logs "readiness-$runId.json"
    Start-Transcript -Path $logPath -NoClobber | Out-Null
    $transcribing = $true
    Write-Stage "Setup log: $logPath"
    Write-Host "Windows installation log (created if installation is needed): $dismLog"
    Write-Host 'Progress appears when Windows reports it. A quiet period alone does not mean failure.'
    if ($previous -and -not $WindowsUser) { $WindowsUser = $previous.User; Write-Host "Retrying saved Windows user: $WindowsUser" }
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
    $rdpWanted = [bool]$EnableRdp
    $rdpSkipped = $null
    if ($rdpWanted) {
        # Decide before writing the SSH config: Windows Home cannot host Remote Desktop, so allow no RDP forwarding there.
        $edition = Get-CimInstance Win32_OperatingSystem
        if ($edition.Caption -match 'Home' -or $edition.OperatingSystemSKU -in @(98,99,100,101)) {
            $rdpWanted = $false
            $rdpSkipped = "NOT enabled: $($edition.Caption) cannot host Remote Desktop. SSH still works; no RDP forwarding was allowed."
            Write-Host $rdpSkipped -ForegroundColor Yellow
        }
    }
    $expectedConfig = Get-OfficeConfig $WindowsUser $MacIP $rdpWanted
    if ($previous) {
        Assert-OfficeRetry $previous $WindowsUser $MacIP $PublicKey $keyFile $config @(
            (Get-OfficeConfig $WindowsUser $MacIP $false), (Get-OfficeConfig $WindowsUser $MacIP $true))
        $existingSvc = Get-CimInstance Win32_Service -Filter "Name='sshd'"
        $expectedExe = Join-Path $env:WINDIR 'System32\OpenSSH\sshd.exe'
        if ($existingSvc -and $existingSvc.PathName.Trim('"') -ine $expectedExe) {
            throw 'SSH service uses an unexpected executable or arguments; review it before retrying.'
        }
        if ($previous.Status -eq 'Restart required' -and
            (Get-CimInstance Win32_OperatingSystem).LastBootUpTime -lt [datetime]$previous.Started) {
            throw 'The previous installation requires a restart. No restart was performed; arrange it before retrying.'
        }
    }
    # Re-checking an earlier success is read-only only when its configuration already matches this request.
    $checkOnly = $previous -and $previous.Status -in @('Ready','Local checks passed') -and
        (Test-Path $config) -and ((Normalize-Text (Get-Content $config -Raw)) -ceq (Normalize-Text $expectedConfig))
    $state = [ordered]@{ User = $WindowsUser; MacIP = $MacIP; PublicKey = $PublicKey; Started = (Get-Date).ToString('o'); Status = 'Installing'; Log = $logPath; Report = $reportPath }
    if ($previous -and $previous.Rdp) { Assert-RdpState $previous.Rdp; $state['Rdp'] = $previous.Rdp }   # keep the ORIGINAL pre-change RDP state for revocation
    $report = [ordered]@{ Computer = $env:COMPUTERNAME; User = $WindowsUser; MacIP = $MacIP; Time = (Get-Date).ToString('o'); Status = 'In progress'; Checks = @(); MacConnection = 'Not tested'; Log = $logPath; DismLog = $dismLog }
    Save-Json $report $reportPath
    Write-Stage 'Checking installed Windows SSH feature'
    $capability = 'OpenSSH.Server~~~~0.0.1.0'
    $featureState = (Get-WindowsCapability -Online -Name $capability).State.ToString()
    Write-Stage "Feature state: $featureState"
    if (-not $previous -and $featureState -ne 'NotPresent') {
        throw 'An existing or pending SSH feature was found without our setup marker. Review it first.'
    }
    if ($featureState -eq 'Staged') {
        # Files are in Windows' component store but the feature is not installed. Install from them unless Windows wants a restart first.
        $pendingKeys = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\PackagesPending') | Where-Object { Test-Path $_ }
        if ($pendingKeys.Count) { throw 'Windows has the SSH feature staged AND a restart pending. Save work, restart this PC yourself, then run this again. No restart was performed and nothing was changed.' }
        Write-Stage 'SSH feature is staged (not installed) and no restart is pending; installing from the staged files'
    } elseif ($featureState -notin @('Installed','NotPresent')) {
        throw "Windows reports the SSH feature as '$featureState', so an earlier install did not finish (often it needs a restart). Run diagnose-office-ssh.ps1 to check for a pending restart; if one is pending, save work, restart this PC yourself, then run this again. No restart was performed and nothing was changed."
    }
    $sshDir = Join-Path $env:WINDIR 'System32\OpenSSH'
    if ($checkOnly) {
        Write-Stage 'Previous setup finished with the same settings; checking it without reinstalling or restarting SSH'
        if ($featureState -ne 'Installed') { throw 'Previously completed SSH feature is now missing; review the installation.' }
    } else {
        if ($featureState -ne 'Installed' -and (Get-Process -Name dism,dismhost -ErrorAction SilentlyContinue)) {
            throw 'A Windows servicing process is still running. Inspect its progress before retrying; it was not stopped.'
        }
        $mutating = $true
        Save-Json $state $statePath
        if ($featureState -ne 'Installed') {
            Write-Stage 'Installing SSH through Windows Update. Leave this window open.'
            $result = Add-WindowsCapability -Online -Name $capability -LogPath $dismLog
            Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
            if ($result.RestartNeeded) {
                $state.Status = 'Restart required'
                throw 'Windows requires a restart. No restart was performed; SSH has not been enabled.'
            }
            if ((Get-WindowsCapability -Online -Name $capability).State -ne 'Installed') { throw 'Windows did not report the feature as installed.' }
            Write-Stage 'Windows feature installation finished'
        } else { Write-Stage 'SSH feature already installed by the previous run; skipping download' }
        # Stop only our known incomplete setup before writing its configuration.
        Get-Service sshd -ErrorAction SilentlyContinue | Stop-Service
        Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
        Write-Stage 'Configuring key-only SSH and the single-Mac firewall rule'
        $PublicKey | Set-Content -LiteralPath $keyFile -Encoding Ascii
        Protect-AdminFile $keyFile
        New-Item -ItemType Directory -Path (Split-Path $config) -Force | Out-Null
        $expectedConfig | Set-Content -LiteralPath $config -Encoding Ascii
        Protect-AdminFile $config
        & "$sshDir\ssh-keygen.exe" -A
        if ($LASTEXITCODE -ne 0) { throw 'Host-key generation failed.' }
        # sshd runs as SYSTEM and refuses private host keys that others can read: keep them SYSTEM/Administrators only.
        Get-ChildItem (Join-Path $env:ProgramData 'ssh') -Filter 'ssh_host_*_key' | ForEach-Object { Protect-AdminFile $_.FullName }
        & "$sshDir\sshd.exe" -t -f $config
        if ($LASTEXITCODE -ne 0) { throw 'SSH configuration validation failed.' }
        Get-NetFirewallRule -Name 'ModernReno-Office-SSH' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        New-NetFirewallRule -Name 'ModernReno-Office-SSH' -DisplayName 'Modern Reno SSH - single Mac' `
            -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 `
            -RemoteAddress $MacIP -Profile Any | Out-Null
        Set-Service sshd -StartupType Automatic
        Start-Service sshd
        (Get-Service sshd).WaitForStatus('Running', [TimeSpan]::FromSeconds(15))
        $deadline = (Get-Date).AddSeconds(10)
        do {
            $servicePid = (Get-CimInstance Win32_Service -Filter "Name='sshd'").ProcessId
            $listening = @(Get-NetTCPConnection -State Listen -LocalPort 22 -ErrorAction SilentlyContinue | Where-Object OwningProcess -eq $servicePid)
            if ($listening.Count) { break }
            Start-Sleep -Milliseconds 250
        } while ((Get-Date) -lt $deadline)
    }
    Write-Stage 'Running local readiness checks'
    & "$sshDir\sshd.exe" -t -f $config
    if ($LASTEXITCODE -ne 0) { throw 'SSH configuration validation failed.' }
    if (-not (Test-Path $keyFile) -or (Get-Content $keyFile -Raw).Trim() -cne $PublicKey) { throw 'Authorized public key is missing or differs.' }
    if (-not (Test-Path $config) -or (Normalize-Text (Get-Content $config -Raw)) -cne (Normalize-Text $expectedConfig)) { throw 'SSH configuration differs from expected key-only restrictions.' }
    $checks = @(Get-OfficeReadiness $MacIP)
    $report.Checks = $checks
    foreach ($check in $checks) {
        $label = if ($check.Passed) { 'PASS' } else { 'FAIL' }
        Write-Host "$label - $($check.Check)"
    }
    if (@($checks | Where-Object { -not $_.Passed }).Count) { throw 'One or more local readiness checks failed. See the saved report.' }
    if (-not (Test-RuleEnforced @('ModernReno-Office-SSH'))) {
        $fwWarning = "Windows Firewall is NOT enforcing the single-Mac SSH rule (firewall in control: $(Get-FirewallOwners)). Port 22 may be reachable from the office network; SSH itself still only accepts $WindowsUser from $MacIP with your key."
        Write-Host "WARN - $fwWarning" -ForegroundColor Yellow
        $report['FirewallWarning'] = $fwWarning
    }
    $state.Status = 'Local checks passed'
    Save-Json $state $statePath

    # ---- Optional Remote Desktop, loopback only (reached through the SSH tunnel) ----
    $rdpSummary = if ($rdpSkipped) { $rdpSkipped } else { 'Not requested' }
    if ($rdpWanted) {
        try {
            Write-Stage 'Configuring Remote Desktop for tunnel-only use'
            $os = Get-CimInstance Win32_OperatingSystem
            if ($os.Caption -match 'Home' -or $os.OperatingSystemSKU -in @(98,99,100,101)) {
                throw "$($os.Caption) cannot host Remote Desktop. SSH still works; use another remote tool for this PC."
            }
            if (-not $state['Rdp']) {
                $ts = Get-CimInstance Win32_Service -Filter "Name='TermService'"
                $state['Rdp'] = [ordered]@{
                    DenyConnections = Get-RegInt $tsKey 'fDenyTSConnections'
                    Nla = Get-RegInt $rdpTcpKey 'UserAuthentication'
                    ServiceStartMode = "$($ts.StartMode)"
                    AllowRules = @(Get-RdpAllowRules | ForEach-Object Name)
                }
                Save-Json $state $statePath   # original state is on disk BEFORE anything is changed
            }
            # Close the LAN first: explicit Block rules (block beats allow; Windows does not filter loopback, so the tunnel is unaffected).
            foreach ($proto in 'TCP', 'UDP') {
                $ruleName = "ModernReno-Office-RDP-Block-$proto"
                Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
                New-NetFirewallRule -Name $ruleName -DisplayName "Modern Reno RDP - block network ($proto)" -Enabled True `
                    -Direction Inbound -Protocol $proto -Action Block -LocalPort 3389 -Profile Any | Out-Null
            }
            Start-Sleep -Seconds 2
            if (-not (Test-RuleEnforced @('ModernReno-Office-RDP-Block-TCP', 'ModernReno-Office-RDP-Block-UDP'))) {
                throw "Windows Firewall rules are not being enforced on this PC (firewall in control: $(Get-FirewallOwners)). Remote Desktop would be reachable from the office network, so it was not enabled."
            }
            @(Get-RdpAllowRules) | Disable-NetFirewallRule
            Set-ItemProperty -LiteralPath $tsKey -Name fDenyTSConnections -Value 0 -Type DWord
            Set-ItemProperty -LiteralPath $rdpTcpKey -Name UserAuthentication -Value 1 -Type DWord   # keep Network Level Authentication on
            Set-Service TermService -StartupType Automatic
            if ((Get-Service TermService).Status -ne 'Running') { Start-Service TermService }
            (Get-Service TermService).WaitForStatus('Running', [TimeSpan]::FromSeconds(20))
            $tsPid = (Get-CimInstance Win32_Service -Filter "Name='TermService'").ProcessId
            $deadline = (Get-Date).AddSeconds(10)
            do {
                $rdpListeners = @(Get-NetTCPConnection -State Listen -LocalPort 3389 -ErrorAction SilentlyContinue | Where-Object OwningProcess -eq $tsPid)
                if ($rdpListeners.Count) { break }
                Start-Sleep -Milliseconds 250
            } while ((Get-Date) -lt $deadline)
            $effective = @(& "$sshDir\sshd.exe" -T -f $config)
            $blocks = @(Get-NetFirewallRule -Name 'ModernReno-Office-RDP-Block-TCP', 'ModernReno-Office-RDP-Block-UDP' -PolicyStore ActiveStore -ErrorAction SilentlyContinue |
                Where-Object { $_.Enabled -eq 'True' -and $_.Direction -eq 'Inbound' -and $_.Action -eq 'Block' })
            $isAdmin = [bool](Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "*\$WindowsUser" })
            $inRdpUsers = [bool](Get-LocalGroupMember -SID 'S-1-5-32-555' -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "*\$WindowsUser" })
            $rdpChecks = @(
                [pscustomobject]@{ Check = 'Remote Desktop enabled and service running'; Passed = ((Get-RegInt $tsKey 'fDenyTSConnections') -eq 0 -and (Get-Service TermService).Status -eq 'Running') }
                [pscustomobject]@{ Check = 'Remote Desktop listening on port 3389'; Passed = ($rdpListeners.Count -gt 0) }
                [pscustomobject]@{ Check = 'Network Level Authentication required'; Passed = ((Get-RegInt $rdpTcpKey 'UserAuthentication') -eq 1) }
                [pscustomobject]@{ Check = 'Firewall blocks LAN Remote Desktop (TCP and UDP 3389)'; Passed = ($blocks.Count -eq 2) }
                [pscustomobject]@{ Check = 'SSH forwards only to 127.0.0.1:3389'; Passed = (($effective -contains 'allowtcpforwarding local') -and ($effective -contains 'permitopen 127.0.0.1:3389')) }
                [pscustomobject]@{ Check = "$WindowsUser may sign in over Remote Desktop (administrator or Remote Desktop Users)"; Passed = ($isAdmin -or $inRdpUsers) }
            )
            $report['RdpChecks'] = $rdpChecks
            foreach ($check in $rdpChecks) {
                $label = if ($check.Passed) { 'PASS' } else { 'FAIL' }
                Write-Host "$label - $($check.Check)"
            }
            # The first five are safety/function checks: any failure rolls Remote Desktop back. The last (sign-in right) is advice only.
            $fatal = @($rdpChecks[0..4] | Where-Object { -not $_.Passed })
            if ($fatal.Count) { throw "Remote Desktop checks failed: $(($fatal | ForEach-Object Check) -join '; ')" }
            $rdpSummary = if ($rdpChecks[5].Passed) { 'Local checks passed - tunnel and sign-in still need a Mac test' } else { 'Enabled, but this user is neither an administrator nor in Remote Desktop Users' }
            $state['RdpStatus'] = $rdpSummary
        } catch {
            $rdpFailure = $_.Exception.Message
            try {
                if ($state['Rdp']) { Restore-OfficeRdp $state['Rdp']; $rdpFailure += ' Remote Desktop was rolled back to its earlier state.' }
            } catch { $rdpFailure += " ROLLBACK FAILED ($($_.Exception.Message)); run disable-office-ssh.ps1 and review Remote Desktop." }
            $rdpSummary = "NOT enabled: $rdpFailure"
            $state['RdpStatus'] = $rdpSummary
            Write-Host "RDP $rdpSummary" -ForegroundColor Yellow
        }
        Save-Json $state $statePath
    }

    $addresses = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.AddressState -eq 'Preferred' -and $_.IPAddress -notmatch '^(127\.|169\.254\.)' } | Select-Object InterfaceAlias, IPAddress)
    $fingerprint = & "$sshDir\ssh-keygen.exe" -lf (Join-Path $env:ProgramData 'ssh\ssh_host_ed25519_key.pub')
    if ($LASTEXITCODE -ne 0) { throw 'Could not read the SSH host fingerprint.' }
    $report.Status = 'Local checks passed - Mac connection still required'
    $report['Addresses'] = $addresses
    $report['HostFingerprint'] = "$fingerprint"
    $report['Rdp'] = $rdpSummary
    Save-Json $report $reportPath
    Write-Host "`nLOCAL SSH CHECKS PASSED - test from the Mac next" -ForegroundColor Green
    Write-Host "Computer: $env:COMPUTERNAME | Windows user: $WindowsUser | Allowed Mac: $MacIP | Remote Desktop: $rdpSummary"
    $addresses | Format-Table | Out-Host
    Write-Host "Host fingerprint: $fingerprint"
    Write-Host "From Mac: ssh -o IdentitiesOnly=yes -i /path/to/private_key -l '$WindowsUser' <PC-IP>"
    if ($rdpWanted) {
        Write-Host "Remote Desktop from Mac: ssh -N -L 13389:127.0.0.1:3389 -i /path/to/private_key -l '$WindowsUser' <PC-IP>, then connect Windows App to 127.0.0.1:13389 with the Windows password."
        Write-Host 'A Remote Desktop sign-in locks or signs out whoever is using this PC. Use SSH for background work.'
    }
    Write-Host "Readiness report: $reportPath"
    Write-Host "Setup log: $logPath"
    Write-Host 'Local checks do not prove Wi-Fi reachability or a successful key login. Test both from the Mac.'
    Write-Host 'SSH does not export email. Keep the PC awake. Revoke access with disable-office-ssh.ps1.'
} catch {
    $failure = $_
    if ($transcribing) {
        Write-Stage 'Why it failed: recent SSH and Windows service evidence (read-only)'
        try { Write-SshDiagnostics $config } catch { Write-Host "Diagnostics incomplete: $($_.Exception.Message)" }
    }
    Write-Host "SETUP NOT READY: $($failure.Exception.Message)" -ForegroundColor Red
    if ($mutating) {
        Write-Host 'Attempting to disable this incomplete SSH setup; preserving logs for diagnosis.'
        Get-Service sshd -ErrorAction SilentlyContinue | Stop-Service -ErrorAction Continue
        Get-Service sshd -ErrorAction SilentlyContinue | Set-Service -StartupType Disabled -ErrorAction Continue
        Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP','ModernReno-Office-SSH' -ErrorAction SilentlyContinue | Disable-NetFirewallRule -ErrorAction Continue
        if ($state.Status -ne 'Restart required') { $state.Status = 'Failed' }
        try { Save-Json $state $statePath } catch { Write-Host "Could not save state: $($_.Exception.Message)" }
    }
    if ($report) {
        $report.Status = 'Not ready'
        $report['Error'] = $failure.Exception.Message
        try { Save-Json $report $reportPath } catch { Write-Host "Could not save report: $($_.Exception.Message)" }
        Write-Host "Readiness report: $reportPath"
    }
    if ($transcribing) { Write-Host "Setup log: $logPath"; Write-Host "Windows installation log (if created): $dismLog" }
    throw $failure
} finally {
    if ($transcribing) { Stop-Transcript -ErrorAction SilentlyContinue | Out-Null }
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}

#Requires -Version 5.1
#Requires -RunAsAdministrator
# Repair this repository's existing key-only office SSH setup after a Mac DHCP change.
[CmdletBinding()]
param([ValidatePattern('^[a-z0-9][a-z0-9._-]{0,31}$')][string]$WindowsUser)

$ErrorActionPreference = 'Stop'

function Get-ExistingOfficeUser([string]$Text) {
    $rules = [regex]::Matches($Text, '(?im)^[ \t]*AllowUsers[ \t]+([^\r\n]+)')
    if ($rules.Count -ne 1) { throw 'Expected exactly one office SSH user. Nothing changed.' }
    $value = $rules[0].Groups[1].Value.Trim()
    if ($value.StartsWith('"') -and $value.EndsWith('"')) { $value = $value.Substring(1, $value.Length - 2) }
    if ($value -cnotmatch '^([a-z0-9][a-z0-9._-]{0,31})@192\.168\.0\.(?:[0-9]{1,3}|\*)$') {
        throw 'Cannot identify the existing single-user office SSH rule. Nothing changed.'
    }
    $Matches[1]
}

function Get-RepairedOfficeConfig([string]$Text, [string]$User) {
    # Do not reinterpret conditional or multi-user configurations.
    if ($Text -match '(?im)^[ \t]*(Match|Include)[ \t]') {
        throw 'Conditional/included SSH configuration found. Nothing changed.'
    }
    foreach ($entry in @(@('PubkeyAuthentication', 'yes'), @('AuthenticationMethods', 'publickey'), @('PasswordAuthentication', 'no'))) {
        $lines = [regex]::Matches($Text, '(?im)^[ \t]*' + $entry[0] + '[ \t]+([^\r\n#]+)')
        if ($lines.Count -ne 1 -or $lines[0].Groups[1].Value.Trim() -ine $entry[1]) {
            throw "Expected key-only setting $($entry[0]) $($entry[1]). Nothing changed."
        }
    }
    $rules = [regex]::Matches($Text, '(?im)^[ \t]*AllowUsers[ \t]+([^\r\n]+)')
    $expected = '^"?' + [regex]::Escape($User) + '@192\.168\.0\.(?:[0-9]{1,3}|\*)"?$'
    if ($rules.Count -ne 1 -or $rules[0].Groups[1].Value.Trim() -notmatch $expected) {
        throw 'Expected one office-IP AllowUsers rule for the selected user. Nothing changed.'
    }
    $rule = $rules[0]
    $Text.Substring(0, $rule.Index) + ('AllowUsers "{0}@192.168.0.*"' -f $User) + $Text.Substring($rule.Index + $rule.Length)
}

$config = Join-Path $env:ProgramData 'ssh\sshd_config'
$sshd = Join-Path $env:WINDIR 'System32\OpenSSH\sshd.exe'
$ruleName = 'ModernReno-Office-SSH'
$subnet = '192.168.0.0/24'
if (-not (Test-Path -LiteralPath $sshd)) { throw 'OpenSSH Server is not installed.' }
foreach ($path in @((Split-Path -Parent $config), $config)) {
    if ((Get-Item -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Unexpected linked SSH configuration path. Nothing changed.'
    }
}
$original = [IO.File]::ReadAllText($config)
if (-not $PSBoundParameters.ContainsKey('WindowsUser')) { $WindowsUser = Get-ExistingOfficeUser $original }
$updated = Get-RepairedOfficeConfig $original $WindowsUser
Write-Host "Repairing office SSH for existing user '$WindowsUser' on $env:COMPUTERNAME..."
$firewall = @(Get-NetFirewallRule -Name $ruleName -PolicyStore PersistentStore)
if ($firewall.Count -ne 1 -or $firewall[0].Direction -ne 'Inbound' -or $firewall[0].Action -ne 'Allow') {
    throw 'Expected the existing ModernReno-Office-SSH inbound allow rule. Nothing changed.'
}
$ports = @($firewall[0] | Get-NetFirewallPortFilter)
if ($ports.Count -ne 1 -or "$($ports[0].LocalPort)" -ne '22' -or "$($ports[0].Protocol)" -notin @('TCP', '6')) {
    throw 'Office firewall rule is not restricted to TCP 22. Nothing changed.'
}
$addresses = @($firewall[0] | Get-NetFirewallAddressFilter)
if ($addresses.Count -ne 1) { throw 'Unexpected firewall address filters. Nothing changed.' }
$oldAddresses = @($addresses[0].RemoteAddress)
$wasRunning = (Get-Service sshd).Status -eq 'Running'
$stamp = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$backup = "$config.before-office-subnet-$stamp"
$candidate = "$config.candidate-$stamp"
$changed = $false
try {
    # Sidecars stay in the existing administrator-controlled SSH directory.
    Copy-Item -LiteralPath $config -Destination $candidate
    [IO.File]::WriteAllText($candidate, $updated, [Text.UTF8Encoding]::new($false))
    & $sshd -t -f $candidate
    if ($LASTEXITCODE -ne 0) { throw 'Candidate SSH configuration failed validation. Nothing changed.' }
    Copy-Item -LiteralPath $config -Destination $backup
    $oldAddresses | ConvertTo-Json | Set-Content -LiteralPath "$backup.firewall.json" -Encoding UTF8
    $changed = $true
    [IO.File]::WriteAllText($config, $updated, [Text.UTF8Encoding]::new($false))
    $addresses[0] | Set-NetFirewallAddressFilter -RemoteAddress $subnet
    Restart-Service sshd
    if ((Get-Service sshd).Status -ne 'Running') { throw 'SSH did not start.' }
    $actual = @(Get-NetFirewallRule -Name $ruleName -PolicyStore PersistentStore | Get-NetFirewallAddressFilter | ForEach-Object RemoteAddress)
    if ($actual.Count -ne 1 -or $actual[0] -notin @($subnet, '192.168.0.0/255.255.255.0')) {
        throw 'Firewall scope verification failed.'
    }
    Write-Host 'DONE - office-subnet SSH configured; existing key-only authentication preserved.' -ForegroundColor Green
    Write-Host "Configuration backup: $backup"
    Write-Host ("Mac destination: {0}.local (keeps working when the PC's IP changes if local name discovery is available)." -f $env:COMPUTERNAME)
    Write-Host 'Now test SSH from the Mac. This local check does not prove end-to-end access.'
    Write-Host 'Outlook, Windows sign-in, keys and tunnel destinations were not changed.'
} catch {
    $failure = $_
    if ($changed) {
        try {
            Copy-Item -LiteralPath $backup -Destination $config -Force
            Get-NetFirewallRule -Name $ruleName -PolicyStore PersistentStore | Get-NetFirewallAddressFilter |
                Set-NetFirewallAddressFilter -RemoteAddress $oldAddresses
            if ($wasRunning) { Restart-Service sshd } else { Stop-Service sshd }
            Write-Warning 'Repair failed; previous SSH configuration and firewall scope restored.'
        } catch {
            Write-Warning "Rollback needs attention. Original configuration is at $backup. $($_.Exception.Message)"
        }
    }
    throw $failure
} finally {
    if (Test-Path -LiteralPath $candidate) { Remove-Item -LiteralPath $candidate }
}

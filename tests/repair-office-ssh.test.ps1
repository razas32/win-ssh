$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
function Read-Function([string]$Path, [string]$Name) {
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
    $node = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true)
    if (-not $node) { throw "Missing function $Name" }
    $node.Extent.Text
}
Invoke-Expression (Read-Function (Join-Path $repo 'repair-office-ssh.ps1') 'Get-RepairedOfficeConfig')
Invoke-Expression (Read-Function (Join-Path $repo 'repair-office-ssh.ps1') 'Get-ExistingOfficeUser')
Invoke-Expression (Read-Function (Join-Path $repo 'enable-office-ssh.ps1') 'Get-OfficeConfig')
$base = Get-OfficeConfig 'sadiy' '192.168.0.36' $true
$base = $base.Replace('PermitOpen 127.0.0.1:3389', 'PermitOpen 127.0.0.1:3389 127.0.0.1:38473')
foreach ($user in @('sadiy', 'mareb')) {
    $config = $base.Replace('sadiy@', "$user@")
    if ((Get-ExistingOfficeUser $config) -cne $user) { throw 'Wrong detected office user' }
    $fixed = Get-RepairedOfficeConfig $config (Get-ExistingOfficeUser $config)
    if ($fixed -cne $config.Replace('@192.168.0.36', '@192.168.0.*')) { throw 'Auto-detection changed unrelated settings' }
    if ((Get-ExistingOfficeUser $fixed) -cne $user) { throw 'Cannot detect an already-repaired user' }
}
foreach ($rule in @('mareb@192.168.0.36 anotheruser', '*@192.168.0.36', 'mareb@10.0.0.36', '"mareb@192.168.0.36', 'mareb@192.168.0.36"')) {
    $badConfig = "AllowUsers $rule"
    $didReject = $false
    try { Get-ExistingOfficeUser $badConfig | Out-Null } catch { $didReject = $true }
    if (-not $didReject) { throw "Unsafe auto-detection accepted: $rule" }
}
foreach ($text in @($base, $base.Replace("`n", "`r`n"))) {
    $fixed = Get-RepairedOfficeConfig $text 'sadiy'
    if ($fixed -cne $text.Replace('sadiy@192.168.0.36', 'sadiy@192.168.0.*')) { throw 'Changed something beyond the AllowUsers host restriction' }
    if ((Get-RepairedOfficeConfig $fixed 'sadiy') -cne $fixed) { throw 'Repair is not idempotent' }
}
$rejected = 0
foreach ($bad in @(
    $base.Replace('PasswordAuthentication no', 'PasswordAuthentication yes'),
    $base.Replace('AuthenticationMethods publickey', 'AuthenticationMethods any'),
    $base.Replace('sadiy@', 'otheruser@'),
    $base.Replace('192.168.0.36', '10.0.0.36'),
    ($base + "`nAllowUsers anotheruser"),
    ($base + "`nMatch User sadiy"),
    ($base + "`nInclude extra.conf")
)) {
    try { Get-RepairedOfficeConfig $bad 'sadiy' | Out-Null } catch { $rejected++; continue }
    throw 'Unexpected configuration was accepted'
}
Write-Host "PASS: LF/CRLF preservation, tunnel/key settings preserved, idempotency, $rejected unsafe/unexpected configurations rejected."

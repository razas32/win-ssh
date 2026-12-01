# Office PC setup — copy this command

For Ali's current office setup. Open **Windows PowerShell as administrator**,
then copy and paste the entire block below. Do not run this a second time while
an installation is already running.

```powershell
$url = 'https://raw.githubusercontent.com/razas32/win-ssh/a61a73147e58051a64311e1a15a2dcb38dc39f38/enable-office-ssh.ps1'
Invoke-WebRequest $url -OutFile "$env:TEMP\enable-office-ssh.ps1" -UseBasicParsing
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\enable-office-ssh.ps1" -MacIP '192.168.0.36' -PublicKey 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPCRivbQ54fjrWJuI81+yiHzF1zz0RPJJxKxuOawNXT5'
```

When prompted, enter that employee's **local Windows username**, not their email.
For example, if their normal Windows terminal shows `OFFICE-PC\marilyn` when
running `whoami`, enter `marilyn`. If elevation used a different administrator
account, use the employee's account rather than that administrator's name.

This command contains a **public** SSH key. The matching private key stays on
Ali's Mac. It allows SSH only from the Mac's current office IP, `192.168.0.36`.
If the Mac changes networks or IP addresses, verify and update that value before
using this command on another PC.

Windows may take several minutes to install the SSH feature. Progress appears
when Windows reports it. Leave the PowerShell window open until it finishes.
The script does not request a reboot or logout, or change email settings.

When it finishes, note the Windows username, PC IP address, and host fingerprint
shown. Test the connection from the Mac before leaving the PC. This sets up
terminal/file-transfer access; email exports are a separate step.

See [the README](README.md#office-pc-ssh-only) for requirements and how to revoke
access.

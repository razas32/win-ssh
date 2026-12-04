# Office PC setup — copy these commands

For Ali's current office setup. Open **Windows PowerShell as administrator** on the
employee PC, then copy and paste the entire block. Never run setup a second time
while one is already running. The setup and diagnostic commands are pinned to revision `968741e`; the repair
command below has its own pinned revision. Their contents cannot change underneath you.

## Existing Marilyn or Sadiya setup: repair access after Wi-Fi addresses change

Run this in **Windows PowerShell as administrator** on the employee's PC:

```powershell
$url = 'https://raw.githubusercontent.com/razas32/win-ssh/b2502ec5dd24281e59a92eba7015f6c7492066e6/repair-office-ssh.ps1'
Invoke-WebRequest $url -OutFile "$env:TEMP\repair-office-ssh.ps1" -UseBasicParsing
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\repair-office-ssh.ps1"
```

This repairs an existing setup; it does not reinstall OpenSSH. It changes the
single-user SSH source restriction and the existing `ModernReno-Office-SSH`
firewall address filter to the office subnet `192.168.0.0/24`. Devices on that
subnet still need an already-authorized private key: password login remains off.
The script requires the expected key-only configuration, preserves all other
settings (including the RDP and email-viewer tunnel destinations), validates the
candidate, backs up the original config and firewall scope, and restores them if
a change fails. It restarts SSH only, without signing anyone out or touching Outlook.

The existing allowed Windows username is detected from the SSH configuration
(`mareb` on Marilyn's PC, `sadiy` on Sadiya's). It does not use whichever account
opened the administrator window. You can explicitly require an expected username
with `-WindowsUser 'its_local_username'`. Unexpected/conditional configs
are rejected. **Do not rerun the old setup command after this repair:** its retry
check intentionally refuses a modified configuration. The original installer
state is retained; this repair does not pretend it is still restricted to one IP.

`DONE` means local configuration checks passed, not that the Mac connection has
been tested. Run the Mac SSH test below next. A third-party firewall may need its
own configuration. Reserve each PC's address in the router to keep the destination
stable as well; this script does not configure the router or off-site access.

For Marilyn, use `MRPPC.local` as the Mac destination instead of a numeric address;
local name discovery resolved it successfully after her PC moved from `.27` to
`.38`. Her verified SSH host fingerprint is
`SHA256:o1ewkkJj3EOZTODZJqn9jJjKL5BN9Y4FyRj1/5qQke8`.
Local name discovery must be available on the office Wi-Fi; a router reservation
is an alternative if that network blocks it. After the repair, test from the Mac:

```sh
ssh -o IdentitiesOnly=yes -i ~/.ssh/pc1060_ed25519 mareb@MRPPC.local hostname
```

## Any PC where setup stops or fails: find out why (changes nothing)

Use this when the setup command stops with an error, for example *Failed to start service
'OpenSSH SSH Server (sshd)'* (Sadiya's PC, earlier) or *Windows reports the SSH feature as
'Staged'* (Marilyn's PC). It only reads logs, permissions, service state and whether Windows
has a restart pending, then prints them (also saved to `%TEMP%\office-ssh-diagnose.txt`).
Take a photo of the top of the screen, especially *SSH feature* and *pending restart /
servicing evidence*, plus *Service Control Manager events* and *OpenSSH/Operational* if shown.

```powershell
$url = 'https://raw.githubusercontent.com/razas32/win-ssh/968741e260a84f93d06e52fedb2b52b60caf4c12/diagnose-office-ssh.ps1'
Invoke-WebRequest $url -OutFile "$env:TEMP\diagnose-office-ssh.ps1" -UseBasicParsing
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\diagnose-office-ssh.ps1"
```

## Set up (or retry) SSH + Remote Desktop

```powershell
$url = 'https://raw.githubusercontent.com/razas32/win-ssh/968741e260a84f93d06e52fedb2b52b60caf4c12/enable-office-ssh.ps1'
Invoke-WebRequest $url -OutFile "$env:TEMP\enable-office-ssh.ps1" -UseBasicParsing
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\enable-office-ssh.ps1" -EnableRdp -MacIP '192.168.0.36' -PublicKey 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPCRivbQ54fjrWJuI81+yiHzF1zz0RPJJxKxuOawNXT5'
```

Leave `-EnableRdp` off the command for SSH only. When prompted, enter the employee's
**local Windows username**, not their email (e.g. if `whoami` shows `OFFICE-PC\marilyn`,
enter `marilyn`). **On a retry it reuses the saved username and asks nothing.** It
retries only this script's own earlier setup and refuses to touch any other SSH
configuration.

This is a public key; the private key stays on the Mac. Access is allowed only from
the Mac's current office IP, `192.168.0.36` (re-check with `ipconfig getifaddr en0`
before using this on another day or network).

### What it does and leaves alone

- Installs Windows' built-in OpenSSH Server, key-only login for exactly one user from
  exactly one IP. The Windows Firewall rule allows only that IP on port 22, **if Windows
  Firewall is the firewall in charge**. Some PCs run Norton 360 or similar, which takes over and
  leaves Windows' rules inactive. The script warns when that happens; SSH itself still accepts
  only that user from that IP with your key.
- With `-EnableRdp`: turns Remote Desktop on **keeping Network Level Authentication**,
  adds firewall Block rules for TCP/UDP 3389 (before enabling it) and turns off any rule
  that allows it. **It refuses to enable Remote Desktop unless Windows is really enforcing
  those rules** (it will not on a PC where Norton controls the firewall). It lets that SSH
  login forward **only** to the PC's own `127.0.0.1:3389`. This mirrors the 4070
  (RDP through an SSH tunnel), without Tailscale or Google. Windows Home cannot host
  Remote Desktop; the script says so and still sets up SSH.
- Refuses to read its saved setup if anyone other than SYSTEM/Administrators could have
  created or edited it, and rolls Remote Desktop back to its original settings if any of
  its safety checks fail.
- Does not reboot, sign anyone out, reset passwords, change power settings, or touch email.
- Saves a log, a Windows install log and a readiness report in
  `C:\ProgramData\ModernRenoSSH\Logs`. If it fails it prints the reason (service
  events, exit codes, file permissions) and turns the new SSH access back off.

### If it stops with "Windows reports ... Staged" (or InstallPending)

*Staged* means Windows has the SSH files but did not finish installing. The setup script now
installs from those files when no restart is pending, and says so. If it stops saying a
restart IS pending: save work, restart the PC yourself (with the employee's OK), and run the
setup command again. Run the diagnose command above any time to see the feature state and
restart evidence. Nothing is restarted for you.

### Reading the result

`LOCAL SSH CHECKS PASSED` means the PC's own settings look right. It does **not**
prove the Wi-Fi path or your key works. Before leaving the PC, test from the Mac:

```sh
ssh -o IdentitiesOnly=yes -i ~/.ssh/pc1060_ed25519 -l 'WINDOWS_USERNAME' PC_IP
```

For Remote Desktop, from the Mac (keep this running, then open Windows App to
`127.0.0.1:13389` and sign in with the employee's Windows password):

```sh
ssh -N -L 13389:127.0.0.1:3389 -o IdentitiesOnly=yes -i ~/.ssh/pc1060_ed25519 -l 'WINDOWS_USERNAME' PC_IP
```

Prove the office network cannot reach Remote Desktop directly. This must fail or time out. (On Marilyn's PC it caught Norton overriding the rules, so always run it):

```sh
nc -zv -w 4 PC_IP 3389
```

Remote Desktop needs that Windows account's real password (a PIN does not work, and
nothing here resets it). Signing in over Remote Desktop **locks or signs out whoever is
sitting at the PC**; for work while employees keep working, use SSH.

### Undo

`disable-office-ssh.ps1` (run as administrator) turns SSH off and puts Remote Desktop
back exactly as it was. It is access revocation, not a full uninstall.

See [the README](README.md#office-pc-ssh-only) for requirements.

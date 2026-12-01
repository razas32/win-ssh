# win-ssh

One command to set up a Windows PC for **remote access and Wake-on-LAN** — including waking it from a full shutdown so it acts like a remote power button.

The script installs **OpenSSH Server** + **Tailscale**, enables **Wake-on-LAN** on the wired adapter, and disables **Fast Startup** (which otherwise blocks wake from a full shutdown).

## Use

Run in **PowerShell as Administrator**:

```powershell
irm https://raw.githubusercontent.com/razas32/win-ssh/main/enable-ssh.ps1 | iex
```

When it finishes:

1. Open the **Tailscale sign-in link** it prints and approve the machine on your account.
2. It prints the machine's **Wake MAC address** — note it for waking the PC later (e.g. from the ASUS Router app).

## Wake-from-full-shutdown also needs BIOS settings

Software can't change these — set them once in the BIOS/UEFI:

- **Wake on LAN** / **Power On By PCI-E** / **Resume By PCI-E Device** → **Enabled**
- **ErP / EuP Ready** → **Disabled** (if Enabled, it cuts standby power to the network card and WoL won't work)

Keep the PC on **Ethernet** and **plugged into power** for reliable wake-on-LAN.

## Office PC: SSH only

`enable-office-ssh.ps1` is a smaller alternative for an employee PC on the same
LAN as your Mac. Requires administrator PowerShell, Windows 10/11, Windows
Update access, and an existing local Windows account. Entra-only accounts need
a different setup. The original Wake-on-LAN script is unchanged.

Download the script, then run from **Windows PowerShell as Administrator**:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\enable-office-ssh.ps1
```

It asks for the local Windows username, your Mac's office IPv4 address, and its
Ed25519 **public** key. On the Mac, use `ipconfig getifaddr en0` for Wi-Fi on most
Macs (confirm the interface), and read the chosen `.pub` file. Keep the matching
private key on your Mac. In a normal, unelevated terminal on the employee PC,
`whoami` shows the employee's account; don't accidentally select a different
administrator account used only for elevation.

The script installs Microsoft's Windows OpenSSH optional feature, enables
key-only access for exactly that account and source IP, and prints PC addresses
and a host-key fingerprint to compare on first connection. It refuses an
existing SSH installation it did not create, but can retry its own earlier
setup (same user, Mac IP and key) after a failure. It writes a log, a Windows
install log and a PASS/FAIL readiness report to
`C:\ProgramData\ModernRenoSSH\Logs`. The key grants the selected
account's Windows permissions, including administrator rights if that account is
an administrator. No new Windows account is created or password changed.

Connect from your Mac using the printed username and PC IP:

```sh
ssh -o IdentitiesOnly=yes -i ~/.ssh/YOUR_KEY -l 'WINDOWS_USERNAME' PC_IP
```

The installer can take several minutes while Windows downloads the feature.
Add `-EnableRdp` to also enable Windows Remote Desktop for tunnel-only use: NLA
stays on, rules exposing RDP to the LAN are disabled (the original state is saved
in `setup.json`), and the SSH key may forward only to `127.0.0.1:3389`. From the Mac,
`ssh -N -L 13389:127.0.0.1:3389 ...` then connect to `127.0.0.1:13389`. It needs
Windows Pro or better and the account's real password, and it locks the
employee's console session; use SSH alone for background work.
`diagnose-office-ssh.ps1` is a read-only report for a failed service start.
Copy-paste commands pinned to a reviewed revision are in `OFFICE-QUICKSTART.md`.

It does not install Tailscale, change power settings/adapters, reboot, log out
the employee, or change mail settings. The firewall uses all Windows network
profiles but allows only the supplied IP; SSH also checks that IP. No router
port forwarding is needed. Existing broader firewall rules do not bypass the
SSH username/source-IP and key checks. Wi-Fi client isolation can still block
connections. Keep the PC awake; if your Mac IP changes, access stops until the
configuration and firewall rule are deliberately updated.

SSH provides a terminal and file transfer, **not control of the employee's open
Outlook/browser session**. Export mail with the appropriate email application;
copy completed, closed exports, not live PST/OST files. A copied OST is not a
complete mailbox backup. Test connectivity before leaving the employee PC.

To revoke access, run `disable-office-ssh.ps1` as administrator. It stops and
disables SSH and its installation firewall rules, leaving the installed feature,
configuration and key files for review, and restores Remote Desktop to its saved
earlier state. Setup failure also attempts to disable SSH; a Windows Update failure
may need administrator repair. This is access revocation, not full uninstallation.

Implementation references: [Windows OpenSSH installation](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_install_firstuse),
[server configuration](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh-server-configuration),
[key management](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_keymanagement).

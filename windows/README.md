# VM Deck for Windows

**[Download for Windows](https://github.com/vneculcea/vm-deck/releases/latest/download/VM-Deck-Windows.msi)**

## Get started

1. Open the file you downloaded. Windows asks for admin rights, because it installs for everyone on the PC.
2. Open **VM Deck** from the Start menu.
3. For Azure VMs, click **Accounts... > Sign in**. If the Azure CLI is missing, the app offers to install it.
4. Double-click a VM to connect.

## Connect

- **Azure VMs:** the app finds a way in by itself (Azure Bastion, public address or private address). If a VM is off, it offers to start it.
- **Linux VMs:** SSH with a password, a key file or Entra ID.
- **Other computers:** add them by address, for Remote Desktop, SSH or VNC.
- **Saved passwords** are encrypted, and only you can read them on this PC. Right-click a VM to forget its password.

**Stop** on an Azure VM also stops its compute billing.

## Sessions

- Tick **Open side by side** to put up to 8 sessions in one tab.
- **More... > Open in its own window** moves a session out of its tab. Close the window to put it back.
- **More...** also has **Send Ctrl+Alt+Del** and **Type clipboard**.
- **Full screen:** press Ctrl+Alt+Break to leave it.
- **Overview** shows a small picture of every open session.

| Key in the VM list | What it does |
|---|---|
| Enter | Connect |
| F5 | Refresh |
| Ctrl+N | New VM on this PC |
| Ctrl+Shift+N | Add a computer |

## VMs on this PC

**New VM...** creates a Windows 11 or Linux VM from an installer image (ISO).

- You need Windows Pro, Enterprise or Education. If Hyper-V is off, the app offers to turn it on. That needs admin rights and a restart.
- For Windows, choose **Pro** in setup, so the VM can use Remote Desktop.
- VMs keep running when you close the app.
- Deleting a VM moves its files to the Recycle Bin.

## Azure access

- To see VMs you need the *Reader* role. To start and stop them you need *Virtual Machine Contributor* or similar.
- For Entra ID sign-in, the VM must be Entra-joined, and you need *Virtual Machine User Login* or *Virtual Machine Administrator Login*.
- Azure Bastion must be Standard or higher, with native client support on. Entra ID sign-in through Bastion opens in a separate window.

## Good to know

- Settings are in `%LOCALAPPDATA%\VMDeck`.
- The app checks for updates when it starts. To check yourself, use **About > Check for updates**.

<details>
<summary>For developers</summary>

`VMDeck.ps1` is the app and `VMDeck.wxs` is the installer. GitHub builds the installer for every pull request and every push to `main`.

To release a version, update `release-notes.md`, then push a tag such as `v2.0.0`. Mac releases use tags such as `mac-v2.0.0` and must not be marked as latest, because the Windows download link and updater use the latest release.

To build it yourself on Linux, from the top folder: `wixl -a x64 -o VM-Deck-Windows.msi windows/VMDeck.wxs`

To get updates from somewhere else, set `UpdateFeedUrl` in `prefs.json` to a JSON file with `version`, `msi`, `sha256` and optional `notes` and `page`.

</details>
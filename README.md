# Azure VM Deck

A Windows desktop app that lists the Azure virtual machines you can access, lets you start, stop (deallocate) and restart them, and opens Remote Desktop sessions in tabs inside the app. It also creates and runs Windows 11 and Linux VMs on the PC itself.

> **On a Mac?** [VM Deck for Mac](mac/README.md) does the same on Apple silicon Macs. The rest of this page is about the Windows app.

Each person signs in with their own Azure account, so they see the VMs they have access to, as in the Azure portal.

## Features

- **All your VMs in one list.** Every subscription and directory your Azure account can access, and several accounts signed in at once if you need them.
- **Power controls.** Start, Stop (deallocate, which ends compute billing) and Restart, for one VM or several selected VMs. Connecting to a stopped VM offers to start it, then connects automatically once it's ready.
- **Finds the way in for you.** When you connect, the app tests Azure Bastion, the public IP and the private IP. If more than one works, it asks which to use, with a *Remember my choice* option.
- **Azure Bastion.** Reaches VMs without a public IP through a Bastion in the VM's network or a peered network (Standard SKU or higher, with native client support turned on). Local and domain sign-ins open in a tab. Entra ID sign-in over Bastion opens in a separate window, because Microsoft requires that.
- **Remote Desktop in tabs.** Sessions open inside the app at full resolution, using Windows' built-in Remote Desktop control. Tick *Open side by side* to put up to 8 sessions in one tab, and use *Focus* to enlarge one. Right-click a session tab to merge tabs together or split them apart, without reconnecting.
- **Full screen and Overview.** *Full screen* puts a session on the whole monitor, and Ctrl+Alt+Break or the bar at the top brings it back. The *Overview* tab shows a thumbnail of every open session; click one to jump to it.
- **Own window.** *More... > Open in its own window* moves a live session out of its tab without reconnecting. Close the window to put it back.
- **Update notice.** At startup, and from *About → Check for updates*, the app looks for a newer release. *Install now* downloads the MSI, checks it against the release's checksum, installs it and reopens the app. To use a different source, set `UpdateFeedUrl` in `prefs.json` to a JSON file with `version`, `msi`, `sha256` and optional `notes` and `page` fields.
- **Clipboard.** Copy and paste between your PC and the VM. *More... → Type clipboard* types the clipboard text as keystrokes, for sign-in screens and other places that block pasting. *Send Ctrl+Alt+Del* is in the same menu.
- **Other computers.** Add machines outside Azure by hand: Remote Desktop (opens in a tab), SSH, or VNC for Mac Screen Sharing (opens in RealVNC Viewer, which the app offers to install). For a computer at home, use Tailscale and its 100.x.x.x address.
- **Linux VMs.** SSH with a password, an SSH key file or Entra ID, directly or through Azure Bastion. The app asks for the username and method the first time and can remember them. Linux VMs running xrdp can use Remote Desktop in a tab.
- **Sign-in method for each VM.** Local account, Microsoft Entra ID, domain account, ask every time, or SSH for Linux VMs.
- **Favorites and search.** Star the VMs you use most and filter the list.
- **Saved passwords (optional).** Encrypted with Windows DPAPI, so only the same Windows user on the same PC can read them. Right-click a VM to forget its password.
- **Shortcuts in the VM list.** Enter connects, F5 or Ctrl+R refreshes, Ctrl+N makes a new VM on this PC, Ctrl+Shift+N adds a computer.

## VMs on this PC

**New VM...** creates a Windows 11 or Linux VM from an installer image (ISO) and shows its screen in a tab from the first boot. The VMs run on Hyper-V, with Secure Boot and, for Windows 11, a virtual TPM.

- You need Windows Pro, Enterprise or Education. If Hyper-V is off, or your account isn't in the *Hyper-V Administrators* group, the app offers to set that up. This needs admin rights once, and a restart or sign-out. Members of that group have full control of every Hyper-V VM on the PC.
- For Windows, choose **Pro** in setup. Remote Desktop is turned on during installation, so the VM later opens as a Remote Desktop tab that resizes and shares the clipboard. Windows Home stays on the VM's own screen.
- **Stop** shuts the VM down, **Restart** is an immediate reset, and *Force off* in the right-click menu is like pulling the plug.
- VMs keep running if you close the app. Deleting a VM moves its files to the Recycle Bin.
- The app only lists VMs it created, not your other Hyper-V VMs.

## Install

1. Download the latest `AzureVmDeck-<version>.msi` from [Releases](../../releases).
   No admin rights? Download `AzureVmDeckUser-<version>.msi` instead: it installs just for you. Use one or the other, not both.
2. Run it. `AzureVmDeck` asks for admin rights, because it installs for all users of the PC.
3. Open **Azure VM Deck** from the Start menu or the desktop, then click **Accounts... → Sign in**.

The app needs the [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli-windows). If it's missing, the app offers to install it.

> The MSI isn't code-signed yet, so Windows SmartScreen may warn you when you open it. Choose **More info → Run anyway**, or deploy it through Intune.

## Requirements

- Windows 10 or 11, 64-bit, with Windows PowerShell 5.1 (built in)
- Azure CLI, for Azure VMs
- For VMs on this PC: Windows Pro, Enterprise or Education with Hyper-V
- An Azure role that allows reading VMs (Reader) and, for power controls, starting and stopping them (Virtual Machine Contributor or similar)
- For Entra ID sign-in to VMs: the VM must be Entra-joined, and you need the *Virtual Machine Administrator Login* or *Virtual Machine User Login* role

## Where it keeps data

Everything is per user, in `%LOCALAPPDATA%\AzureVmDeck`:

| File | Contents |
|---|---|
| `settings.json` | The sign-in method chosen for each VM |
| `favorites.json` | Favorite VMs |
| `computers.json` | Other computers you've added (no passwords) |
| `vms.json`, `vms\` | VMs on this PC and their disks |
| `prefs.json` | App preferences, such as dismissed notices |
| `tunnel-*.log`, `bastion-rdp-*.log` | Azure Bastion connection logs |
| `credentials.json` | Saved passwords, encrypted with DPAPI (only if you tick *Remember password*) |
| `error.log` | Errors, if any |

Azure sign-in itself is handled by the Azure CLI.

## Build

The MSI is built automatically by GitHub Actions ([`.github/workflows/build-msi.yml`](.github/workflows/build-msi.yml)) using `wixl` from msitools.

- Every push to `main` builds the MSI and attaches it to the run under **Artifacts**.
- Pushing a tag such as `v1.2.0` builds that version and publishes it as a GitHub Release.

```bash
git tag v1.2.0
git push origin v1.2.0
```

Mac releases use tags such as `mac-v2.0.0` and must not be marked as the latest release: the Windows app looks for its MSI in the latest one. The Mac app is built by hand; see [`mac/README.md`](mac/README.md).

To build it yourself on Linux:

```bash
sudo apt-get install -y wixl
wixl -a x64 -o AzureVmDeck.msi installer/AzureVmDeck.wxs
wixl -a x64 -o AzureVmDeckUser.msi installer/AzureVmDeckUser.wxs
```

## Project layout

```
src/AzureVmDeck.ps1          The app (PowerShell + WinForms; runs az in the background)
installer/AzureVmDeck.wxs    MSI for all users of the PC (x64, Start menu + desktop shortcuts)
installer/AzureVmDeckUser.wxs  MSI for one user, without admin rights
installer/AzureVmDeck.ico    App icon
mac/                         VM Deck for Mac (Swift, FreeRDP and QEMU), with its own README and build scripts
```

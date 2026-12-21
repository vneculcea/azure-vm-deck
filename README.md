# Azure VM Deck

A Windows desktop app that lists the Azure virtual machines you can access, lets you start, stop (deallocate) and restart them, and opens Remote Desktop sessions in tabs inside the app.

Each person signs in with their own Azure account, so they see the VMs they have access to, as in the Azure portal.

## Features

- **All your VMs in one list.** Every subscription and directory your Azure account can access, and several accounts signed in at once if you need them.
- **Power controls.** Start, Stop (deallocate, which ends compute billing) and Restart, for one VM or several selected VMs.
- **Remote Desktop in tabs.** Sessions open inside the app at full resolution, using Windows' built-in Remote Desktop control. You can also open any session in a separate window.
- **Sign-in method for each VM.** Local account, Microsoft Entra ID, domain account, ask every time, or SSH for Linux VMs.
- **Favorites and search.** Star the VMs you use most and filter the list.
- **Saved passwords (optional).** Encrypted with Windows DPAPI, so only the same Windows user on the same PC can read them.

## Install

1. Download the latest `AzureVmDeck-<version>.msi` from [Releases](../../releases).
2. Run it. Admin rights are needed, because it installs for all users of the PC.
3. Open **Azure VM Deck** from the Start menu or the desktop, then click **Accounts... → Sign in**.

The app needs the [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli-windows). If it's missing, the app offers to install it.

> The MSI isn't code-signed yet, so Windows SmartScreen may warn you when you open it. Choose **More info → Run anyway**, or deploy it through Intune.

## Requirements

- Windows 10 or 11, 64-bit, with Windows PowerShell 5.1 (built in)
- Azure CLI
- An Azure role that allows reading VMs (Reader) and, for power controls, starting and stopping them (Virtual Machine Contributor or similar)
- For Entra ID sign-in to VMs: the VM must be Entra-joined, and you need the *Virtual Machine Administrator Login* or *Virtual Machine User Login* role

## Where it keeps data

Everything is per user, in `%LOCALAPPDATA%\AzureVmDeck`:

| File | Contents |
|---|---|
| `settings.json` | The sign-in method chosen for each VM |
| `favorites.json` | Favorite VMs |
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

To build it yourself on Linux:

```bash
sudo apt-get install -y wixl
wixl -a x64 -o AzureVmDeck.msi installer/AzureVmDeck.wxs
```

## Project layout

```
src/AzureVmDeck.ps1          The app (PowerShell + WinForms; runs az in the background)
installer/AzureVmDeck.wxs    MSI definition (per-machine, x64, Start menu + desktop shortcuts)
installer/AzureVmDeck.ico    App icon
```

# VM Deck for Mac

**[Download for Mac](https://github.com/vneculcea/vm-deck/releases/download/mac-v2.0.0/VM-Deck-2.0.0.pkg)**

## Get started

1. Open the file you downloaded. macOS blocks it the first time: open **System Settings > Privacy & Security** and choose **Open Anyway**.
2. Install it just for you (no admin password) or for everyone on the Mac.
3. Open **VM Deck** and sign in to Azure. This needs the Azure CLI (`brew install azure-cli`). VMs on this Mac and other computers don't need it.

You need an Apple silicon Mac with macOS 15 or later.

## VMs on this Mac

**+ > New VM on This Mac** creates a Windows 11 or Linux VM from an ARM64 installer image, and shows its screen in a tab from the first boot. VM Deck has its own copy of QEMU, a virtual TPM and Secure Boot firmware.

- For Windows, choose **Pro** in setup. Remote Desktop is turned on during installation, so the VM later opens as a Remote Desktop tab that resizes and shares the clipboard. Windows Home stays on the VM's own screen.
- Network and display drivers are on a second disc that Windows setup reads by itself.
- VMs keep running if you quit VM Deck. Deleting a VM moves it to the Trash.

## Azure and other computers

- Remote Desktop is built in (FreeRDP). SSH opens in Terminal. VNC opens in Screen Sharing.
- Passwords you choose to remember go in your login keychain.
- Entra ID sign-in opens Microsoft's page in a window.
- The app asks you to trust each VM's certificate once, and warns if it changes.

## Keys in a session

- Command+C, V, X, A, Z and similar are sent as Ctrl. Command alone opens Start.
- Control+Option+Return switches full screen.

## Not tested yet

Linux VMs, Entra ID sign-in and Azure Bastion against real Azure resources.

<details>
<summary>For developers</summary>

    scripts/build-engine.sh                               # FreeRDP (needs cmake, openssl@3, jansson)
    python3 scripts/get-engine-packages.py DOWNLOADS      # QEMU and swtpm packages from Homebrew
    python3 scripts/bundle-engine.py DOWNLOADS/cellar "$PWD/vendor/engine" "$PWD/Resources/engine.entitlements" FIRMWARE
    scripts/make-drivers.sh virtio-win.iso                # Windows drivers, from the Fedora project's ISO
    python3 scripts/collect-licenses.py DOWNLOADS
    ./build.sh && scripts/make-installer.sh               # makes dist/VM Deck <version>.pkg

FIRMWARE is Debian 13's `qemu-efi-aarch64` package, unpacked.

The app is signed for local use only. To share it, sign the engine, app and installer with an Apple Developer ID (`SIGN_ID`, `INSTALLER_SIGN_ID`) and have Apple notarize the installer.

</details>

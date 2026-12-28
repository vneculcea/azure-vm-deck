#!/bin/bash
# Makes vendor/engine/share/windows-drivers.iso from the Fedora virtio-win ISO (ARM64 drivers for Windows 11 only).
set -euo pipefail
cd "$(dirname "$0")/.."; ISO=$1; T=$(mktemp -d); trap 'hdiutil detach "$T/m" >/dev/null 2>&1 || true; rm -rf "$T"' EXIT
hdiutil attach -nobrowse -readonly -mountpoint "$T/m" "$ISO" >/dev/null
mkdir -p "$T/d/\$WinPEDriver\$"
for n in NetKVM viostor vioscsi viorng vioserial Balloon viogpudo; do
  mkdir "$T/d/\$WinPEDriver\$/$n"; cp "$T/m/$n/w11/ARM64/"* "$T/d/\$WinPEDriver\$/$n/"; rm -f "$T/d/\$WinPEDriver\$/$n/"*.pdb
done
cp "$T/m/virtio-win_license.txt" "$T/d/"; cp "$T/m/virtio-win_license.txt" vendor/licenses/virtio-win.txt
cp Resources/Autounattend.xml "$T/d/"
chmod -R u+w "$T/d"; rm -f vendor/engine/share/windows-drivers.iso
hdiutil makehybrid -quiet -iso -joliet -udf -default-volume-name VMDECK -o vendor/engine/share/windows-drivers.iso "$T/d"

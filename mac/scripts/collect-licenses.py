#!/usr/bin/env python3
"""Usage: collect-licenses.py ENGINE_DOWNLOADS   Writes the engine's licence texts and source list to vendor/licenses."""
import glob, json, os, shutil, sys, urllib.request
r = sys.argv[1]; used = json.load(open('vendor/engine/packages.json')); out = 'vendor/licenses/engine'
shutil.rmtree(out, ignore_errors=True); os.makedirs(out)
src = ["VM Deck runs local VMs with these separate, unmodified programs and libraries (binaries from Homebrew).",
       "Their complete source code is available at these addresses:\n"]
for n, v, tag, lic, url in json.load(open(f'{r}/manifest.json')):
    if n not in used: continue
    src.append(f'{n} {v}\n  Licence: {lic}\n  Source:  {url}\n')
    fs = [f for p in ('COPYING*', 'LICEN*', 'COPYRIGHT*') for f in glob.glob(f'{r}/cellar/{n}/{p}') if os.path.isfile(f)]
    if not fs and n not in ('dtc', 'glib', 'json-glib'): raise SystemExit(f'no licence file in package: {n}')
    for f in fs: shutil.copy(f, f'{out}/{n}-{os.path.basename(f)}')
# These packages don't carry their licence text
for n in ('glib', 'json-glib'): shutil.copy(f'{r}/cellar/libusb/COPYING', f'{out}/{n}-LGPL-2.1.txt')
urllib.request.urlretrieve('https://raw.githubusercontent.com/dgibson/dtc/main/BSD-2-Clause', f'{out}/dtc-BSD-2-Clause.txt')
src += ['UEFI firmware (EDK II) 2025.02-8+deb13u1, from Debian 13 package qemu-efi-aarch64\n  Licence: see efi-licenses.txt\n  Source:  https://packages.debian.org/source/trixie/edk2\n',
        'virtio-win 0.1.302 Windows drivers, from the Fedora project\n  Licence: see virtio-win.txt\n  Source:  https://github.com/virtio-win/kvm-guest-drivers-windows\n']
open(f'{out}/SOURCES.txt', 'w').write('\n'.join(src)); shutil.copy('vendor/engine/share/efi-licenses.txt', out)

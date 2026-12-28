#!/usr/bin/env python3
"""Copies QEMU and swtpm out of unpacked Homebrew packages into one self-contained folder.
Usage: bundle-engine.py CELLAR OUT ENTITLEMENTS FIRMWARE
CELLAR holds one folder per package; FIRMWARE is the unpacked Debian package qemu-efi-aarch64."""
import glob, json, os, re, shutil, subprocess, sys
cellar, out, ent, fw = sys.argv[1:5]
run = lambda *a: subprocess.run(a, check=True, capture_output=True, text=True).stdout
shutil.rmtree(out, ignore_errors=True); os.makedirs(f'{out}/bin'); os.makedirs(f'{out}/lib'); os.makedirs(f'{out}/share')
libs = {}
for f in glob.glob(f'{cellar}/*/lib/**/*.dylib', recursive=True): libs.setdefault(os.path.basename(f), f)
used = set()
def take(src, dst, is_lib):
    shutil.copy(os.path.realpath(src), dst); os.chmod(dst, 0o755)
    args = ['-id', '@rpath/' + os.path.basename(dst)] if is_lib else []
    for line in run('otool', '-L', dst).splitlines()[1:]:
        p = line.strip().split(' (')[0]; b = os.path.basename(p)
        if p.startswith(('/usr/lib', '/System')) or (is_lib and b == os.path.basename(dst)): continue
        if b not in libs: raise SystemExit(f'{dst} needs {p}, which is missing')
        used.add(libs[b].split(cellar)[1].strip('/').split('/')[0])
        args += ['-change', p, ('@loader_path/' if is_lib else '@loader_path/../lib/') + b]
        if not os.path.exists(f'{out}/lib/{b}'): take(libs[b], f'{out}/lib/{b}', True)
    if args: subprocess.run(['install_name_tool', *args, dst], check=True, capture_output=True)
for pkg, b in (('qemu', 'qemu-system-aarch64'), ('qemu', 'qemu-img'), ('swtpm', 'swtpm')):
    take(f'{cellar}/{pkg}/bin/{b}', f'{out}/bin/{b}', False); used.add(pkg)
q = f'{cellar}/qemu/share/qemu'
# Startup firmware from Debian's qemu-efi-aarch64 package: it has Secure Boot, which Windows 11 asks for.
# Use 2025.02 (Debian 13). 2022.11 and 2026.11 crash with a TPM on Apple silicon.
for a, b in (('AAVMF_CODE.secboot.fd', 'efi-code.fd'), ('AAVMF_VARS.fd', 'efi-vars.fd'), ('AAVMF_VARS.ms.fd', 'efi-vars-windows.fd')):
    shutil.copy(f'{fw}/usr/share/AAVMF/{a}', f'{out}/share/{b}')
shutil.copy(f'{fw}/usr/share/doc/qemu-efi-aarch64/copyright', f'{out}/share/efi-licenses.txt')
shutil.copytree(f'{q}/keymaps', f'{out}/share/keymaps')
for f in glob.glob(f'{out}/lib/*') + glob.glob(f'{out}/bin/*'):
    subprocess.run(['strip', '-x', f], capture_output=True)
    e = ['--entitlements', ent] if f.endswith('qemu-system-aarch64') else []
    subprocess.run(['codesign', '--force', '--sign', os.environ.get('SIGN_ID', '-'), *e, f], check=True, capture_output=True)
json.dump(sorted(used), open(f'{out}/packages.json', 'w'))
print('packages used:', ', '.join(sorted(used)))
for f in glob.glob(f'{out}/bin/*') + glob.glob(f'{out}/lib/*'):
    bad = [l for l in run('otool', '-L', f).splitlines()[1:] if not re.search(r'^\s+(/usr/lib|/System|@loader_path|@rpath)', l)]
    if bad: raise SystemExit(f'{f}: {bad}')

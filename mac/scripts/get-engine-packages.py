#!/usr/bin/env python3
"""Usage: get-engine-packages.py DOWNLOADS   Downloads QEMU, swtpm and their libraries from Homebrew, checking each SHA-256."""
import json,sys,hashlib,os,subprocess,urllib.request as u
from concurrent.futures import ThreadPoolExecutor
R=sys.argv[1]; seen={}
for d in ('tgz','cellar'): os.makedirs(f'{R}/{d}',exist_ok=True)
def get(n): return json.load(u.urlopen(f'https://formulae.brew.sh/api/formula/{n}.json',timeout=20))
def walk(n):
    if n in seen: return
    seen[n]=j=get(n)
    for d in j['dependencies']: walk(d)
walk('qemu'); walk('swtpm')
def dl(n):
    f=seen[n]['bottle']['stable']['files']
    k=next((k for k in('arm64_sequoia','all','arm64_tahoe','arm64_golden_gate') if k in f),None)
    p=f'{R}/tgz/{n}.tgz'
    subprocess.run(['curl','-fsSL','-H','Authorization: Bearer QQ==','-o',p,f[k]['url']],check=True)
    h=hashlib.sha256(open(p,'rb').read()).hexdigest()
    assert h==f[k]['sha256'],n
    d=f'{R}/cellar/{n}'; os.makedirs(d,exist_ok=True); subprocess.run(['tar','xzf',p,'-C',d,'--strip-components=2'],check=True)
    return n,seen[n]['versions']['stable'],k,seen[n]['license'],seen[n]['urls']['stable']['url']
with ThreadPoolExecutor(6) as p: r=list(p.map(dl,seen))
json.dump(r,open(f'{R}/manifest.json','w'),indent=1)
for x in r: print(*x[:4],sep=' | ')

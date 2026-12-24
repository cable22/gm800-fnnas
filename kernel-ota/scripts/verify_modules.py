#!/usr/bin/env python3
"""Validate built GM800 external modules against target official kernel ABI.

Checks vermagic against an official .ko from linux-image deb, checks every
undefined symbol exists in headers Module.symvers OR another built module's
exports, and writes a sha256 manifest. Inspired by SlAlot's verify-module.py.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

ap = argparse.ArgumentParser()
ap.add_argument('--modules-root', required=True, help='Root containing lib/modules/<krel>/...')
ap.add_argument('--headers', required=True)
ap.add_argument('--reference-ko', required=True, help='An official .ko from linux-image deb for expected vermagic')
ap.add_argument('--vmlinuz-sha256', default='')
ap.add_argument('--out-json', required=True)
ap.add_argument('--official-modules-root', action='append', default=[], help='Unpacked official deb module dirs (extra known exported symbols)')
args = ap.parse_args()

kroot = Path(args.modules_root)
expected_vermagic = subprocess.check_output(['modinfo', '-F', 'vermagic', args.reference_ko], text=True).strip()

known = {}
for line in (Path(args.headers) / 'Module.symvers').read_text().splitlines():
    cols = line.split()
    if len(cols) >= 2:
        known[cols[1]] = cols[0]

ko_files = sorted(kroot.rglob('*.ko'))
assert ko_files, f'No .ko files found under {kroot}'

exports = {}
for ko in ko_files:
    nm_out = subprocess.check_output(['nm', '--defined-only', str(ko)], text=True)
    for line in nm_out.splitlines():
        f = line.split()
        if len(f) >= 3 and f[1] in ('T', 'R', 'D', 'B', 't', 'W'):
            exports[f[2]] = str(ko.relative_to(kroot))

official_exports = {}
for odir in args.official_modules_root:
    od = Path(odir)
    if not od.is_dir():
        continue
    for oko in od.rglob('*.ko'):
        try:
            nm_out = subprocess.check_output(['nm', '--defined-only', str(oko)], text=True, stderr=subprocess.DEVNULL)
        except subprocess.CalledProcessError:
            continue
        for line in nm_out.splitlines():
            f = line.split()
            if len(f) >= 3 and f[1] in ('T', 'R', 'D', 'B', 'W'):
                official_exports[f[2]] = f'official:{oko.name}'

results = []
all_missing = {}
for ko in ko_files:
    vm = subprocess.check_output(['modinfo', '-F', 'vermagic', str(ko)], text=True).strip()
    assert vm == expected_vermagic, f'{ko.name} vermagic {vm!r} != expected {expected_vermagic!r}'
    undef = subprocess.check_output(['nm', '--undefined-only', str(ko)], text=True)
    missing = []
    cross_mod = set()
    count = 0
    for line in undef.splitlines():
        f = line.split()
        if len(f) == 2 and f[0] == 'U':
            name = f[1]
            count += 1
            if name in known:
                continue
            if name in exports and exports[name] != str(ko.relative_to(kroot)):
                cross_mod.add(f'{name}<-{exports[name]}')
                continue
            if name in official_exports:
                cross_mod.add(f'{name}<-{official_exports[name]}')
                continue
            missing.append(name)
    rel = str(ko.relative_to(kroot))
    if missing:
        all_missing[rel] = sorted(missing)
    sha = hashlib.sha256(ko.read_bytes()).hexdigest()
    results.append({
        'path': rel, 'sha256': sha, 'size': ko.stat().st_size,
        'vermagic': vm, 'checked_symbols': count,
        'cross_module_deps': sorted(cross_mod),
    })

if all_missing:
    print('MISSING KERNEL SYMBOLS:', json.dumps(all_missing, indent=2))
    raise SystemExit(1)

manifest = {
    'kernel_release': expected_vermagic.split()[0],
    'vermagic': expected_vermagic,
    'vmlinuz_sha256': args.vmlinuz_sha256,
    'module_count': len(results),
    'modules': results,
}
Path(args.out_json).write_text(json.dumps(manifest, indent=2) + '\n')
print(f'OK: {len(results)} modules verified against {expected_vermagic}')

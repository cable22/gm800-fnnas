#!/usr/bin/env python3
"""Download official FnNAS ARM OTA kernel debs using the dlkey CDN signature.

Algorithm cross-checked against GreenDamTan/DockerFile signforfn.sh and
SlAlot/FnNAS_Photonicat1 fetch-ota-kernel.py, and tested live on 2026-12-24.
"""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import time
import urllib.parse
import urllib.request

API = 'https://apiv2-liveupdate.fnnas.com/'


def query_metadata(kernel_hint='6.18.18-trim', board='rock-3c'):
    q = urllib.parse.urlencode({
        'kv': kernel_hint, 'tv': '1.1.31', 'dv': '12', 'arch': 'aarch64',
        'edition': 'Mainland-PE', 'platform': 'arm', 'boot_mode': 'uboot',
        'boot_brand': 'rockchip', 'boot_family': 'rk35xx', 'boot_board': board,
    })
    req = urllib.request.Request(API + '?' + q, headers={'User-Agent': 'liveupdate'})
    raw = urllib.request.urlopen(req, timeout=60).read(4 * 1024 * 1024).decode('utf-8', 'replace')
    meta, _ = json.JSONDecoder().raw_decode(raw)
    return meta


def signed_url(url, dlkey):
    pad = (4 - len(dlkey) % 4) % 4
    key = bytes(b ^ 94 for b in base64.b64decode(dlkey + '=' * pad, validate=True))
    path = urllib.parse.urlsplit(url).path.encode()
    stamp = str(int(time.time()))
    sign = hashlib.md5(key + path + stamp.encode()).hexdigest()
    return url + '?' + urllib.parse.urlencode({'sign': sign, 't': stamp})


def download(item, target_dir):
    target_dir = Path(target_dir)
    url = item['url']
    fn = url.split('/')[-1]
    dst = target_dir / fn
    expected_sha = item['sign']
    for attempt in range(3):
        try:
            u = signed_url(url, item['dlkey'])
            with urllib.request.urlopen(u, timeout=300) as resp:
                data = resp.read()
            got = hashlib.sha256(data).hexdigest()
            if got != expected_sha:
                raise RuntimeError(f'sha256 mismatch for {fn}: {got} != {expected_sha}')
            dst.write_bytes(data)
            print(f'Downloaded {fn}: {len(data)} bytes sha256={got}')
            return dst
        except Exception as exc:
            print(f'Attempt {attempt + 1} failed for {fn}: {exc}')
            time.sleep(3)
    raise SystemExit(f'Failed to download {fn}')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--out', default='')
    ap.add_argument('--print-latest-kernel', action='store_true')
    ap.add_argument('--kernel-release', default='', help='e.g. 6.18.18.c1276-trim (default: latest offered by API)')
    args = ap.parse_args()
    if args.print_latest_kernel:
        print((query_metadata()['kernel']['version'] or '').split('#')[0])
        return
    if not args.out:
        ap.error('--out is required')
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    meta = query_metadata()
    (out / 'ota-response.json').write_text(json.dumps(meta, indent=2, ensure_ascii=False))

    k = meta.get('kernel') or {}
    kver = (k.get('version') or '').split('#')[0]
    if args.kernel_release:
        if args.kernel_release != kver:
            raise SystemExit(f'Requested {args.kernel_release} but API currently offers {kver}. Pin explicitly after review.')
        krel = args.kernel_release
    else:
        krel = kver
    if not krel or not krel.endswith('-trim'):
        raise SystemExit(f'Unexpected kernel version from API: {kver!r}')

    cands = ([k] if k.get('url') else []) + (meta.get('packages') or [])
    def pick(sub):
        hit = next((p for p in cands if sub in p.get('url', '') and '_arm64' in p['url']), None)
        if not hit:
            raise SystemExit(f'Package matching {sub!r} (_arm64) not found in OTA metadata')
        return hit

    items = {
        'image': pick(f'linux-image-{krel}_'),
        'headers': pick(f'linux-headers-{krel}_'),
        'modules_trim': pick(f'linux-modules-trim-{krel}_'),
    }
    paths = {name: str(download(it, out)) for name, it in items.items()}
    lock = {
        'kernel_release': krel,
        'kernel_meta_version': k.get('version'),
        'packages': {name: {'url': items[name]['url'], 'sha256': items[name]['sign'], 'file': paths[name]} for name in items},
    }
    (out / 'lock.json').write_text(json.dumps(lock, indent=2) + '\n')
    print('LOCK:', json.dumps({'kernel_release': krel}))


if __name__ == '__main__':
    main()

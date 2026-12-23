#!/usr/bin/env python3
import argparse
import hashlib
import json
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def fetch(url: str, destination: Path, expected: str, expected_size: int) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.is_file():
        actual = sha256(destination)
        if actual == expected and destination.stat().st_size == expected_size:
            print(f'Input already verified: {destination}')
            return

    temporary = destination.with_suffix(destination.suffix + '.part')
    for attempt in range(3):
        try:
            request = urllib.request.Request(url, headers={'User-Agent': 'GM800-FnNAS-Builder/1.0'})
            with urllib.request.urlopen(request, timeout=60) as response:
                if response.status and response.status != 200:
                    raise RuntimeError(f'HTTP {response.status}')
                with temporary.open('wb') as output:
                    while True:
                        block = response.read(1024 * 1024)
                        if not block:
                            break
                        output.write(block)
            if sha256(temporary) != expected:
                raise RuntimeError(f'SHA-256 mismatch: {temporary}')
            if temporary.stat().st_size != expected_size:
                raise RuntimeError(f'Size mismatch: {temporary.stat().st_size} != {expected_size}')
            temporary.replace(destination)
            print(f'Downloaded and verified: {destination}')
            return
        except Exception as error:
            temporary.unlink(missing_ok=True)
            if attempt == 2:
                raise RuntimeError(f'Failed to fetch {url}: {error}')
            time.sleep(2)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument('--mode', choices=['image', 'kernel'], default='image')
    parser.add_argument('destination', type=Path)
    args = parser.parse_args()

    lock = json.loads((ROOT / 'sources.lock.json').read_text())
    target = lock['target']
    item = target['base_image'] if args.mode == 'image' else target['kernel_package']
    sha = item['expanded_sha256'] if args.mode == 'image' and 'expanded_sha256' in item else item['sha256']
    size = item['expanded_size'] if args.mode == 'image' and 'expanded_size' in item else item['size']

    if args.mode == 'image':
        sha = item['sha256']
        size = item['size']

    fetch(item['url'], args.destination, sha, size)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())

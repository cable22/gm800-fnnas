#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

python3 -m json.tool sources.lock.json >/dev/null
(cd "$REPO" && sha256sum -c patches/SHA256SUMS >/dev/null)
(cd adaptation/source-overlay && sha256sum -c SHA256SUMS >/dev/null)

for script in tools/*.sh; do
  bash -n "$script"
done

if find adaptation -type f \( -name '*.ko' -o -name 'authorized_keys' -o -name 'id_*' -o -name 'ssh_host_*_key' -o -name '*.pem' -o -name '*.key' -o -name '*loader*head*' \) -print -quit | grep -q .; then
  echo 'ERROR: public adaptation contains private modules or identity files' >&2
  find adaptation -type f \( -name '*.ko' -o -name 'authorized_keys' -o -name 'id_*' -o -name 'ssh_host_*_key' -o -name '*.pem' -o -name '*.key' -o -name '*loader*head*' \) -print >&2
  exit 1
fi

DTB=adaptation/boot/rk3566-gm800.dtb
[[ -f "$DTB" ]] || { echo 'ERROR: fixed GM800 DTB missing' >&2; exit 1; }
printf '384891345d48a168ebc9768fa73356855a7f864f3796316f86d670aa1e783ee5  %s\n' "$DTB" | sha256sum -c -
if find adaptation -type f -name '*.dtb' ! -path "$DTB" -print -quit | grep -q .; then
  echo 'ERROR: unexpected additional DTB in public adaptation' >&2
  exit 1
fi

python3 - <<'PY'
from pathlib import Path
markers = (
    b'-----BEGIN PRIVATE KEY-----',
    b'-----BEGIN RSA PRIVATE KEY-----',
    b'-----BEGIN EC PRIVATE KEY-----',
    b'-----BEGIN OPENSSH PRIVATE KEY-----',
    b'-----BEGIN DSA PRIVATE KEY-----',
    b'github_pat_',
    b'ghp_',
)
for path in Path('.').rglob('*'):
    if not path.is_file():
        continue
    if '.git' in path.parts or 'work' in path.parts or 'dist' in path.parts or 'tools' in path.parts:
        continue
    try:
        prefix = path.open('rb').read(4096)
    except (OSError, PermissionError):
        continue
    if any(marker in prefix for marker in markers):
        raise SystemExit(f'ERROR: secret-like text found: {path}')
PY

echo 'GM800 public asset audit: PASS'

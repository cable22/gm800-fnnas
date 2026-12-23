#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_FILE="${1:-$REPO/.github/ophub-last-release.txt}"
RELEASES_URL="https://github.com/ophub/fnnas/releases"

for cmd in curl python3; do
  command -v "$cmd" >/dev/null || exit 69
done

html="$(curl --fail --silent --show-error --location --retry 3 --connect-timeout 10 --max-time 60 "$RELEASES_URL")"
latest_tag="$(printf '%s' "$html" | python3 -c '
import re,sys
text=sys.stdin.read()
tags=set(re.findall(r"/ophub/fnnas/releases/tag/(fnnas_rockchip_[0-9]+)", text))
if not tags:
    raise SystemExit("no fnnas Rockchip release tag found")
print(max(tags, key=lambda tag: tuple(map(int, re.findall(r"[0-9]+", tag)))))
')"

assets="$(curl --fail --silent --show-error --location --retry 3 --connect-timeout 10 --max-time 60 "https://github.com/ophub/fnnas/releases/expanded_assets/$latest_tag")"
asset_name="$(printf '%s' "$assets" | python3 -c '
import re,sys
text=sys.stdin.read()
pattern=r"fnnas_rockchip_rock-3c_k6\.18\.[^/\"]+\.img\.gz"
files=sorted(set(re.findall(pattern,text)))
if len(files)!=1:
    raise SystemExit(f"expected one Rock-3C 6.18 image asset, found {files}")
print(files[0])
')"
asset_url="https://github.com/ophub/fnnas/releases/download/$latest_tag/$asset_name"

previous=""
[[ ! -f "$STATE_FILE" ]] || previous="$(tr -d '\r\n' < "$STATE_FILE")"
if [[ "$previous" == "$latest_tag" ]]; then
  status="unchanged"
  new_release=0
else
  status="new"
  new_release=1
fi

printf 'LATEST_TAG=%s\n' "$latest_tag"
printf 'PREVIOUS_TAG=%s\n' "$previous"
printf 'ASSET_NAME=%s\n' "$asset_name"
printf 'ASSET_URL=%s\n' "$asset_url"
printf 'STATUS=%s\n' "$status"
printf 'NEW_RELEASE=%s\n' "$new_release"

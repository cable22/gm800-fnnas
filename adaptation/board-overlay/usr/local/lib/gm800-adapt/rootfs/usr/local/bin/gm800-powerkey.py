#!/usr/bin/env python3
"""GM800 FnNAS: bridge KEY_POWER to the proven gm800-screen.sh toggle.

The kernel reports KEY_POWER through gpio-keys-polled. systemd-logind must not
handle that key (50-gm800-powerkey.conf). XFCE used to receive the key on the
U-disk desktop; FnNAS has no XFCE, so this small bridge replaces only that part.
"""

import glob
import os
from pathlib import Path
import select
import struct
import subprocess
import time

EV_KEY = 0x01
KEY_POWER = 116
EVENT = struct.Struct("=QQHHi")  # aarch64 struct input_event: 24 bytes


def find_power_input():
    """Find by driver name; never rely on a stable event number."""
    for name_path in sorted(glob.glob("/sys/class/input/event*/device/name")):
        try:
            if Path(name_path).read_text().strip() != "gpio-keys-polled":
                continue
        except OSError:
            continue
        event_name = Path(name_path).parents[1].name
        return f"/dev/input/{event_name}"
    return None


def toggle_screen():
    # U-disk proven interface owns state detection, debounce and screen policy.
    subprocess.run(["/usr/local/bin/gm800-screen.sh", "toggle"], check=True)
    print("gm800-powerkey: gm800-screen.sh toggle", flush=True)


def main():
    fd = None
    buffered = b""
    missing_reported = False

    while True:
        if fd is None:
            device = find_power_input()
            if device is None:
                if not missing_reported:
                    print("gm800-powerkey: waiting for gpio-keys-polled", flush=True)
                    missing_reported = True
                time.sleep(1)
                continue
            try:
                fd = os.open(device, os.O_RDONLY | os.O_NONBLOCK)
            except OSError as exc:
                print(f"gm800-powerkey: open {device}: {exc}", flush=True)
                time.sleep(1)
                continue
            print(f"gm800-powerkey: listening on {device}", flush=True)
            missing_reported = False

        try:
            readable, _, _ = select.select([fd], [], [], 1.0)
            if not readable:
                continue
            chunk = os.read(fd, 64 * EVENT.size)
            if not chunk:
                raise OSError("input device disconnected")
            buffered += chunk
        except OSError as exc:
            print(f"gm800-powerkey: {exc}; rescanning", flush=True)
            os.close(fd)
            fd = None
            buffered = b""
            time.sleep(1)
            continue

        complete = len(buffered) - len(buffered) % EVENT.size
        for offset in range(0, complete, EVENT.size):
            _, _, event_type, code, value = EVENT.unpack_from(buffered, offset)
            if event_type != EV_KEY or code != KEY_POWER or value != 1:
                continue
            try:
                toggle_screen()
            except (OSError, subprocess.CalledProcessError) as exc:
                print(f"gm800-powerkey: toggle failed: {exc}", flush=True)
        buffered = buffered[complete:]


if __name__ == "__main__":
    main()

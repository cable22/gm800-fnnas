#!/usr/bin/env python3
"""GM800 FnNAS 纯官方网页 API 初始化与 P3 存储挂载工具（零 usermod、零裸 mount、零手改 sshd_config）。

实测环境：GM800 飞牛 fnOS 1.2.1202（内核 6.18.18.c1276-trim），2026-12-31。

鉴权与通信协议（完全复刻前端 bundle 行为，全部实测通过）：
  1. WebSocket 入口直连 127.0.0.1:5666/websocket?type=main（80 端口 nginx 只返回 302）。
  2. 未登录接口先调 util.crypto.getRSAPub 拿 {pub, si}，发加密信封：
       AES-256-CBC(key=WJ[32B], iv=KJ[16B]) 加密内层 JSON，RSA-PKCS1(pub) 加密 WJ，
       外层 {"req":"encrypted","iv":b64(KJ),"rsa":b64(RSA(WJ)),"aes":b64(ct)}。
  3. user.login 用账号明文密码登录（密码永不明文上网）。服务端返回的 secret 是用本次
     信封的 WJ/KJ 加密过的密文 —— 前端 YJ(secret) = fJ.decrypt(secret, GJ, {iv: KJ})，
     用 WJ/KJ 做 AES-256-CBC 解密得到的原始字节才是真正的 HMAC 密钥（实测 16 字节）。
  4. 登录后所有 RPC 走前端 sWe 格式字符串帧：
       base64(HMAC-SHA256(key=real_secret, msg=json_str)) + json_str
     其中 json_str 为紧凑 JSON {"reqid":..., "req":..., ...params}。

官方 API 流程（与网页初始化向导 system-*.js 顺序一致）：
  - 未初始化 hasUsers=false：user.add1000 {user, password, setAdmin:true}（直接建用户原密码，
    飞牛自己写 /etc/shadow，无需 usermod）→ appcgi.sysinfo.initHostName {hostName}。
  - 登录 user.login 后：
      * 主机名不一致：appcgi.sysinfo.setHostName {hostName}
      * 开 SSH：appcgi.network.ssh.status / switch {enable:true}（幂等）
      * 挂 P3：stor.listStor 找系统盘 p3 对应阵列 → stor.mount {name, uuid}（挂载到 /vol1，
        自带飞牛 trimacl,prjquota 选项，只激活挂载绝不格式化/重建；已挂载则跳过）
      * Docker 恢复：appcgi.dockermgr.systemChangeRootDir {dataRoot:1}（指向 /vol1/docker，
        若 data-root 已为 1 则跳过）+ appcgi.dockermgr.systemStart {}

仅连 127.0.0.1，不访问外网，无第三方 Python 依赖（AES/RSA 用系统自带 openssl 命令）。
"""
import base64
import hashlib
import hmac
import json
import os
import secrets
import socket
import string
import struct
import subprocess
import sys
import tempfile
import time

WS_PORT = 5666
P3_MOUNT_POINT = "/vol1"
DOCKER_VOL_NUM = 1


def log(msg: str):
    print(f"[official-api] {msg}", flush=True)


class WSClient:
    def __init__(self, host="127.0.0.1", port=WS_PORT, path="/websocket?type=main", timeout=20):
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.settimeout(timeout)
        key = base64.b64encode(os.urandom(16)).decode()
        req = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self.sock.sendall(req.encode())
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise RuntimeError("websocket handshake closed early")
            buf += chunk
        header, self.rest = buf.split(b"\r\n\r\n", 1)
        if b"101" not in header.split(b"\r\n", 1)[0]:
            raise RuntimeError(f"websocket handshake failed: {header[:120]!r}")
        self.hmac_key = None  # set after user.login

    def _send_frame(self, payload: bytes):
        header = bytearray([0x81])
        n = len(payload)
        if n < 126:
            header.append(0x80 | n)
        elif n < 65536:
            header.append(0x80 | 126)
            header += struct.pack(">H", n)
        else:
            header.append(0x80 | 127)
            header += struct.pack(">Q", n)
        mask = os.urandom(4)
        header += mask
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        self.sock.sendall(bytes(header) + masked)

    def _recv_exact(self, n: int) -> bytes:
        out = bytearray()
        while len(out) < n:
            chunk = self.sock.recv(n - len(out))
            if not chunk:
                raise RuntimeError("websocket closed")
            out += chunk
        return bytes(out)

    def _recv_frame(self):
        b1, b2 = self._recv_exact(2)
        opcode = b1 & 0x0F
        masked = b2 & 0x80
        length = b2 & 0x7F
        if length == 126:
            length = struct.unpack(">H", self._recv_exact(2))[0]
        elif length == 127:
            length = struct.unpack(">Q", self._recv_exact(8))[0]
        mask = self._recv_exact(4) if masked else None
        data = self._recv_exact(length)
        if mask:
            data = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
        return opcode, data

    def _wait_json(self, reqid: str, timeout: float):
        deadline = time.time() + timeout
        while time.time() < deadline:
            self.sock.settimeout(max(0.5, deadline - time.time()))
            try:
                op, data = self._recv_frame()
            except socket.timeout:
                break
            if op == 0x8:
                raise RuntimeError("websocket close frame received")
            if op == 0x9:
                self.sock.sendall(bytes([0x8A, 0x80]) + b"\x00\x00\x00\x00")
                continue
            if op not in (0x1, 0x2):
                continue
            try:
                obj = json.loads(data.decode("utf-8", errors="ignore"))
            except Exception:
                continue
            if isinstance(obj, dict) and (obj.get("reqid") == reqid or obj.get("reqId") == reqid):
                return obj
        raise TimeoutError(f"no response for reqid={reqid} within {timeout}s")

    def call(self, method: str, params: dict = None, timeout=30.0, signed: bool = None):
        """调官方 RPC。登录后默认走 sWe HMAC 签名帧，未登录走普通 JSON（nosig 白名单）。"""
        reqid = "gm" + secrets.token_hex(10)
        obj = dict(params or {})
        obj["reqid"] = reqid
        obj["req"] = method
        js = json.dumps(obj, separators=(",", ":"), ensure_ascii=False)
        use_sig = (self.hmac_key is not None) if signed is None else signed
        if use_sig:
            if not self.hmac_key:
                raise RuntimeError(f"{method} requires login session")
            sig = base64.b64encode(
                hmac.new(self.hmac_key, js.encode("utf-8"), hashlib.sha256).digest()
            ).decode()
            payload = (sig + js).encode("utf-8")
        else:
            payload = js.encode("utf-8")
        self._send_frame(payload)
        r = self._wait_json(reqid, timeout)
        if r.get("result") == "fail" or ("errno" in r and r.get("result") != "succ"):
            raise RuntimeError(f"{method} failed: {json.dumps(r, ensure_ascii=False)}")
        return r

    def login(self, user: str, password: str):
        rk = self.call("util.crypto.getRSAPub", {}, signed=False)
        pub, si = rk["pub"], rk["si"]
        WJ = "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(32)).encode()
        KJ = os.urandom(16)
        reqid = "lg" + secrets.token_hex(10)
        body = {
            "req": "user.login",
            "user": user,
            "password": password,
            "stay": True,
            "deviceType": "Browser",
            "deviceName": "Linux-GM800-Init",
            "did": "gm800init" + secrets.token_hex(6),
            "si": si,
            "reqid": reqid,
        }
        ct = subprocess.run(
            ["openssl", "enc", "-aes-256-cbc", "-K", WJ.hex(), "-iv", KJ.hex()],
            input=json.dumps(body, separators=(",", ":")).encode(), capture_output=True, check=True,
        ).stdout
        with tempfile.NamedTemporaryFile("w", suffix=".pem", delete=False) as tf:
            tf.write(pub)
            pub_path = tf.name
        try:
            rsa_b = base64.b64encode(subprocess.run(
                ["openssl", "pkeyutl", "-encrypt", "-pubin", "-inkey", pub_path, "-pkeyopt", "rsa_padding_mode:pkcs1"],
                input=WJ, capture_output=True, check=True,
            ).stdout).decode()
        finally:
            try:
                os.unlink(pub_path)
            except OSError:
                pass
        env = {
            "req": "encrypted",
            "iv": base64.b64encode(KJ).decode(),
            "rsa": rsa_b,
            "aes": base64.b64encode(ct).decode(),
        }
        self._send_frame(json.dumps(env, separators=(",", ":")).encode())
        resp = self._wait_json(reqid, 20)
        if resp.get("result") != "succ" or not resp.get("secret"):
            raise RuntimeError(f"user.login failed: {json.dumps(resp, ensure_ascii=False)}")
        # YJ(secret) = AES-256-CBC decrypt with this envelope's WJ/KJ -> raw HMAC key
        dec = subprocess.run(
            ["openssl", "enc", "-d", "-aes-256-cbc", "-K", WJ.hex(), "-iv", KJ.hex()],
            input=base64.b64decode(resp["secret"]), capture_output=True,
        )
        if dec.returncode != 0 or not dec.stdout:
            raise RuntimeError(f"failed to decrypt login secret: {dec.stderr!r}")
        self.hmac_key = dec.stdout

    def close(self):
        try:
            self.sock.close()
        except Exception:
            pass


def is_mounted(path: str) -> bool:
    try:
        with open("/proc/mounts", "r") as f:
            for line in f:
                parts = line.split()
                if len(parts) >= 2 and parts[1].replace("\\040", " ") == path:
                    return True
    except OSError:
        pass
    return False


def root_disk_name() -> str:
    """返回系统根分区所在物理盘名，例如 /dev/mmcblk2p2 -> mmcblk2。"""
    with open("/proc/mounts", "r") as f:
        for line in f:
            p = line.split()
            if len(p) >= 2 and p[1] == "/":
                src = p[0]
                if src.startswith("/dev/mmcblk") and "p" in src:
                    return src.rsplit("p", 1)[0][5:]
                if src.startswith("/dev/"):
                    import re
                    m = re.match(r"/dev/([a-z]+)", src)
                    if m:
                        return m.group(1)
    return "mmcblk2"


def find_p3_storage(ls_resp: dict, sysdisk: str) -> dict:
    for item in ls_resp.get("array", []):
        for md in item.get("md", []):
            for d in md.get("disk", []):
                if d.get("name") != sysdisk:
                    continue
                part_name = d.get("part", "")
                pnos = [p.get("no") for p in d.get("partitions", [])]
                if part_name == f"{sysdisk}p3" or (not part_name and 3 in pnos and len(pnos) == 1):
                    return {"name": item["name"], "uuid": item["uuid"]}
    raise RuntimeError(f"no P3 storage pool found on system disk {sysdisk} in stor.listStor")


def run_system(cmd: list, timeout: int = 30) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)


def do_init() -> int:
    user = os.environ.get("GM800_ADMIN_USER", "admin")
    hostname = os.environ.get("GM800_HOSTNAME", "GM800")
    password = os.environ.get("GM800_ADMIN_PASSWORD", "")
    if not password:
        log("ERROR: GM800_ADMIN_PASSWORD is empty. Pure Web API init/login requires the admin "
            "password in plaintext (set GM800_ADMIN_PASSWORD in 0600 /etc/gm800-init/local.conf).")
        return 2

    # 1. Wait for local fnOS websocket API
    deadline = time.time() + int(os.environ.get("GM800_INIT_WAIT_SECS", "180"))
    ws = None
    info = None
    while time.time() < deadline:
        try:
            ws = WSClient()
            info = ws.call("appcgi.sysinfo.getHostName", {}, signed=False)
            break
        except Exception as e:
            log(f"waiting for fnOS websocket... ({e})")
            if ws:
                ws.close()
            ws = None
            time.sleep(3)
    if not ws or not info:
        log("ERROR: fnOS websocket API unreachable before timeout")
        return 1

    try:
        data = info.get("data", info)
        has_users = isinstance(data, dict) and data.get("hasUsers") is True
        cur_host = data.get("hostName", "") if isinstance(data, dict) else ""
        log(f"getHostName: hostName={cur_host} hasUsers={has_users}")

        # 2. Uninitialized wizard steps (exact frontend sequence: add1000 -> initHostName)
        if not has_users:
            log(f"hasUsers=false -> user.add1000 user={user}")
            ws.call("user.add1000", {"user": user, "password": password, "setAdmin": True}, timeout=60, signed=False)
            log(f"appcgi.sysinfo.initHostName -> {hostname}")
            try:
                ws.call("appcgi.sysinfo.initHostName", {"hostName": hostname}, timeout=60, signed=False)
            except Exception as e:
                log(f"initHostName returned: {e} (will verify after login)")
        else:
            log("hasUsers=true -> skip account creation (idempotent)")

        # 3. Login via official Web API (retry once on transient shadow-cache timing)
        logged = False
        last_err = None
        for attempt in (1, 2):
            try:
                ws.login(user, password)
                logged = True
                break
            except Exception as e:
                last_err = e
                log(f"user.login attempt {attempt} failed: {e}")
                if attempt == 1:
                    time.sleep(4)
        if not logged:
            log(f"ERROR: user.login failed with provided GM800_ADMIN_PASSWORD: {last_err}")
            return 3
        log("user.login succeeded; signed HMAC-SHA256 session established")

        # 4. Hostname via official API
        hinfo = ws.call("appcgi.sysinfo.getHostName", {}, signed=False)
        cur_host = hinfo.get("data", {}).get("hostName", "")
        if cur_host != hostname:
            log(f"setting hostname via appcgi.sysinfo.setHostName -> {hostname}")
            try:
                ws.call("appcgi.sysinfo.setHostName", {"hostName": hostname}, timeout=60)
            except Exception as e:
                log(f"setHostName failed ({e}), trying initHostName fallback")
                ws.call("appcgi.sysinfo.initHostName", {"hostName": hostname}, timeout=60, signed=False)
            for _ in range(15):
                if open("/proc/sys/kernel/hostname").read().strip() == hostname:
                    break
                time.sleep(1)
        log(f"hostname verified: kernel={open('/proc/sys/kernel/hostname').read().strip()}")

        # 5. SSH switch via official API (idempotent)
        st = ws.call("appcgi.network.ssh.status", {})
        enabled = bool(st.get("data", {}).get("enable"))
        log(f"appcgi.network.ssh.status enable={enabled}")
        if not enabled:
            ws.call("appcgi.network.ssh.switch", {"enable": True}, timeout=60)
            st2 = ws.call("appcgi.network.ssh.status", {})
            if not st2.get("data", {}).get("enable"):
                raise RuntimeError(f"SSH switch did not enable SSH: {st2}")
            log("SSH enabled via appcgi.network.ssh.switch")

        # 6. Mount P3 via official stor.mount API (never format/recreate)
        if is_mounted(P3_MOUNT_POINT):
            log(f"{P3_MOUNT_POINT} already mounted -> skip stor.mount (idempotent)")
        else:
            ls_resp = ws.call("stor.listStor", {}, timeout=60)
            target = find_p3_storage(ls_resp, root_disk_name())
            log(f"mounting P3 via stor.mount {target}")
            ws.call("stor.mount", target, timeout=180)
            for _ in range(60):
                if is_mounted(P3_MOUNT_POINT):
                    break
                time.sleep(1)
            if not is_mounted(P3_MOUNT_POINT):
                log(f"ERROR: {P3_MOUNT_POINT} still not mounted after stor.mount")
                return 4
        log(f"{P3_MOUNT_POINT} mount confirmed in /proc/mounts")

        # 7. Point Docker data-root at /vol1 (dataRoot=1) and start via official dockermgr API
        conf_path = "/usr/trim/etc/dockermgr.conf"
        need_root = True
        try:
            conf = json.load(open(conf_path))
            need_root = conf.get("data-root") != DOCKER_VOL_NUM
        except Exception:
            pass
        if need_root:
            log(f"appcgi.dockermgr.systemChangeRootDir dataRoot={DOCKER_VOL_NUM}")
            ws.call("appcgi.dockermgr.systemChangeRootDir", {"dataRoot": DOCKER_VOL_NUM}, timeout=120)
        else:
            log("docker data-root already 1 -> skip systemChangeRootDir (idempotent)")
        log("appcgi.dockermgr.systemStart")
        ws.call("appcgi.dockermgr.systemStart", {}, timeout=120)
        for _ in range(30):
            active = run_system(["systemctl", "is-active", "docker.service"], timeout=10).stdout.strip()
            if active == "active":
                log("docker.service is active")
                break
            time.sleep(2)
        else:
            log(f"WARNING: docker.service state={active} (not fatal for storage init)")

        # 8. Optional: restore pre-flash original password hashes in /etc/shadow AFTER all
        # official Web API steps have succeeded. Uses pure file field replacement (never
        # usermod/chpasswd), atomic write, and bumps mtime for trim shadow cache refresh.
        restore_file = os.environ.get("GM800_RESTORE_SHADOW_FILE", "")
        if restore_file and os.path.isfile(restore_file):
            orig = {}
            with open(restore_file, encoding="utf-8") as fh:
                for line in fh.read().splitlines():
                    parts = line.split(":")
                    if len(parts) >= 2 and parts[0] in ("root", "admin") and len(parts[1]) > 10:
                        orig[parts[0]] = parts[1]
            with open("/etc/shadow", encoding="utf-8") as fh:
                raw = fh.read()
            out_lines = []
            for line in raw.splitlines(True):
                nl = "\n" if line.endswith("\n") else ""
                fields = line.rstrip("\n").split(":")
                if fields and fields[0] in orig:
                    fields[1] = orig[fields[0]]
                    line = ":".join(fields)
                out_lines.append(line + ("" if nl else ""))
            tmp_path = "/etc/.shadow.gm800-init.tmp"
            with open(tmp_path, "w", encoding="utf-8") as fh:
                fh.writelines(out_lines)
            os.chmod(tmp_path, 0o640)
            os.replace(tmp_path, "/etc/shadow")
            now = time.time()
            os.utime("/etc/shadow", (now + 30, now + 30))
            os.sync()
            log(f"restored original password hashes for users: {', '.join(sorted(orig))}")

        print("OFFICIAL_INIT_API_OK", flush=True)
        return 0
    except Exception as e:
        log(f"ERROR: {type(e).__name__}: {e}")
        return 1
    finally:
        ws.close()


if __name__ == "__main__":
    sys.exit(do_init())

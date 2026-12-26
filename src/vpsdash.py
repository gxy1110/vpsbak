#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
vpsdash.py -- vpsbak Web 控制面板服务端（纯 Python 3 标准库，零外部依赖）

核心能力:
  * 用户名 + PBKDF2-HMAC-SHA256 密码登录，HttpOnly/SameSite=Strict 会话 Cookie
  * 支持反向代理真实 IP 限速（可配置 TRUST_PROXY_HEADERS），10 次失败锁定 10 分钟并自动重置窗口
  * 探测外部 cron / CLI 持有的 flock 锁，避免锁冲突误报
  * 缓存批次清单与聚合统计（服务端复制省流比例、体积趋势、耗时、加密标识）
  * 结构化日志查询 / 级别过滤 / 关键字检索 / 下载
  * 在线查看覆盖报告、资产清单与 pm2 清单
  * 安全管理 crontab 定时策略（白名单动作 + 严格 5 段 cron 校验）
  * Telegram / Webhook 通知状态查询与在线测试
  * 模块化静态前端托管（web/index.html, app.css, app.js）

生成/重置密码哈希:
    python3 -c "import vpsdash,getpass;print(vpsdash.hash_password(getpass.getpass()))"
"""
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import hmac
import ipaddress
import json
import mimetypes
import os
import platform
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

try:
    import fcntl
except ImportError:  # Windows 本地测试环境
    fcntl = None

VERSION = "2.0.0"

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
WEB_DIR = os.environ.get("VPSDASH_WEB_DIR", os.path.join(BASE_DIR, "web"))
VPSBAK = os.environ.get("VPSBAK_BIN", "/root/vpsbak/vpsbak.sh")
RESTORE_BIN = os.environ.get("VPSBAK_RESTORE_BIN", "/root/vpsbak/restore.sh")
BAK_CONF = os.environ.get("VPSBAK_CONF", "/etc/vpsbak/vpsbak.conf")
DASH_CONF = os.environ.get("VPSDASH_CONF", "/etc/vpsbak/dash.conf")
SECRETS_ENC = os.environ.get("VPSBAK_SECRETS", "/etc/vpsbak/secrets.enc")
SECRETS_KEY = os.environ.get("VPSBAK_SECRETS_KEY", "/etc/vpsbak/secrets.key")
LOG_FILE = os.environ.get("VPSBAK_LOG", "/var/log/vpsbak.log")
LOCK_FILE = os.environ.get("VPSBAK_LOCK", "/root/.vpsbak/.lock")
META_ROOT = os.environ.get("VPSBAK_META_ROOT", "/root/.vpsbak/meta")
STAGE_ROOT = os.environ.get("VPSBAK_STAGE_ROOT", "/root/.vpsbak/stage")

COOKIE_NAME = "vpsdash_sid"
SEC_OPTS = ["enc", "-aes-256-cbc", "-pbkdf2", "-iter", "100000"]

ACTIONS = {
    "all": ["--all"],
    "cfg": ["--cfg"],
    "files": ["--files"],
    "check": ["--check"],
    "prune": ["--prune"],
    "discover": ["--discover"],
}
CRON_ACTIONS = {"all": "--all", "cfg": "--cfg", "files": "--files"}
RUN_RE = re.compile(r"^\d{4}-\d{2}-\d{2}_\d{6}$")
LOG_LINE_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2})\s+\[([A-Za-z]+)\s*\]\s*(.*)$")
CRON_TOKEN_RE = re.compile(r"^[0-9*,/-]+$")
CRON_PATH_LINE = (
    "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:"
    "/root/.local/share/fnm/aliases/default/bin:/root/.local/bin"
)

STATE = {
    "running": False,
    "action": None,
    "started": None,
    "finished": None,
    "exit": None,
    "pid": None,
}
LOCK = threading.Lock()

SESSIONS = {}        # sid -> {"user", "exp", "ip", "created", "ua"}
SESS_LOCK = threading.Lock()

LOGIN_FAIL = {}      # ip -> (count, first_ts)
FAIL_LOCK = threading.Lock()
FAIL_LIMIT = 10
FAIL_WINDOW = 600

KV_CACHE = {}        # path -> (sig, dict)
KV_LOCK = threading.Lock()

SEC_CACHE = {"sig": None, "data": {}}
SEC_LOCK = threading.Lock()

OL_AUTH = {"token": "", "exp": 0.0, "mode": "", "err": ""}
OL_LOCK = threading.Lock()

BATCHES_CACHE = {"ts": 0.0, "data": None}
MANIFEST_CACHE = {}  # run -> manifest dict
CACHE_LOCK = threading.Lock()
BATCHES_TTL = 20.0


class ConflictError(RuntimeError):
    """资源或任务锁冲突。"""


# --------------------------------------------------------------------- 口令
def hash_password(password, iterations=260000):
    salt = secrets.token_bytes(16)
    dk = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, iterations)
    return "pbkdf2_sha256$%d$%s$%s" % (
        iterations,
        base64.b64encode(salt).decode(),
        base64.b64encode(dk).decode(),
    )


def verify_password(password, spec):
    try:
        algo, iters, salt_b64, hash_b64 = spec.split("$")
        if algo != "pbkdf2_sha256":
            return False
        salt = base64.b64decode(salt_b64)
        want = base64.b64decode(hash_b64)
        dk = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, int(iters))
        return hmac.compare_digest(dk, want)
    except Exception:
        return False


# --------------------------------------------------------------------- 会话与限速
def new_session(user, ttl, ip="", ua=""):
    sid = secrets.token_urlsafe(32)
    now = time.time()
    with SESS_LOCK:
        for k in [k for k, v in SESSIONS.items() if v["exp"] < now]:
            SESSIONS.pop(k, None)
        SESSIONS[sid] = {
            "user": user,
            "exp": now + ttl,
            "ip": ip,
            "created": now,
            "ua": (ua or "")[:80],
        }
    return sid


def session_user(sid):
    if not sid:
        return None
    with SESS_LOCK:
        rec = SESSIONS.get(sid)
        if not rec:
            return None
        if rec["exp"] < time.time():
            SESSIONS.pop(sid, None)
            return None
        return rec["user"]


def drop_session(sid):
    if sid:
        with SESS_LOCK:
            SESSIONS.pop(sid, None)


def revoke_all_sessions(keep_sid=None):
    with SESS_LOCK:
        removed = 0
        for k in list(SESSIONS.keys()):
            if keep_sid and k == keep_sid:
                continue
            SESSIONS.pop(k, None)
            removed += 1
        return removed


def active_session_count():
    now = time.time()
    with SESS_LOCK:
        for k in [k for k, v in SESSIONS.items() if v["exp"] < now]:
            SESSIONS.pop(k, None)
        return len(SESSIONS)


def check_rate_limit(ip, now=None):
    """返回 (allowed: bool, retry_after: int)。窗口到期自动重置并清理过期记录。"""
    now = time.time() if now is None else now
    with FAIL_LOCK:
        # 清理长期无活动的记录，防止内存增长
        if len(LOGIN_FAIL) > 256:
            stale = [k for k, (_, ts) in LOGIN_FAIL.items() if now - ts >= FAIL_WINDOW * 2]
            for k in stale:
                LOGIN_FAIL.pop(k, None)
        rec = LOGIN_FAIL.get(ip)
        if not rec:
            return True, 0
        fails, first = rec
        if now - first >= FAIL_WINDOW:
            LOGIN_FAIL.pop(ip, None)
            return True, 0
        if fails >= FAIL_LIMIT:
            return False, max(1, int(FAIL_WINDOW - (now - first)))
        return True, 0


def record_login_failure(ip, now=None):
    now = time.time() if now is None else now
    with FAIL_LOCK:
        rec = LOGIN_FAIL.get(ip)
        if not rec or now - rec[1] >= FAIL_WINDOW:
            LOGIN_FAIL[ip] = (1, now)
        else:
            LOGIN_FAIL[ip] = (rec[0] + 1, rec[1])


def clear_login_failure(ip):
    with FAIL_LOCK:
        LOGIN_FAIL.pop(ip, None)


def get_cookie(header, name):
    if not header:
        return None
    for part in header.split(";"):
        part = part.strip()
        if part.startswith(name + "="):
            return part[len(name) + 1:]
    return None


# --------------------------------------------------------------------- 配置与加密凭据
def read_kv(path):
    try:
        st = os.stat(path)
        sig = (st.st_mtime_ns, st.st_size)
    except OSError:
        return {}
    with KV_LOCK:
        cached = KV_CACHE.get(path)
        if cached and cached[0] == sig:
            return dict(cached[1])
    d = {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                # 忽略 bash 数组行，如 L1_PATHS=(
                k, v = line.split("=", 1)
                k = k.strip()
                if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", k):
                    continue
                v = v.strip()
                if v.startswith("("):
                    continue
                if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
                    v = v[1:-1]
                d[k] = v
    except OSError:
        pass
    with KV_LOCK:
        KV_CACHE[path] = (sig, d)
    return dict(d)


def have_key():
    return os.path.exists(SECRETS_KEY) and os.path.exists(SECRETS_ENC)


def read_secrets():
    """解密 secrets.enc（带 mtime 缓存）；密钥只在宿主本地，不入备份。"""
    try:
        st = os.stat(SECRETS_ENC)
        sig = (st.st_mtime_ns, st.st_size)
    except OSError:
        return {}
    with SEC_LOCK:
        if SEC_CACHE["sig"] == sig:
            return dict(SEC_CACHE["data"])
    data = {}
    if os.path.exists(SECRETS_KEY):
        try:
            p = subprocess.run(
                ["openssl"] + SEC_OPTS + ["-d", "-pass", "file:" + SECRETS_KEY, "-in", SECRETS_ENC],
                capture_output=True,
                timeout=15,
            )
            if p.returncode == 0:
                for line in p.stdout.decode("utf-8", "replace").splitlines():
                    line = line.strip()
                    if not line or line.startswith("#") or "=" not in line:
                        continue
                    k, v = line.split("=", 1)
                    k = k.strip()
                    v = v.strip()
                    if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
                        v = v[1:-1]
                    data[k] = v
        except Exception:
            pass
    with SEC_LOCK:
        SEC_CACHE.update(sig=sig, data=data)
    return dict(data)


def write_secrets(d):
    if not os.path.exists(SECRETS_KEY):
        raise RuntimeError("缺少 secrets.key，无法加密写入")
    body = "".join("%s=%s\n" % (k, v) for k, v in d.items())
    sec_dir = os.path.dirname(os.path.abspath(SECRETS_ENC))
    fd, tmpin = tempfile.mkstemp(prefix=".sec-", dir=sec_dir)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(body)
        try:
            os.chmod(tmpin, 0o600)
        except OSError:
            pass
        tmpout = SECRETS_ENC + ".tmp"
        p = subprocess.run(
            ["openssl"] + SEC_OPTS + ["-salt", "-pass", "file:" + SECRETS_KEY, "-in", tmpin, "-out", tmpout],
            capture_output=True,
            timeout=20,
        )
        if p.returncode != 0:
            raise RuntimeError(p.stderr.decode("utf-8", "replace")[:200])
        try:
            os.chmod(tmpout, 0o600)
        except OSError:
            pass
        os.replace(tmpout, SECRETS_ENC)
    finally:
        try:
            os.unlink(tmpin)
        except OSError:
            pass
    with SEC_LOCK:
        SEC_CACHE.update(sig=None, data={})


def _to_int(val, default):
    try:
        return int(val)
    except (TypeError, ValueError):
        return default


def cfg():
    c = read_kv(BAK_CONF)
    d = read_kv(DASH_CONF)
    s = read_secrets()
    return {
        "ol_url": c.get("OL_URL", "http://127.0.0.1:5244").rstrip("/"),
        "ol_token": s.get("OL_TOKEN") or c.get("OL_TOKEN", ""),
        "ol_user": s.get("OL_USER") or c.get("OL_USER", ""),
        "ol_pass": s.get("OL_PASS") or c.get("OL_PASS", ""),
        "dest": c.get("DEST", ""),
        "keep": _to_int(c.get("KEEP", "4"), 4),
        "skip_l3": c.get("SKIP_L3", "1") == "1",
        "encrypt_archives": c.get("ENCRYPT_ARCHIVES", "0") == "1",
        "auto_discover": c.get("AUTO_DISCOVER", "1") == "1",
        "sqlite_snapshot": c.get("SQLITE_SNAPSHOT", "1") == "1",
        "notify_on": c.get("NOTIFY_ON", "fail"),
        "notify_tg_token": s.get("NOTIFY_TG_TOKEN") or c.get("NOTIFY_TG_TOKEN", ""),
        "notify_tg_chat_id": s.get("NOTIFY_TG_CHAT_ID") or c.get("NOTIFY_TG_CHAT_ID", ""),
        "notify_tg_api_base": (c.get("NOTIFY_TG_API_BASE") or "https://api.telegram.org").rstrip("/"),
        "notify_webhook_url": s.get("NOTIFY_WEBHOOK_URL") or c.get("NOTIFY_WEBHOOK_URL", ""),
        "bind": d.get("BIND", "127.0.0.1"),
        "port": _to_int(d.get("PORT", "8787"), 8787),
        "token": d.get("TOKEN") or s.get("DASH_TOKEN", ""),
        "user": d.get("AUTH_USER", "admin"),
        "pass_hash": d.get("AUTH_PASS_HASH", ""),
        "ttl": _to_int(d.get("SESSION_TTL", "43200"), 43200),
        "allow": d.get("ALLOW_CIDRS", "127.0.0.0/8,172.16.0.0/12"),
        "trust_proxy": d.get("TRUST_PROXY_HEADERS", "1") != "0",
    }


def client_allowed(ip):
    """严格基于 TCP peer IP 做白名单放行（绝不信任客户端伪造的请求头）。"""
    try:
        addr = ipaddress.ip_address(ip)
    except ValueError:
        return False
    for part in cfg()["allow"].split(","):
        part = part.strip()
        if not part:
            continue
        try:
            if addr in ipaddress.ip_network(part, strict=False):
                return True
        except ValueError:
            continue
    return False


def extract_real_ip(peer_ip, headers, trust_proxy=True):
    """在已通过 ALLOW_CIDRS 校验的前提下，提取反代透传的真实客户端 IP 用于限速与审计。"""
    if not trust_proxy:
        return peer_ip
    xri = (headers.get("X-Real-IP") or "").strip()
    if xri:
        try:
            ipaddress.ip_address(xri)
            return xri
        except ValueError:
            pass
    xff = (headers.get("X-Forwarded-For") or "").strip()
    if xff:
        first = xff.split(",")[0].strip()
        try:
            ipaddress.ip_address(first)
            return first
        except ValueError:
            pass
    return peer_ip


# --------------------------------------------------------------------- 外部锁探测
def probe_external_lock():
    """探测 /root/.vpsbak/.lock 是否被外部 cron / CLI 持有。"""
    if fcntl is None or not os.path.exists(LOCK_FILE):
        return None
    fd = None
    try:
        fd = os.open(LOCK_FILE, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(fd, fcntl.LOCK_UN)
            return None
        except BlockingIOError:
            os.lseek(fd, 0, os.SEEK_SET)
            raw = os.read(fd, 256).decode("utf-8", "replace").strip()
            parts = raw.split("\t")
            pid = int(parts[0]) if parts and parts[0].isdigit() else None
            action = parts[1] if len(parts) > 1 and parts[1] else "external"
            started = float(parts[2]) if len(parts) > 2 and parts[2].isdigit() else None
            return {"pid": pid, "action": action, "started": started}
    except OSError:
        return None
    finally:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass


def disk_usage_info():
    target = STAGE_ROOT if os.path.exists(STAGE_ROOT) else (
        os.path.dirname(STAGE_ROOT) if os.path.exists(os.path.dirname(STAGE_ROOT)) else "/"
    )
    try:
        du = shutil.disk_usage(target)
        return {
            "path": target,
            "total": du.total,
            "used": du.used,
            "free": du.free,
            "used_pct": round((du.used / du.total) * 100, 1) if du.total else 0.0,
        }
    except OSError:
        return None


# --------------------------------------------------------------------- OpenList 客户端
def ol_login():
    c = cfg()
    if not (c["ol_user"] and c["ol_pass"]):
        return ""
    payload = json.dumps({"username": c["ol_user"], "password": c["ol_pass"]}).encode()
    req = urllib.request.Request(
        c["ol_url"] + "/api/auth/login",
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            d = json.loads(r.read().decode())
        tok = ((d.get("data") or {}).get("token")) or ""
        if tok:
            with OL_LOCK:
                OL_AUTH.update(token=tok, exp=time.time() + 47 * 3600, mode="login", err="")
            return tok
        with OL_LOCK:
            OL_AUTH["err"] = str(d.get("message"))[:120]
    except Exception as e:
        with OL_LOCK:
            OL_AUTH["err"] = str(e)[:120]
    return ""


def ol_token(force=False):
    with OL_LOCK:
        tok, exp = OL_AUTH["token"], OL_AUTH["exp"]
    if not force and tok and exp > time.time() + 300:
        return tok
    tok = ol_login()
    if tok:
        return tok
    c = cfg()
    with OL_LOCK:
        OL_AUTH.update(token=c["ol_token"], exp=time.time() + 300, mode="static")
    return c["ol_token"]


def ol_post(endpoint, payload):
    c = cfg()
    d = {}
    for attempt in (0, 1):
        tok = ol_token(force=(attempt > 0))
        req = urllib.request.Request(
            c["ol_url"] + endpoint,
            data=json.dumps(payload).encode(),
            headers={"Authorization": tok, "Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=25) as r:
            d = json.loads(r.read().decode())
        if d.get("code") == 401 and attempt == 0 and c["ol_user"]:
            continue
        return d
    return d


def ol_fetch_text(remote_path):
    r = ol_post("/api/fs/get", {"path": remote_path, "password": ""})
    if r.get("code") != 200:
        raise RuntimeError(r.get("message", "get failed"))
    raw_url = (r.get("data") or {}).get("raw_url")
    if not raw_url:
        raise RuntimeError("missing raw_url")
    req = urllib.request.Request(raw_url, headers={"Authorization": ol_token()})
    with urllib.request.urlopen(req, timeout=25) as resp:
        return resp.read().decode("utf-8", "replace")


def get_manifest(run):
    if not RUN_RE.match(run or ""):
        raise ValueError("bad run name")
    with CACHE_LOCK:
        cached = MANIFEST_CACHE.get(run)
        if cached is not None:
            return cached
    c = cfg()
    path = "%s/runs/%s/MANIFEST.json" % (c["dest"], run)
    data = json.loads(ol_fetch_text(path))
    with CACHE_LOCK:
        if len(MANIFEST_CACHE) > 64:
            MANIFEST_CACHE.clear()
        MANIFEST_CACHE[run] = data
    return data


def _summarize_manifest(m):
    archives = m.get("archives") or []
    summary = m.get("summary") or {}
    total = summary.get("total_bytes")
    up = summary.get("uploaded_bytes")
    cp = summary.get("copied_bytes")
    if total is None:
        total = sum(int(a.get("size") or 0) for a in archives)
        cp = sum(int(a.get("size") or 0) for a in archives if a.get("via") == "copy")
        up = total - cp
    ratio = summary.get("copy_ratio")
    if ratio is None:
        ratio = round(cp / total, 4) if total else 0.0
    return {
        "has_manifest": True,
        "duration_sec": m.get("duration_sec"),
        "encrypted": bool(m.get("encrypted", False)),
        "fail_count": int(m.get("fail_count") or 0),
        "archive_count": len(archives),
        "l3_count": len(m.get("l3") or []),
        "uploaded_bytes": int(up or 0),
        "copied_bytes": int(cp or 0),
        "copy_ratio": float(ratio or 0.0),
        "sqlite_count": int(summary.get("sqlite_count") or 0),
        "created": m.get("created"),
    }


def list_batches(force_refresh=False):
    c = cfg()
    if not c["dest"]:
        return []
    now = time.time()
    if not force_refresh:
        with CACHE_LOCK:
            if BATCHES_CACHE["data"] is not None and (now - BATCHES_CACHE["ts"]) < BATCHES_TTL:
                return BATCHES_CACHE["data"]
    try:
        r = ol_post(
            "/api/fs/list",
            {"path": c["dest"] + "/runs", "page": 1, "per_page": 200, "refresh": True},
        )
    except Exception as e:
        return [{"error": str(e)}]

    dirs = [it.get("name", "") for it in ((r.get("data") or {}).get("content") or []) if it.get("is_dir")]
    dirs.sort(reverse=True)

    def inspect_run(name):
        files, size = 0, 0
        has_manifest = False
        try:
            rr = ol_post(
                "/api/fs/list",
                {"path": c["dest"] + "/runs/" + name, "page": 1, "per_page": 500, "refresh": False},
            )
            for f in (rr.get("data") or {}).get("content") or []:
                if not f.get("is_dir"):
                    files += 1
                    size += int(f.get("size") or 0)
                    if f.get("name") == "MANIFEST.json":
                        has_manifest = True
        except Exception:
            pass
        item = {
            "name": name,
            "files": files,
            "bytes": size,
            "has_manifest": has_manifest,
            "duration_sec": None,
            "encrypted": False,
            "fail_count": 0,
            "archive_count": 0,
            "l3_count": 0,
            "uploaded_bytes": size,
            "copied_bytes": 0,
            "copy_ratio": 0.0,
            "sqlite_count": 0,
            "created": None,
        }
        if has_manifest and RUN_RE.match(name):
            try:
                m = get_manifest(name)
                item.update(_summarize_manifest(m))
            except Exception:
                pass
        return item

    if dirs:
        with ThreadPoolExecutor(max_workers=min(4, len(dirs))) as ex:
            out = list(ex.map(inspect_run, dirs))
    else:
        out = []

    with CACHE_LOCK:
        BATCHES_CACHE.update(ts=time.time(), data=out)
    return out


def ol_status():
    c = cfg()
    out = {
        "url": c["ol_url"],
        "mode": "unknown",
        "ok": False,
        "user": "",
        "err": "",
        "has_login_creds": bool(c["ol_user"] and c["ol_pass"]),
    }
    try:
        tok = ol_token()
        req = urllib.request.Request(c["ol_url"] + "/api/me", headers={"Authorization": tok})
        with urllib.request.urlopen(req, timeout=10) as r:
            d = json.loads(r.read().decode())
        if d.get("code") == 200:
            out.update(ok=True, user=(d.get("data") or {}).get("username", ""))
            with OL_LOCK:
                out["mode"] = OL_AUTH["mode"]
        else:
            out["err"] = str(d.get("message"))[:120]
            if d.get("code") == 401 and not c["ol_user"]:
                out["err"] = "令牌已失效，请更新令牌或配置 OL_USER/OL_PASS"
    except Exception as e:
        out["err"] = str(e)[:120]
    return out


def set_static_token(newtok):
    lines = []
    if os.path.exists(BAK_CONF):
        with open(BAK_CONF, "r", encoding="utf-8") as f:
            lines = f.readlines()
    out, found = [], False
    for line in lines:
        if line.startswith("OL_TOKEN="):
            out.append("OL_TOKEN=%s\n" % newtok)
            found = True
        else:
            out.append(line)
    if not found:
        out.append("OL_TOKEN=%s\n" % newtok)
    tmp = BAK_CONF + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.writelines(out)
    try:
        os.chmod(tmp, 0o600)
    except OSError:
        pass
    os.replace(tmp, BAK_CONF)
    with KV_LOCK:
        KV_CACHE.pop(BAK_CONF, None)
    with OL_LOCK:
        OL_AUTH.update(token="", exp=0.0, mode="")


# --------------------------------------------------------------------- 报告与日志
def read_reports():
    """优先读取本地最新报告（META_ROOT/latest），缺失时回退到远端最新批次。"""
    latest_dir = os.path.join(META_ROOT, "latest")
    names = ("coverage.md", "inventory.md", "pm2-apps.md")
    result = {"stamp": "", "source": "local", "files": {}}

    stamp_file = os.path.join(latest_dir, ".stamp")
    if os.path.isfile(stamp_file):
        try:
            with open(stamp_file, "r", encoding="utf-8") as f:
                result["stamp"] = f.read().strip()
        except OSError:
            pass

    for fn in names:
        p = os.path.join(latest_dir, fn)
        if os.path.isfile(p):
            try:
                with open(p, "r", encoding="utf-8", errors="replace") as f:
                    result["files"][fn] = f.read()
            except OSError:
                result["files"][fn] = ""

    # 若本地尚无报告，尝试从远端最新批次读取
    if not any(result["files"].values()):
        c = cfg()
        batches = list_batches()
        if batches and "name" in batches[0] and c["dest"]:
            run = batches[0]["name"]
            result["stamp"] = run
            result["source"] = "remote"
            for fn in names:
                try:
                    result["files"][fn] = ol_fetch_text("%s/runs/%s/%s" % (c["dest"], run, fn))
                except Exception:
                    result["files"][fn] = ""
    return result


def tail_log(n=300, level="ALL", query=""):
    try:
        size = os.path.getsize(LOG_FILE)
        with open(LOG_FILE, "rb") as f:
            f.seek(max(0, size - 512 * 1024))
            data = f.read().decode("utf-8", "replace")
        raw_lines = data.splitlines()
    except OSError:
        return {"size": 0, "total_lines": 0, "entries": [], "lines": []}

    lvl_want = (level or "ALL").upper()
    q_low = (query or "").strip().lower()
    entries = []
    for ln in raw_lines:
        m = LOG_LINE_RE.match(ln)
        if m:
            ts, lvl, msg = m.group(1), m.group(2).upper(), m.group(3)
        else:
            ts, lvl, msg = "", "INFO", ln
        if lvl_want != "ALL" and lvl != lvl_want:
            continue
        if q_low and q_low not in ln.lower():
            continue
        entries.append({"ts": ts, "level": lvl, "msg": msg, "raw": ln})

    sliced = entries[-n:]
    return {
        "size": size,
        "total_lines": len(raw_lines),
        "filtered_lines": len(entries),
        "entries": sliced,
        "lines": [e["raw"] for e in sliced],
    }


# --------------------------------------------------------------------- Crontab 管理
def validate_cron_expr(expr):
    """严格校验 5 段标准 cron 表达式，拒绝一切 shell 元字符。"""
    parts = (expr or "").strip().split()
    if len(parts) != 5:
        return False, "Cron 表达式必须包含 5 段（分 时 日 月 周）"
    ranges = [(0, 59, "分钟"), (0, 23, "小时"), (1, 31, "日期"), (1, 12, "月份"), (0, 7, "星期")]
    for tok, (lo, hi, label) in zip(parts, ranges):
        if not CRON_TOKEN_RE.fullmatch(tok):
            return False, "%s字段包含非法字符: %s" % (label, tok)
        for seg in tok.split(","):
            if not seg:
                return False, "%s字段格式错误" % label
            step_parts = seg.split("/")
            if len(step_parts) > 2:
                return False, "%s步长格式错误" % label
            if len(step_parts) == 2:
                if not step_parts[1].isdigit() or int(step_parts[1]) < 1 or int(step_parts[1]) > hi:
                    return False, "%s步长超范围" % label
            base = step_parts[0]
            if base == "*":
                continue
            if "-" in base:
                ab = base.split("-")
                if len(ab) != 2 or not ab[0].isdigit() or not ab[1].isdigit():
                    return False, "%s区间格式错误" % label
                a, b = int(ab[0]), int(ab[1])
                if a < lo or b > hi or a > b:
                    return False, "%s区间超出 %d-%d" % (label, lo, hi)
            else:
                if not base.isdigit():
                    return False, "%s数值格式错误" % label
                v = int(base)
                if v < lo or v > hi:
                    return False, "%s数值超出 %d-%d" % (label, lo, hi)
    return True, " ".join(parts)


def parse_vpsbak_cron(crontab_text):
    """从 crontab 文本中解析 vpsbak.sh 定时任务行。"""
    for raw in (crontab_text or "").splitlines():
        s = raw.strip()
        if not s:
            continue
        disabled = False
        body = s
        if s.startswith("# vpsbak-disabled:"):
            disabled = True
            body = s[len("# vpsbak-disabled:"):].strip()
        elif s.startswith("#"):
            continue
        if "vpsbak.sh" not in body:
            continue
        parts = body.split()
        if len(parts) < 6:
            continue
        sched = " ".join(parts[:5])
        rest = " ".join(parts[5:])
        action = "all"
        for k, flag in CRON_ACTIONS.items():
            if flag in rest:
                action = k
                break
        return {
            "found": True,
            "enabled": not disabled,
            "schedule": sched,
            "action": action,
            "raw_line": raw,
        }
    return {"found": False, "enabled": False, "schedule": "0 3 * * 0", "action": "all", "raw_line": ""}


def update_vpsbak_cron_text(crontab_text, enabled, schedule, action):
    """纯函数：安全替换 crontab 文本中的 vpsbak.sh 行，不改动其他任务。"""
    ok, clean_sched = validate_cron_expr(schedule)
    if not ok:
        raise ValueError(clean_sched)
    if action not in CRON_ACTIONS:
        raise ValueError("不支持的定时动作: %s" % action)
    cmd = "%s %s %s >/dev/null 2>&1" % (clean_sched, VPSBAK, CRON_ACTIONS[action])
    new_line = cmd if enabled else ("# vpsbak-disabled: " + cmd)

    lines = (crontab_text or "").splitlines()
    out = []
    replaced = False
    has_path = False
    for ln in lines:
        s = ln.strip()
        if s.startswith("PATH="):
            has_path = True
        is_vpsbak = ("vpsbak.sh" in s and (not s.startswith("#") or s.startswith("# vpsbak-disabled:")))
        if is_vpsbak:
            if not replaced:
                out.append(new_line)
                replaced = True
            continue
        out.append(ln)
    if not replaced:
        if not has_path:
            out.append(CRON_PATH_LINE)
        out.append(new_line)
    return "\n".join(out).rstrip("\n") + "\n"


def get_cron_status():
    presets = [
        {"label": "每周日 03:00（推荐）", "schedule": "0 3 * * 0"},
        {"label": "每天 03:00", "schedule": "0 3 * * *"},
        {"label": "每 3 天 04:00", "schedule": "0 4 */3 * *"},
        {"label": "每周三、日 03:30", "schedule": "30 3 * * 0,3"},
        {"label": "每月 1 日 03:00", "schedule": "0 3 1 * *"},
    ]
    if not shutil.which("crontab"):
        return {
            "supported": False,
            "enabled": False,
            "schedule": "0 3 * * 0",
            "action": "all",
            "raw_line": "",
            "presets": presets,
            "err": "当前系统未检测到 crontab 命令",
        }
    p = subprocess.run(["crontab", "-l"], capture_output=True, text=True, timeout=10)
    text = p.stdout if p.returncode == 0 else ""
    info = parse_vpsbak_cron(text)
    info.update(supported=True, presets=presets)
    return info


def save_cron_schedule(enabled, schedule, action):
    if not shutil.which("crontab"):
        raise RuntimeError("当前系统未检测到 crontab 命令")
    p = subprocess.run(["crontab", "-l"], capture_output=True, text=True, timeout=10)
    cur = p.stdout if p.returncode == 0 else ""
    updated = update_vpsbak_cron_text(cur, bool(enabled), schedule, action)
    p2 = subprocess.run(["crontab", "-"], input=updated, capture_output=True, text=True, timeout=10)
    if p2.returncode != 0:
        raise RuntimeError(p2.stderr.strip()[:200] or "写入 crontab 失败")
    return get_cron_status()


# --------------------------------------------------------------------- 通知状态与测试
def notify_status():
    c = cfg()
    tg_ok = bool(c["notify_tg_token"] and c["notify_tg_chat_id"])
    wh_url = c["notify_webhook_url"]
    wh_host = ""
    if wh_url:
        try:
            wh_host = urllib.parse.urlparse(wh_url).netloc
        except Exception:
            wh_host = "configured"
    chat = c["notify_tg_chat_id"]
    chat_mask = (chat[:3] + "***" + chat[-2:]) if len(chat) > 6 else ("***" if chat else "")
    return {
        "notify_on": c["notify_on"],
        "telegram_configured": tg_ok,
        "tg_chat_id_masked": chat_mask,
        "webhook_configured": bool(wh_url),
        "webhook_host": wh_host,
    }


def send_test_notify():
    c = cfg()
    host = platform.node() or "vps"
    ts = time.strftime("%Y-%m-%d %H:%M:%S")
    msg = "这是一条来自 vpsdash %s 的测试通知（%s）。" % (VERSION, ts)
    title = "[vpsbak] %s · TEST" % host
    results = []

    if c["notify_tg_token"] and c["notify_tg_chat_id"]:
        url = "%s/bot%s/sendMessage" % (c["notify_tg_api_base"], c["notify_tg_token"])
        body = json.dumps({
            "chat_id": c["notify_tg_chat_id"],
            "text": title + "\n" + msg,
            "disable_web_page_preview": True,
        }).encode()
        try:
            req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"}, method="POST")
            with urllib.request.urlopen(req, timeout=15) as r:
                d = json.loads(r.read().decode())
            results.append({"channel": "telegram", "ok": bool(d.get("ok")), "detail": "ok" if d.get("ok") else str(d)[:120]})
        except Exception as e:
            results.append({"channel": "telegram", "ok": False, "detail": str(e)[:120]})

    if c["notify_webhook_url"]:
        body = json.dumps({
            "tool": "vpsbak",
            "version": VERSION,
            "host": host,
            "status": "test",
            "text": "%s: %s" % (title, msg),
            "content": "%s: %s" % (title, msg),
            "message": msg,
        }).encode()
        try:
            req = urllib.request.Request(
                c["notify_webhook_url"],
                data=body,
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=15) as r:
                ok = 200 <= r.status < 300
                results.append({"channel": "webhook", "ok": ok, "detail": "HTTP %d" % r.status})
        except Exception as e:
            results.append({"channel": "webhook", "ok": False, "detail": str(e)[:120]})

    if not results:
        return {"ok": False, "error": "尚未在配置或 secrets.enc 中配置任何通知通道（Telegram / Webhook）", "results": []}
    return {"ok": all(r["ok"] for r in results), "results": results}


# --------------------------------------------------------------------- 任务执行
def start_job(act):
    if act not in ACTIONS:
        raise ValueError("动作不在白名单: %s" % act)
    with LOCK:
        if STATE["running"]:
            raise ConflictError("已有面板任务在运行：%s" % STATE["action"])
        ext = probe_external_lock()
        if ext is not None:
            raise ConflictError("已有外部任务正在运行（%s，PID %s）" % (ext["action"], ext["pid"] or "?"))
        STATE.update(running=True, action=act, started=time.time(), finished=None, exit=None, pid=None)
    threading.Thread(target=_worker, args=(act,), daemon=True).start()


def _worker(act):
    env = dict(os.environ)
    env["PATH"] = (
        "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:"
        "/root/.local/share/fnm/aliases/default/bin:/root/.local/bin:"
        + env.get("PATH", "")
    )
    rc = -1
    try:
        p = subprocess.Popen(
            [VPSBAK] + ACTIONS[act],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            stdin=subprocess.DEVNULL,
            env=env,
            cwd="/",
            start_new_session=True,
        )
        with LOCK:
            STATE["pid"] = p.pid
        rc = p.wait()
    except Exception:
        rc = -1
    with LOCK:
        STATE.update(running=False, exit=rc, finished=time.time())
    # 任务结束后失效批次缓存
    with CACHE_LOCK:
        BATCHES_CACHE["ts"] = 0.0


# --------------------------------------------------------------------- 静态文件与 HTTP 服务
def load_static_file(rel_path):
    """安全加载 WEB_DIR 下的静态资源，禁止路径穿越。"""
    clean = rel_path.lstrip("/")
    if not clean or clean == "index.html":
        clean = "index.html"
    if ".." in clean.split("/") or clean.startswith("."):
        return None, None
    full = os.path.abspath(os.path.join(WEB_DIR, clean))
    root = os.path.abspath(WEB_DIR)
    if not (full == root or full.startswith(root + os.sep)):
        return None, None
    if not os.path.isfile(full):
        return None, None
    ctype, _ = mimetypes.guess_type(full)
    if full.endswith(".js"):
        ctype = "application/javascript; charset=utf-8"
    elif full.endswith(".css"):
        ctype = "text/css; charset=utf-8"
    elif full.endswith(".html"):
        ctype = "text/html; charset=utf-8"
    elif full.endswith(".svg"):
        ctype = "image/svg+xml"
    else:
        ctype = ctype or "application/octet-stream"
    with open(full, "rb") as f:
        return f.read(), ctype


class QuietThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def handle_error(self, request, client_address):
        exc_type = sys.exc_info()[0]
        if exc_type in (ConnectionResetError, BrokenPipeError, TimeoutError, ConnectionAbortedError):
            return
        super().handle_error(request, client_address)


class Handler(BaseHTTPRequestHandler):
    server_version = "vpsdash/" + VERSION
    protocol_version = "HTTP/1.1"

    def _send(self, code, body, ctype="application/json; charset=utf-8", extra=None, cache="no-store"):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; "
            "script-src 'self'; connect-src 'self'; frame-ancestors 'none'",
        )
        self.send_header("Cache-Control", cache)
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _json(self, obj, code=200, extra=None):
        self._send(code, json.dumps(obj, ensure_ascii=False), extra=extra)

    def _sid(self):
        return get_cookie(self.headers.get("Cookie"), COOKIE_NAME)

    def _authed(self):
        if session_user(self._sid()):
            return True
        c = cfg()
        hdr = self.headers.get("Authorization", "")
        tok = hdr[7:] if hdr.startswith("Bearer ") else ""
        return bool(c["token"] and tok and hmac.compare_digest(tok, c["token"]))

    def _body(self):
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            return {}
        if n <= 0 or n > 65536:
            return {}
        try:
            return json.loads(self.rfile.read(n).decode("utf-8"))
        except Exception:
            return {}

    def _cookie_secure(self):
        return "Secure" if (self.headers.get("X-Forwarded-Proto") or "").lower() == "https" else ""

    def _query(self):
        if "?" not in self.path:
            return {}
        qs = urllib.parse.parse_qs(self.path.split("?", 1)[1], keep_blank_values=True)
        return {k: v[0] for k, v in qs.items()}

    def _require_csrf(self):
        if self.headers.get("X-Requested-With") != "fetch":
            self._json({"error": "缺少 X-Requested-With 请求头，拒绝跨站请求"}, 400)
            return False
        return True

    def log_message(self, fmt, *args):
        pass

    # ---------- GET ----------
    def do_GET(self):
        path = self.path.split("?")[0]
        if not client_allowed(self.client_address[0]):
            return self._send(403, "forbidden: 请通过受信任的反向代理访问\n", "text/plain; charset=utf-8")

        if path == "/healthz":
            return self._json({"ok": True, "version": VERSION})

        # 静态资源（登录页与前端模块）
        if path in ("/", "/index.html") or path.startswith("/assets/"):
            rel = "index.html" if path in ("/", "/index.html") else path[len("/assets/"):]
            data, ctype = load_static_file(rel)
            if data is None:
                return self._send(404, "not found\n", "text/plain; charset=utf-8")
            cache = "no-store" if rel == "index.html" else "public, max-age=300"
            return self._send(200, data, ctype, cache=cache)

        if not self._authed():
            return self._json({"error": "unauthorized"}, 401)

        if path == "/api/session":
            return self._json({
                "user": session_user(self._sid()) or "token",
                "host": platform.node(),
                "version": VERSION,
                "active_sessions": active_session_count(),
            })

        if path == "/api/status":
            c = cfg()
            now = time.time()
            with LOCK:
                st = dict(STATE)
            external = False
            if not st["running"]:
                ext = probe_external_lock()
                if ext is not None:
                    external = True
                    st.update(running=True, action=ext["action"], pid=ext["pid"], started=ext["started"])
            st.update(
                external=external,
                host=platform.node(),
                version=VERSION,
                elapsed=round(now - st["started"], 1) if (st["running"] and st["started"]) else None,
                dest=c["dest"],
                keep=c["keep"],
                skip_l3=c["skip_l3"],
                encrypt_archives=c["encrypt_archives"],
                auto_discover=c["auto_discover"],
                sqlite_snapshot=c["sqlite_snapshot"],
                restore_bin=RESTORE_BIN,
                disk=disk_usage_info(),
                active_sessions=active_session_count(),
            )
            return self._json(st)

        if path == "/api/log":
            q = self._query()
            n = max(20, min(2000, _to_int(q.get("n"), 300)))
            return self._json(tail_log(n=n, level=q.get("level", "ALL"), query=q.get("q", "")))

        if path == "/api/log/download":
            try:
                size = os.path.getsize(LOG_FILE)
                with open(LOG_FILE, "rb") as f:
                    f.seek(max(0, size - 2 * 1024 * 1024))
                    raw = f.read()
            except OSError:
                raw = b""
            return self._send(
                200,
                raw,
                "text/plain; charset=utf-8",
                extra={"Content-Disposition": 'attachment; filename="vpsbak.log"'},
            )

        if path == "/api/batches":
            q = self._query()
            return self._json(list_batches(force_refresh=(q.get("refresh") == "1")))

        if path == "/api/olstatus":
            return self._json(ol_status())

        if path == "/api/manifest":
            run = self._query().get("run", "")
            try:
                return self._json(get_manifest(run))
            except Exception as e:
                return self._json({"error": str(e)}, 400)

        if path == "/api/reports":
            return self._json(read_reports())

        if path == "/api/cron":
            return self._json(get_cron_status())

        if path == "/api/notify":
            return self._json(notify_status())

        return self._json({"error": "not found"}, 404)

    # ---------- POST ----------
    def do_POST(self):
        path = self.path.split("?")[0]
        if not client_allowed(self.client_address[0]):
            return self._send(403, "forbidden: 请通过受信任的反向代理访问\n", "text/plain; charset=utf-8")

        if path == "/api/login":
            c = cfg()
            ip = extract_real_ip(self.client_address[0], self.headers, c["trust_proxy"])
            allowed, retry_after = check_rate_limit(ip)
            if not allowed:
                return self._json(
                    {"error": "尝试次数过多，请 %d 秒后再试" % retry_after, "retry_after": retry_after},
                    429,
                )
            body = self._body()
            u = str(body.get("username") or "")
            p = str(body.get("password") or "")
            ok = (
                hmac.compare_digest(u, c["user"])
                and bool(c["pass_hash"])
                and verify_password(p, c["pass_hash"])
            )
            if not ok:
                record_login_failure(ip)
                time.sleep(0.4)
                return self._json({"error": "用户名或密码错误"}, 401)
            clear_login_failure(ip)
            sid = new_session(c["user"], c["ttl"], ip=ip, ua=self.headers.get("User-Agent", ""))
            ck = "%s=%s; Path=/; HttpOnly; SameSite=Strict; Max-Age=%d%s" % (
                COOKIE_NAME,
                sid,
                c["ttl"],
                ("; " + self._cookie_secure()) if self._cookie_secure() else "",
            )
            return self._json({"ok": True, "user": c["user"]}, extra={"Set-Cookie": ck})

        if path == "/api/logout":
            drop_session(self._sid())
            ck = "%s=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0" % COOKIE_NAME
            return self._json({"ok": True}, extra={"Set-Cookie": ck})

        if not self._authed():
            return self._json({"error": "unauthorized"}, 401)

        if path == "/api/run":
            if not self._require_csrf():
                return
            act = (self._body() or {}).get("action", "")
            try:
                start_job(act)
                return self._json({"ok": True, "action": act})
            except ConflictError as e:
                return self._json({"error": str(e)}, 409)
            except ValueError as e:
                return self._json({"error": str(e)}, 400)
            except Exception as e:
                return self._json({"error": str(e)}, 500)

        if path == "/api/oltoken":
            if not self._require_csrf():
                return
            t = str((self._body() or {}).get("token") or "").strip()
            if not re.fullmatch(r"[A-Za-z0-9._\-]{20,300}", t):
                return self._json({"error": "令牌格式不合法（只允许字母数字和 . _ -，20~300 位）"}, 400)
            try:
                if have_key():
                    sd = read_secrets()
                    sd["OL_TOKEN"] = t
                    write_secrets(sd)
                else:
                    set_static_token(t)
                with OL_LOCK:
                    OL_AUTH.update(token="", exp=0.0, mode="")
            except Exception as e:
                return self._json({"error": "写入失败: %s" % e}, 500)
            st = ol_status()
            if st.get("has_login_creds") and st.get("mode") == "login":
                st["note"] = "静态令牌已保存；当前配置了 OL_USER/OL_PASS，系统仍优先使用账号自动登录换新 JWT。"
            return self._json(st)

        if path == "/api/cron":
            if not self._require_csrf():
                return
            body = self._body() or {}
            try:
                res = save_cron_schedule(
                    enabled=bool(body.get("enabled", True)),
                    schedule=str(body.get("schedule") or ""),
                    action=str(body.get("action") or "all"),
                )
                return self._json(res)
            except ValueError as e:
                return self._json({"error": str(e)}, 400)
            except Exception as e:
                return self._json({"error": str(e)}, 500)

        if path == "/api/notify/test":
            if not self._require_csrf():
                return
            res = send_test_notify()
            return self._json(res, 200 if res.get("ok") else 400)

        if path == "/api/sessions/revoke-all":
            if not self._require_csrf():
                return
            body = self._body() or {}
            keep = self._sid() if body.get("keep_current", True) else None
            removed = revoke_all_sessions(keep_sid=keep)
            return self._json({"ok": True, "removed": removed, "active_sessions": active_session_count()})

        return self._json({"error": "not found"}, 404)


def main():
    c = cfg()
    if not c["pass_hash"]:
        raise SystemExit("dash.conf 缺少 AUTH_PASS_HASH，拒绝启动")
    binds = [b.strip() for b in c["bind"].split(",") if b.strip()] or ["127.0.0.1"]
    servers = []
    for b in binds:
        try:
            srv = QuietThreadingHTTPServer((b, c["port"]), Handler)
        except OSError as e:
            print("绑定 %s:%s 失败: %s" % (b, c["port"], e), flush=True)
            continue
        servers.append(srv)
        print("vpsdash %s listening on %s:%s (web=%s)" % (VERSION, b, c["port"], WEB_DIR), flush=True)
    if not servers:
        raise SystemExit("没有任何地址绑定成功")
    for srv in servers[1:]:
        threading.Thread(target=srv.serve_forever, daemon=True).start()
    servers[0].serve_forever()


if __name__ == "__main__":
    main()

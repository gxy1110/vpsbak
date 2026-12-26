#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""vpsdash v2.0 单元测试与 HTTP 集成测试（纯标准库，跨平台可运行）"""
import http.client
import json
import os
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC_DIR = os.path.join(REPO_ROOT, "src")
sys.path.insert(0, SRC_DIR)

import vpsdash  # noqa: E402


class MockOpenListHandler(BaseHTTPRequestHandler):
    """模拟 OpenList API 与通用 Webhook 端点。"""
    webhook_hits = []

    def log_message(self, fmt, *args):
        pass

    def _json(self, obj, code=200):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/api/me":
            return self._json({"code": 200, "data": {"username": "tester"}})
        if self.path == "/raw/manifest":
            return self._json({
                "tool": "vpsbak",
                "version": "3.0.0",
                "stamp": "2026-12-20_030001",
                "host": "demo-vps",
                "created": "2026-12-20T03:00:01+08:00",
                "duration_sec": 124,
                "encrypted": False,
                "fail_count": 0,
                "archives": [
                    {"file": "L1-sys.tar.zst", "size": 1200000, "sha256": "a" * 64, "via": "copy"},
                    {"file": "L2b-svc.tar.zst", "size": 48000000, "sha256": "b" * 64, "via": "upload"},
                ],
                "l3": [],
                "failures": [],
                "summary": {
                    "total_bytes": 49200000,
                    "uploaded_bytes": 48000000,
                    "copied_bytes": 1200000,
                    "copy_ratio": 0.0244,
                    "sqlite_count": 5,
                },
            })
        return self._json({"code": 404}, 404)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(n).decode("utf-8")) if n else {}

        if self.path == "/webhook":
            MockOpenListHandler.webhook_hits.append(body)
            return self._json({"ok": True})

        if self.path == "/api/auth/login":
            return self._json({"code": 200, "data": {"token": "mock_jwt_token_1234567890"}})

        if self.path == "/api/fs/list":
            p = body.get("path", "")
            if p.endswith("/runs"):
                return self._json({
                    "code": 200,
                    "data": {"content": [{"name": "2026-12-20_030001", "is_dir": True, "size": 0}]},
                })
            if p.endswith("/2026-12-20_030001"):
                return self._json({
                    "code": 200,
                    "data": {
                        "content": [
                            {"name": "L1-sys.tar.zst", "is_dir": False, "size": 1200000},
                            {"name": "L2b-svc.tar.zst", "is_dir": False, "size": 48000000},
                            {"name": "MANIFEST.json", "is_dir": False, "size": 900},
                        ]
                    },
                })
            return self._json({"code": 200, "data": {"content": []}})

        if self.path == "/api/fs/get":
            host, port = self.server.server_address
            return self._json({
                "code": 200,
                "data": {"raw_url": f"http://{host}:{port}/raw/manifest", "size": 900},
            })

        return self._json({"code": 404}, 404)


class TestVpsdashUnit(unittest.TestCase):
    def test_password_hash_and_verify(self):
        h = vpsdash.hash_password("S3cur3!Pass", iterations=10000)
        self.assertTrue(h.startswith("pbkdf2_sha256$10000$"))
        self.assertTrue(vpsdash.verify_password("S3cur3!Pass", h))
        self.assertFalse(vpsdash.verify_password("wrong", h))
        self.assertFalse(vpsdash.verify_password("x", "invalid-spec"))

    def test_rate_limit_window_resets_properly(self):
        ip = "198.51.100.42"
        vpsdash.clear_login_failure(ip)
        t0 = 10000.0
        for _ in range(vpsdash.FAIL_LIMIT):
            vpsdash.record_login_failure(ip, now=t0)
        ok, retry = vpsdash.check_rate_limit(ip, now=t0 + 10)
        self.assertFalse(ok)
        self.assertGreater(retry, 0)

        # 超过 10 分钟窗口后应自动清零并允许重新尝试
        ok2, retry2 = vpsdash.check_rate_limit(ip, now=t0 + vpsdash.FAIL_WINDOW + 1)
        self.assertTrue(ok2)
        self.assertEqual(retry2, 0)

        # 清零后再次失败只计 1 次，不会立刻锁定
        vpsdash.record_login_failure(ip, now=t0 + vpsdash.FAIL_WINDOW + 2)
        ok3, _ = vpsdash.check_rate_limit(ip, now=t0 + vpsdash.FAIL_WINDOW + 3)
        self.assertTrue(ok3)
        vpsdash.clear_login_failure(ip)

    def test_extract_real_ip(self):
        self.assertEqual(
            vpsdash.extract_real_ip("172.18.0.2", {"X-Real-IP": "203.0.113.9"}, True),
            "203.0.113.9",
        )
        self.assertEqual(
            vpsdash.extract_real_ip("172.18.0.2", {"X-Forwarded-For": "203.0.113.8, 172.18.0.2"}, True),
            "203.0.113.8",
        )
        self.assertEqual(
            vpsdash.extract_real_ip("172.18.0.2", {"X-Real-IP": "not-an-ip"}, True),
            "172.18.0.2",
        )
        self.assertEqual(
            vpsdash.extract_real_ip("172.18.0.2", {"X-Real-IP": "203.0.113.9"}, False),
            "172.18.0.2",
        )

    def test_cron_validation_and_update(self):
        for valid in ("0 3 * * 0", "*/15 * * * *", "30 4 */3 1-12 0,3", "0 0 1 * *"):
            ok, _ = vpsdash.validate_cron_expr(valid)
            self.assertTrue(ok, f"should accept {valid}")

        for bad in (
            "0 3 * *",
            "60 3 * * 0",
            "0 24 * * 0",
            "0 3 * * 0; rm -rf /",
            "0 3 * * `id`",
            "0 3 * * 8",
        ):
            ok, _ = vpsdash.validate_cron_expr(bad)
            self.assertFalse(ok, f"should reject {bad}")

        base = "0 */4 * * * /usr/bin/python3 /opt/job.py\n"
        added = vpsdash.update_vpsbak_cron_text(base, True, "0 3 * * 0", "all")
        self.assertIn("/opt/job.py", added)
        self.assertIn("PATH=", added)
        self.assertIn("0 3 * * 0 ", added)

        parsed = vpsdash.parse_vpsbak_cron(added)
        self.assertTrue(parsed["found"])
        self.assertTrue(parsed["enabled"])
        self.assertEqual(parsed["schedule"], "0 3 * * 0")
        self.assertEqual(parsed["action"], "all")

        disabled = vpsdash.update_vpsbak_cron_text(added, False, "30 2 * * *", "cfg")
        parsed2 = vpsdash.parse_vpsbak_cron(disabled)
        self.assertTrue(parsed2["found"])
        self.assertFalse(parsed2["enabled"])
        self.assertEqual(parsed2["schedule"], "30 2 * * *")
        self.assertEqual(parsed2["action"], "cfg")

    def test_static_file_path_traversal_blocked(self):
        data, ctype = vpsdash.load_static_file("index.html")
        self.assertIsNotNone(data)
        self.assertIn("text/html", ctype)

        for bad in ("../vpsdash.py", "../../README.md", ".hidden", "a/../../vpsdash.py"):
            d, _ = vpsdash.load_static_file(bad)
            self.assertIsNone(d, f"traversal must be blocked: {bad}")

    def test_shell_scripts_lf_endings(self):
        for rel in ("src/vpsbak.sh", "src/restore.sh", "install.sh"):
            with open(os.path.join(REPO_ROOT, rel), "rb") as f:
                raw = f.read()
            self.assertNotIn(b"\r\n", raw, f"{rel} must use LF line endings")
            self.assertTrue(raw.startswith(b"#!/usr/bin/env bash\n"))


class TestVpsdashHTTPIntegration(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.mock_ol = HTTPServer(("127.0.0.1", 0), MockOpenListHandler)
        cls.ol_port = cls.mock_ol.server_address[1]
        threading.Thread(target=cls.mock_ol.serve_forever, daemon=True).start()

        cls.bak_conf = os.path.join(cls.tmp.name, "vpsbak.conf")
        cls.dash_conf = os.path.join(cls.tmp.name, "dash.conf")
        cls.log_file = os.path.join(cls.tmp.name, "vpsbak.log")
        cls.meta_root = os.path.join(cls.tmp.name, "meta")
        os.makedirs(os.path.join(cls.meta_root, "latest"), exist_ok=True)

        with open(cls.bak_conf, "w", encoding="utf-8") as f:
            f.write(
                f"OL_URL=http://127.0.0.1:{cls.ol_port}\n"
                "OL_USER=tester\n"
                "OL_PASS=secret\n"
                "DEST=/115/backups/vps-demo\n"
                "KEEP=4\n"
                "NOTIFY_ON=always\n"
                f"NOTIFY_WEBHOOK_URL=http://127.0.0.1:{cls.ol_port}/webhook\n"
            )
        pw_hash = vpsdash.hash_password("admin1234", iterations=10000)
        with open(cls.dash_conf, "w", encoding="utf-8") as f:
            f.write(
                "BIND=127.0.0.1\n"
                "AUTH_USER=admin\n"
                f"AUTH_PASS_HASH={pw_hash}\n"
                "ALLOW_CIDRS=127.0.0.0/8\n"
                "TRUST_PROXY_HEADERS=1\n"
            )
        with open(cls.log_file, "w", encoding="utf-8") as f:
            f.write(
                "2026-12-20 03:00:01 [INFO ] ===== vpsbak 3.0.0 action=all =====\n"
                "2026-12-20 03:00:10 [WARN ] 某路径跳过\n"
                "2026-12-20 03:00:20 [ERROR] 测试错误行\n"
            )
        with open(os.path.join(cls.meta_root, "latest", "coverage.md"), "w", encoding="utf-8") as f:
            f.write("# 覆盖报告\n\n- `/etc`\n")
        with open(os.path.join(cls.meta_root, "latest", ".stamp"), "w", encoding="utf-8") as f:
            f.write("2026-12-20_030001\n")

        cls._orig = (
            vpsdash.BAK_CONF,
            vpsdash.DASH_CONF,
            vpsdash.LOG_FILE,
            vpsdash.META_ROOT,
            vpsdash.SECRETS_ENC,
            vpsdash.SECRETS_KEY,
        )
        vpsdash.BAK_CONF = cls.bak_conf
        vpsdash.DASH_CONF = cls.dash_conf
        vpsdash.LOG_FILE = cls.log_file
        vpsdash.META_ROOT = cls.meta_root
        vpsdash.SECRETS_ENC = os.path.join(cls.tmp.name, "missing.enc")
        vpsdash.SECRETS_KEY = os.path.join(cls.tmp.name, "missing.key")
        vpsdash.KV_CACHE.clear()
        vpsdash.BATCHES_CACHE.update(ts=0.0, data=None)
        vpsdash.MANIFEST_CACHE.clear()
        vpsdash.OL_AUTH.update(token="", exp=0.0, mode="", err="")

        cls.srv = vpsdash.QuietThreadingHTTPServer(("127.0.0.1", 0), vpsdash.Handler)
        cls.port = cls.srv.server_address[1]
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()
        cls.srv.server_close()
        cls.mock_ol.shutdown()
        cls.mock_ol.server_close()
        (
            vpsdash.BAK_CONF,
            vpsdash.DASH_CONF,
            vpsdash.LOG_FILE,
            vpsdash.META_ROOT,
            vpsdash.SECRETS_ENC,
            vpsdash.SECRETS_KEY,
        ) = cls._orig
        cls.tmp.cleanup()

    def _req(self, method, path, body=None, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        hdrs = dict(headers or {})
        payload = None
        if body is not None:
            payload = json.dumps(body).encode("utf-8")
            hdrs.setdefault("Content-Type", "application/json")
        conn.request(method, path, body=payload, headers=hdrs)
        resp = conn.getresponse()
        raw = resp.read()
        resp_hdrs = dict(resp.getheaders())
        conn.close()
        return resp.status, resp_hdrs, raw

    def _login(self):
        code, hdrs, _ = self._req("POST", "/api/login", {"username": "admin", "password": "admin1234"})
        self.assertEqual(code, 200)
        cookie = hdrs["Set-Cookie"].split(";")[0]
        return cookie

    def test_full_api_flow(self):
        # Health & static assets + security headers
        code, hdrs, raw = self._req("GET", "/healthz")
        self.assertEqual(code, 200)
        self.assertEqual(hdrs.get("X-Frame-Options"), "DENY")
        self.assertIn("default-src 'self'", hdrs.get("Content-Security-Policy", ""))

        code, _, raw = self._req("GET", "/")
        self.assertEqual(code, 200)
        self.assertIn(b"vpsbak", raw)

        code, _, _ = self._req("GET", "/assets/app.css")
        self.assertEqual(code, 200)
        code, _, _ = self._req("GET", "/assets/app.js")
        self.assertEqual(code, 200)

        # Unauthenticated blocked
        code, _, _ = self._req("GET", "/api/status")
        self.assertEqual(code, 401)

        # Bad password fails
        code, _, _ = self._req("POST", "/api/login", {"username": "admin", "password": "wrong"})
        self.assertEqual(code, 401)

        # Good login
        cookie = self._login()
        auth_hdr = {"Cookie": cookie, "X-Requested-With": "fetch"}

        # Status & Batches & Manifest
        code, _, raw = self._req("GET", "/api/status", headers=auth_hdr)
        self.assertEqual(code, 200)
        st = json.loads(raw)
        self.assertEqual(st["version"], vpsdash.VERSION)
        self.assertEqual(st["keep"], 4)

        code, _, raw = self._req("GET", "/api/batches?refresh=1", headers=auth_hdr)
        self.assertEqual(code, 200)
        batches = json.loads(raw)
        self.assertEqual(len(batches), 1)
        self.assertEqual(batches[0]["sqlite_count"], 5)
        self.assertAlmostEqual(batches[0]["copy_ratio"], 0.0244, places=3)

        code, _, raw = self._req("GET", "/api/manifest?run=2026-12-20_030001", headers=auth_hdr)
        self.assertEqual(code, 200)
        self.assertEqual(len(json.loads(raw)["archives"]), 2)

        # Structured log filtering
        code, _, raw = self._req("GET", "/api/log?level=ERROR", headers=auth_hdr)
        self.assertEqual(code, 200)
        lg = json.loads(raw)
        self.assertEqual(len(lg["entries"]), 1)
        self.assertEqual(lg["entries"][0]["level"], "ERROR")

        # Reports
        code, _, raw = self._req("GET", "/api/reports", headers=auth_hdr)
        self.assertEqual(code, 200)
        rep = json.loads(raw)
        self.assertIn("/etc", rep["files"]["coverage.md"])

        # CSRF enforced on POST
        code, _, _ = self._req("POST", "/api/notify/test", {}, headers={"Cookie": cookie})
        self.assertEqual(code, 400)

        # Webhook test succeeds
        MockOpenListHandler.webhook_hits.clear()
        code, _, raw = self._req("POST", "/api/notify/test", {}, headers=auth_hdr)
        self.assertEqual(code, 200)
        self.assertTrue(json.loads(raw)["ok"])
        self.assertEqual(len(MockOpenListHandler.webhook_hits), 1)

        # Session revocation keeps current session
        other_cookie = self._login()
        code, _, raw = self._req("POST", "/api/sessions/revoke-all", {"keep_current": True}, headers=auth_hdr)
        self.assertEqual(code, 200)
        self.assertGreaterEqual(json.loads(raw)["removed"], 1)

        code, _, _ = self._req("GET", "/api/status", headers={"Cookie": other_cookie})
        self.assertEqual(code, 401)
        code, _, _ = self._req("GET", "/api/status", headers=auth_hdr)
        self.assertEqual(code, 200)


if __name__ == "__main__":
    unittest.main()

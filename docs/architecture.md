# 架构说明

## 组件总览

| 组件 | 版本 | 职责 |
|---|---|---|
| `src/vpsbak.sh` | 3.0.0 | 主备份引擎：发现 → SQLite 快照 → 确定性打包 → 可选加密 → 复制/上传 → 清单 → 裁剪 → 通知 |
| `src/restore.sh` | 2.0.0 | 分阶段灾难恢复引擎：`env / verify / l1 / l2 / l3 / up`，兼容加密与 v2/v3 归档 |
| `src/vpsdash.py` | 2.0.0 | Web 控制面板后端（纯 Python 3 标准库，无第三方依赖） |
| `src/web/` | 2.0.0 | 零构建静态运维控制台（`index.html` / `app.css` / `app.js`） |
| `install.sh` | — | 幂等安装与升级脚本 |

## 备份分层设计

| 归档产物 | 内容 | 稳定性策略 |
|---|---|---|
| `L1-sys.tar.zst` | `/etc`、crontab、自定义系统路径（排除密钥与活跃 SQLite） | 剥离时间戳元数据，未改动即可命中服务端复制 |
| `L1-meta.tar.zst` | 运行时快照（`system.txt`、`docker-inspect.json`、`compose-dirs.txt`、`custom-units.txt`、`coverage.md`、`inventory.md`、`pm2-apps.md`） | 体积仅数十 KB，每次独立上传 |
| `L2a-pm2.tar.zst` | 应用与 pm2 运行时栈（排除 `pids/`、`*.sock`、`pm2.log*`、`dump.pm2*`、`__pycache__`） | 排除运行态高频变动文件，提升服务端复制命中率 |
| `L2a-pm2dump.tar.zst` | 仅 `$PM2_HOME/dump.pm2` | 单独成小包 |
| `L2b-svc.tar.zst` | Docker Compose 配置与服务数据（排除 `*.swp`、NPM 访问日志、SQLite 与 WAL/SHM） | 排除活跃库与日志，静态大包更易命中复制 |
| `L2b-volumes-<vol>.tar.zst` | 每个 Docker named volume 独立一包 | 按卷粒度独立命中复制 |
| `L2c-extra.tar.zst` | 自动发现补入的未覆盖路径（按需生成） | 自动补漏 |
| `L2-sqlite.tar.zst` | Python `sqlite3.backup()` 生成的全部活跃 SQLite 一致性快照 | 完整保留原路径、权限与属主，恢复时校验完整性 |
| `L3/<name>/L3-<name>-<bucket>.tar.zst` | 大目录固定分桶哈希增量（默认 16 桶） | 仅重传签名与内容发生变化的桶 |

> 开启 `ENCRYPT_ARCHIVES=1` 后，所有归档后缀为 `.tar.zst.enc`，同时 `MANIFEST.json` 记录 `plain_sha256` 以便在加密状态下继续命中服务端复制。

## 远端目录结构

```text
<DEST>/
├── runs/
│   └── 2026-12-20_030001/
│       ├── L1-sys.tar.zst(.enc)
│       ├── L1-meta.tar.zst(.enc)
│       ├── L2a-pm2.tar.zst(.enc)
│       ├── L2a-pm2dump.tar.zst(.enc)
│       ├── L2b-svc.tar.zst(.enc)
│       ├── L2b-volumes-<volume>.tar.zst(.enc)
│       ├── L2c-extra.tar.zst(.enc)       # 存在自动发现路径时生成
│       ├── L2-sqlite.tar.zst(.enc)       # 存在 SQLite 快照时生成
│       ├── MANIFEST.json                 # 含 archives(via/sha256/plain_sha256)、l3、summary、failures、duration_sec
│       ├── SHA256SUMS.txt
│       ├── coverage.md / inventory.md / pm2-apps.md
│       ├── vpsbak.sh / restore.sh
└── L3/
    └── <name>/
        ├── L3-<name>-000.tar.zst(.enc) ...
        └── .state                        # 每桶 file / sig / sha256 / plain_sha256 / files / bytes
```

## 单次运行流程（`--all`）

1. 获取 `flock` 独占锁（`/root/.vpsbak/.lock`），并写入 `PID\taction\tstart_epoch` 供面板感知。
2. 刷新 `pm2 save --force`。
3. 运行 `discover_extra` 扫描 pm2、Docker bind mount、Compose 项目、自定义 systemd unit 与 crontab 脚本。
4. 运行 `snapshot_sqlite` 使用 Python `sqlite3.Connection.backup()` 对 L1/L2 内所有 SQLite 库做在线一致性快照。
5. 生成系统元数据、`coverage.md`、`inventory.md`、`pm2-apps.md`（默认脱敏），并同步至 `$META_ROOT/latest/` 供面板读取。
6. 按分层确定性打包（`tar --sort=name | zstd`），可选 AES-256 加密。
7. 若未关闭 L3，对各 L3 目录按固定分桶做增量打包与上传。
8. 对比上一批次 `MANIFEST.json` 的 `sha256` / `plain_sha256`，一致则调用 OpenList `POST /api/fs/copy` 服务端复制，否则使用 `curl -T` 流式上传 `PUT /api/fs/put`（带 401 自动重登重试）。
9. 生成并上传 `MANIFEST.json`、`SHA256SUMS.txt` 与附属报告脚本，执行 `KEEP` 保留策略裁剪。
10. 清理本地暂存；如有任何失败项记录到 `FAIL_COUNT` 并以非 0 退出码结束，同时按 `NOTIFY_ON` 发送 Telegram / Webhook 通知。

## 安全模型

- **凭据隔离**：`secrets.enc` 密文可在备份中存在，但 `secrets.key` 与 `archive.key` 被强制排除在归档之外，且解密全程在内存中完成，不落明文临时文件。
- **面板访问控制**：
  - 严格基于 TCP peer IP 校验 `ALLOW_CIDRS`，公网直连返回 403。
  - 通过白名单的反代请求支持读取 `X-Real-IP` / `X-Forwarded-For` 做登录限速（10 次/10 分钟，窗口自动重置）。
  - Cookie 启用 `HttpOnly; SameSite=Strict`（HTTPS 反代自动附加 `Secure`），所有写入型 API 强制 `X-Requested-With: fetch`。
  - 响应头强制 `Content-Security-Policy`、`X-Frame-Options: DENY`、`X-Content-Type-Options: nosniff`。
  - 所有操作通过严格白名单与 `subprocess` 数组传参执行，`shell=False`；Crontab 写入对 5 段表达式做逐段范围校验。

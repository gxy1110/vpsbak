# 更新日志

## v3.0.0 / vpsdash v2.0.0 / restore v2.0.0

### 核心备份引擎（`vpsbak.sh` v3.0.0）
- **通用化与配置解耦**：默认路径全面通用化，打包前自动过滤不存在的路径，支持各层自定义排除数组（`L1_EXCLUDES` / `L2A_EXCLUDES` / `L2B_EXCLUDES`）。
- **SQLite 在线一致性快照**：通过 Python 内置 `sqlite3.Connection.backup()` 自动扫描并热备活跃 SQLite 数据库到独立归档 `L2-sqlite.tar.zst`，保留权限与属主，同时从 L1/L2 常规包中排除对应文件与 WAL/SHM，既保证一致性又大幅提升服务端复制命中率。
- **分层稳定性优化**：`L1-meta.tar.zst` 与 `L1-sys.tar.zst` 拆分；`tar` 启用 `--sort=name` 确定性排序；默认排除 `.pm2/{pids,*.sock,pm2.pid,pm2.log*,dump.pm2.bak,touch}`、`__pycache__`、NPM 日志与 WAL/SHM。
- **L3 固定分桶**：新增 `L3_FIXED_BUCKETS`（默认 16），避免目录体积跨阈值后全部桶重新洗牌重传。
- **可选归档加密**：新增 `ENCRYPT_ARCHIVES=0|1` 与 `ARCHIVE_KEY_FILE`，开启时使用 AES-256-CBC/PBKDF2 加密归档并记录 `plain_sha256`，加密模式下依然支持服务端复制去重。
- **安全与可靠性修复**：
  - `load_secrets()` 改为内存中解析 `openssl` 标准输出，不再写明文临时文件到磁盘。
  - `pm2-apps.md` 默认对敏感环境变量脱敏（`REDACT_PM2_ENV=1`）。
  - 引入全局 `FAIL_COUNT` 与 `FAIL_REASONS`，L3 / volume / 附属文件失败不再以退出码 `0` 静默吞错。
  - 修复 `do_check` 在 `ol_login` 前误报 `token 缺失`、`ol_upload` 缺少 401 重登重试、L3/volume 未检查 `PIPESTATUS`、JSON 字符串拼接注入等问题。
  - 自动发现新增自定义 `systemd` 单元与 `crontab` 脚本扫描，并将最新报告同步至 `META_ROOT/latest/`。
  - 内置 Telegram Bot 与通用 Webhook 结果通知（支持 `--test-notify`）。
  - 锁文件写入 `PID / action / timestamp` 供控制面板探测外部任务。

### 恢复脚本（`restore.sh` v2.0.0）
- **修复核心 Bug**：`--stage env` / `l3` / `up` 不再强制要求 `--src` 或 `--pull`；`stage_l2` 补全 `L2c-*.tar.zst*` 与 `L2-sqlite.tar.zst*` 恢复。
- **凭据与解密**：完整接入 `secrets.enc` 与账号密码登录（401 重试），新增 `--ol-token` / `--archive-key` 参数，透明支持 `.tar.zst.enc` 解密解包。
- **完整性保障**：SQLite 恢复前清理旧 WAL/SHM 并执行 `PRAGMA integrity_check`；L3 下载后按 `.state` 校验 SHA256；`stage_up` 动态读取备份记录的 Compose 目录与自定义 systemd 单元。

### Web 控制面板（`vpsdash.py` v2.0.0 + `src/web/`）
- **UI 全面重构**：前端拆分为零构建静态模块，采用 Linear/Vercel 风格极简运维控制台，支持深浅色切换与移动端自适应。
- **新增能力**：SVG 批次体积与服务端复制省流趋势图、滑出式 MANIFEST 详情抽屉、增强型日志终端（分级着色/搜索/暂停滚动/下载）、Markdown 报告在线渲染、Crontab 定时策略管理、恢复命令生成器、Telegram/Webhook 通知测试与一键会话吊销。
- **后端修复与加固**：反代场景支持读取 `X-Real-IP` / `X-Forwarded-For` 用于登录限速（同时白名单严格校验 TCP peer IP）；修复失败窗口到期不清零 Bug；新增 `flock` 外部锁探测（冲突返回 409）；静默处理客户端断连堆栈；修复前端重登定时器泄漏与强制滚底问题；新增严格 CSP 响应头。

---

## v2.1.0 / vpsdash v1.2.0 / restore v1.1.0
- 服务端复制去重（`/api/fs/copy`）、`dump.pm2` 独立打包、pm2/Docker 自动发现（L2c）、`secrets.enc` 凭据加密。
- 面板支持 PBKDF2 密码登录、会话 Cookie、来源网段白名单、OpenList 自动登录换 JWT。

## v2.0.0
- L3 改为确定性分桶增量；修复 `mawk` 32 位整数截断与 `curl` 流式上传 OOM 问题。

## v1.0.0
- 初版：L1/L2 打包、OpenList 上传、SHA256 清单、保留裁剪与基础 Web 面板。

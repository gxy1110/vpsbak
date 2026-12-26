# vpsbak — 分级 VPS 备份引擎与 Web 控制面板

轻量、零第三方运行时依赖的 Linux VPS 分级备份与恢复工具集：将系统配置、SQLite 数据库、pm2 应用栈、Docker Compose 服务与 Named Volumes、以及大目录增量分桶归档，经 **OpenList** 推送至 115 / WebDAV / 对象存储等后端，并附带基于纯 Python 标准库构建的现代运维控制面板。

## 核心特性

- **零外部运行时依赖**：仅需系统常见工具（`bash`、`tar`、`zstd`、`curl`、`jq`、`openssl`、`python3`），Web 面板无需 Node/npm 构建、无需 `pip install`。
- **分层归档 + 服务端复制去重**：
  - `L1-sys`（系统骨架）与 `L1-meta`（含时间戳元数据）拆分，结合 `tar --sort=name` 确定性打包，内容未变直接走 OpenList `/api/fs/copy` 服务端复制，节省上行带宽。
  - `L2a`（应用与 pm2 运行时，排除易变 pid/sock/logs，`dump.pm2` 独立打包）+ `L2b`（Docker Compose 服务与 Named Volumes）。
  - `L2c`（运行态自动发现）：自动扫描 pm2、Docker bind mount、Compose 项目、自定义 systemd unit 与 crontab 脚本，自动补入遗漏路径。
  - `L2-sqlite`（在线一致性快照）：使用 Python 内置 `sqlite3.Connection.backup()` 自动扫描并热备所有活跃 SQLite 数据库，保留原权限属主，恢复时自动清理旧 WAL/SHM 并执行 `PRAGMA integrity_check`。
  - `L3`（大目录固定分桶增量）：按路径确定性哈希分桶（默认固定 16 桶，避免目录增长跨越阈值导致洗牌重传），只重传内容变化的桶。
- **安全边界清晰**：
  - 敏感凭据支持 `AES-256-CBC / PBKDF2` 加密存储（`secrets.enc`），解密直接在内存中解析，不向磁盘写明文临时文件；密钥文件强制排除在 L1 归档外。
  - 支持可选归档全包加密（`ENCRYPT_ARCHIVES=1`，`restore.sh` 自动识别 `.tar.zst.enc` 解密）。
  - `pm2-apps.md` 默认对敏感环境变量值自动脱敏。
  - OpenList 优先使用账号密码按需换取 JWT，401 自动重登重试（同时兼容静态令牌）。
- **现代极简 Web 控制面板（`vpsdash` v2.0）**：
  - Linear / Vercel 风格深浅色可切换运维控制台，移动端自适应。
  - 实时任务状态 + 外部 `cron / CLI` 锁检测（避免并发冲突）。
  - 历史批次体积与服务端复制省流趋势 SVG 图表 + 批次详情抽屉（MANIFEST、SHA256 一键复制、去重标识）。
  - 增强型实时日志终端（级别着色、搜索过滤、暂停/跟随滚动、下载）。
  - 覆盖报告 / 资产清单 / PM2 清单在线 Markdown 渲染。
  - Crontab 定时策略可视化管理、恢复命令生成器、Telegram / Webhook 通知测试与一键会话吊销。

## 目录结构

```text
vpsbak/
├── install.sh                 # 一键安装/升级脚本（幂等，保留已有配置）
├── src/
│   ├── vpsbak.sh              # 主备份脚本 v3.0.0
│   ├── restore.sh             # 分阶段恢复脚本 v2.0.0
│   ├── vpsdash.py             # Web 控制面板服务端 v2.0.0（纯标准库）
│   └── web/                   # 零构建模块化前端（index.html / app.css / app.js）
├── config/
│   ├── vpsbak.conf.example    # 备份配置模板
│   ├── dash.conf.example      # 面板配置模板
│   └── secrets.env.example    # 加密凭据明文模板
├── deploy/
│   ├── vpsdash.service        # systemd 服务文件
│   └── README.md              # 详细部署与反向代理指南
├── docs/
│   ├── architecture.md        # 架构、分层、安全与恢复说明
│   ├── measured-findings.md   # OpenList / 115 传输特性实测数据
│   └── optimization-notes.md  # 优化记录与演进路线
└── tests/
    └── test_vpsdash.py        # 自动化单元测试套件
```

## 快速开始

### 1. 安装

```bash
git clone https://github.com/gxy1110/vpsbak.git
cd vpsbak
sudo ./install.sh
```

### 2. 配置

1. 编辑 `/etc/vpsbak/vpsbak.conf`，配置 `OL_URL`、`DEST` 以及你需要覆盖的 `L1_PATHS / L2A_PATHS / L2B_PATHS`。
2. 生成 Web 面板密码哈希并写入 `/etc/vpsbak/dash.conf` 的 `AUTH_PASS_HASH`：

```bash
cd /root/vpsbak
python3 -c "import vpsdash,getpass;print(vpsdash.hash_password(getpass.getpass()))"
```

3. （推荐）将 `OL_USER / OL_PASS / NOTIFY_TG_TOKEN` 等凭据加密写入 `/etc/vpsbak/secrets.enc`（详见 [deploy/README.md](deploy/README.md)）。
4. 启动面板服务并配置反向代理（Nginx / Caddy / Nginx Proxy Manager）：

```bash
systemctl enable --now vpsdash
```

### 3. 常用命令

```bash
/root/vpsbak/vpsbak.sh --check          # 自检工具、凭据、OpenList 连通性
/root/vpsbak/vpsbak.sh --discover       # 扫描运行态路径覆盖情况
/root/vpsbak/vpsbak.sh --all --dry-run  # 模拟全量运行
/root/vpsbak/vpsbak.sh --all            # 执行全量备份（L1 + L2 + L3 + 保留裁剪）
/root/vpsbak/vpsbak.sh --cfg            # 仅配置与服务层（L1 + L2）
/root/vpsbak/vpsbak.sh --files          # 仅 L3 大文件分桶增量
/root/vpsbak/vpsbak.sh --list           # 列出远端历史批次与 L3 镜像
/root/vpsbak/vpsbak.sh --prune          # 手动按 KEEP 策略裁剪旧批次
/root/vpsbak/vpsbak.sh --test-notify    # 发送测试通知
```

## 灾难恢复

```bash
# 1. 新机安装基础依赖（Debian / Ubuntu）
/root/vpsbak/restore.sh --stage env --yes

# 2. 从远端拉取指定批次并执行全流程恢复（verify -> l1 -> l2 -> up）
/root/vpsbak/restore.sh --pull 2026-12-20_030001 --stage all

# 3. 按需恢复 L3 大文件分桶
/root/vpsbak/restore.sh --stage l3
```

也可直接在 Web 面板「批次与恢复 → 恢复命令生成器」中可视化勾选批次与阶段，一键生成复制。

## 运行测试

```bash
python3 -m unittest discover -s tests -v
```

## 开源协议

[MIT License](LICENSE)

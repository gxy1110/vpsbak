# 优化记录与后续演进路线

## 已在 v3.0 / vpsdash v2.0 中完成的优化

### P0 · 正确性与可靠性（已解决）
- [x] **`restore.sh` 接入加密凭据与账号登录**：完整复用内存解析版 `load_secrets()` 与 `ol_login()`，支持 `--ol-token` / `--archive-key`。
- [x] **修复 `restore.sh` 关键缺陷**：修复 `--stage env/l3/up` 误要求 `--src/--pull` 的 Bug；补全 `L2c-extra` 与 `L2-sqlite` 恢复；动态读取备份记录的 Compose 目录与自定义 systemd 单元；L3 解包前校验 `.state` SHA256。
- [x] **退出码与失败汇总**：引入 `FAIL_COUNT` 与 `FAIL_REASONS`，任意层/卷/L3/附属文件失败均写入 `MANIFEST.json` 并返回非 0 退出码。
- [x] **SQLite 在线一致性快照**：使用 Python 内置 `sqlite3.Connection.backup()` 零外部依赖热备活跃库，恢复后自动执行 `PRAGMA integrity_check`。
- [x] **外部任务锁感知**：`vpsbak.sh` 写入锁元信息，`vpsdash.py` 通过 `flock` 非阻塞探测外部 cron/CLI 运行状态并返回 `409 Conflict`。

### P1 · 效率与增量能力（已解决）
- [x] **拆分易变文件提升服务端复制命中率**：分离 `L1-meta`、`L2-sqlite`、`L2a-pm2dump`，排除 `.pm2` 运行态 sock/pid/logs 与反代访问日志，启用 `tar --sort=name` 确定性打包。
- [x] **L3 固定分桶防洗牌**：新增 `L3_FIXED_BUCKETS=16`，目录增长不再触发全桶重排重传。
- [x] **上传 401 重登与管道校验**：`ol_upload` 支持 401 重登重试；L3 与 volume 打包严格检查 `PIPESTATUS`。

### P2 · 安全与防护（已解决）
- [x] **内存解密凭据**：`load_secrets()` 不再向 `/tmp` 写明文临时文件。
- [x] **敏感报告脱敏**：`pm2-apps.md` 默认遮蔽 `TOKEN/KEY/SECRET/PASS` 环境变量值。
- [x] **可选归档全包加密**：支持 `ENCRYPT_ARCHIVES=1`（AES-256-CBC/PBKDF2），并通过 `plain_sha256` 兼容服务端复制。
- [x] **面板安全加固**：反代真实 IP 限速、限速窗口到期重置、严格 CSP 与防点击劫持头、静默处理扫描断连堆栈、一键会话吊销。

### P3 · 控制面板与工程化（已解决）
- [x] **UI 全面重构**：模块化零构建前端，深浅色主题，SVG 体积与省流趋势图、批次详情抽屉、增强型日志终端、Markdown 报告在线渲染、Crontab 管理、恢复命令生成器、Telegram/Webhook 通知。
- [x] **自动化测试与一键安装脚本**：新增 `tests/test_vpsdash.py` 与幂等 `install.sh`。

---

## 未来可选演进方向

1. **干净容器/VM 端到端恢复演练 CI**：基于 Docker-in-Docker 或 QEMU 镜像自动验证 `restore.sh --stage all` 完整链路。
2. **大归档分片上传**：针对超大单层归档（> 1 GB）支持 `split` 分片与断点续传，降低弱网重传成本。
3. **多远端后端插件化**：在 OpenList 之外评估原生 S3 / WebDAV / restic 后端适配层。
4. **多用户与细粒度审计日志**：如需多人协作运维，可扩展只读观察者角色与持久化操作审计表。

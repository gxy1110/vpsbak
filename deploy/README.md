# 部署指南

适用环境：Debian 12 / Ubuntu 22.04+（root 权限），已安装 `tar`、`zstd`、`curl`、`jq`、`openssl`、`python3`（推荐 3.9+），并运行本机或内网可访问的 OpenList 服务。

## 1. 一键安装或升级

```bash
sudo ./install.sh
```

脚本会把程序与静态前端安装到 `/root/vpsbak/`，初始化 `/etc/vpsbak/`（权限 `700`），且**不会覆盖**已有的 `vpsbak.conf`、`dash.conf`、`secrets.*`。

## 2. 生成面板登录密码哈希

```bash
cd /root/vpsbak
python3 -c "import vpsdash,getpass;print(vpsdash.hash_password(getpass.getpass()))"
```

将输出结果整行填入 `/etc/vpsbak/dash.conf` 的 `AUTH_PASS_HASH=`。

## 3. 配置加密凭据（推荐）

准备临时明文文件（参考 `config/secrets.env.example`），加密生成 `/etc/vpsbak/secrets.enc` 并彻底删除明文文件：

```bash
umask 077
openssl rand -hex 32 > /etc/vpsbak/secrets.key
openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -salt \
    -pass file:/etc/vpsbak/secrets.key \
    -in /tmp/secrets.env -out /etc/vpsbak/secrets.enc
shred -u /tmp/secrets.env
chmod 600 /etc/vpsbak/secrets.key /etc/vpsbak/secrets.enc
```

> **重要**：`/etc/vpsbak/secrets.key`（以及启用归档加密时的 `/etc/vpsbak/archive.key`）已强制排除在 L1 归档外，不会上传至网盘。请务必在密码管理器中离线备份密钥。

## 4. 启动面板并配置反向代理

```bash
systemctl enable --now vpsdash
systemctl status vpsdash --no-pager
```

### 网络收紧建议

- 若反向代理（Nginx / Caddy）运行在宿主机，`/etc/vpsbak/dash.conf` 保持 `BIND=127.0.0.1`。
- 若反向代理运行在 Docker 容器中（如 Nginx Proxy Manager），可将 `BIND` 设为 `127.0.0.1,<docker网桥IP>`（例如 `127.0.0.1,172.17.0.1`），避免在公网网卡暴露 `8787` 端口。
- `ALLOW_CIDRS` 默认放行 `127.0.0.0/8,172.16.0.0/12`，同时开启 `TRUST_PROXY_HEADERS=1` 以便在反代后按真实客户端 IP 做登录防爆破限速。

### Nginx 反向代理参考

```nginx
location / {
    proxy_pass http://127.0.0.1:8787;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
}
```

## 5. 配置定时备份

可直接在 Web 面板 **「定时与通知」** 页面可视化启用/修改，或手工执行 `crontab -e`：

```cron
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/share/fnm/aliases/default/bin:/root/.local/bin
0 3 * * 0 /root/vpsbak/vpsbak.sh --all >/dev/null 2>&1
```

## 6. 上线前验证

```bash
/root/vpsbak/vpsbak.sh --check
/root/vpsbak/vpsbak.sh --discover
/root/vpsbak/vpsbak.sh --all --dry-run
```

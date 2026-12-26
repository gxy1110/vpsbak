#!/usr/bin/env bash
# =============================================================================
# install.sh -- 安装或升级 vpsbak 与 vpsdash Web 控制面板（幂等，保留已有配置）
# 用法: sudo ./install.sh [--prefix /root/vpsbak] [--no-service]
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREFIX="/root/vpsbak"
CONF_DIR="/etc/vpsbak"
INSTALL_SERVICE=1

while [ $# -gt 0 ]; do
    case "$1" in
        --prefix) PREFIX="$2"; shift;;
        --conf-dir) CONF_DIR="$2"; shift;;
        --no-service) INSTALL_SERVICE=0;;
        -h|--help)
            echo "用法: $0 [--prefix /root/vpsbak] [--conf-dir /etc/vpsbak] [--no-service]"
            exit 0;;
        *) echo "未知参数: $1" >&2; exit 1;;
    esac
    shift
done

if [ "$(id -u)" -ne 0 ]; then
    echo "请使用 root 权限运行 install.sh" >&2
    exit 1
fi

echo "==> 安装脚本与 Web 资源到 $PREFIX"
install -d -m 755 "$PREFIX" "$PREFIX/web"
install -m 755 "$REPO_DIR/src/vpsbak.sh" "$PREFIX/vpsbak.sh"
install -m 755 "$REPO_DIR/src/restore.sh" "$PREFIX/restore.sh"
install -m 755 "$REPO_DIR/src/vpsdash.py" "$PREFIX/vpsdash.py"
install -m 644 "$REPO_DIR/src/web/index.html" "$PREFIX/web/index.html"
install -m 644 "$REPO_DIR/src/web/app.css" "$PREFIX/web/app.css"
install -m 644 "$REPO_DIR/src/web/app.js" "$PREFIX/web/app.js"
install -m 644 "$REPO_DIR/README.md" "$PREFIX/README.md"

echo "==> 初始化配置目录 $CONF_DIR（已存在文件不会被覆盖）"
install -d -m 700 "$CONF_DIR"
[ -f "$CONF_DIR/vpsbak.conf" ] || install -m 600 "$REPO_DIR/config/vpsbak.conf.example" "$CONF_DIR/vpsbak.conf"
[ -f "$CONF_DIR/dash.conf" ]   || install -m 600 "$REPO_DIR/config/dash.conf.example" "$CONF_DIR/dash.conf"

if [ "$INSTALL_SERVICE" = "1" ] && command -v systemctl >/dev/null 2>&1; then
    echo "==> 安装 systemd 服务 vpsdash.service"
    sed "s|/root/vpsbak|$PREFIX|g" "$REPO_DIR/deploy/vpsdash.service" > /etc/systemd/system/vpsdash.service
    chmod 644 /etc/systemd/system/vpsdash.service
    systemctl daemon-reload
    if grep -q '^AUTH_PASS_HASH=pbkdf2_sha256\$' "$CONF_DIR/dash.conf" 2>/dev/null; then
        systemctl enable --now vpsdash
        systemctl restart vpsdash
        echo "==> vpsdash 服务已启动并重启生效"
    else
        echo "==> 提示: 请先在 $CONF_DIR/dash.conf 中设置 AUTH_PASS_HASH 后再执行 systemctl enable --now vpsdash"
    fi
fi

echo ""
echo "安装完成！下一步："
echo "  1. 编辑 $CONF_DIR/vpsbak.conf 与 $CONF_DIR/dash.conf"
echo "  2. 自检: $PREFIX/vpsbak.sh --check"
echo "  3. 扫描覆盖: $PREFIX/vpsbak.sh --discover"

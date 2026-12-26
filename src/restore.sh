#!/usr/bin/env bash
# =============================================================================
# restore.sh -- 从 OpenList / 本地批次目录恢复 VPS 备份
#
# 用法:
#   restore.sh --stage env --yes                              # 安装基础恢复依赖（Debian/Ubuntu）
#   restore.sh --pull 2026-12-20_030001 --stage all           # 从远端拉取批次并全流程恢复
#   restore.sh --src /root/restore/2026-12-20_030001          # 从本地目录全流程恢复
#   restore.sh --src DIR --stage verify                       # 仅校验 SHA256SUMS.txt
#   restore.sh --src DIR --stage l1                           # 恢复系统骨架（L1-sys + L1-meta）
#   restore.sh --src DIR --stage l2                           # 恢复 L2a/L2b/L2c/SQLite/Volumes
#   restore.sh --stage l3                                     # 从远端恢复 L3 大文件分桶
#   restore.sh --stage up                                     # 拉起 Docker Compose / systemd / pm2
#
# 可选参数:
#   --ol-token TOKEN       临时覆盖 OpenList 静态令牌
#   --archive-key FILE     指定加密归档解密密钥（默认 /etc/vpsbak/archive.key）
#   --with-firewall        L1 阶段同步恢复 iptables 规则
#   --yes | -y             跳过交互确认
#   -h | --help            显示帮助
#
# 版本: 2.0.0
# =============================================================================
set -uo pipefail

VER="2.0.0"
CONF="${VPSBAK_CONF:-/etc/vpsbak/vpsbak.conf}"
[ -r "$CONF" ] && . "$CONF"

SECRETS_ENC="${VPSBAK_SECRETS:-/etc/vpsbak/secrets.enc}"
SECRETS_KEY="${VPSBAK_SECRETS_KEY:-/etc/vpsbak/secrets.key}"

load_secrets() {
    [ -r "$SECRETS_ENC" ] && [ -r "$SECRETS_KEY" ] || return 0
    command -v openssl >/dev/null 2>&1 || return 0
    local plain line k v
    plain=$(openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 \
            -pass "file:$SECRETS_KEY" -in "$SECRETS_ENC" 2>/dev/null) || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" == *=* ]] || continue
        k="${line%%=*}"
        v="${line#*=}"
        k="${k//[[:space:]]/}"
        if [[ "$v" =~ ^\"(.*)\"$ ]]; then v="${BASH_REMATCH[1]}"
        elif [[ "$v" =~ ^\'(.*)\'$ ]]; then v="${BASH_REMATCH[1]}"; fi
        if [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
            printf -v "$k" '%s' "$v"
            export "$k"
        fi
    done <<< "$plain"
}
load_secrets

: "${OL_URL:=http://127.0.0.1:5244}"
: "${OL_TOKEN:=}"
: "${OL_USER:=}"
: "${OL_PASS:=}"
: "${DEST:=/backups/vps-$(hostname -s)}"
: "${PM2_HOME:=/root/.pm2}"
: "${ARCHIVE_KEY_FILE:=/etc/vpsbak/archive.key}"
: "${META_ROOT:=/root/.vpsbak/meta}"

SRC=""; STAGE="all"; ASSUME_YES=0; PULL=""
WITH_FIREWALL=0; CLI_OL_TOKEN=""
FAIL_COUNT=0

TMPD="$(mktemp -d /tmp/vpsrestore.XXXXXX)"
trap 'rm -rf "$TMPD"' EXIT

log() { printf '%s [%-5s] %s\n' "$(date '+%F %T')" "$1" "${*:2}"; }
die() { log ERROR "$*"; exit 1; }
confirm() { [ "$ASSUME_YES" = "1" ] && return 0; read -r -p "$1 [y/N] " a; [ "$a" = "y" ] || [ "$a" = "Y" ]; }
usage() { sed -n '2,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
    case "$1" in
        --src) SRC="$2"; shift;;
        --stage) STAGE="$2"; shift;;
        --pull) PULL="$2"; shift;;
        --ol-token) CLI_OL_TOKEN="$2"; shift;;
        --archive-key) ARCHIVE_KEY_FILE="$2"; shift;;
        --yes|-y) ASSUME_YES=1;;
        --with-firewall) WITH_FIREWALL=1;;
        -h|--help) usage;;
        *) die "未知参数 $1";;
    esac
    shift
done

[ -n "$CLI_OL_TOKEN" ] && OL_TOKEN="$CLI_OL_TOKEN"

# ---------------------------------------------------------------- OpenList 客户端
ol_login() {
    [ -n "$OL_USER" ] && [ -n "$OL_PASS" ] || return 1
    local r t
    r=$(curl -sS --connect-timeout 20 --max-time 30 \
        -X POST -H 'Content-Type: application/json' \
        --data-binary "$(jq -cn --arg u "$OL_USER" --arg p "$OL_PASS" '{username:$u,password:$p}')" \
        "${OL_URL}/api/auth/login" 2>/dev/null)
    t=$(printf '%s' "$r" | jq -r '.data.token // empty' 2>/dev/null)
    if [ -n "$t" ]; then
        OL_TOKEN="$t"
        log INFO "已用账号 $OL_USER 换取 OpenList 令牌"
        return 0
    fi
    return 1
}

ol_ready() {
    if [ -z "$CLI_OL_TOKEN" ] && [ -n "$OL_USER" ] && [ -n "$OL_PASS" ]; then
        ol_login || true
    fi
    [ -n "$OL_TOKEN" ] || die "缺少 OpenList 凭据（请配置 secrets.enc / OL_USER+OL_PASS / --ol-token）"
}

ol_api() {
    local m="$1" e="$2" d="${3:-}" resp
    if [ -n "$d" ]; then
        resp=$(curl -sS --max-time 120 -X "$m" -H "Authorization: ${OL_TOKEN}" \
            -H 'Content-Type: application/json' --data-binary "$d" "${OL_URL}${e}")
    else
        resp=$(curl -sS --max-time 120 -X "$m" -H "Authorization: ${OL_TOKEN}" "${OL_URL}${e}")
    fi
    if printf '%s' "$resp" | jq -e '.code==401' >/dev/null 2>&1; then
        if ol_login; then
            if [ -n "$d" ]; then
                resp=$(curl -sS --max-time 120 -X "$m" -H "Authorization: ${OL_TOKEN}" \
                    -H 'Content-Type: application/json' --data-binary "$d" "${OL_URL}${e}")
            else
                resp=$(curl -sS --max-time 120 -X "$m" -H "Authorization: ${OL_TOKEN}" "${OL_URL}${e}")
            fi
        fi
    fi
    printf '%s' "$resp"
}

ol_get_file() { # REMOTE LOCAL
    local rp="$1" lf="$2" meta url want got
    mkdir -p "$(dirname "$lf")"
    meta=$(ol_api POST /api/fs/get "$(jq -cn --arg p "$rp" '{path:$p,password:""}')")
    if ! printf '%s' "$meta" | jq -e '.code==200' >/dev/null 2>&1; then
        log ERROR "取不到远端元数据: $rp"; return 1
    fi
    url=$(printf '%s' "$meta" | jq -r '.data.raw_url // empty')
    [ -n "$url" ] || { log ERROR "无下载地址: $rp"; return 1; }
    want=$(printf '%s' "$meta" | jq -r '.data.size')
    curl -sSL --retry 3 --retry-delay 3 --connect-timeout 20 --max-time 7200 \
        -H "Authorization: ${OL_TOKEN}" -o "$lf" "$url" || { log ERROR "下载失败: $rp"; return 1; }
    got=$(stat -c %s "$lf" 2>/dev/null || echo -1)
    [ "$got" = "$want" ] || { log ERROR "尺寸不符 $rp 期望=$want 实际=$got"; return 1; }
    return 0
}

ol_pull_tree() { # REMOTE_DIR LOCAL_DIR
    local rd="$1" ld="$2" page=1
    mkdir -p "$ld"
    while :; do
        local resp
        resp=$(ol_api POST /api/fs/list "$(jq -cn --arg p "$rd" --argjson pg "$page" \
                '{path:$p,password:"",page:$pg,per_page:500,refresh:false}')")
        printf '%s' "$resp" | jq -e '.code==200' >/dev/null 2>&1 || { log ERROR "列目录失败 $rd"; return 1; }
        local n=0 nm isdir sz
        while IFS=$'\t' read -r nm isdir sz; do
            [ -z "$nm" ] && continue
            n=$((n+1))
            if [ "$isdir" = "true" ]; then
                ol_pull_tree "$rd/$nm" "$ld/$nm" || return 1
            else
                if [ -f "$ld/$nm" ] && [ "$(stat -c %s "$ld/$nm" 2>/dev/null || echo -1)" = "$sz" ]; then
                    continue
                fi
                log INFO "  下载 $rd/$nm"
                ol_get_file "$rd/$nm" "$ld/$nm" || return 1
            fi
        done < <(printf '%s' "$resp" | jq -r '.data.content[]? | "\(.name)\t\(.is_dir)\t\(.size // 0)"')
        [ "$n" -lt 500 ] && break
        page=$((page+1)); [ "$page" -gt 200 ] && break
    done
}

# ---------------------------------------------------------------- 归档解包（兼容加密与未加密）
stream_archive() { # ARCHIVE_FILE -> stdout tar stream
    local f="$1"
    if [[ "$f" == *.tar.zst.enc ]]; then
        [ -r "$ARCHIVE_KEY_FILE" ] || die "归档已加密但缺少解密密钥: $ARCHIVE_KEY_FILE（可用 --archive-key 指定）"
        openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 -pass "file:$ARCHIVE_KEY_FILE" -in "$f" | zstd -dc
    else
        zstd -dc "$f"
    fi
}

extract_abs_archive() { # ARCHIVE_FILE
    local f="$1"
    stream_archive "$f" | tar -P -xf - -C /
}

extract_rel_archive() { # ARCHIVE_FILE TARGET_DIR
    local f="$1" dst="$2"
    mkdir -p "$dst"
    stream_archive "$f" | tar -C "$dst" -xf -
}

# ---------------------------------------------------------------- 各阶段
stage_verify() {
    [ -f "$SRC/SHA256SUMS.txt" ] || { log WARN "无 SHA256SUMS.txt，跳过校验"; return 0; }
    log INFO "校验归档完整性"
    ( cd "$SRC" && sha256sum -c SHA256SUMS.txt ) || die "校验失败，归档可能损坏"
}

stage_l1() {
    local f=""
    for cand in "$SRC/L1-sys.tar.zst" "$SRC/L1-sys.tar.zst.enc"; do
        [ -f "$cand" ] && { f="$cand"; break; }
    done
    [ -n "$f" ] || die "缺少 L1-sys 归档（$SRC）"
    log INFO "恢复 $(basename "$f") -> /"
    extract_abs_archive "$f" || die "L1-sys 解包失败"

    for cand in "$SRC/L1-meta.tar.zst" "$SRC/L1-meta.tar.zst.enc"; do
        if [ -f "$cand" ]; then
            log INFO "恢复 $(basename "$cand") -> /"
            extract_abs_archive "$cand" || log WARN "L1-meta 解包失败"
        fi
    done

    systemctl daemon-reload 2>/dev/null || true
    if [ -f /var/spool/cron/crontabs/root ]; then
        crontab /var/spool/cron/crontabs/root 2>/dev/null && log INFO "crontab 已恢复"
    fi
    if [ "$WITH_FIREWALL" = "1" ] && [ -f /etc/iptables/rules.v4 ]; then
        confirm "将执行 iptables-restore，可能中断当前连接，继续？" && iptables-restore < /etc/iptables/rules.v4
    fi
    log INFO "L1 完成"
}

verify_sqlite_dbs() {
    command -v python3 >/dev/null 2>&1 || return 0
    local db
    for db in "$@"; do
        [ -f "$db" ] || continue
        if python3 -c "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); r=c.execute('PRAGMA integrity_check').fetchone(); c.close(); sys.exit(0 if r and r[0]=='ok' else 1)" "$db" 2>/dev/null; then
            log INFO "  SQLite 完整性校验通过: $db"
        else
            log ERROR "  SQLite 完整性校验失败: $db"
            FAIL_COUNT=$((FAIL_COUNT + 1))
        fi
    done
}

stage_l2() {
    local f
    # 恢复 L2a、L2b-svc 与自动发现的 L2c（支持加密/非加密）
    for f in "$SRC"/L2a-*.tar.zst "$SRC"/L2a-*.tar.zst.enc \
             "$SRC"/L2b-svc.tar.zst "$SRC"/L2b-svc.tar.zst.enc \
             "$SRC"/L2c-*.tar.zst "$SRC"/L2c-*.tar.zst.enc; do
        [ -f "$f" ] || continue
        log INFO "恢复 $(basename "$f") -> /"
        extract_abs_archive "$f" || die "$(basename "$f") 解包失败"
    done

    # 恢复 SQLite 一致性快照（先清理旧 WAL/SHM，再解压并做 PRAGMA integrity_check）
    for f in "$SRC"/L2-sqlite.tar.zst "$SRC"/L2-sqlite.tar.zst.enc; do
        [ -f "$f" ] || continue
        log INFO "恢复 $(basename "$f")（SQLite 一致性快照）"
        local -a db_list=()
        local rel abs
        while IFS= read -r rel; do
            rel="${rel#./}"
            [ -z "$rel" ] && continue
            [[ "$rel" == */ ]] && continue
            abs="/$rel"
            rm -f "${abs}-wal" "${abs}-shm" "${abs}-journal" 2>/dev/null || true
            db_list+=("$abs")
        done < <(stream_archive "$f" | tar -tf - 2>/dev/null)
        extract_rel_archive "$f" / || die "L2-sqlite 解包失败"
        if [ "${#db_list[@]}" -gt 0 ]; then
            verify_sqlite_dbs "${db_list[@]}"
        fi
    done

    # 恢复 Docker volumes
    for f in "$SRC"/L2b-volumes-*.tar.zst "$SRC"/L2b-volumes-*.tar.zst.enc; do
        [ -f "$f" ] || continue
        local base vol dst
        base=$(basename "$f")
        vol="${base#L2b-volumes-}"
        vol="${vol%.tar.zst.enc}"
        vol="${vol%.tar.zst}"
        dst="/var/lib/docker/volumes/$vol/_data"
        log INFO "恢复 volume $vol"
        command -v docker >/dev/null 2>&1 && docker volume create "$vol" >/dev/null 2>&1 || true
        if ! extract_rel_archive "$f" "$dst"; then
            log ERROR "volume $vol 解包失败"
            FAIL_COUNT=$((FAIL_COUNT + 1))
        fi
    done

    chmod 600 "$PM2_HOME/dump.pm2" 2>/dev/null || true
    log INFO "L2 完成"
}

stage_l3() {
    ol_ready
    log INFO "从 $DEST/L3 恢复大文件"
    local names name
    names=$(ol_api POST /api/fs/list "$(jq -cn --arg p "$DEST/L3" \
        '{path:$p,page:1,per_page:200,refresh:true}')" | jq -r '.data.content[]? | select(.is_dir) | .name')
    [ -z "$names" ] && { log WARN "远端 L3 为空"; return 0; }
    while IFS= read -r name; do
        [ -z "$name" ] && continue
        local rdir="$DEST/L3/$name" st="$TMPD/$name.state.json" src
        ol_get_file "$rdir/.state" "$st" || { log ERROR "$name 缺 .state，跳过"; FAIL_COUNT=$((FAIL_COUNT + 1)); continue; }
        src=$(jq -r '.src' "$st")
        log INFO "== $name -> $src ($(jq -r '.files' "$st") 个文件)"

        local parts p
        parts=$(ol_api POST /api/fs/list "$(jq -cn --arg p "$rdir" \
            '{path:$p,page:1,per_page:200,refresh:false}')" \
            | jq -r '.data.content[]? | select(.is_dir|not) | .name | select(test("\\.tar\\.zst(\\.enc)?$"))')
        while IFS= read -r p; do
            [ -z "$p" ] && continue
            local lf="$TMPD/$name/$p"
            log INFO "  下载 $p"
            if ! ol_get_file "$rdir/$p" "$lf"; then
                log ERROR "下载失败 $p"
                FAIL_COUNT=$((FAIL_COUNT + 1))
                continue
            fi
            # 若 .state 中记录了该桶的 sha256，先校验完整性再解包（兼容 v2 无 file 字段）
            local want_sha got_sha bkey
            bkey=$(printf '%s' "$p" | sed -E 's/^.*-([0-9]+)\.tar\.zst(\.enc)?$/\1/')
            want_sha=$(jq -r --arg fn "$p" --arg bk "$bkey" \
                '(.buckets[]? | select(.file==$fn) | .sha256) // .buckets[$bk].sha256 // empty' \
                "$st" 2>/dev/null | head -1)
            if [ -n "$want_sha" ] && [ "$want_sha" != "dry" ]; then
                got_sha=$(sha256sum "$lf" | cut -d' ' -f1)
                if [ "$got_sha" != "$want_sha" ]; then
                    log ERROR "SHA256 校验失败 $p (期望=$want_sha 实际=$got_sha)"
                    rm -f "$lf"
                    FAIL_COUNT=$((FAIL_COUNT + 1))
                    continue
                fi
            fi
            if ! extract_rel_archive "$lf" "$src"; then
                log ERROR "解包失败 $p"
                FAIL_COUNT=$((FAIL_COUNT + 1))
            fi
            rm -f "$lf"
        done <<< "$parts"
        log INFO "  $name 恢复完成"
    done <<< "$names"
    log INFO "L3 完成"
}

stage_up() {
    confirm "即将启动 Docker Compose 栈、systemd 服务与 pm2，继续？" || { log INFO "已取消"; return 0; }

    # 1. 动态收集 compose 目录（优先读备份记录的 compose-dirs.txt，兜底扫描 /root/docker-compose/*/）
    if command -v docker >/dev/null 2>&1; then
        systemctl enable --now docker 2>/dev/null || true
        local -a compose_dirs=()
        local latest_meta=""
        latest_meta=$(ls -1dt "$META_ROOT"/*/compose-dirs.txt 2>/dev/null | head -1 || true)
        if [ -n "$latest_meta" ] && [ -r "$latest_meta" ]; then
            while IFS= read -r d; do
                [ -n "$d" ] && [ -d "$d" ] && compose_dirs+=("$d")
            done < "$latest_meta"
        fi
        local d
        for d in /root/docker-compose/*/; do
            [ -d "$d" ] || continue
            d="${d%/}"
            local exists=0 x
            for x in "${compose_dirs[@]:-}"; do [ "$x" = "$d" ] && exists=1; done
            [ "$exists" = "0" ] && compose_dirs+=("$d")
        done
        local cnt=0
        for d in "${compose_dirs[@]:-}"; do
            [ -f "$d/docker-compose.yml" ] || [ -f "$d/compose.yaml" ] || [ -f "$d/compose.yml" ] || continue
            log INFO "docker compose up: $d"
            if ( cd "$d" && docker compose up -d --remove-orphans ) 2>&1 | tail -3; then
                cnt=$((cnt+1))
            else
                log ERROR "启动失败: $d"
                FAIL_COUNT=$((FAIL_COUNT + 1))
            fi
        done
        log INFO "已启动 $cnt 个 compose 栈"
    else
        log WARN "docker 未安装，跳过容器"
    fi

    # 2. 动态启用备份时已启用的自定义 systemd 服务 + 常见基础服务
    local -a units=()
    local ufile=""
    ufile=$(ls -1dt "$META_ROOT"/*/custom-units.txt 2>/dev/null | head -1 || true)
    if [ -n "$ufile" ] && [ -r "$ufile" ]; then
        while IFS= read -r u; do [ -n "$u" ] && units+=("$u"); done < "$ufile"
    fi
    for u in pm2-root fail2ban vpsdash; do
        local found=0 x
        for x in "${units[@]:-}"; do [ "$x" = "$u" ] && found=1; done
        [ "$found" = "0" ] && units+=("$u")
    done
    local u
    for u in "${units[@]:-}"; do
        systemctl list-unit-files 2>/dev/null | grep -q "^${u}\.service" || [ -f "/etc/systemd/system/${u}.service" ] || continue
        if systemctl enable --now "$u" >/dev/null 2>&1; then
            log INFO "服务已启动: $u"
        else
            log WARN "服务启动失败: $u"
        fi
    done

    # 3. 核查 OpenList（通常随 pm2-root 拉起）
    if [ -x /root/openlist/openlist ]; then
        if ! pgrep -f 'openlist server' >/dev/null 2>&1; then
            log WARN "OpenList 未由 pm2 拉起，尝试兜底启动"
            ( cd /root/openlist && nohup ./openlist server --force-bin-dir >/var/log/openlist.log 2>&1 & )
            sleep 3
        fi
        if pgrep -f 'openlist server' >/dev/null 2>&1; then
            log INFO "OpenList 运行正常"
        else
            log WARN "OpenList 未能启动，请检查 pm2 logs openlist 或 /var/log/openlist.log"
        fi
    fi

    log INFO "服务拉起完成。建议核对：pm2 list / docker ps / ss -tulnp"
}

stage_env() {
    log INFO "基础环境准备（Debian / Ubuntu）"
    local cmd="apt-get update && apt-get install -y docker.io docker-compose-plugin fail2ban cron jq zstd curl openssl python3"
    if [ "$ASSUME_YES" = "1" ]; then
        eval "$cmd"
    else
        confirm "执行: $cmd ?" && eval "$cmd"
    fi
}

# ---------------------------------------------------------------- 主流程
main() {
    log INFO "restore.sh $VER  stage=$STAGE src=${SRC:-<未指定>}"

    # 仅需要本地批次文件的阶段才要求 --src / --pull
    case "$STAGE" in
        env) stage_env; log INFO "===== 完成 stage=$STAGE ====="; exit 0;;
        l3)  stage_l3; [ "$FAIL_COUNT" -gt 0 ] && exit 1; log INFO "===== 完成 stage=$STAGE ====="; exit 0;;
        up)  stage_up; [ "$FAIL_COUNT" -gt 0 ] && exit 1; log INFO "===== 完成 stage=$STAGE ====="; exit 0;;
    esac

    if [ -n "$PULL" ]; then
        ol_ready
        SRC="/root/restore/$PULL"
        mkdir -p "$SRC"
        log INFO "从 $DEST/runs/$PULL 拉取批次到 $SRC"
        ol_pull_tree "$DEST/runs/$PULL" "$SRC" || die "拉取批次失败"
    fi

    [ -n "$SRC" ] || die "stage=$STAGE 必须指定 --src 或 --pull"
    [ -d "$SRC" ] || die "目录不存在: $SRC"

    case "$STAGE" in
        all)
            stage_verify; stage_l1; stage_l2; stage_up
            log INFO "如需大文件，另执行: $0 --stage l3"
            ;;
        verify) stage_verify;;
        l1)     stage_l1;;
        l2)     stage_l2;;
        *)      die "未知 stage: $STAGE";;
    esac

    if [ "$FAIL_COUNT" -gt 0 ]; then
        log ERROR "===== 完成 stage=$STAGE，但存在 $FAIL_COUNT 项错误 ====="
        exit 1
    fi
    log INFO "===== 完成 stage=$STAGE ====="
}

main

#!/usr/bin/env bash
# =============================================================================
# vpsbak.sh -- 分级 VPS 备份并推送至 OpenList 挂载网盘（如 115 / WebDAV / S3 等）
#
#   L1   系统骨架 : /etc、crontab、自定义路径；L1-meta 独立存运行时快照元数据
#   L2a  应用栈   : pm2 / fnm / venv / 应用代码；dump.pm2 单独打包
#   L2b  服务栈   : Docker Compose 栈、OpenList、ACME、Docker named volumes
#   L2c  自动发现 : 自动补入运行中但未覆盖的 pm2 / Docker / systemd / cron 路径
#   L2s  SQLite   : 通过 Python sqlite3.backup() 在线一致性快照
#   L3   大文件   : 固定分桶哈希增量归档，只重传内容变化的桶
#
# 用法:
#   vpsbak.sh --all              全量备份（cfg + files + upload + retention）
#   vpsbak.sh --cfg              仅配置与服务层（L1 + L2）
#   vpsbak.sh --files            仅 L3 大文件分桶增量
#   vpsbak.sh --check            自检依赖、凭据、OpenList 连通性与路径
#   vpsbak.sh --discover         运行态覆盖检查（列出未覆盖与告警路径）
#   vpsbak.sh --list             列出远端已有批次与 L3 镜像
#   vpsbak.sh --prune            仅执行保留策略清理旧批次
#   vpsbak.sh --test-notify      发送测试通知（Telegram / Webhook）
#   vpsbak.sh --no-upload        仅打包到本地暂存，不推送
#   vpsbak.sh --no-retention     本次不执行旧批次裁剪
#   vpsbak.sh --dry-run          模拟演练，不执行实际打包/上传/删除
#   vpsbak.sh --keep N           临时覆盖保留批次数
#   vpsbak.sh --dest PATH        临时覆盖远端根目录
#   vpsbak.sh -h | --help        显示帮助
#
# 版本: 3.0.0
# =============================================================================
set -uo pipefail

VPSBAK_VER="3.0.0"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
START_EPOCH="$(date +%s)"

# ------------------------------------------------------------------ 配置载入
CONF="${VPSBAK_CONF:-/etc/vpsbak/vpsbak.conf}"
if [ -r "$CONF" ]; then
    # shellcheck source=/dev/null
    . "$CONF"
fi

# ------------------------------------------------------------------ 加密凭据
# /etc/vpsbak/secrets.enc : AES-256-CBC/PBKDF2 加密的 KEY=VALUE（密文，可进备份）
# /etc/vpsbak/secrets.key : 解密密钥，0600，绝不纳入 L1 备份
# 解密直接在内存中解析，不向磁盘写入明文临时文件。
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
        if [[ "$v" =~ ^\"(.*)\"$ ]]; then
            v="${BASH_REMATCH[1]}"
        elif [[ "$v" =~ ^\'(.*)\'$ ]]; then
            v="${BASH_REMATCH[1]}"
        fi
        if [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
            printf -v "$k" '%s' "$v"
            export "$k"
        fi
    done <<< "$plain"
}
load_secrets

# ------------------------------------------------------------------ 默认参数
: "${OL_URL:=http://127.0.0.1:5244}"
: "${OL_TOKEN:=}"
: "${OL_USER:=}"
: "${OL_PASS:=}"
: "${DEST:=/backups/vps-$(hostname -s)}"
: "${STAGE_ROOT:=/root/.vpsbak/stage}"
: "${META_ROOT:=/root/.vpsbak/meta}"
: "${CACHE_ROOT:=/root/.vpsbak/cache}"
: "${LOG_FILE:=/var/log/vpsbak.log}"
: "${LOCK_FILE:=/root/.vpsbak/.lock}"
: "${KEEP:=4}"
: "${ZSTD_LEVEL:=6}"
: "${ZSTD_THREADS:=0}"
: "${L3_ZSTD_LEVEL:=3}"
: "${L3_CHUNK_MB:=1900}"
: "${L3_FIXED_BUCKETS:=16}"
: "${CURL_RETRIES:=3}"
: "${CURL_CONNECT_TIMEOUT:=20}"
: "${UPLOAD_MAXTIME:=7200}"
: "${KEEP_STAGING:=0}"
: "${PM2_SAVE:=1}"
: "${PM2_HOME:=/root/.pm2}"
: "${EXCLUDE_GITNEXUS:=1}"
: "${AUTO_DISCOVER:=1}"
: "${AUTO_ADD_MAX_MB:=3072}"
: "${SKIP_L3:=1}"
: "${SQLITE_SNAPSHOT:=1}"
: "${REDACT_PM2_ENV:=1}"
: "${ENCRYPT_ARCHIVES:=0}"
: "${ARCHIVE_KEY_FILE:=/etc/vpsbak/archive.key}"
: "${NOTIFY_ON:=fail}"
: "${NOTIFY_TG_TOKEN:=}"
: "${NOTIFY_TG_CHAT_ID:=}"
: "${NOTIFY_TG_API_BASE:=https://api.telegram.org}"
: "${NOTIFY_WEBHOOK_URL:=}"

L3_CHUNK=$(( L3_CHUNK_MB * 1024 * 1024 ))

# ------------------------------------------------------------------ 通用默认清单
# 所有路径在打包前都会自动过滤掉本机不存在的条目，用户可在 vpsbak.conf 中覆盖。
declare -a L1_PATHS
[ -z "${L1_PATHS+x}" ] && L1_PATHS=(
    /etc
    /var/spool/cron/crontabs
)

declare -a L2A_PATHS
[ -z "${L2A_PATHS+x}" ] && L2A_PATHS=(
    "$PM2_HOME"
    /root/.local/share/fnm
    /root/.local/bin
)

declare -a L2B_PATHS
[ -z "${L2B_PATHS+x}" ] && L2B_PATHS=(
    /root/docker-compose
    /root/openlist
    /root/.acme.sh
)

declare -a L3_PATHS
[ -z "${L3_PATHS+x}" ] && L3_PATHS=()

declare -a L3_EXCLUDES
[ -z "${L3_EXCLUDES+x}" ] && L3_EXCLUDES=(
    -name '*.part' -o -name '*.tmp' -o -name '*.crdownload'
    -o -name '.DS_Store' -o -name 'Thumbs.db' -o -name 'desktop.ini'
)

# 额外自定义排除规则（可在 vpsbak.conf 中按层补充）
declare -a L1_EXCLUDES
[ -z "${L1_EXCLUDES+x}" ] && L1_EXCLUDES=()
declare -a L2A_EXCLUDES
[ -z "${L2A_EXCLUDES+x}" ] && L2A_EXCLUDES=()
declare -a L2B_EXCLUDES
[ -z "${L2B_EXCLUDES+x}" ] && L2B_EXCLUDES=()
declare -a SQLITE_DBS
[ -z "${SQLITE_DBS+x}" ] && SQLITE_DBS=()

[ "${SKIP_L3:-0}" = "1" ] && L3_PATHS=()

# ------------------------------------------------------------------ 运行时变量
STAMP="$(date +%Y-%m-%d_%H%M%S)"
RUN_LOCAL="$STAGE_ROOT/$STAMP"
META_DIR="$META_ROOT/$STAMP"
META_LATEST="$META_ROOT/latest"
SQLITE_STAGE="$RUN_LOCAL/_sqlite_stage"
REMOTE_RUN="$DEST/runs/$STAMP"
REMOTE_L3="$DEST/L3"

ACTION=""
DO_UPLOAD=1; DO_RETENTION=1; DRY_RUN=0
LOCK_HELD=0
FAIL_COUNT=0
declare -a FAIL_REASONS=()
declare -A MADE_DIRS=()
declare -A VIA=()
declare -A PLAIN_SHA=()
declare -a ARCHIVES=()
declare -a TAR_EXCLUDES=()
declare -a SQLITE_SNAPSHOTTED=()
declare -a L3_REPORT=()
declare -a L2C_PATHS=()
declare -a DISCOVER_WARN=()
PREV_RUN=""; PREV_MANIFEST=""

# ------------------------------------------------------------------ 基础工具
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true

log() {
    local lvl="$1"; shift
    printf '%s [%-5s] %s\n' "$(date '+%F %T')" "$lvl" "$*" | tee -a "$LOG_FILE" >&2
}

record_fail() {
    local msg="$*"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    FAIL_REASONS+=("$msg")
    log ERROR "$msg"
}

die() {
    local msg="$*"
    record_fail "$msg"
    if [ -n "$ACTION" ] && [[ "$ACTION" == "all" || "$ACTION" == "cfg" || "$ACTION" == "files" ]]; then
        send_notify "fail" "vpsbak ($ACTION) 中止: $msg" || true
    fi
    exit 1
}

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "${1}B"; }
urlenc() { printf '%s' "$1" | jq -sRr @uri; }
usage() { sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }

cleanup_on_exit() {
    if [ "$LOCK_HELD" = "1" ]; then
        : > "$LOCK_FILE" 2>/dev/null || true
    fi
}
trap cleanup_on_exit EXIT

existing_paths() {
    local p
    EXISTING_OUT=()
    for p in "$@"; do
        [ -n "$p" ] && [ -e "$p" ] && EXISTING_OUT+=("$p")
    done
}

# ------------------------------------------------------------------ 通知推送
send_notify() { # STATUS(ok|fail|test) MESSAGE
    local status="$1" msg="$2"
    if [ "$status" != "test" ]; then
        case "$NOTIFY_ON" in
            none|off|0) return 0;;
            fail) [ "$status" = "fail" ] || return 0;;
            always|all) ;;
            *) [ "$status" = "fail" ] || return 0;;
        esac
    fi
    local host sent=0 rc=0
    host="$(hostname -s 2>/dev/null || hostname)"
    local title="[vpsbak] ${host} · ${status^^}"

    if [ -n "$NOTIFY_TG_TOKEN" ] && [ -n "$NOTIFY_TG_CHAT_ID" ]; then
        sent=1
        local tg_url="${NOTIFY_TG_API_BASE%/}/bot${NOTIFY_TG_TOKEN}/sendMessage"
        local tg_body resp
        tg_body=$(jq -cn --arg c "$NOTIFY_TG_CHAT_ID" --arg t "${title}"$'\n'"${msg}" \
            '{chat_id:$c,text:$t,disable_web_page_preview:true}')
        resp=$(curl -sS --connect-timeout 15 --max-time 25 -X POST \
            -H 'Content-Type: application/json' --data-binary "$tg_body" "$tg_url" 2>&1) || true
        if printf '%s' "$resp" | jq -e '.ok==true' >/dev/null 2>&1; then
            log INFO "Telegram 通知已发送"
        else
            log WARN "Telegram 通知发送失败: ${resp:0:180}"
            rc=1
        fi
    fi

    if [ -n "$NOTIFY_WEBHOOK_URL" ]; then
        sent=1
        local wh_body code
        wh_body=$(jq -cn --arg tool "vpsbak" --arg ver "$VPSBAK_VER" --arg host "$host" \
            --arg status "$status" --arg action "${ACTION:-manual}" --arg stamp "$STAMP" \
            --arg text "${title}: ${msg}" --arg message "$msg" \
            '{tool:$tool,version:$ver,host:$host,status:$status,action:$action,stamp:$stamp,text:$text,content:$text,message:$message}')
        code=$(curl -sS --connect-timeout 15 --max-time 25 -o /dev/null -w '%{http_code}' \
            -X POST -H 'Content-Type: application/json' --data-binary "$wh_body" "$NOTIFY_WEBHOOK_URL" 2>/dev/null || echo 000)
        if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
            log INFO "Webhook 通知已发送 (HTTP $code)"
        else
            log WARN "Webhook 通知发送失败 (HTTP $code)"
            rc=1
        fi
    fi

    if [ "$status" = "test" ] && [ "$sent" = "0" ]; then
        log WARN "未配置任何通知通道（NOTIFY_TG_TOKEN/NOTIFY_TG_CHAT_ID 或 NOTIFY_WEBHOOK_URL）"
        return 1
    fi
    return "$rc"
}

# ------------------------------------------------------------------ OpenList API
ol_login() {
    [ -n "$OL_USER" ] && [ -n "$OL_PASS" ] || return 1
    local r t
    r=$(curl -sS --connect-timeout "$CURL_CONNECT_TIMEOUT" --max-time 30 \
        -X POST -H 'Content-Type: application/json' \
        --data-binary "$(jq -cn --arg u "$OL_USER" --arg p "$OL_PASS" \
            '{username:$u,password:$p}')" \
        "${OL_URL}/api/auth/login" 2>/dev/null)
    t=$(printf '%s' "$r" | jq -r '.data.token // empty' 2>/dev/null)
    if [ -n "$t" ]; then
        OL_TOKEN="$t"
        log INFO "已用账号 $OL_USER 换取新的 OpenList 令牌"
        return 0
    fi
    log WARN "账号登录 OpenList 失败: ${r:0:160}"
    return 1
}

ol_api() { # METHOD ENDPOINT [JSON]
    local m="$1" e="$2" d="${3:-}" resp
    if [ -n "$d" ]; then
        resp=$(curl -sS --connect-timeout "$CURL_CONNECT_TIMEOUT" --max-time 120 \
            -X "$m" -H "Authorization: ${OL_TOKEN}" \
            -H 'Content-Type: application/json' --data-binary "$d" "${OL_URL}${e}")
    else
        resp=$(curl -sS --connect-timeout "$CURL_CONNECT_TIMEOUT" --max-time 120 \
            -X "$m" -H "Authorization: ${OL_TOKEN}" "${OL_URL}${e}")
    fi
    if printf '%s' "$resp" | jq -e '.code==401' >/dev/null 2>&1; then
        if ol_login; then
            log WARN "OpenList 令牌失效，已重新登录并重试 $e"
            if [ -n "$d" ]; then
                resp=$(curl -sS --connect-timeout "$CURL_CONNECT_TIMEOUT" --max-time 120 \
                    -X "$m" -H "Authorization: ${OL_TOKEN}" \
                    -H 'Content-Type: application/json' --data-binary "$d" "${OL_URL}${e}")
            else
                resp=$(curl -sS --connect-timeout "$CURL_CONNECT_TIMEOUT" --max-time 120 \
                    -X "$m" -H "Authorization: ${OL_TOKEN}" "${OL_URL}${e}")
            fi
        fi
    fi
    printf '%s' "$resp"
}

ol_ready() {
    if [ -n "$OL_USER" ] && [ -n "$OL_PASS" ]; then
        ol_login || true
    fi
    [ -n "$OL_TOKEN" ] || { log ERROR "既无 OL_USER/OL_PASS 也无 OL_TOKEN"; return 1; }
    local r; r=$(ol_api GET /api/me 2>/dev/null)
    if printf '%s' "$r" | jq -e '.code==200' >/dev/null 2>&1; then
        log INFO "OpenList 在线: $(printf '%s' "$r" | jq -r '.data.username') @ $OL_URL"
        return 0
    fi
    log ERROR "OpenList 鉴权失败: ${r:0:200}"
    return 1
}

ol_mkdir_p() {
    local p="$1" cur="" seg
    [ -z "$p" ] && return 0
    [ "$DRY_RUN" = "1" ] && return 0
    [ -n "${MADE_DIRS[$p]:-}" ] && return 0
    local IFS='/'
    for seg in $p; do
        [ -z "$seg" ] && continue
        cur="$cur/$seg"
        if [ -z "${MADE_DIRS[$cur]:-}" ]; then
            ol_api POST /api/fs/mkdir "$(jq -cn --arg p "$cur" '{path:$p}')" >/dev/null 2>&1
            MADE_DIRS[$cur]=1
        fi
    done
}

ol_size() {
    ol_api POST /api/fs/get "$(jq -cn --arg p "$1" '{path:$p,password:""}')" 2>/dev/null \
        | jq -r 'if .code==200 then (.data.size|tostring) else "-1" end' 2>/dev/null
}

ol_upload() { # LOCAL_FILE REMOTE_PATH
    local f="$1" rp="$2" sz i=0 enc resp code body
    [ -f "$f" ] || { log ERROR "本地文件不存在: $f"; return 1; }
    sz=$(stat -c %s "$f")
    enc=$(urlenc "$rp")
    if [ "$DRY_RUN" = "1" ]; then log INFO "[dry] upload $(basename "$f") -> $rp ($(human "$sz"))"; return 0; fi
    ol_mkdir_p "$(dirname "$rp")"
    # 必须使用 curl -T 流式上传，避免 --data-binary @file 读入内存导致 OOM
    while [ "$i" -lt "$CURL_RETRIES" ]; do
        i=$((i+1))
        resp=$(curl -sS --connect-timeout "$CURL_CONNECT_TIMEOUT" --max-time "$UPLOAD_MAXTIME" \
                -w '\n%{http_code}' -X PUT -T "$f" \
                -H "Authorization: ${OL_TOKEN}" -H "File-Path: ${enc}" \
                "${OL_URL}/api/fs/put" 2>&1) || true
        code=$(printf '%s' "$resp" | tail -n1)
        body=$(printf '%s' "$resp" | sed '$d')
        if [ "$code" = "200" ] && printf '%s' "$body" | jq -e '.code==200' >/dev/null 2>&1; then
            local rsz; rsz=$(ol_size "$rp")
            if [ "$rsz" = "$sz" ] || [ "$rsz" = "-1" ]; then
                log INFO "  上传 $(basename "$f") ($(human "$sz"))"
                return 0
            fi
            log WARN "  尺寸不符 本地=$sz 远端=$rsz，重传"
        elif printf '%s' "$body" | jq -e '.code==401' >/dev/null 2>&1; then
            log WARN "  上传遇到 401，尝试重新登录 OpenList（第 $i 次）"
            ol_login || true
        else
            log WARN "  上传失败(第 $i 次) http=$code ${body:0:160}"
        fi
        [ "$i" -lt "$CURL_RETRIES" ] && sleep $((i * 5))
    done
    log ERROR "上传最终失败: $f"
    return 1
}

ol_download() { # REMOTE LOCAL
    local rp="$1" lf="$2" meta url
    mkdir -p "$(dirname "$lf")"
    meta=$(ol_api POST /api/fs/get "$(jq -cn --arg p "$rp" '{path:$p,password:""}')" 2>/dev/null)
    printf '%s' "$meta" | jq -e '.code==200' >/dev/null 2>&1 || return 1
    url=$(printf '%s' "$meta" | jq -r '.data.raw_url // empty')
    [ -n "$url" ] || return 1
    curl -sSL --retry 3 --connect-timeout "$CURL_CONNECT_TIMEOUT" --max-time 1800 \
        -H "Authorization: ${OL_TOKEN}" -o "$lf" "$url" 2>/dev/null || return 1
    return 0
}

ol_list_names() { # REMOTE_DIR -> name<TAB>size
    local d="$1" page=1
    while :; do
        local resp got
        resp=$(ol_api POST /api/fs/list "$(jq -cn --arg p "$d" --argjson pg "$page" \
                '{path:$p,password:"",page:$pg,per_page:500,refresh:false}')" 2>/dev/null)
        printf '%s' "$resp" | jq -r '.data.content[]? | "\(.name)\t\(.size)"' 2>/dev/null
        got=$(printf '%s' "$resp" | jq -r '(.data.content//[])|length' 2>/dev/null)
        [ "${got:-0}" -lt 500 ] && break
        page=$((page+1)); [ "$page" -gt 40 ] && break
    done
}

ol_remove() { # NAME REMOTE_DIR
    ol_api POST /api/fs/remove "$(jq -cn --arg d "$2" --arg n "$1" '{dir:$d,names:[$n]}')" >/dev/null 2>&1
}

# ------------------------------------------------------------------ 自动发现
is_covered() {
    local p="$1" q
    local -a all=()
    [ "${#L1_PATHS[@]}" -gt 0 ] && all+=("${L1_PATHS[@]}")
    [ "${#L2A_PATHS[@]}" -gt 0 ] && all+=("${L2A_PATHS[@]}")
    [ "${#L2B_PATHS[@]}" -gt 0 ] && all+=("${L2B_PATHS[@]}")
    [ "${#L2C_PATHS[@]}" -gt 0 ] && all+=("${L2C_PATHS[@]}")
    for q in "${all[@]}"; do
        [ -z "$q" ] && continue
        case "$p" in
            "$q"|"$q"/*) return 0;;
        esac
    done
    return 1
}

consider_path() { # 返回 0=已纳入 1=跳过 2=告警
    local p="$1" why="$2" szmb q
    p=$(readlink -f "$p" 2>/dev/null || printf '%s' "$p")
    [ -d "$p" ] || return 1
    case "$p" in
        /|/root|/home|/opt|/srv|/var|/bin|/bin/*|/sbin|/sbin/*|/lib|/lib/*|/lib64|/lib64/*) return 1;;
        /proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/run|/run/*|/tmp|/tmp/*) return 1;;
        /var/lib/docker|/var/lib/docker/*|/var/cache|/var/cache/*) return 1;;
        /var/log|/var/log/*|/usr|/usr/*) return 1;;
    esac
    is_covered "$p" && return 1
    if [ "${#L2C_PATHS[@]}" -gt 0 ]; then
        for q in "${L2C_PATHS[@]}"; do
            [ "$q" = "$p" ] && return 1
        done
    fi
    szmb=$(du -sm "$p" 2>/dev/null | cut -f1)
    [ -z "$szmb" ] && szmb=0
    if [ "$szmb" -gt "$AUTO_ADD_MAX_MB" ]; then
        log WARN "未覆盖且过大（$why）: $p (${szmb}MB > ${AUTO_ADD_MAX_MB}MB)，需人工处理"
        DISCOVER_WARN+=("$why: $p 体积 ${szmb}MB 超过阈值 ${AUTO_ADD_MAX_MB}MB，未自动纳入")
        return 2
    fi
    L2C_PATHS+=("$p")
    log INFO "自动发现未覆盖路径（$why）: $p ($(human $((szmb*1024*1024))))"
    return 0
}

discover_extra() {
    L2C_PATHS=(); DISCOVER_WARN=()
    [ "$AUTO_DISCOVER" = "1" ] || return 0
    local p name cwd ex rc cand

    # 1. pm2 应用
    if command -v pm2 >/dev/null 2>&1; then
        while IFS=$'\t' read -r name cwd ex; do
            [ -z "$name" ] && continue
            [ -n "$ex" ] && is_covered "$ex" && continue
            local -a cands=()
            [ -n "$ex" ] && cands+=("$(dirname "$ex")")
            [ -n "$cwd" ] && [ "$cwd" != "/" ] && cands+=("$cwd")
            local done_flag=0 warned=0
            for cand in "${cands[@]}"; do
                consider_path "$cand" "pm2 应用 $name"
                rc=$?
                if [ "$rc" = "0" ] || [ "$rc" = "1" ]; then done_flag=1; break; fi
                warned=1
            done
            [ "$done_flag" = "0" ] && [ "$warned" = "1" ] && \
                DISCOVER_WARN+=("pm2 应用 $name 无合适可纳入路径（入口 $ex / cwd $cwd）")
        done < <(pm2 jlist 2>/dev/null \
                 | jq -r '.[] | [(.name//""), (.pm2_env.pm_cwd//""), (.pm2_env.pm_exec_path//"")] | @tsv' 2>/dev/null)
    fi

    # 2. Docker bind mount 与 Compose 项目
    if command -v docker >/dev/null 2>&1; then
        while IFS= read -r p; do
            [ -n "$p" ] && consider_path "$p" "docker bind mount"
        done < <(docker ps -aq 2>/dev/null | xargs -r docker inspect \
                 --format '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}{{"\n"}}{{end}}{{end}}' 2>/dev/null \
                 | sort -u)
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            case "$p" in /*) consider_path "$(dirname "$p")" "compose 项目";; esac
        done < <(docker compose ls -a --format json 2>/dev/null \
                 | jq -r '.[].ConfigFiles // empty' 2>/dev/null | tr ',' '\n')
    fi

    # 3. 自定义 systemd unit 的 WorkingDirectory / ExecStart
    local unit wd exe_bin
    for unit in /etc/systemd/system/*.service; do
        [ -f "$unit" ] && [ ! -L "$unit" ] || continue
        name="$(basename "$unit")"
        wd=$(awk -F= '/^[[:space:]]*WorkingDirectory=/{print $2; exit}' "$unit" 2>/dev/null | tr -d '[:space:]"')
        if [ -n "$wd" ] && [[ "$wd" == /* ]]; then
            consider_path "$wd" "systemd $name (WorkingDirectory)" || true
        fi
        exe_bin=$(awk -F= '/^[[:space:]]*ExecStart=/{sub(/^[[:space:]]*ExecStart=/,""); print; exit}' "$unit" 2>/dev/null \
                  | sed 's/^[-@+!]*//' | awk '{print $1}' | tr -d '"')
        if [ -n "$exe_bin" ] && [[ "$exe_bin" == /* ]] && [ -e "$exe_bin" ]; then
            is_covered "$exe_bin" || consider_path "$(dirname "$exe_bin")" "systemd $name (ExecStart)" || true
        fi
    done

    # 4. crontab 中调用的自定义脚本所在目录
    while IFS= read -r p; do
        [ -n "$p" ] && [ -f "$p" ] || continue
        is_covered "$p" || consider_path "$(dirname "$p")" "crontab 脚本" || true
    done < <(crontab -l 2>/dev/null | grep -v '^[[:space:]]*#' \
             | grep -oE '/[A-Za-z0-9_./-]+\.(sh|py|js|pl|rb)' | sort -u)

    log INFO "自动发现完成: 新增 ${#L2C_PATHS[@]} 个路径，告警 ${#DISCOVER_WARN[@]} 条"
}

write_coverage() {
    local out="$1"
    mkdir -p "$(dirname "$out")"
    {
        echo "# 备份覆盖报告 ($(date '+%F %T'))"
        echo
        echo "## 固定清单"
        echo '```'
        [ "${#L1_PATHS[@]}" -gt 0 ] && printf 'L1 : %s\n' "${L1_PATHS[@]}"
        [ "${#L2A_PATHS[@]}" -gt 0 ] && printf 'L2a: %s\n' "${L2A_PATHS[@]}"
        [ "${#L2B_PATHS[@]}" -gt 0 ] && printf 'L2b: %s\n' "${L2B_PATHS[@]}"
        [ "${#L3_PATHS[@]}" -gt 0 ] && printf 'L3 : %s\n' "${L3_PATHS[@]}"
        echo '```'
        echo
        echo "## 运行态发现"
        echo '```'
        if command -v pm2 >/dev/null 2>&1; then
            pm2 jlist 2>/dev/null | jq -r '.[] | "pm2 \(.name)\tcwd=\(.pm2_env.pm_cwd // "-")\texec=\(.pm2_env.pm_exec_path // "-")"' 2>/dev/null
        fi
        if command -v docker >/dev/null 2>&1; then
            docker compose ls -a 2>/dev/null
        fi
        echo '```'
        echo
        echo "## SQLite 一致性快照"
        if [ "${#SQLITE_SNAPSHOTTED[@]}" -gt 0 ]; then
            printf -- '- `%s`\n' "${SQLITE_SNAPSHOTTED[@]}"
        else
            echo '（无或未启用）'
        fi
        echo
        echo "## 未覆盖但已自动纳入（L2c）"
        if [ "${#L2C_PATHS[@]}" -gt 0 ]; then printf -- '- `%s`\n' "${L2C_PATHS[@]}"; else echo '（无）'; fi
        echo
        echo "## 未覆盖且未纳入（需人工处理）"
        if [ "${#DISCOVER_WARN[@]}" -gt 0 ]; then printf -- '- %s\n' "${DISCOVER_WARN[@]}"; else echo '（无）'; fi
    } > "$out" 2>&1
}

# ------------------------------------------------------------------ SQLite 一致性快照
snapshot_sqlite() {
    SQLITE_SNAPSHOTTED=()
    [ "$SQLITE_SNAPSHOT" = "1" ] || return 0
    if ! command -v python3 >/dev/null 2>&1; then
        log WARN "未检测到 python3，跳过 SQLite 一致性快照"
        return 0
    fi
    if [ "$DRY_RUN" = "1" ]; then
        log INFO "[dry] SQLite 一致性快照扫描"
        return 0
    fi

    rm -rf "$SQLITE_STAGE"
    mkdir -p "$SQLITE_STAGE"
    local list_file="$RUN_LOCAL/_sqlite_list.txt"
    : > "$list_file"

    local -a roots=()
    [ "${#L1_PATHS[@]}" -gt 0 ] && roots+=("${L1_PATHS[@]}")
    [ "${#L2A_PATHS[@]}" -gt 0 ] && roots+=("${L2A_PATHS[@]}")
    [ "${#L2B_PATHS[@]}" -gt 0 ] && roots+=("${L2B_PATHS[@]}")
    [ "${#L2C_PATHS[@]}" -gt 0 ] && roots+=("${L2C_PATHS[@]}")

    local roots_json dbs_json
    roots_json=$(printf '%s\n' "${roots[@]:-}" | jq -R . | jq -s 'map(select(length>0))')
    dbs_json=$(printf '%s\n' "${SQLITE_DBS[@]:-}" | jq -R . | jq -s 'map(select(length>0))')

    python3 - "$SQLITE_STAGE" "$list_file" "$roots_json" "$dbs_json" <<'PYEOF'
import json, os, shutil, sqlite3, sys

stage_dir, list_file, roots_json, dbs_json = sys.argv[1:5]
roots = json.loads(roots_json)
explicit_dbs = json.loads(dbs_json)

SKIP_DIRS = {"node_modules", ".git", "venv", ".venv", "fnm", "__pycache__", "logs", ".cache"}
EXTS = (".db", ".sqlite", ".sqlite3")

candidates = []
seen = set()

def add_cand(p):
    if not p or not os.path.isfile(p) or os.path.islink(p):
        return
    rp = os.path.abspath(p)
    if rp in seen:
        return
    try:
        with open(rp, "rb") as f:
            hdr = f.read(16)
        if hdr != b"SQLite format 3\x00":
            return
    except OSError:
        return
    seen.add(rp)
    candidates.append(rp)

for p in explicit_dbs:
    add_cand(p)

for root in roots:
    if not os.path.exists(root):
        continue
    if os.path.isfile(root):
        add_cand(root)
        continue
    base_depth = root.rstrip(os.sep).count(os.sep)
    for cur, dirs, files in os.walk(root):
        depth = cur.rstrip(os.sep).count(os.sep) - base_depth
        if depth >= 5:
            dirs[:] = []
            continue
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
        for fn in files:
            if fn.endswith(EXTS):
                add_cand(os.path.join(cur, fn))

ok_paths = []
for src_path in sorted(candidates):
    rel = src_path.lstrip("/")
    dst_path = os.path.join(stage_dir, rel)
    os.makedirs(os.path.dirname(dst_path), exist_ok=True)
    try:
        st = os.stat(src_path)
        src_conn = sqlite3.connect(src_path, timeout=15.0)
        dst_conn = sqlite3.connect(dst_path)
        try:
            src_conn.backup(dst_conn, pages=256, sleep=0.02)
            dst_conn.commit()
        finally:
            dst_conn.close()
            src_conn.close()
        shutil.copystat(src_path, dst_path)
        try:
            os.chown(dst_path, st.st_uid, st.st_gid)
        except OSError:
            pass
        ok_paths.append(src_path)
    except Exception as exc:
        sys.stderr.write(f"sqlite backup failed for {src_path}: {exc}\n")
        try:
            if os.path.exists(dst_path):
                os.unlink(dst_path)
        except OSError:
            pass

with open(list_file, "w", encoding="utf-8") as f:
    for p in ok_paths:
        f.write(p + "\n")
PYEOF

    local p
    while IFS= read -r p; do
        [ -n "$p" ] && SQLITE_SNAPSHOTTED+=("$p")
    done < "$list_file"
    rm -f "$list_file"

    if [ "${#SQLITE_SNAPSHOTTED[@]}" -gt 0 ]; then
        log INFO "SQLite 一致性快照完成: ${#SQLITE_SNAPSHOTTED[@]} 个数据库"
    fi
}

append_sqlite_excludes() {
    local p
    if [ "${#SQLITE_SNAPSHOTTED[@]}" -gt 0 ]; then
        for p in "${SQLITE_SNAPSHOTTED[@]}"; do
            TAR_EXCLUDES+=(
                "--exclude=$p"
                "--exclude=${p}-wal"
                "--exclude=${p}-shm"
                "--exclude=${p}-journal"
            )
        done
    fi
}

# ------------------------------------------------------------------ 元数据
pm2_save() {
    [ "$PM2_SAVE" = "1" ] || return 0
    [ -d "$PM2_HOME" ] || return 0
    if command -v pm2 >/dev/null 2>&1; then
        if pm2 save --force >/dev/null 2>&1; then
            log INFO "pm2 save 完成（dump.pm2 已刷新）"
        else
            log WARN "pm2 save 失败，沿用现有 dump.pm2"
        fi
    else
        log WARN "pm2 不在 PATH，跳过 pm2 save"
    fi
}

build_meta() {
    local m="$1"
    mkdir -p "$m"
    log INFO "采集系统元数据 -> $m"

    {
        echo "# hostname: $(hostname)"; echo "# date: $(date -Is)"
        echo; echo "## os"; cat /etc/os-release 2>/dev/null
        echo; echo "## kernel"; uname -a
        echo; echo "## cpu/mem"; nproc; free -h
        echo; echo "## disk"; lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT 2>/dev/null; df -hT -x tmpfs -x devtmpfs
        echo; echo "## blkid"; blkid 2>/dev/null
        echo; echo "## network"; ip -br a 2>/dev/null; ip r 2>/dev/null
        echo; echo "## listen"; ss -tulnp 2>/dev/null
        echo; echo "## services running"; systemctl list-units --type=service --state=running --no-pager --no-legend 2>/dev/null
        echo; echo "## services enabled"; systemctl list-unit-files --state=enabled --type=service --no-pager --no-legend 2>/dev/null
        echo; echo "## custom units"
        for u in /etc/systemd/system/*.service; do [ -e "$u" ] && { echo "--- $u"; cat "$u"; }; done
        echo; echo "## cron"; crontab -l 2>&1; ls -l /etc/cron.d 2>/dev/null
        echo; echo "## packages(manual)"; apt-mark showmanual 2>/dev/null
        echo; echo "## docker ps"; docker ps -a --format '{{.Names}}|{{.Image}}|{{.Status}}|{{.Ports}}' 2>/dev/null
        echo; echo "## docker images"; docker images --format '{{.Repository}}:{{.Tag}}|{{.ID}}|{{.Size}}' 2>/dev/null
        echo; echo "## docker volumes"; docker volume ls 2>/dev/null
        echo; echo "## docker networks"; docker network ls 2>/dev/null
    } > "$m/system.txt" 2>&1

    if command -v docker >/dev/null 2>&1; then
        local cids
        cids=$(docker ps -aq 2>/dev/null || true)
        [ -n "$cids" ] && docker inspect $cids > "$m/docker-inspect.json" 2>/dev/null || true
        # 记录活跃的 compose 项目目录供 restore.sh 动态拉起
        docker compose ls -a --format json 2>/dev/null \
            | jq -r '.[].ConfigFiles // empty' 2>/dev/null \
            | tr ',' '\n' | sed '/^$/d' | xargs -r -I{} dirname "{}" | sort -u > "$m/compose-dirs.txt" 2>/dev/null || true
    fi

    # 记录已启用的自定义 systemd 服务名供 restore.sh 使用
    for u in /etc/systemd/system/*.service; do
        [ -f "$u" ] && [ ! -L "$u" ] || continue
        local uname_s
        uname_s="$(basename "$u" .service)"
        systemctl is-enabled "$uname_s" >/dev/null 2>&1 && echo "$uname_s"
    done | sort -u > "$m/custom-units.txt" 2>/dev/null || true

    iptables-save > "$m/iptables.v4" 2>/dev/null || true
    nft list ruleset > "$m/nft.ruleset" 2>/dev/null || true
    [ -d "$PM2_HOME" ] && command -v pm2 >/dev/null 2>&1 && pm2 jlist > "$m/pm2-jlist.json" 2>/dev/null || true

    {
        echo "# pm2 应用清单 ($(date '+%F %T'))"; echo
        echo "| 应用 | 状态 | cwd | 入口 | 解释器 |"
        echo "|---|---|---|---|---|"
        if command -v pm2 >/dev/null 2>&1; then
            pm2 jlist 2>/dev/null | jq -r '.[] | "| \(.name) | \(.pm2_env.status) | \(.pm2_env.pm_cwd // "-") | \(.pm2_env.pm_exec_path // "-") | \(.pm2_env.exec_interpreter // "-") |"' 2>/dev/null
            echo
            if [ "$REDACT_PM2_ENV" = "1" ]; then
                echo "## 关键环境变量（敏感值已脱敏）"
                pm2 jlist 2>/dev/null | jq -r '.[] | "\n### \(.name)\n```\n" + ((.pm2_env | to_entries | map(select(.key|test("^(NODE_ENV|PORT|API|TOKEN|KEY|SECRET|PASS|PROXY|BOT|TG|OPENAI|BASE_URL|PYTHON|HOST|DB|REDIS)")) | if (.key|test("(TOKEN|KEY|SECRET|PASS|COOKIE|AUTH|BOT)")) then "\(.key)=***REDACTED***" else "\(.key)=\(.value|tostring)" end)) | join("\n")) + "\n```"' 2>/dev/null
            else
                echo "## 环境变量（未脱敏，注意保管）"
                pm2 jlist 2>/dev/null | jq -r '.[] | "\n### \(.name)\n```\n" + ((.pm2_env | to_entries | map(select(.key|test("^(NODE_ENV|PORT|API|TOKEN|KEY|SECRET|PASS|PROXY|BOT|TG|OPENAI|BASE_URL|PYTHON|HOST|DB|REDIS)")) | "\(.key)=\(.value|tostring)")) | join("\n")) + "\n```"' 2>/dev/null
            fi
        else
            echo "| （未安装 pm2） | - | - | - | - |"
        fi
        echo; echo "## pm2 运行时"
        echo '```'
        echo "node: $(command -v node 2>/dev/null || echo '-') $(node -v 2>/dev/null || true)"
        echo "pm2 : $(command -v pm2 2>/dev/null || echo '-') $(pm2 -v 2>/dev/null || true)"
        echo "PM2_HOME: $PM2_HOME"
        echo '```'
    } > "$m/pm2-apps.md" 2>&1

    {
        echo "# VPS 资产清单 ($(date '+%F %T'))"; echo
        echo "## 容器"; echo '| 名称 | 镜像 | 状态 | 端口 |'; echo '|---|---|---|---|'
        if command -v docker >/dev/null 2>&1; then
            docker ps -a --format '| {{.Names}} | {{.Image}} | {{.Status}} | {{.Ports}} |' 2>/dev/null
        fi
        echo; echo "## pm2 应用"
        if command -v pm2 >/dev/null 2>&1; then
            pm2 jlist 2>/dev/null | jq -r '.[] | "- `\(.name)` — \(.pm2_env.status) — \(.pm2_env.pm_exec_path)"' 2>/dev/null
        fi
        echo; echo "## systemd 已启用单元"; echo '```'
        systemctl list-unit-files --state=enabled --type=service --no-pager --no-legend 2>/dev/null
        echo '```'
        echo; echo "## 监听端口"; echo '```'
        ss -tulnp 2>/dev/null | awk 'NR==1||/LISTEN/'
        echo '```'
        echo; echo "## crontab"; echo '```'; crontab -l 2>/dev/null; echo '```'
    } > "$m/inventory.md" 2>&1
}

sync_latest_reports() {
    mkdir -p "$META_LATEST" 2>/dev/null || return 0
    local f
    for f in coverage.md inventory.md pm2-apps.md system.txt compose-dirs.txt custom-units.txt; do
        [ -f "$META_DIR/$f" ] && cp -f "$META_DIR/$f" "$META_LATEST/$f" 2>/dev/null || true
    done
    printf '%s\n' "$STAMP" > "$META_LATEST/.stamp" 2>/dev/null || true
}

# ------------------------------------------------------------------ 加密与打包
maybe_encrypt_archive() { # PLAINTEXT_TAR_ZST -> outputs final archive path in FINAL_ARCHIVE
    local src="$1"
    FINAL_ARCHIVE="$src"
    if [ "$DRY_RUN" = "1" ]; then
        [ "$ENCRYPT_ARCHIVES" = "1" ] && FINAL_ARCHIVE="${src}.enc"
        return 0
    fi
    local psha
    psha=$(sha256sum "$src" | cut -d' ' -f1)
    if [ "$ENCRYPT_ARCHIVES" != "1" ]; then
        PLAIN_SHA[$(basename "$src")]="$psha"
        return 0
    fi
    [ -r "$ARCHIVE_KEY_FILE" ] || { record_fail "启用了归档加密但缺少密钥文件: $ARCHIVE_KEY_FILE"; return 1; }
    local enc="${src}.enc"
    if ! openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -salt \
            -pass "file:$ARCHIVE_KEY_FILE" -in "$src" -out "$enc" 2>/dev/null; then
        record_fail "归档加密失败: $(basename "$src")"
        rm -f "$enc"
        return 1
    fi
    rm -f "$src"
    FINAL_ARCHIVE="$enc"
    PLAIN_SHA[$(basename "$enc")]="$psha"
    return 0
}

pack_safe() { # OUTFILE PATH...
    local out="$1"; shift
    existing_paths "$@"
    if [ "${#EXISTING_OUT[@]}" -eq 0 ]; then
        log INFO "跳过 $(basename "$out")（无存在路径）"
        return 0
    fi
    [ -f "$out" ] && { log INFO "已存在，跳过: $(basename "$out")"; ARCHIVES+=("$out"); return 0; }
    log INFO "打包 $(basename "$out")  (来源 ${#EXISTING_OUT[@]} 项)"
    if [ "$DRY_RUN" = "1" ]; then
        maybe_encrypt_archive "$out"
        log INFO "[dry] tar ... -> $(basename "$FINAL_ARCHIVE")"
        ARCHIVES+=("$FINAL_ARCHIVE")
        return 0
    fi
    tar --sort=name -P -cf - --warning=no-file-changed --warning=no-file-ignored \
        --warning=no-file-removed "${TAR_EXCLUDES[@]}" "${EXISTING_OUT[@]}" 2>"$out.tarlog" \
        | zstd -q "-$ZSTD_LEVEL" "-T$ZSTD_THREADS" -o "$out"
    local trc=${PIPESTATUS[0]} zrc=${PIPESTATUS[1]}
    if [ "$trc" -ne 0 ] && [ "$trc" -ne 1 ]; then
        record_fail "tar 失败 rc=$trc: $(basename "$out")（见 $out.tarlog）"
        return 1
    fi
    if [ "$zrc" -ne 0 ]; then
        record_fail "zstd 失败 rc=$zrc: $(basename "$out")"
        return 1
    fi
    rm -f "$out.tarlog"
    maybe_encrypt_archive "$out" || return 1
    log INFO "完成 $(basename "$FINAL_ARCHIVE") $(human "$(stat -c %s "$FINAL_ARCHIVE")")"
    ARCHIVES+=("$FINAL_ARCHIVE")
}

pack_dir_contents() { # OUTFILE ROOT_DIR
    local out="$1" dir="$2"
    [ -d "$dir" ] || return 0
    if [ -z "$(ls -A "$dir" 2>/dev/null)" ]; then
        return 0
    fi
    log INFO "打包 $(basename "$out")  (目录 $dir)"
    if [ "$DRY_RUN" = "1" ]; then
        maybe_encrypt_archive "$out"
        ARCHIVES+=("$FINAL_ARCHIVE")
        return 0
    fi
    tar --sort=name -C "$dir" -cf - . 2>"$out.tarlog" \
        | zstd -q "-$ZSTD_LEVEL" "-T$ZSTD_THREADS" -o "$out"
    local trc=${PIPESTATUS[0]} zrc=${PIPESTATUS[1]}
    if [ "$trc" -ne 0 ] && [ "$trc" -ne 1 ]; then
        record_fail "tar 失败 rc=$trc: $(basename "$out")"
        return 1
    fi
    if [ "$zrc" -ne 0 ]; then
        record_fail "zstd 失败 rc=$zrc: $(basename "$out")"
        return 1
    fi
    rm -f "$out.tarlog"
    maybe_encrypt_archive "$out" || return 1
    log INFO "完成 $(basename "$FINAL_ARCHIVE") $(human "$(stat -c %s "$FINAL_ARCHIVE")")"
    ARCHIVES+=("$FINAL_ARCHIVE")
}

pack_volumes() {
    local prefix="$1" v data out
    command -v docker >/dev/null 2>&1 || return 0
    for v in $(docker volume ls -q 2>/dev/null | sort); do
        data="/var/lib/docker/volumes/$v/_data"
        [ -d "$data" ] || continue
        out="${prefix}${v}.tar.zst"
        log INFO "打包 volume $v ($(du -sh "$data" 2>/dev/null | cut -f1))"
        if [ "$DRY_RUN" = "1" ]; then
            maybe_encrypt_archive "$out"
            ARCHIVES+=("$FINAL_ARCHIVE")
            continue
        fi
        tar --sort=name -C "$data" -cf - . 2>"$out.tarlog" \
            | zstd -q "-$ZSTD_LEVEL" "-T$ZSTD_THREADS" -o "$out"
        local trc=${PIPESTATUS[0]} zrc=${PIPESTATUS[1]}
        if [ "$trc" -ne 0 ] && [ "$trc" -ne 1 ]; then
            record_fail "volume $v tar 失败 rc=$trc"
            continue
        fi
        if [ "$zrc" -ne 0 ]; then
            record_fail "volume $v zstd 失败 rc=$zrc"
            continue
        fi
        rm -f "$out.tarlog"
        if maybe_encrypt_archive "$out"; then
            ARCHIVES+=("$FINAL_ARCHIVE")
        fi
    done
}

# ------------------------------------------------------------------ L3 固定分桶增量
l3_hash_buckets() { # LIST N_BUCKETS OUT
    LC_ALL=C awk -F'\t' -v nb="$2" '
        {
            p = $2; h = 0; n = length(p)
            for (i = 1; i <= n; i++) {
                c = substr(p, i, 1)
                v = index("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ._-/", c)
                if (v == 0) v = 131
                h = (h * 131 + v) % 1000003
            }
            printf "%03d\t%s\t%s\n", (h % nb), $1, $2
        }' "$1" | sort -t$'\t' -k1,1 -k3,3 > "$3"
}

l3_sync_dir() { # SRC REMOTE_NAME
    local src="$1" name="$2"
    local rdir="$REMOTE_L3/$name"
    local dir_fail=0

    if [ ! -d "$src" ]; then
        log WARN "  L3 跳过不存在的目录: $src"
        return 0
    fi

    local list="$CACHE_ROOT/l3-$name.files"
    find "$src" -type f \( "${L3_EXCLUDES[@]}" \) -prune -o -type f -printf '%s\t%P\n' 2>/dev/null > "$list"
    local nfiles total
    nfiles=$(wc -l < "$list" | tr -d ' ')
    total=$(awk -F'\t' '{s+=$1} END{printf "%.0f", s+0}' "$list")
    if [ "$nfiles" -eq 0 ]; then
        log INFO "  $name: 空目录，跳过"
        return 0
    fi

    # 优先使用固定桶数，避免总大小跨越分界线时全部桶洗牌重传
    local nb
    if [ "$L3_FIXED_BUCKETS" -gt 0 ]; then
        nb="$L3_FIXED_BUCKETS"
    else
        nb=$(( (total + L3_CHUNK - 1) / L3_CHUNK ))
        [ "$nb" -lt 1 ] && nb=1
        [ "$nb" -gt 80 ] && nb=80
    fi
    log INFO "  $name: $nfiles 个文件 / $(human "$total") -> $nb 个固定分桶"

    local state_local="$CACHE_ROOT/l3-$name.state.json"
    rm -f "$state_local"
    ol_download "$rdir/.state" "$state_local" 2>/dev/null || true

    local buckets="$CACHE_ROOT/l3-$name.buckets"
    l3_hash_buckets "$list" "$nb" "$buckets"

    declare -A BCOUNT=() BBYTES=()
    while IFS=$'\t' read -r bk bc bs; do
        [ -z "$bk" ] && continue
        BCOUNT[$bk]="$bc"; BBYTES[$bk]="$bs"
    done < <(awk -F'\t' '{c[$1]++; s[$1]+=$2} END{for(k in c) printf "%s\t%.0f\t%.0f\n", k, c[k], s[k]}' "$buckets")

    local newjson
    newjson=$(jq -cn --arg n "$name" --arg s "$src" --argjson f "$nfiles" --argjson b "$total" \
        --argjson nb "$nb" --argjson enc "$([ "$ENCRYPT_ARCHIVES" = "1" ] && echo true || echo false)" \
        '{name:$n,src:$s,bucket_count:$nb,encrypted:$enc,buckets:{},files:$f,bytes:$b}')

    local uploaded=0 skipped=0 upbytes=0
    local b ok
    for b in $(printf '%s\n' "${!BCOUNT[@]}" | sort); do
        local blist="$CACHE_ROOT/l3-$name.$b.files"
        awk -F'\t' -v b="$b" 'BEGIN{b=b""} $1==b {print $3}' "$buckets" > "$blist"
        local bfiles="${BCOUNT[$b]}" bbytes="${BBYTES[$b]}"

        local sig
        sig=$(cd "$src" && while IFS= read -r rel; do
                  printf '%s\t%s\n' "$rel" "$(stat -c '%s %Y' "$rel" 2>/dev/null)"
              done < "$blist" | LC_ALL=C sha256sum | cut -d' ' -f1)

        local ext=".tar.zst"
        [ "$ENCRYPT_ARCHIVES" = "1" ] && ext=".tar.zst.enc"
        local partname="L3-$name-${b}${ext}"
        local oldbsig oldbsha oldbplain
        oldbsig=$(jq -r --arg b "$b" '.buckets[$b].sig // empty' "$state_local" 2>/dev/null)
        oldbsha=$(jq -r --arg b "$b" '.buckets[$b].sha256 // empty' "$state_local" 2>/dev/null)
        oldbplain=$(jq -r --arg b "$b" '.buckets[$b].plain_sha256 // .buckets[$b].sha256 // empty' "$state_local" 2>/dev/null)

        if [ -n "$oldbsig" ] && [ "$oldbsig" = "$sig" ] && [ -n "$oldbsha" ]; then
            log INFO "    桶 $b 未变化（$bfiles 个文件 / $(human "$bbytes")），跳过"
            newjson=$(printf '%s' "$newjson" | jq --arg b "$b" --arg s "$sig" --arg h "$oldbsha" \
                --arg ph "$oldbplain" --arg fn "$partname" --argjson f "$bfiles" --argjson y "$bbytes" \
                '.buckets[$b] = {file:$fn,sig:$s,sha256:$h,plain_sha256:$ph,files:$f,bytes:$y}')
            skipped=$((skipped+1))
            continue
        fi

        local rawpart="$RUN_LOCAL/L3-$name-$b.tar.zst"
        log INFO "    桶 $b 打包（$bfiles 个文件 / $(human "$bbytes")）"
        if [ "$DRY_RUN" = "1" ]; then
            newjson=$(printf '%s' "$newjson" | jq --arg b "$b" --arg s "$sig" --arg fn "$partname" \
                --argjson f "$bfiles" --argjson y "$bbytes" \
                '.buckets[$b] = {file:$fn,sig:$s,sha256:"dry",plain_sha256:"dry",files:$f,bytes:$y}')
            continue
        fi

        tar --sort=name -C "$src" --files-from "$blist" -cf - 2>/dev/null \
            | zstd -q "-$L3_ZSTD_LEVEL" "-T$ZSTD_THREADS" -o "$rawpart"
        local trc=${PIPESTATUS[0]} zrc=${PIPESTATUS[1]}
        if { [ "$trc" -ne 0 ] && [ "$trc" -ne 1 ]; } || [ "$zrc" -ne 0 ]; then
            record_fail "L3 $name 桶 $b 打包失败 (tar=$trc zstd=$zrc)"
            rm -f "$rawpart"
            dir_fail=1
            continue
        fi

        local psum sum size finalpart
        psum=$(sha256sum "$rawpart" | cut -d' ' -f1)
        if [ -n "$oldbplain" ] && [ "$oldbplain" = "$psum" ] && [ -n "$oldbsha" ]; then
            log INFO "    桶 $b 内容未变（仅时间戳变化），跳过上传"
            rm -f "$rawpart"
            skipped=$((skipped+1))
            newjson=$(printf '%s' "$newjson" | jq --arg b "$b" --arg s "$sig" --arg h "$oldbsha" \
                --arg ph "$psum" --arg fn "$partname" --argjson f "$bfiles" --argjson y "$bbytes" \
                '.buckets[$b] = {file:$fn,sig:$s,sha256:$h,plain_sha256:$ph,files:$f,bytes:$y}')
            continue
        fi

        if ! maybe_encrypt_archive "$rawpart"; then
            rm -f "$rawpart"
            dir_fail=1
            continue
        fi
        finalpart="$FINAL_ARCHIVE"
        partname="$(basename "$finalpart")"
        sum=$(sha256sum "$finalpart" | cut -d' ' -f1)
        size=$(stat -c %s "$finalpart")

        ok=0
        if ol_upload "$finalpart" "$rdir/$partname"; then
            uploaded=$((uploaded+1)); upbytes=$((upbytes+size)); ok=1
        else
            record_fail "L3 $name 桶 $b 上传失败"
            dir_fail=1
        fi
        rm -f "$finalpart"

        if [ "$ok" = "1" ]; then
            newjson=$(printf '%s' "$newjson" | jq --arg b "$b" --arg s "$sig" --arg h "$sum" \
                --arg ph "$psum" --arg fn "$partname" --argjson f "$bfiles" --argjson y "$bbytes" \
                '.buckets[$b] = {file:$fn,sig:$s,sha256:$h,plain_sha256:$ph,files:$f,bytes:$y}')
        fi
    done

    # 仅在当前目录所有桶全部成功时清理过期分卷，避免部分失败时误删
    if [ "$dir_fail" = "0" ]; then
        local existing keep_files cur
        existing=$(ol_list_names "$rdir" 2>/dev/null | awk -F'\t' '$1 ~ /^L3-.*\.tar\.zst(\.enc)?$/ {print $1}')
        keep_files=$(printf '%s' "$newjson" | jq -r '.buckets[]?.file' 2>/dev/null)
        while IFS= read -r cur; do
            [ -z "$cur" ] && continue
            if ! printf '%s\n' "$keep_files" | grep -qxF "$cur"; then
                [ "$DRY_RUN" = "1" ] && { log INFO "    [dry] 删除过期分卷 $cur"; continue; }
                ol_remove "$cur" "$rdir" && log INFO "    删除过期分卷 $cur"
            fi
        done <<< "$existing"
    fi

    printf '%s\n' "$newjson" | jq . > "$CACHE_ROOT/l3-$name.new.json"
    if [ "$DRY_RUN" = "0" ]; then
        ol_upload "$CACHE_ROOT/l3-$name.new.json" "$rdir/.state" >/dev/null 2>&1 \
            && log INFO "  状态已更新" || { record_fail "L3 $name 状态文件写入失败"; dir_fail=1; }
    fi
    log INFO "  $name 完成: 重传 $uploaded 卷（$(human "$upbytes")），未变 $skipped 卷"
    L3_REPORT+=("$name|$nfiles|$total|$uploaded|$skipped|$upbytes")
    return "$dir_fail"
}

# ------------------------------------------------------------------ 传输（上传 / 服务端复制）
load_prev() {
    PREV_RUN=""; PREV_MANIFEST=""
    [ "$DRY_RUN" = "1" ] && return 0
    PREV_MANIFEST="$CACHE_ROOT/prev-manifest.json"
    rm -f "$PREV_MANIFEST"
    local resp first
    resp=$(ol_api POST /api/fs/list "$(jq -cn --arg p "$DEST/runs" '{path:$p,page:1,per_page:500,refresh:true}')" 2>/dev/null)
    first=$(printf '%s' "$resp" | jq -r '.data.content[]? | select(.is_dir) | .name' 2>/dev/null \
            | sort -r | grep -vxF "$STAMP" | head -1)
    [ -z "$first" ] && return 0
    PREV_RUN="$first"
    ol_download "$DEST/runs/$first/MANIFEST.json" "$PREV_MANIFEST" 2>/dev/null || true
    [ -s "$PREV_MANIFEST" ] && jq -e '.archives' "$PREV_MANIFEST" >/dev/null 2>&1 || PREV_MANIFEST=""
    [ -n "$PREV_MANIFEST" ] && log INFO "上一批次: $PREV_RUN（将比对内容决定是否服务端复制）"
}

transfer_archive() { # LOCAL_FILE
    local f="$1" name sum psum prev_sha prev_plain prev_size r rsz
    name=$(basename "$f")
    sum=$(sha256sum "$f" | cut -d' ' -f1)
    psum="${PLAIN_SHA[$name]:-$sum}"
    if [ -n "$PREV_MANIFEST" ] && [ -n "$PREV_RUN" ] && [ "$PREV_RUN" != "$STAMP" ]; then
        prev_sha=$(jq -r --arg f "$name" '(.archives // [])[] | select(.file==$f) | .sha256 // empty' \
                    "$PREV_MANIFEST" 2>/dev/null | head -1)
        prev_plain=$(jq -r --arg f "$name" '(.archives // [])[] | select(.file==$f) | .plain_sha256 // .sha256 // empty' \
                    "$PREV_MANIFEST" 2>/dev/null | head -1)
        prev_size=$(jq -r --arg f "$name" '(.archives // [])[] | select(.file==$f) | .size // 0' \
                    "$PREV_MANIFEST" 2>/dev/null | head -1)
        if { [ -n "$prev_sha" ] && [ "$prev_sha" = "$sum" ]; } \
           || { [ -n "$prev_plain" ] && [ "$prev_plain" = "$psum" ]; }; then
            r=$(ol_api POST /api/fs/copy "$(jq -cn --arg s "$DEST/runs/$PREV_RUN" \
                --arg d "$REMOTE_RUN" --arg n "$name" '{src_dir:$s,dst_dir:$d,names:[$n]}')" 2>/dev/null)
            if printf '%s' "$r" | jq -e '.code==200' >/dev/null 2>&1; then
                rsz=$(ol_size "$REMOTE_RUN/$name")
                local expect_sz
                expect_sz=$([ "$ENCRYPT_ARCHIVES" = "1" ] && [ "$prev_size" -gt 0 ] && echo "$prev_size" || stat -c %s "$f")
                if [ "$rsz" = "$expect_sz" ] || [ "$rsz" = "-1" ]; then
                    log INFO "  服务端复制 $name（与上批次一致，省去上传）"
                    VIA[$name]="copy"
                    # 若启用加密且走了服务端复制，远端文件是上一批次的密文，清单应记录上一批次密文 sha256 与 size
                    if [ "$ENCRYPT_ARCHIVES" = "1" ] && [ -n "$prev_sha" ]; then
                        COPIED_SHA[$name]="$prev_sha"
                        COPIED_SIZE[$name]="$prev_size"
                    fi
                    return 0
                fi
                log WARN "  复制后尺寸不符(远端=$rsz 期望=$expect_sz)，改为上传"
            else
                log WARN "  复制失败，改为上传: ${r:0:120}"
            fi
        fi
    fi
    ol_upload "$f" "$REMOTE_RUN/$name" || return 1
    VIA[$name]="upload"
    return 0
}

declare -A COPIED_SHA=()
declare -A COPIED_SIZE=()

write_manifest() {
    local mf="$RUN_LOCAL/MANIFEST.json"
    local dur=$(( $(date +%s) - START_EPOCH ))
    local enc_bool
    enc_bool=$([ "$ENCRYPT_ARCHIVES" = "1" ] && echo true || echo false)

    local json
    json=$(jq -cn --arg ver "$VPSBAK_VER" --arg stamp "$STAMP" --arg host "$(hostname)" \
        --arg created "$(date -Is)" --arg dest "$REMOTE_RUN" --argjson dur "$dur" \
        --argjson enc "$enc_bool" --argjson fc "$FAIL_COUNT" \
        '{tool:"vpsbak",version:$ver,stamp:$stamp,host:$host,created:$created,dest:$dest,duration_sec:$dur,encrypted:$enc,fail_count:$fc,archives:[],l3:[],failures:[],summary:{}}')

    local a b size sum psum v
    local total_bytes=0 upload_bytes=0 copy_bytes=0
    : > "$RUN_LOCAL/SHA256SUMS.txt"

    if [ "${#ARCHIVES[@]}" -gt 0 ]; then
        for a in "${ARCHIVES[@]}"; do
            [ -f "$a" ] || continue
            b=$(basename "$a")
            v="${VIA[$b]:-upload}"
            if [ -n "${COPIED_SHA[$b]:-}" ]; then
                sum="${COPIED_SHA[$b]}"
                size="${COPIED_SIZE[$b]}"
            else
                size=$(stat -c %s "$a")
                sum=$(sha256sum "$a" | cut -d' ' -f1)
            fi
            psum="${PLAIN_SHA[$b]:-$sum}"
            total_bytes=$((total_bytes + size))
            if [ "$v" = "copy" ]; then
                copy_bytes=$((copy_bytes + size))
            else
                upload_bytes=$((upload_bytes + size))
            fi
            json=$(printf '%s' "$json" | jq --arg f "$b" --argjson s "$size" --arg h "$sum" \
                --arg ph "$psum" --arg v "$v" \
                '.archives += [{file:$f,size:$s,sha256:$h,plain_sha256:$ph,via:$v}]')
            printf '%s  %s\n' "$sum" "$b" >> "$RUN_LOCAL/SHA256SUMS.txt"
        done
    fi

    local r
    if [ "${#L3_REPORT[@]}" -gt 0 ]; then
        for r in "${L3_REPORT[@]}"; do
            [ -z "$r" ] && continue
            local nm nf tb up sk ub
            IFS='|' read -r nm nf tb up sk ub <<< "$r"
            json=$(printf '%s' "$json" | jq --arg n "$nm" --argjson f "$nf" --argjson b "$tb" \
                --argjson u "$up" --argjson s "$sk" --argjson y "$ub" \
                '.l3 += [{name:$n,files:$f,bytes:$b,reuploaded_buckets:$u,unchanged_buckets:$s,uploaded_bytes:$y}]')
        done
    fi

    if [ "${#FAIL_REASONS[@]}" -gt 0 ]; then
        local fr
        for fr in "${FAIL_REASONS[@]}"; do
            json=$(printf '%s' "$json" | jq --arg m "$fr" '.failures += [$m]')
        done
    fi

    local ratio="0"
    if [ "$total_bytes" -gt 0 ]; then
        ratio=$(awk -v c="$copy_bytes" -v t="$total_bytes" 'BEGIN{printf "%.4f", c/t}')
    fi
    json=$(printf '%s' "$json" | jq --argjson tb "$total_bytes" --argjson ub "$upload_bytes" \
        --argjson cb "$copy_bytes" --argjson cr "$ratio" --argjson sq "${#SQLITE_SNAPSHOTTED[@]}" \
        '.summary = {total_bytes:$tb,uploaded_bytes:$ub,copied_bytes:$cb,copy_ratio:$cr,sqlite_count:$sq}')

    printf '%s\n' "$json" | jq . > "$mf"
    log INFO "清单已生成: $mf (总计 $(human "$total_bytes")，复制省流 $(human "$copy_bytes"))"
}

prune() {
    [ "$KEEP" -le 0 ] && return 0
    log INFO "保留策略: 保留最近 $KEEP 个批次"
    local resp names i=0
    resp=$(ol_api POST /api/fs/list "$(jq -cn --arg p "$DEST/runs" '{path:$p,page:1,per_page:500,refresh:true}')" 2>/dev/null)
    names=$(printf '%s' "$resp" | jq -r '.data.content[]? | select(.is_dir) | .name' 2>/dev/null | sort -r)
    [ -z "$names" ] && { log INFO "无历史批次"; return 0; }
    while IFS= read -r d; do
        [ -z "$d" ] && continue
        i=$((i+1)); [ "$i" -le "$KEEP" ] && continue
        if [ "$DRY_RUN" = "1" ]; then log INFO "[dry] 删除旧批次 $d"; continue; fi
        ol_api POST /api/fs/remove "$(jq -cn --arg dir "$DEST/runs" --arg n "$d" '{dir:$dir,names:[$n]}')" >/dev/null 2>&1
        log INFO "已删除旧批次 $d"
    done <<< "$names"
}

list_runs() {
    ol_ready >/dev/null 2>&1 || die "OpenList 不可用"
    printf '%-22s %-8s %s\n' "批次" "文件数" "大小"
    ol_api POST /api/fs/list "$(jq -cn --arg p "$DEST/runs" '{path:$p,page:1,per_page:500,refresh:true}')" 2>/dev/null \
        | jq -r '.data.content[]? | select(.is_dir) | .name' 2>/dev/null | sort -r | while read -r d; do
        ol_api POST /api/fs/list "$(jq -cn --arg p "$DEST/runs/$d" '{path:$p,page:1,per_page:500,refresh:false}')" 2>/dev/null \
            | jq -r --arg d "$d" '"\($d) \(.data.total // 0) \([.data.content[]?|.size]|add // 0|tostring)"' 2>/dev/null \
            | awk '{printf "%-22s %-8s %s\n", $1, $2, $3}'
    done
    echo
    echo "L3 镜像:"
    ol_api POST /api/fs/list "$(jq -cn --arg p "$REMOTE_L3" '{path:$p,page:1,per_page:100,refresh:true}')" 2>/dev/null \
        | jq -r '.data.content[]? | "  \(.name)"' 2>/dev/null
}

do_check() {
    local ok=0
    log INFO "vpsbak $VPSBAK_VER 自检"
    for t in tar zstd curl jq find awk sha256sum numfmt openssl; do
        command -v "$t" >/dev/null 2>&1 && log INFO "  工具 ok: $t" || { log ERROR "  缺工具: $t"; ok=1; }
    done
    if command -v python3 >/dev/null 2>&1 && python3 -c "import sqlite3" >/dev/null 2>&1; then
        log INFO "  SQLite 快照: 就绪（Python sqlite3）"
    else
        log WARN "  SQLite 快照: 不可用（缺少 python3 sqlite3）"
    fi
    [ -r "$CONF" ] && log INFO "  配置: $CONF" || log WARN "  无配置文件: $CONF"
    if [ -r "$SECRETS_ENC" ] && [ -r "$SECRETS_KEY" ]; then
        log INFO "  加密凭据: 已启用 ($SECRETS_ENC)"
    else
        log INFO "  加密凭据: 未启用（使用明文配置）"
    fi
    if [ "$ENCRYPT_ARCHIVES" = "1" ]; then
        [ -r "$ARCHIVE_KEY_FILE" ] && log INFO "  归档加密: 已启用 ($ARCHIVE_KEY_FILE)" || { log ERROR "  归档加密已开启但缺少密钥: $ARCHIVE_KEY_FILE"; ok=1; }
    else
        log INFO "  归档加密: 关闭（可选开启）"
    fi
    if ol_ready; then
        if [ -n "$OL_USER" ] && [ -n "$OL_PASS" ]; then
            log INFO "  OpenList 鉴权: 账号登录模式 ($OL_USER)"
        else
            log INFO "  OpenList 鉴权: 静态令牌 (${#OL_TOKEN} 字符)"
        fi
    else
        ok=1
    fi
    local df_kb; df_kb=$(df -P "$STAGE_ROOT" 2>/dev/null | awk 'NR==2{print $4}')
    [ -n "${df_kb:-}" ] && log INFO "  暂存可用: $(human $((df_kb*1024)))"
    local p
    for p in "${L1_PATHS[@]:-}" "${L2A_PATHS[@]:-}" "${L2B_PATHS[@]:-}"; do
        [ -z "$p" ] && continue
        [ -e "$p" ] || log WARN "  路径不存在（打包时将自动跳过）: $p"
    done
    if [ "${SKIP_L3:-0}" = "1" ]; then
        log INFO "  L3 大文件: 已关闭（SKIP_L3=1）"
    elif [ "${#L3_PATHS[@]}" -gt 0 ]; then
        for p in "${L3_PATHS[@]}"; do
            [ -d "${p%%:*}" ] && log INFO "  L3 ok: ${p%%:*} ($(du -sh "${p%%:*}" 2>/dev/null | cut -f1))" \
                || log WARN "  L3 路径不存在: ${p%%:*}"
        done
    else
        log INFO "  L3 大文件: 未配置目录"
    fi
    log INFO "自检结束，问题数=$ok"
    return "$ok"
}

# ------------------------------------------------------------------ 主流程
main() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --all) ACTION=all;;
            --cfg) ACTION=cfg;;
            --files) ACTION=files;;
            --prune) ACTION=prune;;
            --list) ACTION=list;;
            --check) ACTION=check;;
            --discover) ACTION=discover;;
            --test-notify) ACTION=test-notify;;
            --no-upload) DO_UPLOAD=0;;
            --no-retention) DO_RETENTION=0;;
            --dry-run) DRY_RUN=1;;
            --keep) KEEP="$2"; shift;;
            --dest) DEST="$2"; REMOTE_RUN="$DEST/runs/$STAMP"; REMOTE_L3="$DEST/L3"; shift;;
            -h|--help) usage;;
            *) log ERROR "未知参数: $1"; exit 1;;
        esac
        shift
    done
    [ -z "$ACTION" ] && usage

    mkdir -p "$STAGE_ROOT" "$META_ROOT" "$CACHE_ROOT" "$(dirname "$LOCK_FILE")" 2>/dev/null
    exec 9>"$LOCK_FILE"
    flock -n 9 || { log ERROR "已有备份任务在运行（锁: $LOCK_FILE）"; exit 2; }
    LOCK_HELD=1
    printf '%s\t%s\t%s\n' "$$" "$ACTION" "$START_EPOCH" >&9

    log INFO "===== vpsbak $VPSBAK_VER  action=$ACTION  dry=$DRY_RUN ====="
    log INFO "批次 $STAMP  目标 $DEST"

    case "$ACTION" in
        check) do_check; exit $?;;
        list)  list_runs; exit $?;;
        prune) ol_ready || exit 1; prune; exit 0;;
        test-notify)
            send_notify "test" "这是一条来自 vpsbak ${VPSBAK_VER} 的测试通知（$(date '+%F %T')）。"
            exit $?;;
        discover)
            pm2_save
            discover_extra
            build_meta "$META_DIR"
            write_coverage "$META_DIR/coverage.md"
            sync_latest_reports
            rm -rf "$META_DIR" 2>/dev/null || true
            log INFO "== 未覆盖但已自动纳入（L2c）=="
            if [ "${#L2C_PATHS[@]}" -gt 0 ]; then
                local q; for q in "${L2C_PATHS[@]}"; do log INFO "  + $q"; done
            else log INFO "  （无）"; fi
            log INFO "== 未覆盖且未纳入（需人工处理）=="
            if [ "${#DISCOVER_WARN[@]}" -gt 0 ]; then
                for q in "${DISCOVER_WARN[@]}"; do log WARN "  ! $q"; done
            else log INFO "  （无）"; fi
            exit 0;;
    esac

    mkdir -p "$RUN_LOCAL"

    if [ "$ACTION" = "all" ] || [ "$ACTION" = "cfg" ]; then
        pm2_save
        discover_extra
        snapshot_sqlite
        build_meta "$META_DIR"
        write_coverage "$META_DIR/coverage.md"
        sync_latest_reports

        # L1 系统骨架（静态，排除密钥与活跃 SQLite，使其尽量命中服务端复制）
        TAR_EXCLUDES=(--exclude='*/secrets.key' --exclude='*/archive.key')
        [ "${#L1_EXCLUDES[@]}" -gt 0 ] && TAR_EXCLUDES+=("${L1_EXCLUDES[@]}")
        append_sqlite_excludes
        pack_safe "$RUN_LOCAL/L1-sys.tar.zst" "${L1_PATHS[@]:-}" || true
        TAR_EXCLUDES=()

        # L1 元数据独立成小包（每次含时间戳，不影响 L1-sys 稳定性）
        pack_safe "$RUN_LOCAL/L1-meta.tar.zst" "$META_DIR" || true

        # L2a 应用运行时栈（排除易变 pids/sock/logs/dump.pm2/__pycache__）
        TAR_EXCLUDES=(
            --exclude='*/.pm2/logs' --exclude='*/.pm2/pids' --exclude='*/.pm2/*.sock'
            --exclude='*/.pm2/pm2.pid' --exclude='*/.pm2/pm2.log*'
            --exclude='*/.pm2/dump.pm2' --exclude='*/.pm2/dump.pm2.bak'
            --exclude='*/.pm2/touch' --exclude='*/__pycache__' --exclude='*.pyc'
        )
        [ "$EXCLUDE_GITNEXUS" = "1" ] && TAR_EXCLUDES+=(--exclude='*/node_modules/gitnexus')
        [ "${#L2A_EXCLUDES[@]}" -gt 0 ] && TAR_EXCLUDES+=("${L2A_EXCLUDES[@]}")
        append_sqlite_excludes
        pack_safe "$RUN_LOCAL/L2a-pm2.tar.zst" "${L2A_PATHS[@]:-}" || true
        TAR_EXCLUDES=()

        # dump.pm2 单独成小包
        if [ -f "$PM2_HOME/dump.pm2" ]; then
            pack_safe "$RUN_LOCAL/L2a-pm2dump.tar.zst" "$PM2_HOME/dump.pm2" || true
        fi

        # L2b 服务与容器栈（排除 vim 交换文件、NPM 访问日志与活跃 SQLite）
        TAR_EXCLUDES=(
            --exclude='*.swp' --exclude='*.swo' --exclude='*~'
            --exclude='*/npm/data/logs' --exclude='*/npm/data/logs/*'
            --exclude='*.db-wal' --exclude='*.db-shm'
            --exclude='*.sqlite-wal' --exclude='*.sqlite-shm'
            --exclude='*.sqlite3-wal' --exclude='*.sqlite3-shm'
        )
        [ "${#L2B_EXCLUDES[@]}" -gt 0 ] && TAR_EXCLUDES+=("${L2B_EXCLUDES[@]}")
        append_sqlite_excludes
        pack_safe "$RUN_LOCAL/L2b-svc.tar.zst" "${L2B_PATHS[@]:-}" || true
        TAR_EXCLUDES=()

        # L2c 自动发现补入路径
        if [ "${#L2C_PATHS[@]}" -gt 0 ]; then
            TAR_EXCLUDES=(--exclude='*.swp' --exclude='*.swo' --exclude='*~')
            append_sqlite_excludes
            pack_safe "$RUN_LOCAL/L2c-extra.tar.zst" "${L2C_PATHS[@]}" || true
            TAR_EXCLUDES=()
        fi

        # L2-sqlite 一致性快照包
        if [ "${#SQLITE_SNAPSHOTTED[@]}" -gt 0 ]; then
            pack_dir_contents "$RUN_LOCAL/L2-sqlite.tar.zst" "$SQLITE_STAGE" || true
        fi

        # Docker named volumes
        pack_volumes "$RUN_LOCAL/L2b-volumes-"
    fi

    if [ "$ACTION" = "all" ] || [ "$ACTION" = "files" ]; then
        if [ "${SKIP_L3:-0}" = "1" ]; then
            log INFO "L3 已关闭（SKIP_L3=1），跳过大文件分桶备份"
        elif [ "${#L3_PATHS[@]}" -eq 0 ]; then
            log INFO "L3 未配置目录（L3_PATHS 为空），跳过大文件分桶备份"
        elif [ "$DO_UPLOAD" = "0" ]; then
            log WARN "L3 依赖上传通道，--no-upload 时跳过"
        else
            ol_ready || die "OpenList 不可用，无法同步 L3"
            local p
            for p in "${L3_PATHS[@]}"; do
                l3_sync_dir "${p%%:*}" "${p##*:}" || record_fail "L3 同步存在失败项: ${p%%:*}"
            done
        fi
    fi

    if [ "$ACTION" != "files" ] && [ -d "$RUN_LOCAL" ]; then
        cp -f "$SELF_DIR/vpsbak.sh" "$RUN_LOCAL/" 2>/dev/null || true
        cp -f "$SELF_DIR/restore.sh" "$RUN_LOCAL/" 2>/dev/null || true
        cp -f "$META_DIR/pm2-apps.md" "$RUN_LOCAL/" 2>/dev/null || true
        cp -f "$META_DIR/inventory.md" "$RUN_LOCAL/" 2>/dev/null || true
        cp -f "$META_DIR/coverage.md" "$RUN_LOCAL/" 2>/dev/null || true

        if [ "$DO_UPLOAD" = "1" ]; then
            ol_ready || die "OpenList 不可用，中止上传"
            ol_mkdir_p "$REMOTE_RUN"
            load_prev
            local a
            if [ "${#ARCHIVES[@]}" -gt 0 ]; then
                for a in "${ARCHIVES[@]}"; do
                    [ -f "$a" ] || continue
                    transfer_archive "$a" || die "关键归档传输失败: $(basename "$a")"
                done
            fi
        fi

        write_manifest

        if [ "$DO_UPLOAD" = "1" ]; then
            local f
            for f in vpsbak.sh restore.sh MANIFEST.json pm2-apps.md inventory.md coverage.md SHA256SUMS.txt; do
                if [ -f "$RUN_LOCAL/$f" ]; then
                    ol_upload "$RUN_LOCAL/$f" "$REMOTE_RUN/$f" || record_fail "附属文件上传失败: $f"
                fi
            done
            [ "$DO_RETENTION" = "1" ] && prune
        fi
    fi

    local elapsed=$(( $(date +%s) - START_EPOCH ))
    if [ "$KEEP_STAGING" != "1" ] && [ "$DRY_RUN" = "0" ]; then
        rm -rf "$RUN_LOCAL" "$META_DIR" "$CACHE_ROOT"/*.files "$CACHE_ROOT"/*.buckets "$CACHE_ROOT"/*.json 2>/dev/null || true
        log INFO "已清理本地暂存"
    else
        log INFO "本地暂存保留: $RUN_LOCAL"
    fi

    if [ "$FAIL_COUNT" -gt 0 ]; then
        log ERROR "===== 完成但存在 $FAIL_COUNT 项失败（耗时 ${elapsed}s） ====="
        send_notify "fail" "批次 $STAMP 完成但存在 $FAIL_COUNT 项失败（耗时 ${elapsed}s）: ${FAIL_REASONS[*]}" || true
        exit 1
    fi

    log INFO "===== 完成（耗时 ${elapsed}s） ====="
    send_notify "ok" "批次 $STAMP 备份成功（action=$ACTION，耗时 ${elapsed}s，目标 $DEST）" || true
}

main "$@"

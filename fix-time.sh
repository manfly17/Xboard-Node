
#!/usr/bin/env bash
# ============================================================
# VPS 永久自动校时工具
# Version: 2.1.0
#
# 首选：chrony / NTP 持续自动同步
# 备用：HTTPS Date 定时校时
#
# 备用模式：
#   正常校时：每 6 小时
#   失败重试：每 15 分钟
#   开机首次检查：2 分钟后
#
# 用法：
#   bash fix-time.sh
#   bash fix-time.sh Asia/Shanghai
# ============================================================

set -u

SCRIPT_VERSION="2.1.0"
TZ_TARGET="${1:-Asia/Shanghai}"

HTTP_SYNC_SCRIPT="/usr/local/sbin/fix-time-http-sync"
HTTP_SERVICE="/etc/systemd/system/fix-time-http.service"
HTTP_TIMER="/etc/systemd/system/fix-time-http.timer"
HTTP_STATE="/var/lib/fix-time-http/last-success"

NORMAL_INTERVAL=21600
RETRY_INTERVAL=900

CHRONY_UNIT=""
SYNC_MODE=""

log() {
    echo "[信息] $*"
}

warn() {
    echo "[提醒] $*" >&2
}

err() {
    echo "[错误] $*" >&2
}

die() {
    err "$*"
    exit 1
}

need_root() {
    [[ "$(id -u)" -eq 0 ]] || die "请使用 root 用户运行。"
}

check_systemd() {
    command -v systemctl >/dev/null 2>&1 &&
        [[ -d /run/systemd/system ]]
}

set_timezone() {
    log "设置时区：${TZ_TARGET}"

    if ! [[ -f "/usr/share/zoneinfo/${TZ_TARGET}" ]]; then
        warn "时区不存在：${TZ_TARGET}"
        return 1
    fi

    if command -v timedatectl >/dev/null 2>&1 &&
       timedatectl set-timezone "$TZ_TARGET" 2>/dev/null; then
        log "时区设置成功。"
        return 0
    fi

    if ln -sf "/usr/share/zoneinfo/${TZ_TARGET}" /etc/localtime; then
        echo "$TZ_TARGET" > /etc/timezone
        log "已通过 /etc/localtime 设置时区。"
        return 0
    fi

    warn "时区设置失败。"
    return 1
}

print_install_error() {
    local file="$1"

    echo
    err "chrony 安装过程失败，最近的错误信息："

    if [[ -s "$file" ]]; then
        tail -n 15 "$file" >&2
    else
        err "包管理器没有提供具体错误信息。"
    fi
}

install_chrony() {
    local output
    local update_rc=0
    local install_rc=0

    output="$(mktemp /var/tmp/fix-time-install.XXXXXX)" || {
        warn "无法创建安装日志。"
        return 1
    }

    log "检查 chrony 软件包..."

    if command -v chronyd >/dev/null 2>&1; then
        rm -f "$output"
        log "检测到 chrony 已安装。"
        return 0
    fi

    if command -v apt-get >/dev/null 2>&1; then

        log "使用 APT 安装 chrony..."

        export DEBIAN_FRONTEND=noninteractive

        if ! apt-get update >>"$output" 2>&1; then
            update_rc=1
            warn "APT 软件源更新失败，仍尝试使用现有软件包索引安装。"
        fi

        if apt-get install -y chrony >>"$output" 2>&1; then
            install_rc=0
        else
            install_rc=1
        fi

    elif command -v dnf >/dev/null 2>&1; then

        log "使用 DNF 安装 chrony..."

        if dnf install -y chrony >>"$output" 2>&1; then
            install_rc=0
        else
            install_rc=1
        fi

    elif command -v yum >/dev/null 2>&1; then

        log "使用 YUM 安装 chrony..."

        if yum install -y chrony >>"$output" 2>&1; then
            install_rc=0
        else
            install_rc=1
        fi

    else
        warn "未找到支持的包管理器。"
        rm -f "$output"
        return 1
    fi

    if (( install_rc != 0 )); then
        print_install_error "$output"
        rm -f "$output"
        return 1
    fi

    if (( update_rc != 0 )); then
        warn "软件源更新曾有错误，但 chrony 软件包安装成功。"
    fi

    rm -f "$output"

    if ! command -v chronyd >/dev/null 2>&1; then
        warn "安装命令成功，但未找到 chronyd 程序。"
        return 1
    fi

    log "chrony 安装成功。"
    return 0
}

find_chrony_unit() {
    local unit

    for unit in chrony.service chronyd.service; do
        if systemctl show "$unit" \
            -p LoadState --value 2>/dev/null |
            grep -qx loaded; then
            CHRONY_UNIT="$unit"
            return 0
        fi
    done

    return 1
}

enable_chrony() {
    log "检查 chrony 服务单元..."

    if ! find_chrony_unit; then
        warn "未找到 chrony.service 或 chronyd.service。"
        return 1
    fi

    log "检测到服务：${CHRONY_UNIT}"
    log "设置 chrony 开机启动..."

    if ! systemctl enable "$CHRONY_UNIT" 2>&1; then
        warn "chrony 开机启动设置失败。"
        return 1
    fi

    log "启动 chrony..."

    if ! systemctl restart "$CHRONY_UNIT" 2>&1; then
        warn "chrony 服务启动失败。"
        return 1
    fi

    sleep 2

    if ! systemctl is-active --quiet "$CHRONY_UNIT"; then
        warn "chrony 服务未处于 active 状态。"
        return 1
    fi

    if command -v chronyc >/dev/null 2>&1; then
        log "尝试立即进行首次时间校准..."
        chronyc -a makestep >/dev/null 2>&1 || \
            warn "首次立即校时未成功，chrony 将继续在后台尝试同步。"
    fi

    log "chrony 服务已启动并设置为开机自动运行。"

    return 0
}

disable_chrony() {
    local unit

    for unit in chrony.service chronyd.service; do
        if systemctl show "$unit" \
            -p LoadState --value 2>/dev/null |
            grep -qx loaded; then
            systemctl disable --now "$unit" >/dev/null 2>&1 || true
        fi
    done
}

create_http_sync_script() {
    log "创建 HTTPS Date 备用校时程序..."

    mkdir -p /usr/local/sbin /var/lib/fix-time-http || return 1

    cat > "$HTTP_SYNC_SCRIPT" <<'SYNC_SCRIPT'
#!/usr/bin/env bash

set -u

STATE="/var/lib/fix-time-http/last-success"
NORMAL_INTERVAL=21600

log() {
    echo "[fix-time-http] $*"
    logger -t fix-time-http "$*" 2>/dev/null || true
}

get_http_epoch() {
    local url="$1"
    local header=""
    local epoch=""

    if command -v curl >/dev/null 2>&1; then
        header="$(
            curl -fsSI \
                --connect-timeout 8 \
                --max-time 12 \
                "$url" 2>/dev/null |
            awk 'tolower($1) == "date:" {
                sub(/\r$/, "")
                sub(/^[^:]*:[[:space:]]*/, "")
                print
                exit
            }'
        )"
    fi

    if [[ -n "$header" ]]; then
        epoch="$(date -u -d "$header" +%s 2>/dev/null || true)"
    fi

    # curl 不可用或无法取得有效 Date 时，尝试 Python 标准库。
    if ! [[ "$epoch" =~ ^[0-9]+$ ]] &&
       command -v python3 >/dev/null 2>&1; then

        epoch="$(
            python3 -c '
import sys
import urllib.request
import email.utils

url = sys.argv[1]
req = urllib.request.Request(url, method="HEAD")

try:
    with urllib.request.urlopen(req, timeout=12) as r:
        value = r.headers.get("Date")
        if value:
            dt = email.utils.parsedate_to_datetime(value)
            print(int(dt.timestamp()))
except Exception:
    pass
' "$url" 2>/dev/null
        )"
    fi

    [[ "$epoch" =~ ^[0-9]+$ ]] || return 1

    (( epoch > 1700000000 )) || return 1

    printf '%s\n' "$epoch"
}

sync_time() {
    local last_success=0
    local now=0
    local epoch=""
    local source=""
    local url

    local urls=(
        "https://www.cloudflare.com/"
        "https://www.google.com/"
        "https://www.baidu.com/"
    )

    now="$(date +%s)"

    if [[ -s "$STATE" ]]; then
        read -r last_success < "$STATE" || true
    fi

    if [[ "$last_success" =~ ^[0-9]+$ ]] &&
       (( last_success > 0 && now >= last_success )) &&
       (( now - last_success < NORMAL_INTERVAL )); then

        log "距离上次成功校时未满 6 小时，本次跳过。"
        return 0
    fi

    log "开始获取 HTTPS Date 时间..."

    for url in "${urls[@]}"; do
        log "尝试时间源：${url}"

        epoch="$(get_http_epoch "$url" 2>/dev/null || true)"

        if [[ "$epoch" =~ ^[0-9]+$ ]]; then
            source="$url"
            break
        fi

        warn="时间源获取失败：${url}"
        log "$warn"
    done

    if [[ -z "$epoch" ]]; then
        log "所有 HTTPS 时间源均不可用，本次校时失败。"
        return 1
    fi

    log "获取时间成功：$(date -u -d "@${epoch}" '+%Y-%m-%d %H:%M:%S UTC')"

    if ! date -u -s "@${epoch}" >/dev/null 2>&1; then
        log "修改系统时间失败，可能缺少 CAP_SYS_TIME 权限。"
        return 1
    fi

    mkdir -p "$(dirname "$STATE")" || return 1

    now="$(date +%s)"
    printf '%s\n' "$now" > "${STATE}.tmp" || return 1
    mv -f "${STATE}.tmp" "$STATE" || return 1

    if command -v hwclock >/dev/null 2>&1; then
        hwclock --systohc >/dev/null 2>&1 || \
            log "RTC 写入失败，不影响本次系统时间校准。"
    fi

    log "HTTP Date 校时成功。"
    log "时间来源：${source}"
    log "当前时间：$(date '+%Y-%m-%d %H:%M:%S %Z')"

    return 0
}

sync_time
SYNC_SCRIPT

    chmod 755 "$HTTP_SYNC_SCRIPT"
}

create_http_systemd_units() {
    log "创建 HTTP 备用校时服务..."

    cat > "$HTTP_SERVICE" <<'SERVICE'
[Unit]
Description=HTTPS Date Automatic Time Synchronization
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fix-time-http-sync
SERVICE

    cat > "$HTTP_TIMER" <<'TIMER'
[Unit]
Description=HTTPS Date Automatic Time Synchronization Timer

[Timer]
OnBootSec=2min
OnUnitActiveSec=15min
AccuracySec=30s
Unit=fix-time-http.service

[Install]
WantedBy=timers.target
TIMER

    chmod 644 "$HTTP_SERVICE" "$HTTP_TIMER"

    systemctl daemon-reload || return 1

    log "启用备用校时定时器..."

    if ! systemctl enable --now fix-time-http.timer; then
        warn "HTTP 备用校时定时器启用失败。"
        return 1
    fi

    log "备用校时定时器已启用。"
    log "正常校时：每 6 小时。"
    log "失败重试：每 15 分钟。"
    log "开机首次检查：2 分钟后。"

    return 0
}

run_first_http_sync() {
    log "立即执行首次 HTTP Date 校时..."

    if systemctl start fix-time-http.service; then
        log "首次备用校时任务执行完毕。"
    else
        warn "首次备用校时未成功，后续定时器将自动重试。"
    fi
}

sync_rtc() {
    if command -v hwclock >/dev/null 2>&1; then
        hwclock --systohc >/dev/null 2>&1 || \
            warn "RTC 硬件时钟写入失败，不影响持续校时服务。"
    fi
}

show_chrony_status() {
    echo
    echo "=================================================="
    echo "             最终校时模式：chrony / NTP"
    echo "=================================================="

    echo "脚本版本：${SCRIPT_VERSION}"
    echo "时区：${TZ_TARGET}"
    echo "当前时间：$(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo
    echo "校时模式：chrony 持续 NTP 自动同步"
    echo "服务名称：${CHRONY_UNIT}"
    echo "开机启动：$(systemctl is-enabled "$CHRONY_UNIT" 2>/dev/null || echo 未启用)"
    echo "运行状态：$(systemctl is-active "$CHRONY_UNIT" 2>/dev/null || echo 未运行)"

    if command -v chronyc >/dev/null 2>&1; then
        echo
        echo "---------- NTP 同步状态 ----------"
        chronyc tracking 2>/dev/null || true
        echo
        chronyc sources -v 2>/dev/null || true
    fi

    echo
    echo "说明：chrony 已负责后台持续同步。"
    echo "首次同步可能需要等待 NTP 时间源响应。"
    echo "=================================================="
}

show_http_status() {
    echo
    echo "=================================================="
    echo "          最终校时模式：HTTPS Date 备用"
    echo "=================================================="

    echo "脚本版本：${SCRIPT_VERSION}"
    echo "时区：${TZ_TARGET}"
    echo "当前时间：$(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo
    echo "校时模式：HTTPS Date 定时自动校时"
    echo "开机启动：$(systemctl is-enabled fix-time-http.timer 2>/dev/null || echo 未启用)"
    echo "运行状态：$(systemctl is-active fix-time-http.timer 2>/dev/null || echo 未运行)"
    echo
    echo "正常校时：每 6 小时"
    echo "失败重试：每 15 分钟"
    echo "开机首次检查：2 分钟后"
    echo
    echo "定时器状态："
    systemctl list-timers fix-time-http.timer --no-pager 2>/dev/null || true

    echo
    if [[ -s "$HTTP_STATE" ]]; then
        local last
        read -r last < "$HTTP_STATE" || true

        if [[ "${last:-}" =~ ^[0-9]+$ ]]; then
            echo "上次成功校时：$(date -d "@${last}" '+%Y-%m-%d %H:%M:%S %Z')"
        else
            echo "上次成功校时：暂无有效记录"
        fi
    else
        echo "上次成功校时：暂无记录"
    fi

    echo
    echo "说明：HTTP Date 不是标准 NTP，精度低于 chrony。"
    echo "=================================================="
}

main() {
    echo
    echo "=================================================="
    echo "          VPS 永久自动校时工具 v${SCRIPT_VERSION}"
    echo "=================================================="
    echo

    need_root

    check_systemd ||
        die "当前系统没有运行 systemd，无法配置开机自动校时。"

    set_timezone ||
        warn "时区设置未成功，继续尝试配置校时。"

    echo
    log "第一优先级：尝试配置 chrony / NTP。"
    echo

    if install_chrony && enable_chrony; then

        # chrony 成功时，关闭 HTTP 备用定时器，避免双重校时。
        systemctl disable --now fix-time-http.timer \
            >/dev/null 2>&1 || true

        sync_rtc

        SYNC_MODE="chrony"

        show_chrony_status

    else

        echo
        warn "chrony 安装或启动失败。"
        warn "自动切换到 HTTPS Date 备用校时模式。"
        echo

        disable_chrony

        create_http_sync_script ||
            die "创建 HTTP 校时程序失败。"

        create_http_systemd_units ||
            die "创建或启用 HTTP 定时服务失败。"

        SYNC_MODE="http"

        run_first_http_sync
        sync_rtc

        show_http_status
    fi

    echo
    echo "=================================================="
    echo "                  安装结果"
    echo "=================================================="

    if [[ "$SYNC_MODE" == "chrony" ]]; then
        echo "[成功] 最终使用模式：chrony / NTP"
        echo "[成功] chrony 已配置为开机自动启动。"
        echo "[成功] 后续由 chrony 在后台持续同步。"
        echo "[信息] HTTP 备用定时器未启用。"
    else
        echo "[成功] 最终使用模式：HTTPS Date 备用校时"
        echo "[成功] systemd 定时器已设置开机启动。"
        echo "[信息] 正常校时周期：6 小时。"
        echo "[信息] 校时失败重试：15 分钟。"
        echo "[信息] 开机后 2 分钟首次检查。"
    fi

    echo
    echo "[提醒] 如果 VPS 是受限容器且没有 CAP_SYS_TIME，"
    echo "       容器内无法修改系统时间，需要在宿主机配置。"
    echo "=================================================="
    echo
}

main "$@"

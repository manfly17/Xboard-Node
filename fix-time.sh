
#!/usr/bin/env bash
# ============================================================
# VPS 永久自动校时工具
# Version: 3.0.0
# 功能：永久自动校时 / 取消永久自动校时 / 立即校准一次
# ============================================================

set -u

SCRIPT_VERSION="3.0.0"
TIMEZONE="Asia/Shanghai"

HTTP_DIR="/var/lib/fix-time-http"
HTTP_HELPER="/usr/local/sbin/fix-time-http-sync"
HTTP_SERVICE="/etc/systemd/system/fix-time-http.service"
HTTP_TIMER="/etc/systemd/system/fix-time-http.timer"

# -------------------- 终端颜色 --------------------

if [[ -t 1 ]]; then
    C_RESET='\033[0m'
    C_BOLD='\033[1m'
    C_CYAN='\033[36m'
    C_BLUE='\033[34m'
    C_GREEN='\033[32m'
    C_YELLOW='\033[33m'
    C_RED='\033[31m'
    C_GRAY='\033[90m'
else
    C_RESET=''
    C_BOLD=''
    C_CYAN=''
    C_BLUE=''
    C_GREEN=''
    C_YELLOW=''
    C_RED=''
    C_GRAY=''
fi

info()    { echo -e "${C_CYAN}[信息]${C_RESET} $*"; }
success() { echo -e "${C_GREEN}[成功]${C_RESET} $*"; }
warn()    { echo -e "${C_YELLOW}[提醒]${C_RESET} $*"; }
error()   { echo -e "${C_RED}[错误]${C_RESET} $*" >&2; }

line() {
    echo -e "${C_GRAY}------------------------------------------------------------${C_RESET}"
}

pause() {
    echo
    read -r -p "按 Enter 键返回菜单..." _
}

# -------------------- 基础检查 --------------------

check_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        error "请使用 root 权限运行此脚本。"
        exit 1
    fi
}

check_systemd() {
    if ! command -v systemctl >/dev/null 2>&1; then
        error "当前系统没有 systemctl，无法配置永久自动校时。"
        return 1
    fi

    if [[ ! -d /run/systemd/system ]]; then
        error "当前环境未运行 systemd，无法配置后台定时任务。"
        return 1
    fi

    return 0
}

set_timezone() {
    if command -v timedatectl >/dev/null 2>&1; then
        timedatectl set-timezone "$TIMEZONE" >/dev/null 2>&1 || true
    fi
}

show_header() {
    clear 2>/dev/null || true

    echo
    echo -e "${C_CYAN}${C_BOLD}  VPS 永久自动校时工具${C_RESET}"
    echo -e "${C_GRAY}  Version ${SCRIPT_VERSION}${C_RESET}"
    line

    if command -v timedatectl >/dev/null 2>&1; then
        echo -e "  系统时区：${C_BOLD}$(timedatectl show -p Timezone --value 2>/dev/null || echo 未知)${C_RESET}"
    fi

    echo -e "  VPS 当前时间：${C_BOLD}$(date '+%Y-%m-%d %H:%M:%S %Z')${C_RESET}"
    line
}

# -------------------- 获取 HTTPS 标准时间 --------------------

get_http_epoch() {
    local url headers date_value epoch

    local urls=(
        "https://www.cloudflare.com/"
        "https://www.google.com/"
        "https://www.baidu.com/"
    )

    for url in "${urls[@]}"; do
        headers=""

        if command -v curl >/dev/null 2>&1; then
            headers=$(curl -sSI --max-time 8 "$url" 2>/dev/null || true)

            date_value=$(printf '%s\n' "$headers" |
                awk 'BEGIN{IGNORECASE=1} /^Date:/ {
                    sub(/^[^:]*:[[:space:]]*/, "");
                    sub(/\r$/, "");
                    print;
                    exit
                }')

            if [[ -n "$date_value" ]]; then
                epoch=$(date -u -d "$date_value" +%s 2>/dev/null || true)

                if [[ "$epoch" =~ ^[0-9]+$ ]]; then
                    echo "$epoch"
                    return 0
                fi
            fi
        fi

        # curl 不可用或请求失败时，尝试 Python
        if command -v python3 >/dev/null 2>&1; then
            epoch=$(python3 - "$url" <<'PY' 2>/dev/null || true
import sys
import urllib.request
import email.utils

url = sys.argv[1]
try:
    req = urllib.request.Request(url, method="HEAD")
    with urllib.request.urlopen(req, timeout=8) as response:
        value = response.headers.get("Date")
        if value:
            dt = email.utils.parsedate_to_datetime(value)
            print(int(dt.timestamp()))
except Exception:
    pass
PY
)

            if [[ "$epoch" =~ ^[0-9]+$ ]]; then
                echo "$epoch"
                return 0
            fi
        fi
    done

    return 1
}

# -------------------- 时间偏差显示 --------------------

show_time_difference() {
    local reference="$1"
    local local_time="$2"
    local difference
    local absolute

    difference=$((reference - local_time))
    absolute=${difference#-}

    echo
    line
    echo -e "${C_BOLD}  时间偏差检测${C_RESET}"
    line

    echo "  VPS 当前时间：$(date -d "@$local_time" '+%Y-%m-%d %H:%M:%S')"
    echo "  参考标准时间：$(date -d "@$reference" '+%Y-%m-%d %H:%M:%S UTC')"

    if (( difference > 0 )); then
        echo -e "  检测结果：${C_YELLOW}VPS 时间慢了 ${absolute} 秒${C_RESET}"
    elif (( difference < 0 )); then
        echo -e "  检测结果：${C_YELLOW}VPS 时间快了 ${absolute} 秒${C_RESET}"
    else
        echo -e "  检测结果：${C_GREEN}VPS 时间与参考时间一致${C_RESET}"
    fi

    line
}

# -------------------- chrony 状态检测 --------------------

get_chrony_service() {
    local service

    for service in chrony.service chronyd.service; do
        if systemctl list-unit-files "$service" --no-legend 2>/dev/null |
            grep -q "$service"; then
            echo "$service"
            return 0
        fi
    done

    return 1
}

chrony_is_synced() {
    command -v chronyc >/dev/null 2>&1 || return 1

    local tracking leap reference stratum sources

    tracking=$(chronyc tracking 2>/dev/null) || return 1

    leap=$(printf '%s\n' "$tracking" |
        awk -F: '/Leap status/ {
            sub(/^[[:space:]]*/, "", $2);
            print $2
        }')

    reference=$(printf '%s\n' "$tracking" |
        awk -F: '/Reference ID/ {
            sub(/^[[:space:]]*/, "", $2);
            print $2
        }')

    stratum=$(printf '%s\n' "$tracking" |
        awk -F: '/Stratum/ {
            sub(/^[[:space:]]*/, "", $2);
            print $2
        }')

    [[ "$leap" == "Normal" ]] || return 1
    [[ -n "$reference" && "$reference" != "00000000" ]] || return 1
    [[ "$stratum" =~ ^[0-9]+$ ]] || return 1
    (( stratum > 0 )) || return 1

    sources=$(chronyc sources 2>/dev/null) || return 1

    printf '%s\n' "$sources" |
        awk '$1 ~ /\*/ {found=1} END {exit !found}'
}

# -------------------- 安装 chrony --------------------

install_chrony() {
    info "正在检查 chrony 时间同步服务..."

    if command -v chronyc >/dev/null 2>&1; then
        success "检测到 chrony 已安装。"
        return 0
    fi

    info "系统尚未安装 chrony，准备安装..."

    if command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq || warn "软件源更新失败，将继续尝试安装。"
        apt-get install -y chrony
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y chrony
    elif command -v yum >/dev/null 2>&1; then
        yum install -y chrony
    elif command -v apk >/dev/null 2>&1; then
        apk add chrony
    else
        error "无法识别当前系统的软件包管理器。"
        return 1
    fi

    command -v chronyc >/dev/null 2>&1 || {
        error "chrony 安装后仍无法找到 chronyc。"
        return 1
    }

    success "chrony 安装完成。"
    return 0
}

start_chrony() {
    local service

    service=$(get_chrony_service 2>/dev/null || true)

    if [[ -z "$service" ]]; then
        if systemctl list-unit-files chrony.service --no-legend 2>/dev/null |
            grep -q chrony; then
            service="chrony.service"
        elif systemctl list-unit-files chronyd.service --no-legend 2>/dev/null |
            grep -q chronyd; then
            service="chronyd.service"
        else
            error "找不到 chrony systemd 服务。"
            return 1
        fi
    fi

    if ! systemctl enable --now "$service" >/dev/null 2>&1; then
        error "chrony 服务启动或设置开机启动失败。"
        return 1
    fi

    success "chrony 服务已启动，并设置为开机启动。"
    return 0
}

wait_chrony_sync() {
    local i

    info "正在等待 NTP 首次同步，最多等待 30 秒..."

    for i in {1..6}; do
        if chrony_is_synced; then
            success "chrony 已完成 NTP 同步。"
            return 0
        fi

        sleep 5
    done

    warn "chrony 服务已运行，但暂未完成 NTP 同步。"
    warn "将启用 HTTPS Date 备用校时，chrony 会继续在后台尝试同步。"
    return 1
}

# -------------------- 安装 HTTP 备用校时 --------------------

install_http_fallback() {
    info "正在配置 HTTPS Date 备用校时..."

    mkdir -p "$HTTP_DIR" || return 1

    cat > "$HTTP_HELPER" <<'HELPER'
#!/usr/bin/env bash
set -u

STATE_DIR="/var/lib/fix-time-http"
LAST_SUCCESS="$STATE_DIR/last-success"

mkdir -p "$STATE_DIR" || exit 1

# NTP 已经同步时，不再修改系统时间。
if command -v chronyc >/dev/null 2>&1; then
    tracking=$(chronyc tracking 2>/dev/null || true)

    leap=$(printf '%s\n' "$tracking" |
        awk -F: '/Leap status/ {
            sub(/^[[:space:]]*/, "", $2);
            print $2
        }')

    reference=$(printf '%s\n' "$tracking" |
        awk -F: '/Reference ID/ {
            sub(/^[[:space:]]*/, "", $2);
            print $2
        }')

    stratum=$(printf '%s\n' "$tracking" |
        awk -F: '/Stratum/ {
            sub(/^[[:space:]]*/, "", $2);
            print $2
        }')

    sources=$(chronyc sources 2>/dev/null || true)

    if [[ "$leap" == "Normal" &&
          -n "$reference" &&
          "$reference" != "00000000" &&
          "$stratum" =~ ^[0-9]+$ ]] &&
       (( stratum > 0 )) &&
       printf '%s\n' "$sources" | awk '$1 ~ /\*/ {found=1} END {exit !found}'; then
        exit 0
    fi
fi

# 成功校时后 12 小时内不重复请求。
now=$(date +%s)
if [[ -f "$LAST_SUCCESS" ]]; then
    last=$(cat "$LAST_SUCCESS" 2>/dev/null || echo 0)
    if [[ "$last" =~ ^[0-9]+$ ]] && (( now - last < 43200 )); then
        exit 0
    fi
fi

get_epoch() {
    local url headers value epoch

    local urls=(
        "https://www.cloudflare.com/"
        "https://www.google.com/"
        "https://www.baidu.com/"
    )

    for url in "${urls[@]}"; do
        if command -v curl >/dev/null 2>&1; then
            headers=$(curl -sSI --max-time 8 "$url" 2>/dev/null || true)

            value=$(printf '%s\n' "$headers" |
                awk 'BEGIN{IGNORECASE=1} /^Date:/ {
                    sub(/^[^:]*:[[:space:]]*/, "");
                    sub(/\r$/, "");
                    print;
                    exit
                }')

            if [[ -n "$value" ]]; then
                epoch=$(date -u -d "$value" +%s 2>/dev/null || true)
                if [[ "$epoch" =~ ^[0-9]+$ ]]; then
                    echo "$epoch"
                    return 0
                fi
            fi
        fi

        if command -v python3 >/dev/null 2>&1; then
            epoch=$(python3 - "$url" <<'PY' 2>/dev/null || true
import sys
import urllib.request
import email.utils

try:
    req = urllib.request.Request(sys.argv[1], method="HEAD")
    with urllib.request.urlopen(req, timeout=8) as response:
        value = response.headers.get("Date")
        if value:
            print(int(email.utils.parsedate_to_datetime(value).timestamp()))
except Exception:
    pass
PY
)
            if [[ "$epoch" =~ ^[0-9]+$ ]]; then
                echo "$epoch"
                return 0
            fi
        fi
    done

    return 1
}

epoch=$(get_epoch) || exit 1

date -u -s "@$epoch" >/dev/null 2>&1 || exit 1

if command -v hwclock >/dev/null 2>&1; then
    hwclock --systohc >/dev/null 2>&1 || true
fi

date +%s > "$LAST_SUCCESS"
exit 0
HELPER

    chmod 755 "$HTTP_HELPER" || return 1

    cat > "$HTTP_SERVICE" <<EOF
[Unit]
Description=HTTPS Date Backup Time Synchronization
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$HTTP_HELPER
EOF

    cat > "$HTTP_TIMER" <<'EOF'
[Unit]
Description=HTTPS Date Backup Time Synchronization Timer

[Timer]
OnBootSec=2min
OnUnitActiveSec=15min
AccuracySec=30s
Unit=fix-time-http.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload || return 1

    systemctl enable --now fix-time-http.timer || return 1

    success "HTTPS Date 备用校时已启用。"
    return 0
}

# -------------------- 显示永久校时状态 --------------------

show_permanent_status() {
    local service
    service=$(get_chrony_service 2>/dev/null || true)

    echo
    line
    echo -e "${C_BOLD}  永久自动校时状态${C_RESET}"
    line

    if [[ -n "$service" ]] && systemctl is-active --quiet "$service"; then
        echo -e "  chrony 服务：${C_GREEN}运行中${C_RESET}"
    else
        echo -e "  chrony 服务：${C_YELLOW}未运行${C_RESET}"
    fi

    if [[ -n "$service" ]] && systemctl is-enabled --quiet "$service"; then
        echo -e "  开机启动：${C_GREEN}已启用${C_RESET}"
    else
        echo -e "  开机启动：${C_YELLOW}未启用${C_RESET}"
    fi

    if chrony_is_synced; then
        echo -e "  NTP 同步：${C_GREEN}已完成${C_RESET}"
        echo "  当前模式：chrony / NTP"
    else
        echo -e "  NTP 同步：${C_YELLOW}尚未完成${C_RESET}"

        if systemctl is-active --quiet fix-time-http.timer; then
            echo -e "  HTTP 备用：${C_GREEN}已启用${C_RESET}"
            echo "  当前模式：chrony + HTTPS Date 双重保障"
        else
            echo -e "  HTTP 备用：${C_RED}未启用${C_RESET}"
        fi
    fi

    echo
    echo "  HTTP 检查：每 15 分钟执行一次"
    echo "  正常校时：距离上次成功满 12 小时才执行"
    echo "  失败重试：下一轮 15 分钟后再次尝试"
    echo "  NTP 恢复：HTTP 自动停止修改系统时间"
    line
}

# -------------------- 选项 1：永久自动校时 --------------------

install_permanent_sync() {
    show_header

    echo -e "${C_BOLD}  安装永久自动校时${C_RESET}"
    line

    info "将优先使用 chrony / NTP。"
    info "NTP 暂时不可用时，自动启用 HTTPS Date 备用校时。"
    echo

    local reference local_time
    reference=$(get_http_epoch) || {
        warn "暂时无法获取 HTTPS 参考时间，仍将继续配置 NTP。"
        reference=""
    }

    local_time=$(date +%s)

    if [[ -n "$reference" ]]; then
        show_time_difference "$reference" "$local_time"
    fi

    set_timezone

    if ! check_systemd; then
        pause
        return
    fi

    if install_chrony && start_chrony; then
        if wait_chrony_sync; then
            # 即使 NTP 当前正常，也保留 HTTP 备用监测。
            install_http_fallback || warn "HTTP 备用校时配置失败。"
        else
            install_http_fallback || {
                error "HTTP 备用校时配置失败。"
                pause
                return
            }

            info "正在执行首次 HTTP 备用校时..."
            "$HTTP_HELPER" || warn "首次 HTTP 校时未成功，后台会继续重试。"
        fi
    else
        warn "chrony 无法正常安装或启动，将使用 HTTPS Date 备用校时。"

        # chrony 启动失败时停止其自动启动，避免留下无效服务。
        systemctl disable --now chrony.service >/dev/null 2>&1 || true
        systemctl disable --now chronyd.service >/dev/null 2>&1 || true

        if ! install_http_fallback; then
            error "HTTP 备用校时配置失败。"
            pause
            return
        fi

        info "正在执行首次 HTTP 校时..."
        "$HTTP_HELPER" || warn "首次 HTTP 校时未成功，后台会继续重试。"
    fi

    show_permanent_status

    success "永久自动校时配置流程已完成。"
    echo
    warn "注意：HTTP Date 是备用时间来源，精度通常低于 NTP。"
    pause
}

# -------------------- 选项 2：取消永久自动校时 --------------------

cancel_permanent_sync() {
    show_header

    echo -e "${C_BOLD}  取消永久自动校时${C_RESET}"
    line

    warn "此操作将停止并删除本工具配置的 HTTP 备用校时。"
    warn "同时停止并禁用 chrony / chronyd 服务。"
    echo
    warn "如果 chrony 原本由其他程序或服务使用，也会受到影响。"
    echo

    read -r -p "确认取消永久自动校时？[y/N]：" answer

    case "$answer" in
        y|Y|yes|YES)
            ;;
        *)
            info "已取消操作，没有修改系统配置。"
            pause
            return
            ;;
    esac

    info "正在停止 HTTP 备用定时器..."
    systemctl disable --now fix-time-http.timer >/dev/null 2>&1 || true
    systemctl stop fix-time-http.service >/dev/null 2>&1 || true

    info "正在删除 HTTP 备用校时文件..."
    rm -f "$HTTP_TIMER" "$HTTP_SERVICE" "$HTTP_HELPER"
    rm -rf "$HTTP_DIR"

    info "正在停止并禁用 chrony..."
    systemctl disable --now chrony.service >/dev/null 2>&1 || true
    systemctl disable --now chronyd.service >/dev/null 2>&1 || true

    systemctl daemon-reload
    systemctl reset-failed >/dev/null 2>&1 || true

    line
    success "永久自动校时已取消。"
    echo "  HTTP 备用定时器：已删除"
    echo "  HTTP 校时程序：已删除"
    echo "  chrony 自动启动：已禁用"
    echo
    warn "chrony 软件包没有卸载。"
    warn "系统时区没有修改。"
    line

    pause
}

# -------------------- 选项 3：立即校准一次 --------------------

one_time_sync() {
    show_header

    echo -e "${C_BOLD}  立即校准一次时间${C_RESET}"
    line

    info "本操作只校准当前系统时间。"
    info "不会安装定时任务，也不会启用后台自动校时。"
    echo

    set_timezone

    local reference local_time

    info "正在获取 HTTPS 标准时间..."

    reference=$(get_http_epoch) || {
        error "无法从时间服务器获取标准时间。"
        warn "请检查 VPS 网络、DNS 或 HTTPS 连接。"
        pause
        return
    }

    local_time=$(date +%s)
    show_time_difference "$reference" "$local_time"

    info "正在校准系统时间..."

    if ! date -u -s "@$reference" >/dev/null 2>&1; then
        error "系统时间校准失败。"
        warn "请确认当前环境允许修改系统时间。"
        pause
        return
    fi

    if command -v hwclock >/dev/null 2>&1; then
        hwclock --systohc >/dev/null 2>&1 || true
    fi

    echo
    line
    success "本次时间校准成功。"
    echo "  校准后时间：$(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo
    echo -e "  后台自动校时：${C_GRAY}未启用${C_RESET}"
    echo -e "  定时任务：${C_GRAY}未创建${C_RESET}"
    line

    pause
}

# -------------------- 主菜单 --------------------

main_menu() {
    while true; do
        show_header

        echo -e "${C_BOLD}  请选择操作${C_RESET}"
        echo
        echo -e "  ${C_GREEN}1.${C_RESET} 安装并启用永久自动校时"
        echo -e "     ${C_GRAY}NTP 优先，HTTPS Date 备用，开机自动运行${C_RESET}"
        echo
        echo -e "  ${C_YELLOW}2.${C_RESET} 取消永久自动校时"
        echo -e "     ${C_GRAY}停止并删除后台自动校时配置${C_RESET}"
        echo
        echo -e "  ${C_CYAN}3.${C_RESET} 只立即校准一次时间"
        echo -e "     ${C_GRAY}仅校准当前时间，不启用后台自动校时${C_RESET}"
        echo
        echo -e "  ${C_GRAY}0. 退出${C_RESET}"
        echo
        line

        read -r -p "请输入选项 [0-3]：" choice

        case "$choice" in
            1)
                install_permanent_sync
                ;;
            2)
                cancel_permanent_sync
                ;;
            3)
                one_time_sync
                ;;
            0)
                echo
                info "已退出。"
                exit 0
                ;;
            *)
                error "无效选项，请输入 0、1、2 或 3。"
                sleep 1
                ;;
        esac
    done
}

# -------------------- 程序入口 --------------------

check_root
main_menu

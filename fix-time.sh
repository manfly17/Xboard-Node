#!/usr/bin/env bash
set -u

TZ_TARGET="${1:-Asia/Shanghai}"
MAX_DRIFT_WARN=5

log()  { printf '[%s] %s\n' "$(date -u '+%F %T UTC')" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(date -u '+%F %T UTC')" "$*" >&2; }

need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        warn "请使用 root 或 sudo 运行此脚本"
        exit 1
    fi
}

get_http_epoch() {
    local hdr date_str epoch
    for url in "https://cloudflare.com" "https://www.google.com" "https://www.baidu.com"; do
        hdr=$(curl -sI --max-time 4 "$url" 2>/dev/null | tr -d '\r' | awk -F': ' 'tolower($1)=="date"{print $2; exit}')
        if [ -n "$hdr" ]; then
            epoch=$(date -d "$hdr" +%s 2>/dev/null || true)
            if [[ "$epoch" =~ ^[0-9]+$ ]] && [ "$epoch" -gt 1700000000 ]; then
                printf '%s\n' "$epoch"
                return 0
            fi
        fi
    done
    return 1
}

set_timezone() {
    if command -v timedatectl >/dev/null 2>&1; then
        timedatectl set-timezone "$TZ_TARGET" 2>/dev/null || true
    elif [ -f "/usr/share/zoneinfo/$TZ_TARGET" ]; then
        ln -sf "/usr/share/zoneinfo/$TZ_TARGET" /etc/localtime
    fi
}

sync_with_ntp_client() {
    if command -v chronyc >/dev/null 2>&1; then
        systemctl enable --now chrony 2>/dev/null || systemctl enable --now chronyd 2>/dev/null || true
        chronyc makestep >/dev/null 2>&1 && return 0
    fi

    if systemctl list-unit-files 2>/dev/null | grep -q '^systemd-timesyncd\.service'; then
        timedatectl set-ntp true 2>/dev/null || true
        systemctl restart systemd-timesyncd 2>/dev/null || true
        sleep 2
        if timedatectl show -p NTPSynchronized --value 2>/dev/null | grep -q '^yes$'; then
            return 0
        fi
    fi

    if command -v ntpdate >/dev/null 2>&1; then
        ntpdate -u pool.ntp.org >/dev/null 2>&1 && return 0
    fi

    return 1
}

install_chrony_if_possible() {
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq chrony >/dev/null 2>&1 || return 1
        systemctl enable --now chrony >/dev/null 2>&1 || true
        chronyc makestep >/dev/null 2>&1 || true
        return 0
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q chrony >/dev/null 2>&1 || return 1
        systemctl enable --now chronyd >/dev/null 2>&1 || true
        chronyc makestep >/dev/null 2>&1 || true
        return 0
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q chrony >/dev/null 2>&1 || return 1
        systemctl enable --now chronyd >/dev/null 2>&1 || true
        chronyc makestep >/dev/null 2>&1 || true
        return 0
    fi
    return 1
}

sync_rtc_safe() {
    if command -v hwclock >/dev/null 2>&1; then
        # 若 RTC 明显异常或不可写，不让脚本中断
        hwclock --systohc >/dev/null 2>&1 || warn "hwclock --systohc 跳过（可能是虚拟化/容器限制）"
    fi
}

main() {
    need_root

    local before_epoch net_epoch after_epoch diff
    before_epoch=$(date +%s)
    log "校准前: $(date -u '+%F %T UTC') (epoch=$before_epoch), 目标时区=$TZ_TARGET"

    set_timezone

    if ! sync_with_ntp_client; then
        warn "现有 NTP 同步未直接成功，尝试 HTTP Date 兜底校准..."
        if net_epoch=$(get_http_epoch); then
            date -u -s "@${net_epoch}" >/dev/null 2>&1 || warn "date -u -s 失败（容器可能锁定了宿主机时钟）"
        fi
        install_chrony_if_possible || warn "未能自动安装 chrony，请检查包管理器或网络"
    fi

    sync_rtc_safe

    after_epoch=$(date +%s)
    log "校准后: $(date -u '+%F %T UTC') (epoch=$after_epoch)"

    if net_epoch=$(get_http_epoch); then
        diff=$((after_epoch - net_epoch))
        log "与 HTTP 标准时间偏差: ${diff}s"
        if [ "${diff#-}" -gt "$MAX_DRIFT_WARN" ]; then
            warn "偏差仍大于 ${MAX_DRIFT_WARN}s，可能是宿主机锁定了 guest 时钟（需在宿主机或面板侧同步）"
        fi
    fi

    if command -v timedatectl >/dev/null 2>&1; then
        timedatectl status --no-pager | sed -n '1,6p'
    fi
}

main "$@"
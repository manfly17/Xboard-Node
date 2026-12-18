#!/usr/bin/env bash
# VPS 系统时间校准脚本
# 用法: bash fix-time.sh [时区]
set -u

TZ_TARGET="${1:-Asia/Shanghai}"
MAX_DRIFT_WARN=5
HTTP_TIMEOUT=5
NTP_MODE="none"

log()  { printf '[%s] %s\n' "$(date -u '+%F %T UTC')" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(date -u '+%F %T UTC')" "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        warn "请使用 root 或 sudo 运行此脚本"
        exit 1
    fi
}

validate_timezone() {
    if [ ! -e "/usr/share/zoneinfo/$TZ_TARGET" ]; then
        warn "无效或不可用的时区: $TZ_TARGET"
        return 1
    fi

    if have timedatectl; then
        if timedatectl set-timezone "$TZ_TARGET" >/dev/null 2>&1; then
            log "时区已设置为: $TZ_TARGET"
            return 0
        fi
        warn "timedatectl 设置时区失败，尝试直接设置 /etc/localtime"
    fi

    if ln -sf "/usr/share/zoneinfo/$TZ_TARGET" /etc/localtime; then
        log "已通过 /etc/localtime 设置时区: $TZ_TARGET"
        return 0
    fi

    warn "时区设置失败"
    return 1
}

# 使用 HTTP Date 获取参考时间。Date 响应头精度为秒，因此最终偏差
# 允许存在约 1-2 秒的量化误差。
get_http_epoch() {
    local url hdr epoch
    for url in \
        "https://www.cloudflare.com/" \
        "https://www.google.com/" \
        "https://www.baidu.com/"; do

        hdr=$(
            curl -fsSI --connect-timeout "$HTTP_TIMEOUT" \
                --max-time "$HTTP_TIMEOUT" "$url" 2>/dev/null |
                tr -d '\r' |
                awk 'tolower($1)=="date:" {
                    sub(/^[^:]*:[[:space:]]*/, "")
                    print
                    exit
                }'
        ) || hdr=""

        [ -n "$hdr" ] || continue
        epoch=$(date -u -d "$hdr" +%s 2>/dev/null) || continue

        if [[ "$epoch" =~ ^[0-9]+$ ]] && [ "$epoch" -gt 1700000000 ]; then
            printf '%s\n' "$epoch"
            return 0
        fi
    done
    return 1
}

chrony_service_start() {
    have systemctl || return 1

    if systemctl list-unit-files 2>/dev/null | grep -q '^chrony\.service'; then
        systemctl enable --now chrony >/dev/null 2>&1
    elif systemctl list-unit-files 2>/dev/null | grep -q '^chronyd\.service'; then
        systemctl enable --now chronyd >/dev/null 2>&1
    else
        return 1
    fi
}

check_chrony_sync() {
    have chronyc || return 1

    chronyc tracking >/dev/null 2>&1 || return 1
    chronyc tracking 2>/dev/null |
        grep -qiE '^[[:space:]]*Leap status[[:space:]]*:[[:space:]]*Normal([[:space:]]|$)' ||
        return 1

    # 要求 chrony 至少有一个已选中或可参与同步的时间源。
    chronyc sources -n 2>/dev/null |
        awk '$1 ~ /^\^\*/ || $1 ~ /^\^\+/' |
        grep -q .
}

check_timesyncd_sync() {
    have timedatectl || return 1
    timedatectl show -p NTPSynchronized --value 2>/dev/null |
        grep -qx 'yes'
}

sync_with_ntp_client() {
    local i

    # chrony
    if have chronyc; then
        chrony_service_start || true
        chronyc makestep >/dev/null 2>&1 || true
        if check_chrony_sync; then
            NTP_MODE="persistent"
            log "chrony 已确认同步成功"
            return 0
        fi
    fi

    # systemd-timesyncd
    if have systemctl &&
       systemctl list-unit-files 2>/dev/null |
           grep -q '^systemd-timesyncd\.service'; then
        timedatectl set-ntp true >/dev/null 2>&1 || true
        systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || true
        systemctl restart systemd-timesyncd >/dev/null 2>&1 || true

        for i in 1 2 3 4 5 6; do
            check_timesyncd_sync && {
                NTP_MODE="persistent"
                log "systemd-timesyncd 已确认同步成功"
                return 0
            }
            sleep 2
        done
    fi

    # ntpdate 是一次性校时工具，不代表持续 NTP 服务已建立。
    if have ntpdate; then
        if ntpdate -u pool.ntp.org >/dev/null 2>&1; then
            NTP_MODE="oneshot"
            log "ntpdate 一次性校时成功（不代表持续 NTP 服务已建立）"
            return 0
        fi
    fi

    return 1
}

install_chrony_if_possible() {
    if ! have systemctl; then
        warn "当前环境没有 systemd，无法自动建立 chrony 系统服务"
        return 1
    fi

    if have apt-get; then
        log "尝试通过 APT 安装 chrony..."
        if DEBIAN_FRONTEND=noninteractive apt-get update -qq &&
           DEBIAN_FRONTEND=noninteractive apt-get install -y -qq chrony; then
            chrony_service_start || true
            return 0
        fi
    elif have dnf; then
        log "尝试通过 DNF 安装 chrony..."
        if dnf install -y -q chrony; then
            chrony_service_start || true
            return 0
        fi
    elif have yum; then
        log "尝试通过 YUM 安装 chrony..."
        if yum install -y -q chrony; then
            chrony_service_start || true
            return 0
        fi
    else
        warn "未找到支持的包管理器，无法自动安装 chrony"
        return 1
    fi

    warn "chrony 自动安装失败；HTTP 校时结果仍会保留"
    return 1
}

sync_rtc_safe() {
    if have hwclock; then
        if hwclock --systohc >/dev/null 2>&1; then
            log "RTC 硬件时钟已尝试同步"
        else
            warn "RTC 写入失败或不受虚拟化环境支持，已跳过"
        fi
    fi
}

show_sync_status() {
    local ntp_sync="unknown" ntp_service="unknown"

    if have timedatectl; then
        ntp_sync=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
        ntp_service=$(timedatectl show -p NTP --value 2>/dev/null || true)
        [ -n "$ntp_sync" ] || ntp_sync="unknown"
        [ -n "$ntp_service" ] || ntp_service="unknown"

        printf '\n'
        timedatectl status --no-pager 2>/dev/null | sed -n '1,8p'
    fi

    case "$ntp_sync" in
        yes) log "持续同步状态: 已同步" ;;
        no)  warn "持续同步状态: 尚未同步（不代表 HTTP 校时失败）" ;;
        *)   warn "持续同步状态: 当前环境无法确认（可能是容器或非 systemd 环境）" ;;
    esac
    log "系统 NTP 开关状态: $ntp_service"
}

main() {
    need_root

    local before_epoch after_epoch net_epoch diff
    local time_corrected=0 ntp_synced=0

    validate_timezone || exit 1

    before_epoch=$(date +%s)
    log "校准前: $(date -u '+%F %T UTC') (epoch=$before_epoch), 目标时区=$TZ_TARGET"

    # 第一阶段：优先使用系统现有 NTP 客户端。
    if sync_with_ntp_client; then
        [ "$NTP_MODE" = "persistent" ] && ntp_synced=1
        time_corrected=1
    else
        warn "现有 NTP 同步未成功，尝试 HTTP Date 兜底校准..."

        # 第二阶段：HTTP Date 立即校准系统时间。
        if net_epoch=$(get_http_epoch); then
            if date -u -s "@${net_epoch}" >/dev/null 2>&1; then
                log "HTTP Date 校时成功"
                time_corrected=1
            else
                warn "HTTP Date 已获取，但系统拒绝修改时间（常见于容器权限受限）"
            fi
        else
            warn "无法从备用 HTTP 站点获取 Date 时间"
        fi

        # 第三阶段：尝试建立长期 NTP 服务。安装成功不等于同步成功，
        # 必须重新检查 chrony 的真实同步状态。
        if ! have chronyc; then
            install_chrony_if_possible || true
        fi

        if sync_with_ntp_client; then
            [ "$NTP_MODE" = "persistent" ] && ntp_synced=1
            time_corrected=1
        fi
    fi

    sync_rtc_safe

    after_epoch=$(date +%s)
    log "校准后: $(date -u '+%F %T UTC') (epoch=$after_epoch)"

    # 用新的 HTTP Date 样本独立核验校准结果。
    if net_epoch=$(get_http_epoch); then
        diff=$((after_epoch - net_epoch))
        log "与 HTTP 标准时间偏差: ${diff}s"
        if [ "${diff#-}" -gt "$MAX_DRIFT_WARN" ]; then
            warn "偏差仍大于 ${MAX_DRIFT_WARN}s，可能是时钟权限、网络或宿主机时间问题"
        else
            time_corrected=1
            log "系统时间误差在允许范围内"
        fi
    else
        warn "最终 HTTP 时间核验失败，无法独立计算时间偏差"
    fi

    show_sync_status

    if [ "$ntp_synced" -eq 1 ]; then
        log "结果: NTP 同步已建立"
    elif [ "$time_corrected" -eq 1 ]; then
        warn "结果: 系统时间已校准，但未确认持续 NTP 同步"
    else
        warn "结果: 未能确认系统时间已成功校准"
        exit 1
    fi
}

main "$@"

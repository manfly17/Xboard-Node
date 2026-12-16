#!/usr/bin/env bash
#
# install-deps.sh
# Version: 2.2
# 
# 仅负责系统依赖安装与检查
#
# 支持系统：
#   Debian 11 / 12 / 13
#   Ubuntu 20.04 / 22.04 / 24.04 / 26.04
#
# 支持架构：
#   amd64 / arm64 / armhf / ppc64el / s390x
# 注意：系统版本识别不代表 Docker 官方仓库一定仍提供该系统/架构组合；
#       实际安装前会逐个验证所需 Docker 软件包的 Candidate 来源。
#
# 基础依赖：
#   ca-certificates
#   curl
#   git
#   python3
#
# Docker：
#   Docker CE
#   Docker Compose V2
#
# 安全原则：
#   1. 已安装依赖不重复安装
#   2. 不主动升级已有软件包
#   3. 不执行 apt upgrade
#   4. 安装前模拟 APT 安装计划
#   5. 发现升级已有软件包时停止
#   6. 发现删除软件包时停止
#   7. 不主动替换已有 Docker
#   8. 不删除容器、镜像、卷及数据
#   9. 不改写发行版自带 sources.list 内容；仅在必要时新增/维护脚本专用 Docker 官方源
#  10. APT 安装禁止删除软件包，并使用模拟计划双重检查
#  11. 使用脚本级锁，避免多个安装脚本并发执行
#
# ============================================================

set -Eeuo pipefail

# ============================================================
# 1. 输出及错误处理
# ============================================================

if [[ -t 1 ]]; then
    RED=$'\033[31m'
    GREEN=$'\033[32m'
    YELLOW=$'\033[33m'
    BLUE=$'\033[34m'
    RESET=$'\033[0m'
else
    RED=''
    GREEN=''
    YELLOW=''
    BLUE=''
    RESET=''
fi

info() {
    printf '%s\n' "${BLUE}[信息]${RESET} $*"
}

ok() {
    printf '%s\n' "${GREEN}[成功]${RESET} $*"
}

warn() {
    printf '%s\n' "${YELLOW}[提醒]${RESET} $*"
}

err() {
    printf '%s\n' "${RED}[错误]${RESET} $*" >&2
}

die() {
    err "$*"
    exit 1
}

SCRIPT_VERSION="2.2"
on_error() {
    local exit_code="$1"
    local line="$2"
    local function_name="$3"
    local command="$4"
    local safe_command

    # 防止未来命令行参数包含凭据时被 ERR trap 原样写入日志。
    # 使用 GNU sed 的 I 标志实现大小写不敏感；Debian/Ubuntu 默认提供 GNU sed。
    # 仅脱敏常见 key=value / --key value 形式，不改变实际执行命令。
    safe_command="$(printf '%s\n' "$command" | sed -E \
        -e 's/(^|[[:space:]])(--)?(token|password|passwd|secret|api[-_]?key)(=|[[:space:]]+)[^[:space:]]+/\1\2\3\4[REDACTED]/Ig' \
        -e 's/(Authorization:[[:space:]]*Bearer[[:space:]]+)[^[:space:]]+/\1[REDACTED]/Ig' \
        -e 's/([?&])(token|password|passwd|secret|api[-_]?key)=([^&[:space:]]+)/\1\2=[REDACTED]/Ig')" || safe_command="[命令脱敏失败，原始命令已隐藏]"
    [[ -n "$safe_command" ]] || safe_command="[空命令]"

    err "脚本异常退出（状态码：${exit_code}）"
    err "出错位置：第 ${line} 行"
    err "所在函数：${function_name}"
    err "执行命令：${safe_command}"
    err "请检查上方输出；脚本不会自动回滚已经成功完成的系统操作。"
}
trap '__err_rc=$?; __err_line=$LINENO; __err_function=${FUNCNAME[0]:-main}; __err_command=$BASH_COMMAND; trap - ERR; on_error "$__err_rc" "$__err_line" "$__err_function" "$__err_command"; exit "$__err_rc"' ERR

# ============================================================
# 2. 基础函数
# ============================================================

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

pkg_installed() {
    local package="$1"
    local status

    # 先完整捕获状态，再逐行匹配，避免多架构/多记录时整体字符串比较误判。
    status="$(LC_ALL=C dpkg-query -W -f='${db:Status-Status}\n' \
        "$package" 2>/dev/null || true)"

    grep -qx 'installed' <<< "$status"
}

is_systemd() {
    [[ -d /run/systemd/system ]]
}

# APT 全局状态与选项
APT_BASE_OPTIONS=(
    -o "Acquire::Retries=3"
    -o "Dpkg::Use-Pty=0"
    -o "DPkg::Lock::Timeout=120"
)
APT_OPTIONS=("${APT_BASE_OPTIONS[@]}")
APT_TEMP_DIR=""
TEMP_KEY_FILE=""
TEMP_KEYRING_FILE=""
TEMP_SOURCE_FILE=""
TEMP_GPG_DIR=""
APT_UPDATED=0
SCRIPT_LOCK_FILE="/run/lock/install-deps.lock"

debian_is_eol() {
    local version="${1:-}"

    case "$version" in
        11) return 0 ;;  # Debian 11 Bullseye LTS 于 2026-08-31 结束
        *)  return 1 ;;
    esac
}

setup_debian11_archive_sources() {
    # 使用磁盘临时目录，避免 /run 的 tmpfs 在小内存 VPS 上被大型 deb 缓存占满。
    # SIGKILL 无法触发 EXIT trap，可能留下 /var/tmp/xboard-apt.*；其中仅含
    # 隔离的 APT 索引、软件包缓存和 sources.list，无业务配置或密钥。
    APT_TEMP_DIR="$(mktemp -d /var/tmp/xboard-apt.XXXXXX)" ||
        die "无法在 /var/tmp 创建 Debian 11 APT 临时目录，请检查目录权限及磁盘空间。"

    mkdir -p "$APT_TEMP_DIR/lists/partial" "$APT_TEMP_DIR/archives/partial"

    # 允许 APT 的 _apt 用户访问临时目录及隔离缓存。
    chmod 0755 "$APT_TEMP_DIR" "$APT_TEMP_DIR/lists" "$APT_TEMP_DIR/archives"

    if id _apt >/dev/null 2>&1; then
        chown _apt:root "$APT_TEMP_DIR/lists/partial" "$APT_TEMP_DIR/archives/partial"
        chmod 0700 "$APT_TEMP_DIR/lists/partial" "$APT_TEMP_DIR/archives/partial"
    else
        die "系统不存在 APT 沙箱用户 _apt。"
    fi

    # 使用 HTTP 仅为解决极简 Debian 11 系统可能缺少 CA 根证书的问题。
    # APT 仍强制验证仓库签名，不启用 AllowUnauthenticated。
    cat > "$APT_TEMP_DIR/sources.list" <<'EOF'
deb http://archive.debian.org/debian bullseye main contrib non-free
deb http://archive.debian.org/debian-security bullseye-security main contrib non-free
EOF
    chmod 0644 "$APT_TEMP_DIR/sources.list"

    APT_OPTIONS=(
        "${APT_BASE_OPTIONS[@]}"
        -o "Dir::Etc::sourcelist=$APT_TEMP_DIR/sources.list"
        -o "Dir::Etc::sourceparts=-"
        -o "Dir::State::lists=$APT_TEMP_DIR/lists"
        -o "Dir::Cache::pkgcache=$APT_TEMP_DIR/pkgcache.bin"
        -o "Dir::Cache::srcpkgcache=$APT_TEMP_DIR/srcpkgcache.bin"
        -o "Dir::Cache::archives=$APT_TEMP_DIR/archives"
        -o "Acquire::Check-Valid-Until=false"
        -o "APT::Get::AllowUnauthenticated=false"
        -o "Acquire::AllowInsecureRepositories=false"
    )

    APT_UPDATED=0
    info "Debian 11 已启用隔离的官方归档源与缓存；不会改写系统原有 sources.list 文件。"
}

cleanup_stale_docker_source_temps() {
    local source_dir="/etc/apt/sources.list.d"

    [[ -d "$source_dir" ]] || return 0

    # 只清理本脚本专用前缀、超过 60 分钟的普通文件。
    # 本脚本在取得全局锁后调用；不触碰新文件、符号链接或其他 APT 源。
    if ! find "$source_dir" -maxdepth 1 -type f \
        -name '.docker-source.*' -mmin +60 -delete 2>/dev/null; then
        warn "清理陈旧 Docker 源临时文件时遇到问题；继续运行，APT 不会读取这些隐藏临时文件。"
    fi
}

cleanup_apt_temp() {
    # EXIT trap 只做尽力清理；失败不得触发 ERR trap 或覆盖原始退出码。
    # 临时文件均由本次运行创建并记录，不扫描/删除其他进程的文件。
    if [[ -n "${TEMP_SOURCE_FILE:-}" && -f "$TEMP_SOURCE_FILE" ]]; then
        rm -f -- "$TEMP_SOURCE_FILE" || true
    fi
    if [[ -n "${TEMP_KEY_FILE:-}" && -f "$TEMP_KEY_FILE" ]]; then
        rm -f -- "$TEMP_KEY_FILE" || true
    fi
    if [[ -n "${TEMP_KEYRING_FILE:-}" && -f "$TEMP_KEYRING_FILE" ]]; then
        rm -f -- "$TEMP_KEYRING_FILE" || true
    fi
    if [[ -n "${TEMP_GPG_DIR:-}" && -d "$TEMP_GPG_DIR" ]]; then
        rm -rf -- "$TEMP_GPG_DIR" || true
    fi
    if [[ -n "${APT_TEMP_DIR:-}" && -d "$APT_TEMP_DIR" ]]; then
        rm -rf -- "$APT_TEMP_DIR" || true
    fi
    return 0
}

trap cleanup_apt_temp EXIT

check_dpkg_audit() {
    local audit_output audit_rc

    if audit_output="$(LC_ALL=C dpkg --audit 2>&1)"; then
        :
    else
        audit_rc=$?
        err "执行 dpkg --audit 失败（状态码：${audit_rc}）："
        if [[ -n "$audit_output" ]]; then
            printf '%s\n' "$audit_output" >&2
        fi
        die "无法确认当前 dpkg 状态，为安全起见停止。"
    fi

    [[ -z "$audit_output" ]] && return 0

    # 这些标题表示存在未完成安装、配置或损坏的软件包。
    # 强制 C locale，避免系统语言改变诊断标题而漏检。
    if LC_ALL=C grep -Eq '^[[:space:]]*(The following packages|These packages)' <<< "$audit_output"; then
        err "dpkg 检测到未完成安装、配置或异常状态的软件包："
        printf '%s\n' "$audit_output" >&2
        die "请先修复上述 dpkg 状态，再继续运行本脚本。"
    fi

    # 仅接受明确的 dpkg warning 块及其缩进行。
    # 任何未知格式仍按异常处理，避免静默放过新的诊断类型。
    if LC_ALL=C awk '
        /^[[:space:]]*$/ { next }
        /^dpkg: warning:/ {
            saw_warning = 1
            in_warning = 1
            next
        }
        in_warning && /^[[:space:]]+/ { next }
        { unknown_output = 1 }
        END { exit !(saw_warning && !unknown_output) }
    ' <<< "$audit_output"; then
        warn "dpkg --audit 仅报告状态数据库解析警告，未发现未完成安装/配置的软件包："
        printf '%s\n' "$audit_output" >&2
        return 0
    fi

    err "dpkg --audit 返回无法识别的输出；为避免忽略潜在问题，按异常状态处理："
    printf '%s\n' "$audit_output" >&2
    die "请人工检查 dpkg 输出并修复后重试。"
}

apt_get() {
    LC_ALL=C DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none \
        apt-get "${APT_OPTIONS[@]}" "$@"
}

apt_cache() {
    LC_ALL=C apt-cache "${APT_OPTIONS[@]}" "$@"
}

apt_update() {
    if (( APT_UPDATED == 1 )); then
        info "本次运行的 APT 软件包索引已更新，跳过重复更新。"
        return 0
    fi

    info "更新 APT 软件包索引……"
    if ! apt_get update; then
        die "APT 软件包索引更新失败，请检查网络、软件源及签名验证。"
    fi

    APT_UPDATED=1
    ok "APT 软件包索引更新完成。"
}

# ============================================================
# 3. APT 安装计划安全检查
# ============================================================

check_apt_plan() {

    local simulation install_count

    if (($# == 0)); then
        return 0
    fi

    info "检查软件包安装计划……"

    simulation="$(
        apt_get -s \
            --no-upgrade \
            --no-install-recommends \
            --no-remove \
            install "$@" 2>&1
    )" || {
        err "APT 无法生成安装计划，详细输出如下："
        printf '%s\n' "$simulation" >&2
        return 1
    }

    # 禁止删除或清除现有软件包
    if grep -Eq '^(Remv|Purg) ' <<< "$simulation"; then

        err "安装计划涉及删除或清除现有软件包，已取消。"

        grep -E '^(Remv|Purg) ' <<< "$simulation"

        return 1
    fi

    # 检查已有软件包是否会升级
    if grep -Eq '^Inst [^ ]+ \[[^]]+\]' <<< "$simulation"; then

        err "安装计划涉及升级现有软件包，已取消。"

        grep -E '^Inst [^ ]+ \[[^]]+\]' <<< "$simulation"

        return 1
    fi

    install_count="$(grep -c '^Inst ' <<< "$simulation" || true)"
    info "APT 安装计划摘要：新增安装 ${install_count} 个软件包；升级 0 个；删除 0 个。"

    if [[ "${INSTALL_DEPS_VERBOSE:-0}" == "1" ]]; then
        info "完整 APT 模拟计划："
        printf '%s\n' "$simulation"
    fi

    ok "APT 安装计划检查通过。"

    return 0
}

# ============================================================
# 4. 安全安装软件包
# ============================================================

check_post_install_apt_state() {
    if [[ -n "${APT_TEMP_DIR:-}" ]]; then
        # Debian 11 使用隔离索引，不包含系统全部第三方源；apt-get check 可能
        # 因第三方已安装包缺少索引而误报，因此不能安全地在此运行完整 APT 依赖检查。
        # dpkg --audit 仅检查未完成安装/配置等 dpkg 状态，不验证完整 Depends 关系；
        # 本次新增依赖的满足性主要由 apt-get install --no-upgrade --no-remove
        # 成功完成来保证，dpkg --audit 再检查安装后的包配置状态。
        check_dpkg_audit
        info "Debian 11 隔离源模式：dpkg --audit 检查通过，跳过 apt-get check。"
        return 0
    fi

    if ! apt_get check; then
        die "软件包安装后 APT 依赖状态检查失败，请检查 dpkg 和 APT 错误输出。"
    fi
}

apt_install_safe() {

    local packages=("$@")

    ((${#packages[@]} > 0)) || return 0

    # 安装前模拟
    check_apt_plan "${packages[@]}" || {
        die "安装计划未通过安全检查，已停止安装。"
    }

    info "开始安装以下软件包："

    printf '  - %s\n' "${packages[@]}"

    if ! apt_get \
        --no-upgrade \
        --no-install-recommends \
        --no-remove \
        install -y "${packages[@]}"; then
        die "软件包安装失败，请检查上方 APT 输出及软件源状态。"
    fi

    info "验证安装后的 APT / dpkg 状态……"
    check_post_install_apt_state

    ok "软件包安装完成，状态检查通过。"
}

# ============================================================
# 5. Root 权限检查
# ============================================================

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    cat <<EOF
install-deps.sh ${SCRIPT_VERSION}
版本说明：2.2 维护修正版；区分 dpkg 警告与未完成配置状态，清理陈旧 Docker 源临时文件，拒绝不完整 APT 来源并优化锁文件错误提示；不增加新功能。

用法：bash install-deps.sh [选项]

选项：
  -h, --help      显示帮助
  -V, --version   显示版本

脚本执行依赖检查与必要安装；不执行升级、不主动删除软件包，
不会自动替换已存在的 Docker，也不会删除 Docker 数据。

环境变量：
  INSTALL_DEPS_VERBOSE=1  显示完整 APT 模拟安装计划
EOF
    exit 0
elif [[ "${1:-}" == "--version" || "${1:-}" == "-V" ]]; then
    echo "install-deps.sh ${SCRIPT_VERSION}"
    exit 0
elif (($# > 0)); then
    die "未知参数：$1（使用 --help 查看用法）"
fi

if [[ "$EUID" -ne 0 ]]; then
    die "请使用 root 用户运行此脚本。"
fi

if ! command_exists flock; then
    die "系统缺少 flock，无法确保安装脚本不会并发运行。"
fi

if [[ ! -d /run/lock ]]; then
    if ! mkdir -p /run/lock; then
        die "无法创建 /run/lock，请检查系统权限及文件系统状态。"
    fi
fi
if [[ -L "$SCRIPT_LOCK_FILE" || ( -e "$SCRIPT_LOCK_FILE" && ! -f "$SCRIPT_LOCK_FILE" ) ]]; then
    die "脚本锁路径不是普通文件或是符号链接：${SCRIPT_LOCK_FILE}；为避免跟随异常路径，已停止。"
fi
if ! { exec 9>>"$SCRIPT_LOCK_FILE"; } 2>/dev/null; then
    die "无法创建或打开脚本锁文件：${SCRIPT_LOCK_FILE}，请检查 /run/lock 权限及文件系统状态。"
fi
if ! flock -w 120 9; then
    die "等待 120 秒后仍无法获取安装锁，请确认是否有其他 install-deps.sh 正在运行。"
fi

# 取得脚本锁后再清理，避免与本脚本的并发写入发生竞争。
cleanup_stale_docker_source_temps

# ============================================================
# 6. 操作系统检测
# ============================================================

if [[ ! -f /etc/os-release ]]; then
    die "无法识别当前操作系统。"
fi

# shellcheck disable=SC1091
source /etc/os-release

OS_ID="${ID:-}"
OS_VERSION="${VERSION_ID:-}"
OS_CODENAME="${VERSION_CODENAME:-}"
OS_PRETTY="${PRETTY_NAME:-Unknown}"

ARCH="$(dpkg --print-architecture 2>/dev/null || true)"

info "检测系统：${OS_PRETTY}"
info "系统架构：${ARCH}"

case "$OS_ID" in

    debian)

        case "$OS_VERSION" in
            11|12|13)
                ;;
            *)
                die "暂不支持 Debian 版本：${OS_VERSION:-未提供}（ID=${OS_ID:-未知}，PRETTY_NAME=${OS_PRETTY:-未知}）。"
                ;;
        esac

        ;;

    ubuntu)

        case "$OS_VERSION" in
            20.04|22.04|24.04|26.04)
                ;;
            *)
                die "暂不支持 Ubuntu 版本：${OS_VERSION:-未提供}（ID=${OS_ID:-未知}，PRETTY_NAME=${OS_PRETTY:-未知}）。"
                ;;
        esac

        ;;

    *)
        die "暂不支持当前操作系统：${OS_ID}"
        ;;

esac

if [[ -z "$OS_CODENAME" ]]; then
    OS_CODENAME="${UBUNTU_CODENAME:-}"
fi

if [[ -z "$OS_CODENAME" ]]; then
    die "无法获取系统发行版代号（ID=${OS_ID:-未知}，VERSION_ID=${OS_VERSION:-未知}，UBUNTU_CODENAME=${UBUNTU_CODENAME:-未提供}）。"
fi
if [[ ! "$OS_CODENAME" =~ ^[a-z0-9][a-z0-9.-]*$ ]]; then
    die "系统发行版代号包含非预期字符：${OS_CODENAME}；为避免生成异常 APT 源配置，已停止。"
fi

if [[ -z "$ARCH" ]]; then
    die "无法获取 CPU 架构：dpkg --print-architecture 未返回结果。"
fi

case "$ARCH" in
    amd64|arm64|armhf|ppc64el|s390x)
        ;;
    *)
        die "暂不支持当前 CPU 架构：${ARCH}"
        ;;
esac

if ! command_exists apt-get || ! command_exists dpkg-query; then
    die "当前系统缺少 APT 或 dpkg。"
fi

if ! command_exists timeout; then
    die "系统缺少 timeout 命令（coreutils），无法安全限制 Docker 检查时长。"
fi

if [[ "$OS_ID" == "debian" ]] && debian_is_eol "$OS_VERSION"; then
    warn "Debian ${OS_VERSION} 已结束 LTS 支持，使用官方归档源。"
    setup_debian11_archive_sources
fi

# 在任何 APT 安装动作前检查 dpkg 状态，避免在已有半配置状态上继续叠加变更。
info "检查 dpkg 状态……"
check_dpkg_audit

info "检查现有 APT 依赖状态……"
if [[ -n "${APT_TEMP_DIR:-}" ]]; then
    # Debian 11 隔离 lists 不包含系统原有第三方源索引，apt-get check
    # 可能误报已安装的第三方软件包（例如已有 docker-ce）不可安装。
    info "Debian 11 隔离源模式：跳过 apt-get check；前置 dpkg --audit 已通过。"
else
    if ! apt_get check; then
        die "当前系统在运行本脚本前就存在 APT 依赖问题，请先修复后重试。"
    fi
fi

# ============================================================
# 7. 检测基础依赖
# ============================================================

info "检查基础依赖……"

MISSING_PACKAGES=()

# ca-certificates
if pkg_installed ca-certificates; then

    ok "ca-certificates 已安装，跳过。"

else

    MISSING_PACKAGES+=(ca-certificates)

fi

# curl
if pkg_installed curl && command_exists curl; then

    ok "curl 已安装，跳过。"

elif pkg_installed curl; then

    die "curl 软件包已安装，但命令不存在，请先修复软件包。"

else

    MISSING_PACKAGES+=(curl)

fi

# git
if pkg_installed git && command_exists git; then

    ok "git 已安装，跳过。"

elif pkg_installed git; then

    die "git 软件包已安装，但命令不存在，请先修复软件包。"

else

    MISSING_PACKAGES+=(git)

fi

# python3
if pkg_installed python3 && command_exists python3; then

    ok "python3 已安装，跳过。"

elif pkg_installed python3; then

    die "python3 软件包已安装，但命令不存在，请先修复软件包。"

else

    MISSING_PACKAGES+=(python3)

fi

# ============================================================
# 8. 安装缺失的基础依赖
# ============================================================

if ((${#MISSING_PACKAGES[@]} > 0)); then

    info "发现以下缺失的基础依赖："

    printf '  - %s\n' "${MISSING_PACKAGES[@]}"

    apt_update

    apt_install_safe "${MISSING_PACKAGES[@]}"

else

    ok "基础依赖已全部安装，无需重复安装。"

fi

# ============================================================
# 9. 验证基础依赖
# ============================================================

if ((${#MISSING_PACKAGES[@]} > 0)); then

    info "验证刚刚安装的基础依赖……"

    for command_name in curl git python3; do

        if ! command_exists "$command_name"; then
            die "基础依赖验证失败：${command_name} 命令不存在。"
        fi

    done

    for package in ca-certificates curl git python3; do

        if ! pkg_installed "$package"; then
            die "基础依赖验证失败：${package} 未正确安装。"
        fi

    done

    ok "基础依赖安装后验证通过。"

else

    ok "基础依赖已在本次运行的第 7 节检查中全部通过，跳过重复验证。"

fi

# ============================================================
# 10. Docker 官方仓库配置
# ============================================================

DOCKER_KEYRING="/etc/apt/keyrings/docker.asc"
DOCKER_SOURCE="/etc/apt/sources.list.d/docker-xboard-node.list"

# 仅扫描系统持久源；APT_TEMP_DIR 中的隔离源属于本次运行临时状态，
# 不应被识别为系统已配置的 Docker 源。
# 只认可启用状态下的二进制 deb 源；忽略注释、deb-src 和 Enabled: no。
docker_source_file_has_active_binary_entry() {
    local file="$1"

    case "$file" in
        *.sources)
            # 解析 deb822 源文件的多行 Types / URIs，并按空行分隔 stanza。
            awk '
                function finish_stanza() {
                    if (tolower(enabled) != "no" &&
                        types ~ /(^|[[:space:]])deb([[:space:]]|$)/ &&
                        uris ~ /(^|[[:space:]])https?:\/\/download\.docker\.com\/linux\/[^[:space:]]*([[:space:]]|$)/) {
                        found = 1
                    }
                    types = ""
                    uris = ""
                    enabled = "yes"
                    field = ""
                }
                /^[[:space:]]*$/ { finish_stanza(); next }
                /^[[:space:]]*#/ { next }
                /^[^[:space:]][^:]*:/ {
                    field = $0
                    sub(/:.*/, "", field)
                    field = tolower(field)
                    value = $0
                    sub(/^[^:]*:[[:space:]]*/, "", value)
                }
                {
                    if ($0 !~ /^[^[:space:]][^:]*:/) {
                        value = $0
                        sub(/^[[:space:]]+/, "", value)
                    }
                    if (field == "types") types = types " " value
                    else if (field == "uris") uris = uris " " value
                    else if (field == "enabled") enabled = tolower(value)
                }
                END { finish_stanza(); exit !found }
            ' "$file"
            ;;
        *)
            # one-line sources.list / *.list：只接受未注释的 deb 行。
            awk '
                {
                    line = $0
                    sub(/[[:space:]]*#.*/, "", line)
                    if (line ~ /^[[:space:]]*deb([[:space:]]|\[)/ &&
                        line ~ /(^|[[:space:]])https?:\/\/download\.docker\.com\/linux\/[^[:space:]]*([[:space:]]|$)/) {
                        found = 1
                    }
                }
                END { exit !found }
            ' "$file"
            ;;
    esac
}

find_docker_repository_file() {
    local file

    for file in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [[ -f "$file" ]] || continue
        if [[ ! -r "$file" ]]; then
            warn "无法读取 APT 源文件，已跳过：${file}"
            continue
        fi
        if docker_source_file_has_active_binary_entry "$file"; then
            printf '%s\n' "$file"
            return 0
        fi
    done

    return 1
}

normalize_docker_source() {
    # 忽略注释、首尾空白及多余空白；保留源指令的实际字段和值。
    # 此处按 APT 源文件的 # 注释语法处理，不支持把 # 作为 URI 片段内容。
    sed -e 's/[[:space:]]*#.*$//' \
        -e '/^[[:space:]]*$/d' \
        -e 's/[[:space:]]\+/ /g' \
        -e 's/^ //' \
        -e 's/ $//' <<< "$1"
}

validate_docker_key() {
    local key_file="$1"
    local gpg_home rc gpg_output

    [[ -f "$key_file" && -s "$key_file" ]] || return 1
    # Docker 官方 ASCII-armored 公钥使用 LF 换行；若文件被转换为 CRLF，此处会严格拒绝。
    grep -q '^-----BEGIN PGP PUBLIC KEY BLOCK-----$' "$key_file" || return 1
    grep -q '^-----END PGP PUBLIC KEY BLOCK-----$' "$key_file" || return 1

    # 若系统已有 gpg，则使用独立临时 GNUPGHOME，避免依赖用户现有 keyring。
    if command_exists gpg; then
        if gpg_home="$(mktemp -d /run/docker-gpg-check.XXXXXX 2>/dev/null)"; then
            TEMP_GPG_DIR="$gpg_home"
            if gpg_output="$(timeout --kill-after=2 10 gpg --batch --no-tty --homedir "$gpg_home" --show-keys "$key_file" 2>&1)"; then
                rc=0
            else
                rc=$?
            fi

            if ! rm -rf -- "$gpg_home"; then
                warn "无法立即清理 GPG 临时目录：${gpg_home}；退出时将再次尝试。"
            else
                TEMP_GPG_DIR=""
            fi

            if (( rc == 124 || rc == 137 )); then
                if (( rc == 137 )); then
                    err "GPG 公钥解析超时（10 秒，SIGKILL 强制终止）：${key_file}"
                else
                    err "GPG 公钥解析超时（10 秒）：${key_file}"
                fi
                # 超时期间 GPG 没有输出属于正常情况，不额外报告为解析异常。
                if [[ -n "$gpg_output" ]]; then
                    printf '%s\n' "$gpg_output" >&2
                fi
                return 1
            elif (( rc != 0 )); then
                err "GPG 公钥解析失败（退出状态：${rc}）：${key_file}"
                if [[ -n "$gpg_output" ]]; then
                    printf '%s\n' "$gpg_output" >&2
                else
                    err "GPG 未提供具体错误信息。"
                fi
                return 1
            fi
        else
            # 无法创建独立 GNUPGHOME 时，降级为 armor 边界检查；明确记录限制。
            warn "无法创建 GPG 临时检查目录，已降级为公钥文件头尾格式检查。"
        fi
    else
        # 不为此额外安装依赖；后续 apt-get update 仍会验证仓库签名。
        warn "系统未安装 gpg，当前仅检查公钥 ASCII-armored 头尾格式；仓库签名仍由 APT 验证。"
    fi

    return 0
}

install_docker_key_atomically() {
    local source_file="$1" temp_file

    # 在目标目录内先完整写入并校验权限，再用硬链接原子创建目标名。
    # ln 不会覆盖已存在目标，避免中途写入造成半截 keyring 或覆盖并发创建的文件。
    temp_file="$(mktemp /etc/apt/keyrings/.docker-key.XXXXXX)" || {
        err "无法在 /etc/apt/keyrings 创建临时公钥文件。"
        return 1
    }
    TEMP_KEYRING_FILE="$temp_file"

    if ! install -m 0644 -- "$source_file" "$temp_file"; then
        err "写入临时 Docker 公钥文件失败：$temp_file"
        return 1
    fi

    if [[ -e "$DOCKER_KEYRING" || -L "$DOCKER_KEYRING" ]]; then
        err "Docker 公钥目标在安装过程中已出现，拒绝覆盖：$DOCKER_KEYRING"
        return 1
    fi

    if ! ln -- "$temp_file" "$DOCKER_KEYRING"; then
        err "无法原子创建 Docker GPG 公钥文件：$DOCKER_KEYRING（目标可能已存在或文件系统不支持硬链接）。"
        return 1
    fi

    if rm -f -- "$temp_file"; then
        TEMP_KEYRING_FILE=""
    else
        warn "Docker 公钥已安装，但临时硬链接未能立即删除；退出时将再次清理：$temp_file"
    fi
    return 0
}

write_docker_source_atomically() {
    local destination="$1"
    local content="$2"
    local temp_file

    # SIGKILL 无法触发 EXIT trap，可能留下 .docker-source.* 临时文件。
    # 该文件是隐藏文件且不以 .list/.sources 结尾，APT 不会读取；如有残留可人工清理。
    if ! temp_file="$(mktemp "$(dirname "$destination")/.docker-source.XXXXXX")"; then
        err "无法在 $(dirname "$destination") 创建 Docker 源临时文件，请检查目录权限及磁盘空间。"
        return 1
    fi
    TEMP_SOURCE_FILE="$temp_file"

    if ! printf '%s\n' "$content" > "$temp_file"; then
        err "写入 Docker 源临时文件失败：${temp_file}"
        rm -f -- "$temp_file" || true
        TEMP_SOURCE_FILE=""
        return 1
    fi

    if ! chmod 0644 "$temp_file"; then
        err "设置 Docker 源临时文件权限失败：${temp_file}"
        rm -f -- "$temp_file" || true
        TEMP_SOURCE_FILE=""
        return 1
    fi

    if ! mv -f -- "$temp_file" "$destination"; then
        err "原子替换 Docker 源文件失败：${temp_file} -> ${destination}"
        rm -f -- "$temp_file" || true
        TEMP_SOURCE_FILE=""
        return 1
    fi

    TEMP_SOURCE_FILE=""
    return 0
}

validate_apt_config_dir() {
    local dir="$1" owner mode

    if [[ -L "$dir" ]]; then
        die "APT 配置目录是符号链接，为避免写入非预期位置，已停止：$dir"
    fi
    if [[ ! -d "$dir" ]]; then
        if ! install -d -m 0755 -- "$dir"; then
            die "无法创建 APT 配置目录：$dir"
        fi
    fi

    owner="$(stat -c '%u' -- "$dir" 2>/dev/null)" || die "无法确认 APT 配置目录所有者：$dir"
    mode="$(stat -c '%a' -- "$dir" 2>/dev/null)" || die "无法确认 APT 配置目录权限：$dir"
    if [[ "$owner" != "0" || ! "$mode" =~ ^[0-7]{3,4}$ ]]; then
        die "APT 配置目录所有者或权限格式异常：$dir（UID=${owner:-未知}，权限=${mode:-未知}）。"
    fi
    if (( (8#$mode & 0022) != 0 )); then
        die "APT 配置目录允许组用户或其他用户写入，拒绝继续：$dir（权限 ${mode}）。"
    fi
}

validate_root_apt_file() {
    local file="$1" owner mode

    [[ -f "$file" && ! -L "$file" ]] || die "APT 配置文件不是普通文件：$file"
    owner="$(stat -c '%u' -- "$file" 2>/dev/null)" || die "无法确认 APT 配置文件所有者：$file"
    mode="$(stat -c '%a' -- "$file" 2>/dev/null)" || die "无法确认 APT 配置文件权限：$file"
    if [[ "$owner" != "0" || ! "$mode" =~ ^[0-7]{3,4}$ ]]; then
        die "APT 配置文件所有者或权限格式异常：$file（UID=${owner:-未知}，权限=${mode:-未知}）。"
    fi
    if (( (8#$mode & 0022) != 0 )); then
        die "APT 配置文件允许组用户或其他用户写入，拒绝继续：$file（权限 ${mode}）。"
    fi
}

configure_docker_repository() {
    local temp_key docker_source_line found_file existing_source backup
    local normalized_existing normalized_expected
    local isolated_mode=0

    if [[ -n "${APT_TEMP_DIR:-}" ]]; then
        isolated_mode=1
    fi

    info "检查 Docker 官方软件源……"

    if [[ -L "$DOCKER_SOURCE" ]]; then
        die "Docker 源目标 ${DOCKER_SOURCE} 是符号链接；为避免覆盖或跟随异常路径，已停止，请人工核实。"
    elif [[ -e "$DOCKER_SOURCE" && ! -f "$DOCKER_SOURCE" ]]; then
        die "Docker 源目标 ${DOCKER_SOURCE} 已存在但不是普通文件，请人工核实后再运行。"
    fi
    if [[ -e "$DOCKER_SOURCE" ]]; then
        validate_root_apt_file "$DOCKER_SOURCE"
    fi

    validate_apt_config_dir /etc/apt/keyrings
    validate_apt_config_dir /etc/apt/sources.list.d

    if [[ -e "$DOCKER_KEYRING" || -L "$DOCKER_KEYRING" ]]; then
        if [[ -L "$DOCKER_KEYRING" || ! -f "$DOCKER_KEYRING" ]]; then
            die "${DOCKER_KEYRING} 已存在但不是普通文件（可能是目录、设备文件或异常符号链接），请人工核实。"
        fi
        validate_root_apt_file "$DOCKER_KEYRING"
        if ! validate_docker_key "$DOCKER_KEYRING"; then
            die "Docker GPG 公钥文件已存在但格式校验失败：${DOCKER_KEYRING}。为避免覆盖用户文件，已停止；请人工核实后处理。"
        fi
        ok "Docker GPG 公钥文件存在且格式校验通过。"
    else
        info "下载 Docker 官方 GPG 公钥……"
        temp_key="$(mktemp /run/docker-key.XXXXXX)" ||
            die "无法在 /run 创建临时 Docker 公钥文件，请检查 /run 是否可写。"
        TEMP_KEY_FILE="$temp_key"
        if ! chmod 0600 "$temp_key"; then
            rm -f -- "$temp_key" || true
            TEMP_KEY_FILE=""
            die "无法设置临时 Docker 公钥文件权限：${temp_key}。"
        fi

        if ! curl -fsSL --retry 3 --retry-delay 2 \
            --connect-timeout 10 --max-time 60 \
            --proto '=https' --tlsv1.2 \
            "https://download.docker.com/linux/${OS_ID}/gpg" -o "$temp_key"; then
            rm -f -- "$temp_key" || true
            TEMP_KEY_FILE=""
            die "无法下载 Docker 官方 GPG 公钥。"
        fi

        if ! validate_docker_key "$temp_key"; then
            rm -f -- "$temp_key" || true
            TEMP_KEY_FILE=""
            die "Docker GPG 公钥下载结果未通过格式校验。"
        fi

        if ! install_docker_key_atomically "$temp_key"; then
            rm -f -- "$temp_key" || true
            TEMP_KEY_FILE=""
            die "无法安全安装 Docker GPG 公钥到 ${DOCKER_KEYRING}；请检查目录权限及文件系统状态。"
        fi
        rm -f -- "$temp_key" || true
        TEMP_KEY_FILE=""
        ok "Docker GPG 公钥配置完成。"
        APT_UPDATED=0
    fi

    docker_source_line="deb [arch=${ARCH} signed-by=${DOCKER_KEYRING}] https://download.docker.com/linux/${OS_ID} ${OS_CODENAME} stable"

    # Debian 11 隔离源只负责本次 apt update/install；系统持久源仅供后续系统 APT 使用。
    if (( isolated_mode )); then
        if ! grep -Fq 'download.docker.com/linux/' "$APT_TEMP_DIR/sources.list"; then
            printf '%s\n' "$docker_source_line" >> "$APT_TEMP_DIR/sources.list" ||
                die "无法将 Docker 官方源加入本次 Debian 11 隔离 APT 源。"
            APT_UPDATED=0
        fi
        ok "Docker 官方源已加入本次运行的 Debian 11 隔离 APT 源。"
    fi

    if [[ -f "$DOCKER_SOURCE" ]]; then
        existing_source="$(cat "$DOCKER_SOURCE")"
        normalized_existing="$(normalize_docker_source "$existing_source")"
        normalized_expected="$(normalize_docker_source "$docker_source_line")"

        if grep -Fxq -- "$normalized_expected" <<< "$normalized_existing"; then
            if (( isolated_mode )); then
                ok "持久 Docker 源已存在且语义匹配：${DOCKER_SOURCE}"
                info "本次安装仍使用 Debian 11 隔离 APT 源；持久源供后续系统 apt update 使用。"
            else
                ok "脚本管理的 Docker 官方源语义匹配，保留原文件及注释及其他有效行。"
            fi
            return 0
        fi

        warn "脚本管理的 Docker 源与当前系统的架构、发行版或代号不匹配。"
        printf '  现有：%s\n' "$normalized_existing" >&2
        printf '  期望：%s\n' "$normalized_expected" >&2
        backup="${DOCKER_SOURCE}.bak.$(date +%Y%m%d%H%M%S).$$"
        if ! cp -a -- "$DOCKER_SOURCE" "$backup"; then
            if (( isolated_mode )); then
                warn "无法备份旧 Docker 源，未修改持久源：${DOCKER_SOURCE}"
                warn "本次安装仍使用已配置的 Debian 11 隔离 APT 源；持久源需稍后人工处理。"
                return 0
            fi
            die "备份旧 Docker 源失败，拒绝覆盖。"
        fi
        info "旧 Docker 源已备份到：${backup}"

        if ! write_docker_source_atomically "$DOCKER_SOURCE" "$docker_source_line"; then
            if (( isolated_mode )); then
                warn "无法更新持久 Docker 源：${DOCKER_SOURCE}"
                warn "本次安装仍使用隔离 APT 源继续；持久源需稍后人工处理。"
                return 0
            fi
            die "原子更新 Docker 源文件失败。"
        fi

        APT_UPDATED=0
        if (( isolated_mode )); then
            ok "持久 Docker 源已更新：${DOCKER_SOURCE}"
            info "本次安装仍使用 Debian 11 隔离 APT 源；持久源将在后续系统 apt update 时生效。"
        else
            ok "脚本管理的 Docker 官方源已更新。"
        fi
        return 0
    fi

    if found_file="$(find_docker_repository_file)"; then
        warn "检测到非本脚本管理的 Docker 官方源，保留现有配置：${found_file}"
        warn "请确认其中的发行版代号与当前系统 ${OS_CODENAME} 一致。"
        if (( isolated_mode )); then
            warn "注意：本次运行使用隔离 APT 源，${found_file} 中的 Docker 源不参与本次 apt-get update。"
            warn "本次安装将使用隔离源中追加的 Docker 官方源；系统原有源保持不变。"
        fi
        grep -Ein 'download\.docker\.com' "$found_file" || true
        return 0
    fi

    info "添加 Docker 官方软件源……"
    if ! write_docker_source_atomically "$DOCKER_SOURCE" "$docker_source_line"; then
        if (( isolated_mode )); then
            warn "无法写入持久 Docker 源：${DOCKER_SOURCE}"
            warn "本次安装仍可使用已配置的 Debian 11 隔离 APT 源继续。"
            warn "脚本退出后系统 APT 不会自动使用该源；如需后续手动管理，请自行配置："
            printf '  %s\n' "$docker_source_line" >&2
            return 0
        fi
        die "无法写入 Docker 官方源：${DOCKER_SOURCE}"
    fi

    APT_UPDATED=0
    if (( isolated_mode )); then
        ok "持久 Docker 源已写入：${DOCKER_SOURCE}（供后续系统 APT 使用）。"
        info "本次运行仍使用 Debian 11 隔离 APT 源；持久源将在后续系统 apt update 时生效。"
    else
        ok "Docker 官方源添加完成。"
    fi
}

err_debian11_docker_eol_context() {
    if [[ "$OS_ID" == "debian" && "$OS_VERSION" == "11" ]]; then
        err "Debian 11（Bullseye）已于 2026-08-31 结束 LTS 支持。"
        err "Docker 官方可能已停止或调整 Bullseye 软件包供应；这不一定是本次失败的唯一原因。"
        err "建议迁移到 Debian 12/13，或先自行确认 Docker 官方仍提供当前架构的 Bullseye 软件包。"
    fi
}

verify_docker_package_repository() {
    local package="$1"
    local policy candidate

    policy="$(apt_cache policy "$package" 2>&1)" || {
        err "查询 ${package} 软件包信息失败："
        printf '%s\n' "$policy" >&2
        err_debian11_docker_eol_context
        die "无法确认 ${package} 的 Docker 官方软件源状态。"
    }

    candidate="$(awk '/Candidate:/ {print $2; exit}' <<< "$policy")"
    if [[ -z "$candidate" || "$candidate" == "(none)" ]]; then
        err "${package} 没有可用安装候选版本："
        printf '%s\n' "$policy" >&2
        err_debian11_docker_eol_context
        die "请检查系统版本、CPU 架构及 Docker 官方软件源。"
    fi

    # 只检查 Candidate 对应的版本区块，而不是在整个 policy 输出中搜索域名。
    # 若同一 Candidate 版本还来自其他远程仓库，则拒绝继续，避免来源歧义。
    if ! awk \
        -v candidate="$candidate" \
        -v expected_url="https://download.docker.com/linux/${OS_ID}" \
        -v expected_suite="${OS_CODENAME}/stable" \
        -v expected_arch="$ARCH" '
        /^[[:space:]]*Version table:/ { in_table = 1; next }
        in_table {
            line = $0
            sub(/^[[:space:]]+/, "", line)

            if (line ~ /^\*\*\*[[:space:]]+/) {
                sub(/^\*\*\*[[:space:]]+/, "", line)
                count = split(line, fields, /[[:space:]]+/)
                candidate_block = (count >= 2 && fields[1] == candidate && fields[2] ~ /^[0-9]+$/)
                next
            }

            count = split(line, fields, /[[:space:]]+/)
            # APT 版本行的第二列是优先级；不限制第一列必须包含非数字字符，
            # 从而正确处理纯数字版本号。来源行的第二列则是 URL 或 file 路径。
            if (count >= 2 && fields[2] ~ /^[0-9]+$/) {
                candidate_block = (fields[1] == candidate)
                next
            }

            if (candidate_block && count >= 2 && fields[1] ~ /^[0-9]+$/ &&
                fields[2] != "/var/lib/dpkg/status") {
                # 只忽略 dpkg 本地状态记录；HTTP、file、绝对路径及其他来源
                # 都必须明确匹配 Docker 官方 URL、suite 和架构，否则拒绝。
                if (count < 4) {
                    unexpected_origin = 1
                } else if (fields[2] == expected_url &&
                           fields[3] == expected_suite &&
                           (fields[4] == expected_arch || fields[4] == "all")) {
                    official_origin = 1
                } else {
                    unexpected_origin = 1
                }
            }
        }
        END { exit !(official_origin && !unexpected_origin) }
    ' <<< "$policy"; then
        err "${package} 的 Candidate（${candidate}）未能唯一确认来自 Docker 官方仓库 ${OS_ID}/${OS_CODENAME}/stable（架构 ${ARCH}）："
        printf '%s\n' "$policy" >&2
        err_debian11_docker_eol_context
        die "为避免从非预期或有歧义的软件源安装 ${package}，已停止。"
    fi

    ok "${package} Candidate 来源验证通过：Docker 官方仓库，${OS_CODENAME}/${ARCH}。"
}

verify_docker_repository() {
    local package

    # 对实际安装的每个 Docker 官方包分别验证 Candidate，不能只验证 docker-ce。
    for package in \
        docker-ce \
        docker-ce-cli \
        containerd.io \
        docker-buildx-plugin \
        docker-compose-plugin; do
        verify_docker_package_repository "$package"
    done

    ok "Docker CE、CLI、containerd、Buildx 和 Compose 的 Candidate 来源均已验证。"
}

# ============================================================
# 11. Docker 服务检查
# ============================================================

wait_for_docker() {
    local attempt
    # 20 次检查；每次最多 3 秒并间隔 1 秒，总等待约不超过 80 秒。
    for ((attempt=1; attempt<=20; attempt++)); do
        if timeout 3 docker info >/dev/null 2>&1; then
            return 0
        fi
        if (( attempt < 20 )); then
            sleep 1
        fi
    done
    return 1
}

start_and_check_docker() {
    if ! command_exists docker; then
        die "Docker 命令不存在。"
    fi

    info "检查 Docker 服务状态……"
    if timeout 10 docker info >/dev/null 2>&1; then
        ok "Docker 服务正常运行；保留现有服务启用状态及配置。"
        return 0
    fi

    if ! is_systemd; then
        die "当前环境不是 systemd，且 Docker 服务未运行，无法自动启动。"
    fi

    if ! systemctl cat docker.service >/dev/null 2>&1; then
        die "Docker 服务单元不存在。"
    fi

    info "尝试启动 Docker 服务……"
    if ! systemctl start docker; then
        die "systemctl start docker 执行失败，请检查 systemctl status docker。"
    fi

    if ! wait_for_docker; then
        die "Docker 服务在约 80 秒内未就绪，请检查 systemctl status docker 和 journalctl -u docker。"
    fi
    ok "Docker 服务启动并通过就绪检查。"
}

# ============================================================
# 12. 检查 Docker
# ============================================================

COMPOSE_SOURCE="未判定"
DOCKER_INSTALLED_FRESH=0

# podman-docker 提供 docker 命令兼容层，但底层运行时是 Podman；不能据此认定 Docker 已安装。
# 为避免误启动/误判运行时，也避免 Docker CE 与该兼容包发生冲突，检测到时明确停止。
if pkg_installed podman-docker; then
    die "检测到 podman-docker 软件包。它提供 Docker CLI 兼容命令，但底层是 Podman；本脚本不会将其识别为 Docker CE，也不会自动卸载或替换。请人工确认运行时后再执行。"
fi

if pkg_installed docker-ce && ! command_exists docker; then
    die "docker-ce 软件包已安装，但 docker 命令不存在；请先修复软件包（可检查 dpkg --verify docker-ce），脚本不会自动重装或覆盖现有 Docker。"
fi

if pkg_installed docker-ce-cli && ! command_exists docker; then
    die "docker-ce-cli 软件包已安装，但 docker 命令不存在；请先修复 Docker CLI 软件包，脚本不会自动覆盖现有 Docker。"
fi

if command_exists docker; then

    info "检测到已有 Docker，保留当前 Docker 环境。"

    start_and_check_docker

else

    info "未检测到 Docker，准备安装 Docker CE。"

    if ! is_systemd; then
        die "当前环境未使用 systemd，无法安全安装 Docker 服务。"
    fi

    # 检查可能冲突的软件包
    CONFLICT_PACKAGES=()
    for package in \
        docker.io; do

        if pkg_installed "$package"; then
            CONFLICT_PACKAGES+=("$package")
        fi

    done

    if ((${#CONFLICT_PACKAGES[@]} > 0)); then

        err "检测到可能与 Docker CE 冲突的软件包："

        for package in "${CONFLICT_PACKAGES[@]}"; do
            printf '  - %s（%s）\n' "$package" \
                "$(dpkg-query -W -f='${Version}' "$package" 2>/dev/null || echo '版本未知')"
        done

        die "为避免替换现有容器运行时，已停止 Docker 安装。"

    fi

    for package in docker-doc docker-compose docker-compose-v2 containerd runc; do
        if pkg_installed "$package"; then
            warn "检测到已安装软件包 ${package}；继续前由 APT 模拟计划确认不会升级或删除现有软件包。"
        fi
    done

    configure_docker_repository

    apt_update
    verify_docker_repository

    DOCKER_PACKAGES=(
        docker-ce
        docker-ce-cli
        containerd.io
        docker-buildx-plugin
        docker-compose-plugin
    )

    info "准备安装 Docker CE 和 Compose V2。"

    apt_install_safe "${DOCKER_PACKAGES[@]}"
    COMPOSE_SOURCE="Docker 官方 docker-compose-plugin"
    DOCKER_INSTALLED_FRESH=1

    if ! systemctl enable docker; then
        die "无法启用 Docker 服务，请检查 systemd 配置。"
    fi

    start_and_check_docker

fi

# ============================================================
# 13. Docker Compose V2 检查
# ============================================================

if (( DOCKER_INSTALLED_FRESH )); then

    info "Docker CE 和 Compose V2 已在第 12 步安装；跳过重复检测，由第 14 步统一验证。"

else

    if timeout 10 docker compose version >/dev/null 2>&1; then

        if pkg_installed docker-compose-plugin; then
            COMPOSE_SOURCE="Docker 官方 docker-compose-plugin"
        elif pkg_installed docker-compose-v2; then
            COMPOSE_SOURCE="发行版 docker-compose-v2"
        else
            COMPOSE_SOURCE="现有环境（非上述两个软件包来源）"
        fi
        ok "Docker Compose V2 已安装，跳过。"

    else

        warn "未检测到 Docker Compose V2。"

        if pkg_installed docker-ce-cli; then

            info "检测到 Docker CE CLI，准备补装 Compose V2。"

            configure_docker_repository

            apt_update
            verify_docker_package_repository docker-compose-plugin

            apt_install_safe docker-compose-plugin
            COMPOSE_SOURCE="Docker 官方 docker-compose-plugin"

        else

            info "当前 Docker 并非通过 Docker CE CLI 软件包安装。"

            if ! is_systemd; then
                die "当前环境无法安全补装 Compose V2。"
            fi

            apt_update

            COMPOSE_POLICY="$(apt_cache policy docker-compose-v2 2>&1)" || {
                err "查询 docker-compose-v2 软件包信息失败："
                printf '%s\n' "$COMPOSE_POLICY" >&2
                die "无法确认发行版是否提供 Compose V2。"
            }
            COMPOSE_CANDIDATE="$(awk '/^[[:space:]]*Candidate:/ {print $2; exit}' <<< "$COMPOSE_POLICY")"
            # 只接受 Debian/Ubuntu 官方归档主机提供的候选版本；第三方源或来源不明时拒绝安装。
            COMPOSE_ORIGINS="$(awk -v candidate="$COMPOSE_CANDIDATE" '
                /^[[:space:]]*Version table:/ { in_table=1; next }
                in_table {
                    line=$0
                    sub(/^[[:space:]]+/, "", line)
                    count=split(line, fields, /[[:space:]]+/)

                    if (line ~ /^\*\*\*[[:space:]]+/) {
                        sub(/^\*\*\*[[:space:]]+/, "", line)
                        count=split(line, fields, /[[:space:]]+/)
                        in_candidate=(count >= 2 && fields[1] == candidate)
                        next
                    }
                    if (count >= 2 && fields[2] ~ /^[0-9]+$/) {
                        in_candidate=(fields[1] == candidate)
                        next
                    }
                    if (in_candidate && count >= 2 && fields[1] ~ /^[0-9]+$/) {
                        if (fields[2] == "/var/lib/dpkg/status") next
                        if (fields[2] ~ /^https?:\/\//) print fields[2]
                        else print "UNTRUSTED:" fields[2]
                    }
                }
            ' <<< "$COMPOSE_POLICY")"
            if [[ -n "$COMPOSE_CANDIDATE" && "$COMPOSE_CANDIDATE" != "(none)" && -n "$COMPOSE_ORIGINS" ]]; then
                if ! awk '
                    {
                        url=$0
                        sub(/^https?:\/\//, "", url)
                        host=url
                        sub(/[\/:].*$/, "", host)
                        if (host !~ /(^|\.)debian\.org$/ && host !~ /(^|\.)ubuntu\.com$/) bad=1
                        seen++
                    }
                    END { exit !(seen > 0 && !bad) }
                ' <<< "$COMPOSE_ORIGINS"; then
                    err "docker-compose-v2 候选版本包含非 Debian/Ubuntu 官方域名或无法确认的来源："
                    printf '%s\n' "$COMPOSE_ORIGINS" >&2
                    die "为避免从第三方软件源安装 Compose V2，已停止。"
                fi
                info "检测到 Debian/Ubuntu 官方归档提供的 Compose V2。"
                apt_install_safe docker-compose-v2
                COMPOSE_SOURCE="发行版 docker-compose-v2"
            else
                die "没有找到来源可验证的 Compose V2 软件包，已停止。"
            fi

        fi

    fi

fi

# ============================================================
# 14. 最终验证
# ============================================================

info "检查 dpkg 是否存在未完成配置的软件包……"
check_dpkg_audit

info "执行最终依赖检查……"

for command_name in \
    curl \
    git \
    python3 \
    docker; do

    if ! command_exists "$command_name"; then
        die "最终检查失败：缺少命令 ${command_name}。"
    fi

done

for package in \
    ca-certificates \
    curl \
    git \
    python3; do

    if ! pkg_installed "$package"; then
        die "最终检查失败：软件包 ${package} 未安装。"
    fi

done

if ! timeout 10 docker info >/dev/null 2>&1; then
    die "最终检查失败：Docker 服务不可用。"
fi

if ! timeout 10 docker compose version >/dev/null 2>&1; then
    die "最终检查失败：Docker Compose V2 不可用。"
fi

# ============================================================
# 15. 输出结果
# ============================================================

printf '\n'
printf '%s\n' "============================================"
printf '脚本版本：%s\n' "$SCRIPT_VERSION"
ok "系统依赖安装及检查全部通过！"
printf '%s\n' "============================================"
printf '\n'
printf '系统信息：%s\n' "$OS_PRETTY"
printf 'CPU 架构：%s\n' "$ARCH"
printf '\n'
printf '%s\n' "基础依赖："
printf '%s\n' "  ca-certificates : OK"
printf '%s\n' "  curl            : OK"
printf '%s\n' "  git             : OK"
printf '%s\n' "  python3         : OK"
printf '\n'
printf '%s\n' "Docker 环境："
docker --version
docker compose version
printf 'Compose 来源：%s\n' "$COMPOSE_SOURCE"
printf '\n'
printf '%s\n' "Docker 服务："
ok "运行正常"
printf '\n'
printf '%s\n' "============================================"
printf '%s\n' "本脚本仅负责系统依赖安装与检查。"
printf '%s\n' "============================================"
printf '\n'

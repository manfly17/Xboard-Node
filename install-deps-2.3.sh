#!/usr/bin/env bash
#
# install-deps.sh
# Version: 2.3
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
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin
unset CDPATH BASH_ENV ENV APT_CONFIG PYTHONPATH PYTHONHOME GLOBIGNORE
umask 022
readonly SCRIPT_VERSION="2.3"
# 所有 Docker 检查固定到本机，防止把远端 context 误判为本机服务。
unset DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH DOCKER_API_VERSION
export DOCKER_HOST=unix:///var/run/docker.sock
export SYSTEMD_PAGER=cat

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
    printf '%s\n' "${YELLOW}[提醒]${RESET} $*" >&2
}

err() {
    printf '%s\n' "${RED}[错误]${RESET} $*" >&2
}

die() {
    err "$*"
    exit 1
}

on_error() {
    local exit_code="$1"
    local line="$2"
    local function_name="$3"
    # 不回显完整命令。带引号、空格和 URL 的凭据无法用简单正则可靠脱敏。
    err "脚本异常退出（状态码：${exit_code}）"
    err "出错位置：第 ${line} 行"
    err "所在函数：${function_name}"
    err "已成功安装的软件包不会自动卸载。请检查上方输出。"
}
trap 'rc=$?; on_error "$rc" "$LINENO" "${FUNCNAME[0]:-main}"; exit "$rc"' ERR

# ============================================================
# 2. 基础函数
# ============================================================

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

pkg_installed() {
    local package="$1" status rc
    if status="$(LC_ALL=C dpkg-query -W -f='${db:Status-Status}\n' "$package" 2>/dev/null)"; then
        [[ -n "$status" ]] || die "dpkg-query 未返回有效状态：$package"
        grep -qx 'installed' <<< "$status"
    else
        rc=$?
        (( rc == 1 )) || die "查询软件包状态失败：$package（退出码 $rc）"
        return 1
    fi
}

is_systemd() {
    [[ -d /run/systemd/system ]]
}

# APT 全局状态与选项
APT_BASE_OPTIONS=(
    -o "Acquire::Retries=3"
    -o "Dpkg::Use-Pty=0"
    -o "DPkg::Lock::Timeout=120"
    -o Acquire::http::Timeout=30
    -o Acquire::https::Timeout=30
    -o APT::Get::AllowUnauthenticated=false
    -o Acquire::AllowInsecureRepositories=false
    -o Acquire::AllowDowngradeToInsecureRepositories=false
    -o APT::Get::allow-downgrades=false
    -o APT::Get::allow-change-held-packages=false
)
APT_OPTIONS=("${APT_BASE_OPTIONS[@]}")
APT_TEMP_DIR=""
TEMP_SOURCE_FILE=""
TEMP_GPG_DIR=""
APT_UPDATED=0
readonly SCRIPT_LOCK_FILE=/run/install-deps.lock
APT_GUARD_DIR=""
APT_SIMULATION=""
REPO_COMMITTED=0
SOURCE_BACKUP=""
SOURCE_DRAFT=""
KEY_DRAFT=""
SOURCE_DIGEST=""
KEY_DIGEST=""
readonly DOCKER_KEYRING="/etc/apt/keyrings/docker.asc"
readonly DOCKER_SOURCE="/etc/apt/sources.list.d/docker-xboard-node.list"
readonly DOCKER_FPR=9DC858229FC7DD38854AE2D88D81803C0EBFCD88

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
deb [check-valid-until=no] http://archive.debian.org/debian bullseye main contrib non-free
deb [check-valid-until=no] http://archive.debian.org/debian-security bullseye-security main contrib non-free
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

    )

    APT_UPDATED=0
    info "Debian 11 已启用隔离的官方归档源与缓存；不会改写系统原有 sources.list 文件。"
}

cleanup_stale_docker_source_temps() {
    # 仅在确认目录可信后处理脚本专用临时文件，排除备份、链接及其他用户文件。
    local dir=/etc/apt/sources.list.d
    [[ -d "$dir" && ! -L "$dir" ]] || return 0
    find "$dir" -maxdepth 1 -type f -uid 0 -links 1 -mmin +60 \
        -regextype posix-extended -regex '.*/\.docker-source\.[A-Za-z0-9]{6}' \
        -delete || warn "未能清理陈旧的 Docker 源临时文件。"
}

file_digest() {
    local hash
    hash="$(sha256sum -- "$1")" || return 1
    printf '%s\n' "${hash%% *}"
}

same_publication() {
    [[ -n "$2" && -f "$1" && ! -L "$1" && "$1" -ef "$2" && -n "$3" ]] &&
        [[ "$(file_digest "$1")" == "$3" ]]
}

rollback_repository() {
    # 只回滚本次发布且内容未变的文件。外部修改优先保留，绝不按路径盲删。
    local keep_key=0
    if [[ -n "$SOURCE_DRAFT" && ( -e "$DOCKER_SOURCE" || -L "$DOCKER_SOURCE" ) ]]; then
        if same_publication "$DOCKER_SOURCE" "$SOURCE_DRAFT" "$SOURCE_DIGEST"; then
            if [[ -n "$SOURCE_BACKUP" ]]; then
                if mv -fT -- "$SOURCE_BACKUP" "$DOCKER_SOURCE"; then
                    warn "已还原此前的 Docker 软件源。"
                else
                    keep_key=1
                    err "还原源文件失败，原文件保存在 $SOURCE_BACKUP"
                fi
            elif rm -f -- "$DOCKER_SOURCE"; then
                warn "已撤销本次新增的 Docker 软件源。"
            else
                keep_key=1
                err "无法撤销本次新增的 Docker 源。"
            fi
        else
            keep_key=1
            warn "源文件未发布或已发生外部变化，保留现状。${SOURCE_BACKUP:+原文件在 $SOURCE_BACKUP}"
        fi
    fi
    if (( !keep_key )) && same_publication "$DOCKER_KEYRING" "$KEY_DRAFT" "$KEY_DIGEST"; then
        rm -f -- "$DOCKER_KEYRING" || err "撤销新公钥失败，请检查 $DOCKER_KEYRING"
    fi
    return 0
}

cleanup_apt_temp() {
    local rc=$? tmp
    trap - ERR EXIT
    trap '' INT TERM HUP
    if (( !REPO_COMMITTED && rc != 0 )); then rollback_repository || warn "Docker 源回滚未完成。"; fi
    for tmp in "$SOURCE_DRAFT" "$KEY_DRAFT"; do
        [[ -z "$tmp" ]] || rm -f -- "$tmp" || warn "临时文件未能清理：$tmp"
    done
    for tmp in "$TEMP_SOURCE_FILE" "$APT_GUARD_DIR" "$TEMP_GPG_DIR" "$APT_TEMP_DIR"; do
        [[ -z "$tmp" ]] || rm -rf --one-file-system -- "$tmp" || warn "临时目录未能清理：$tmp"
    done
    exit "$rc"
}
trap cleanup_apt_temp EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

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
        /^dpkg: warning: parsing file .*status[^/]*([, ]|$)/ {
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

    local output rc=0
    info "更新 APT 软件包索引……"
    output="$(apt_get -o APT::Update::Error-Mode=any update 2>&1)" || rc=$?
    printf '%s\n' "$output"
    # 较早版本的 apt 可能忽略 Error-Mode。拒绝使用下载失败后沿用的旧索引。
    if (( rc != 0 )) || grep -Eq '^(Err:|E:|W: (Failed to fetch|Some index files failed))' <<< "$output"; then
        die "APT 索引未完整更新，停止安装。请检查网络、源和签名。"
    fi
    APT_UPDATED=1
    ok "APT 软件包索引更新完成。"
}

# ============================================================
# 3. APT 安装计划安全检查
# ============================================================

# 将已审核的动作交给 APT。模拟后依赖仍可能变化，因此在调用 dpkg 前再次核对实际计划。
# 使用发行版提供的 awk 读取协议 v3，不执行 /run 下的文件（兼容 noexec）。
prepare_apt_guard() {
    local operation="$1" simulation="$2" dir="$3" native
    native="$(dpkg --print-architecture)" || return 1
    [[ "$native" =~ ^[a-z0-9-]+$ ]] || return 1
    LC_ALL=C awk -v operation="$operation" -v native="$native" '
        $1 ~ /^(Inst|Conf|Remv|Purg)$/ {
            if (operation == "install" && $1 == "Conf") next
            split($2, parts, ":")
            if (parts[1] !~ /^[a-z0-9][a-z0-9+.-]*$/ || length(parts[3])) exit 1
            arch = (parts[2] ? parts[2] : native)
            if (arch !~ /^[a-z0-9-]+$/) exit 1
            if (operation == "install") {
                if ($1 != "Inst" || $3 !~ /^\(.+/) exit 1
                version = substr($3,2)
                sub(/\)$/, "", version)
            } else {
                if ($1 !~ /^(Remv|Purg)$/ || $3 !~ /^\[.+\]$/) exit 1
                version = substr($3,2,length($3)-2)
            }
            if (version !~ /^[0-9A-Za-z.+:~-]+$/) exit 1
            print parts[1], arch, version
            seen++
        }
        END { if (!seen) exit 1 }
    ' <<< "$simulation" >"$dir/plan" || return 1
    cat >"$dir/guard.awk" <<'GUARD' || return 1
function reject() {
    print "APT action changed or cannot be verified. Aborting before dpkg." > "/dev/stderr"
    bad = 1
    exit 1
}
BEGIN {
    while ((getline < plan) > 0) {
        approved[$1, $2, $3] = 1
        if ($2 == native) approved[$1, "all", $3] = 1
    }
    close(plan)
}
NR == 1 { if ($0 != "VERSION 3") reject(); next }
!actions { if (!NF) actions=1; next }
{
    if (NF < 9) reject()
    if (operation == "install") {
        if ($2 != "-" || $5 != "<" || $9 == "**REMOVE**" || !(($1,$7,$6) in approved)) reject()
    } else {
        if ($9 != "**REMOVE**" || $6 != "-" || !(($1,$3,$2) in approved)) reject()
    }
    seen++
}
END { if (!seen || bad) exit 1 }
GUARD
    APT_GUARD_OPTIONS=(
        -o "DPkg::Pre-Install-Pkgs::=/usr/bin/awk -v plan=$dir/plan -v native=$native -v operation=$operation -f $dir/guard.awk"
        -o 'DPkg::Tools::options::/usr/bin/awk::Version=3'
        -o 'DPkg::Tools::options::/usr/bin/awk::InfoFD=0'
    )
}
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

    install_count="$(awk '$1=="Inst"{n++} END{print n+0}' <<< "$simulation")"
    (( install_count > 0 )) || { err "没有可核对的新增安装计划，停止执行。"; return 1; }
    APT_SIMULATION="$simulation"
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

    if ! apt_get check </dev/null; then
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

    if [[ -z "$APT_GUARD_DIR" ]]; then
        APT_GUARD_DIR="$(mktemp -d /run/install-deps-plan.XXXXXXXX)" || die "无法创建 APT 校验目录。"
    fi
    local -a APT_GUARD_OPTIONS=()
    prepare_apt_guard install "$APT_SIMULATION" "$APT_GUARD_DIR" || die "无法核对模拟安装计划。"
    if ! apt_get "${APT_GUARD_OPTIONS[@]}" --no-upgrade --no-install-recommends --no-remove \
        install -y "${packages[@]}" </dev/null; then
        die "安装失败。请检查计划变化、APT 及 dpkg 输出，已安装的软件包不会自动卸载。"
    fi
    # 软件已经安装，保留其维护源。之后启动服务失败也不卸载或替换软件。
    if [[ -n "$SOURCE_DRAFT" || -n "$KEY_DRAFT" ]]; then REPO_COMMITTED=1; fi
    check_post_install_apt_state
    local pkg
    for pkg in "${packages[@]}"; do
        pkg_installed "${pkg%%=*}" || die "安装后验证失败：${pkg%%=*}"
    done
    ok "软件包安装完成，状态检查通过。"
}

# ============================================================
# 5. Root 权限检查
# ============================================================

(( $# <= 1 )) || die "只允许一个帮助或版本选项。"
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    cat <<EOF
install-deps.sh ${SCRIPT_VERSION}
2.3 维护版。校验安装计划和来源，安装失败时尝试撤销本次未提交的 Docker 源变更。

用法：bash ${0##*/} [选项]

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

for required in dpkg dpkg-query apt-get apt-cache awk grep sed timeout mktemp stat chmod find sha256sum; do
    command_exists "$required" || die "系统缺少命令：$required"
done
run_mode="$(stat -c %a /run)" || die "无法检查 /run。"
[[ -d /run && -O /run && ! -L /run && "$run_mode" =~ ^[0-7]{3,4}$ ]] &&
    (( (8#$run_mode & 0022) == 0 )) || die "/run 权限异常。"
if [[ -L "$SCRIPT_LOCK_FILE" || ( -e "$SCRIPT_LOCK_FILE" && ! -f "$SCRIPT_LOCK_FILE" ) ]]; then
    die "脚本锁路径不是普通文件或是符号链接：${SCRIPT_LOCK_FILE}；为避免跟随异常路径，已停止。"
fi
if [[ -f "$SCRIPT_LOCK_FILE" ]]; then
    [[ -O "$SCRIPT_LOCK_FILE" && "$(stat -c %h -- "$SCRIPT_LOCK_FILE")" == 1 ]] || die "锁文件身份异常。"
fi
if ! { exec 9>>"$SCRIPT_LOCK_FILE"; } 2>/dev/null; then
    die "无法打开安装锁：$SCRIPT_LOCK_FILE"
fi
if ! flock -w 120 9; then
    die "等待 120 秒后仍无法获取安装锁，请确认是否有其他 install-deps.sh 正在运行。"
fi

# ============================================================
# 6. 操作系统检测
# ============================================================

if [[ ! -f /etc/os-release ]]; then
    die "无法识别当前操作系统。"
fi

unset ID VERSION_ID VERSION_CODENAME UBUNTU_CODENAME PRETTY_NAME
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

case "$OS_ID:$OS_VERSION:$OS_CODENAME" in
    debian:11:bullseye|debian:12:bookworm|debian:13:trixie|ubuntu:20.04:focal|ubuntu:22.04:jammy|ubuntu:24.04:noble|ubuntu:26.04:resolute) ;;
    *) die "发行版与代号不匹配：$OS_ID $OS_VERSION $OS_CODENAME" ;;
esac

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
    if ! apt_get check </dev/null; then
        die "当前系统在运行本脚本前就存在 APT 依赖问题，请先修复后重试。"
    fi
fi

# ============================================================
# 7. 检测基础依赖
# ============================================================

info "检查基础依赖……"

MISSING_PACKAGES=()
for package in ca-certificates curl git python3; do
    if pkg_installed "$package"; then
        if [[ "$package" != ca-certificates ]] && ! command_exists "$package"; then
            die "$package 已登记安装，但命令不可用。请先修复该软件包。"
        fi
        ok "$package 已安装，跳过。"
    else
        MISSING_PACKAGES+=("$package")
    fi
done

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

    ok "基础依赖安装后验证通过。"

else

    ok "基础依赖已在本次运行的第 7 节检查中全部通过，跳过重复验证。"

fi

# ============================================================
# 10. Docker 官方仓库配置
# ============================================================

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
                    if (tolower(enabled) !~ /^(no|false|off|0)$/ &&
                        types ~ /(^|[[:space:]])deb([[:space:]]|$)/ &&
                        uris ~ /(^|[[:space:]])https?:\/\/download\.docker\.com\/linux\/[^[:space:]]*([[:space:]]|$)/) {
                        found = 1
                        if (unsafe) blocked=1
                    }
                    unsafe=0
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
                    sub(/[[:space:]]+$/, "", value)
                }
                {
                    if ($0 !~ /^[^[:space:]][^:]*:/) {
                        value = $0
                        sub(/^[[:space:]]+/, "", value)
                        sub(/[[:space:]]+$/, "", value)
                    }
                    if (field == "types") types = types " " value
                    else if (field == "uris") uris = uris " " value
                    else if (field == "enabled" && value != "") enabled = tolower(value)
                    else if (field ~ /^(trusted|allow-insecure|allow-weak)$/ &&
                             tolower(value) ~ /^(yes|on|true|1)$/) unsafe=1
                }
                END { finish_stanza(); if(blocked) exit 3; exit !found }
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
                        if (tolower(line) ~ /(^|[[:space:]\[])(trusted|allow-insecure|allow-weak)[[:space:]]*=[[:space:]]*(yes|on|true|1)([][:space:]]|$)/) blocked=1
                    }
                }
                END { if(blocked) exit 3; exit !found }
            ' "$file"
            ;;
    esac
}

find_docker_repository_file() {
    local file rc selected=""

    for file in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [[ -e "$file" || -L "$file" ]] || continue
        [[ -f "$file" && -r "$file" ]] || { err "APT 配置不可读取：$file"; return 2; }
        if docker_source_file_has_active_binary_entry "$file"; then
            (validate_root_apt_file "$file") || return 2
            if [[ -z "$selected" ]]; then selected="$file"; fi
        else
            rc=$?
            case "$rc" in
                1) continue ;;
                3) err "启用的 Docker 源允许绕过认证，拒绝使用：$file" ;;
                *) err "解析 APT 源失败：$file" ;;
            esac
            return 2
        fi
    done
    [[ -n "$selected" ]] || return 1
    printf '%s\n' "$selected"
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
    local key="$1" details
    [[ -f "$key" && ! -L "$key" && -s "$key" ]] || return 1
    grep -qx -- '-----BEGIN PGP PUBLIC KEY BLOCK-----' "$key" &&
        grep -qx -- '-----END PGP PUBLIC KEY BLOCK-----' "$key" || return 1
    if ! command_exists gpg; then
        warn "未安装 gpg，将由 APT 的 Signed-By 指纹限制及仓库签名校验确认密钥。"
        return 0
    fi
    TEMP_GPG_DIR="$(mktemp -d /run/docker-gpg-check.XXXXXXXX)" || return 1
    details="$(timeout -k 2 10 gpg --no-options --batch --no-tty --homedir "$TEMP_GPG_DIR" \
        --with-colons --fingerprint --show-keys "$key")" || return 1
    LC_ALL=C awk -F: -v expected="$DOCKER_FPR" '
        $1=="pub" { pubs++; primary=1; next }
        $1=="sub" { primary=0 }
        $1=="fpr" && primary { if ($10==expected) valid++; primary=0 }
        END { exit !(pubs==1 && valid==1) }
    ' <<< "$details"
}

publish_docker_source() {
    local content="$1" old_hash="$2"
    SOURCE_DRAFT="$(mktemp /etc/apt/sources.list.d/.docker-source.XXXXXX)" || return 1
    printf '%s\n' "$content" >"$SOURCE_DRAFT" && chmod 0644 "$SOURCE_DRAFT" || return 1
    SOURCE_DIGEST="$(file_digest "$SOURCE_DRAFT")" || return 1
    if [[ -n "$old_hash" ]]; then
        SOURCE_BACKUP="$(mktemp "$DOCKER_SOURCE.XXXXXXXX.save")" || return 1
        if ! cp -pT -- "$DOCKER_SOURCE" "$SOURCE_BACKUP" || [[ "$(file_digest "$SOURCE_BACKUP")" != "$old_hash" ]]; then
            err "原配置变化或备份失败，拒绝覆盖。"
            return 1
        fi
        info "旧 Docker 源备份保存于 $SOURCE_BACKUP"
        TEMP_SOURCE_FILE="$(mktemp -d /etc/apt/sources.list.d/.docker-publish.XXXXXXXX)" || return 1
        ln -T -- "$SOURCE_DRAFT" "$TEMP_SOURCE_FILE/new" || return 1
        [[ -f "$DOCKER_SOURCE" && ! -L "$DOCKER_SOURCE" && "$(file_digest "$DOCKER_SOURCE")" == "$old_hash" ]] || return 1
        mv -fT -- "$TEMP_SOURCE_FILE/new" "$DOCKER_SOURCE" || return 1
    else
        ln -T -- "$SOURCE_DRAFT" "$DOCKER_SOURCE" || return 1
    fi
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
    local desired existing="" source_hash="" found="" use_external=0 raw=""
    local base="https://download.docker.com/linux/$OS_ID"
    info "检查 Docker 官方软件源……"
    validate_apt_config_dir /etc/apt
    validate_apt_config_dir /etc/apt/sources.list.d
    cleanup_stale_docker_source_temps
    desired="deb [arch=$ARCH signed-by=$DOCKER_KEYRING,$DOCKER_FPR] $base $OS_CODENAME stable"

    if [[ -e "$DOCKER_SOURCE" || -L "$DOCKER_SOURCE" ]]; then
        validate_root_apt_file "$DOCKER_SOURCE"
        source_hash="$(file_digest "$DOCKER_SOURCE")" || die "无法读取原有软件源。"
        raw="$(cat -- "$DOCKER_SOURCE")" || die "无法读取 Docker 源。"
        existing="$(normalize_docker_source "$raw")"
        # 不把用户注释停用的源重新激活，不覆盖混合源、选项或自定义密钥。
        if [[ "$existing" != "$desired" && ! "$existing" =~ ^deb\ \[arch=[a-z0-9-]+\ signed-by=/etc/apt/keyrings/docker\.asc(,$DOCKER_FPR)?\]\ https://download\.docker\.com/linux/(debian|ubuntu)\ [a-z0-9.-]+\ stable$ ]]; then
            die "脚本源已停用或存在自定义内容，保留原文件，请先核对 $DOCKER_SOURCE"
        fi
    elif found="$(find_docker_repository_file)"; then
        use_external=1
        validate_root_apt_file "$found"
        info "保留系统已有的 Docker 仓库配置及其签名策略：$found"
        if [[ -z "$APT_TEMP_DIR" ]]; then
            # 现有仓库由管理员管理，不另写与它无关的密钥和列表。
            return 0
        fi
    elif (( $? != 1 )); then
        die "无法完整识别现有 APT 源。"
    fi

    validate_apt_config_dir /etc/apt/keyrings
    if [[ -e "$DOCKER_KEYRING" || -L "$DOCKER_KEYRING" ]]; then
        validate_root_apt_file "$DOCKER_KEYRING"
        local key_mode
        key_mode="$(stat -c %a -- "$DOCKER_KEYRING")" || die "无法检查公钥权限。"
        (( (8#$key_mode & 0004) )) || die "已有 Docker 公钥不可供 APT 沙箱用户读取，请检查其权限。"
        validate_docker_key "$DOCKER_KEYRING" || die "Docker 公钥格式或指纹不匹配，已保留现有文件。"
    else
        KEY_DRAFT="$(mktemp /etc/apt/keyrings/.docker-key.XXXXXXXX)" || die "无法创建临时密钥文件。"
        curl -q -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 60 \
            --proto '=https' --proto-redir '=https' --tlsv1.2 "$base/gpg" -o "$KEY_DRAFT" ||
            die "下载 Docker 公钥失败。"
        validate_docker_key "$KEY_DRAFT" || die "下载的 Docker 公钥格式或指纹不匹配。"
        chmod 0644 "$KEY_DRAFT"
        KEY_DIGEST="$(file_digest "$KEY_DRAFT")" || die "无法核对下载结果。"
        ln -T -- "$KEY_DRAFT" "$DOCKER_KEYRING" || die "无法安全发布 Docker 公钥。"
        APT_UPDATED=0
    fi
    if [[ -n "$APT_TEMP_DIR" ]]; then
        printf '%s\n' "$desired" >>"$APT_TEMP_DIR/sources.list" || die "无法更新隔离索引配置。"
        APT_UPDATED=0
    fi
    if (( !use_external )) && [[ "$existing" != "$desired" ]]; then
        if [[ -n "$source_hash" ]]; then
            # 更新旧的单行源时保留整行和行尾注释。
            desired="$(awk -v line="$desired" '
                /^[[:space:]]*($|#)/ { print; next }
                { pos=index($0,"#"); print line (pos ? " " substr($0,pos) : "") }
            ' <<< "$raw")" || die "无法保留旧源的注释。"
        fi
        publish_docker_source "$desired" "$source_hash" || die "无法原子更新 Docker 源。"
        APT_UPDATED=0
    fi
    ok "Docker 软件源配置检查完成。"
}

err_debian11_docker_eol_context() {
    if [[ "$OS_ID" == "debian" && "$OS_VERSION" == "11" ]]; then
        err "Debian 11（Bullseye）已于 2026-08-31 结束 LTS 支持。"
        err "Docker 官方可能已停止或调整 Bullseye 软件包供应；这不一定是本次失败的唯一原因。"
        err "建议迁移到 Debian 12/13，或先自行确认 Docker 官方仍提供当前架构的 Bullseye 软件包。"
    fi
}

# 校验候选区块内的每条来源，忽略本机 dpkg 状态行。保留完整版本号，用于锁定安装。
candidate_origin_ok() {
    local mode="$1" version="$2" policy="$3"
    LC_ALL=C awk -v candidate="$version" -v mode="$mode" -v os="$OS_ID" \
        -v suite="$OS_CODENAME" -v arch="$ARCH" '
        function valid(   url,host,release,component,parts) {
            if (NF<4 || ($4!=arch && $4!="all")) return 0
            url=$2
            sub(/\/$/, "", url)
            if (mode=="docker") return url=="https://download.docker.com/linux/" os && $3==suite "/stable"
            if (url !~ /^https?:\/\//) return 0
            sub(/^https?:\/\//,"",url)
            host=url
            sub(/\/.*/,"",host)
            sub(/:(80|443)$/,"",host)
            if (host !~ /^[a-z0-9.-]+$/) return 0
            if (os=="debian" && host !~ /(^|\.)debian\.org$/) return 0
            if (os=="ubuntu" && host !~ /(^|\.)ubuntu\.com$/) return 0
            if (split($3,parts,"/")!=2) return 0
            release=parts[1]; component=parts[2]
            return (release==suite || release==suite "-updates" || release==suite "-security" || release==suite "-backports") && component ~ /^(main|universe)$/
        }
        /^[[:space:]]*Version table:/ { table=1; next }
        table && NF {
            sub(/^[[:space:]]*\*\*\*[[:space:]]+/, "")
            if (NF>=2 && $2 ~ /^-?[0-9]+$/) {
                active=("v" $1=="v" candidate)
                next
            }
            if (!active) next
            if (NF==2 && $1 ~ /^[0-9]+$/ && $2=="/var/lib/dpkg/status") next
            if ($1 !~ /^-?[0-9]+$/ || !valid()) bad=1
            else found=1
        }
        END { exit !(found && !bad) }
    ' <<< "$policy"
}

verify_candidate() {
    local package="$1" mode="$2" policy candidate
    policy="$(apt_cache policy "$package" 2>&1)" || die "查询 $package 的 APT 候选版本失败。"
    candidate="$(awk '$1=="Candidate:" {print $2; exit}' <<< "$policy")"
    if [[ -z "$candidate" || "$candidate" == "(none)" ]]; then
        if [[ "$mode" == distro ]]; then return 1; fi
        err_debian11_docker_eol_context
        die "$package 没有可用候选版本。"
    fi
    [[ "$candidate" =~ ^[0-9A-Za-z.+:~-]+$ ]] || die "候选版本格式异常：$package"
    candidate_origin_ok "$mode" "$candidate" "$policy" ||
        die "$package 的来源、发行代号或架构不符合要求，或存在同版本混合源。"
    VERIFIED_VERSION="$candidate"
    ok "$package 候选版本 $candidate 来源检查通过。"
}

install_distro_compose() {
    local package
    for package in docker-compose-v2 docker-compose; do
        verify_candidate "$package" distro || continue
        # Debian 13 的 v2 插件也可能以 docker-compose 提供，禁止安装旧版 v1。
        dpkg --compare-versions "${VERIFIED_VERSION#*:}" ge 2 || continue
        pkg_installed "$package" && die "$package 已安装但 docker compose 不可用，请检查 CLI 插件路径。"
        apt_install_safe "$package=$VERIFIED_VERSION"
        COMPOSE_SOURCE="发行版 $package"
        return 0
    done
    die "发行版没有来源可验证的 Compose v2 或更新版本。"
}

# ============================================================
# 11. Docker 服务检查
# ============================================================

wait_for_docker() {
    local attempt
    # 每次检查限制 3 秒，另留 1 秒强制终止宽限期。
    for ((attempt=1; attempt<=20; attempt++)); do
        if timeout -k 1 3 docker info >/dev/null 2>&1; then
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
    if timeout -k 2 10 docker info >/dev/null 2>&1; then
        ok "Docker 服务正常运行；保留现有服务启用状态及配置。"
        return 0
    fi

    if ! is_systemd; then
        die "当前环境不是 systemd，且 Docker 服务未运行，无法自动启动。"
    fi

    if ! timeout -k 5 100 systemctl cat docker.service >/dev/null 2>&1; then
        die "Docker 服务单元不存在。"
    fi

    info "尝试启动 Docker 服务……"
    if ! timeout -k 5 100 systemctl start docker; then
        die "systemctl start docker 执行失败，请检查 systemctl status docker。"
    fi

    if ! wait_for_docker; then
        die "Docker 服务在规定时间内未就绪，请检查 systemctl status docker 和 journalctl -u docker。"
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

    if pkg_installed docker.io; then
        die "检测到 docker.io 已安装但 Docker 命令不可用，拒绝替换。"
    fi

    for package in docker-doc docker-compose docker-compose-v2 containerd runc; do
        if pkg_installed "$package"; then
            warn "检测到已安装软件包 ${package}；继续前由 APT 模拟计划确认不会升级或删除现有软件包。"
        fi
    done

    configure_docker_repository

    apt_update
    DOCKER_PACKAGES=()
    for package in docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; do
        if pkg_installed "$package"; then
            info "保留已安装的 $package。"
            continue
        fi
        verify_candidate "$package" docker
        DOCKER_PACKAGES+=("$package=$VERIFIED_VERSION")
    done
    apt_install_safe "${DOCKER_PACKAGES[@]}"
    COMPOSE_SOURCE="Docker 官方 docker-compose-plugin"
    DOCKER_INSTALLED_FRESH=1

    if ! timeout -k 5 100 systemctl enable docker; then
        die "无法启用 Docker 服务，请检查 systemd 配置。"
    fi

    start_and_check_docker

fi

# ============================================================
# 13. Docker Compose V2 检查
# ============================================================

if (( DOCKER_INSTALLED_FRESH )); then

    info "Docker CE 和 Compose 已安装，将统一验证。"

else

    if timeout -k 2 10 docker compose version >/dev/null 2>&1; then

        if pkg_installed docker-compose-plugin; then
            COMPOSE_SOURCE="Docker 官方 docker-compose-plugin"
        elif pkg_installed docker-compose-v2; then
            COMPOSE_SOURCE="发行版 docker-compose-v2"
        elif pkg_installed docker-compose; then
            COMPOSE_SOURCE="发行版 docker-compose"
        else
            COMPOSE_SOURCE="现有环境（非上述两个软件包来源）"
        fi
        ok "Docker Compose V2 已安装，跳过。"

    else

        compose_rc=$?
        if (( compose_rc >= 124 )); then
            die "Docker Compose 版本检查超时、被中断或无法执行（退出码 $compose_rc），已停止补装。"
        fi
        warn "未检测到 Docker Compose V2。"
        if pkg_installed docker-compose-plugin || pkg_installed docker-compose-v2; then
            die "已安装 Compose 插件但无法调用，请检查现有 CLI、插件路径和权限。"
        fi

        if pkg_installed docker-ce-cli; then

            info "检测到 Docker CE CLI，准备补装 Compose V2。"

            configure_docker_repository

            apt_update
            verify_candidate docker-compose-plugin docker
            apt_install_safe "docker-compose-plugin=$VERIFIED_VERSION"
            COMPOSE_SOURCE="Docker 官方 docker-compose-plugin"

        else

            info "当前 Docker 并非通过 Docker CE CLI 软件包安装。"

            if ! is_systemd; then
                die "当前环境无法安全补装 Compose V2。"
            fi

            apt_update

            install_distro_compose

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

if ! timeout -k 2 10 docker info >/dev/null 2>&1; then
    die "最终检查失败：Docker 服务不可用。"
fi

DOCKER_VERSION="$(timeout -k 2 10 docker --version)" || die "Docker 版本查询失败。"
COMPOSE_VERSION="$(timeout -k 2 10 docker compose version)" || die "Docker Compose 不可用。"
[[ -n "$DOCKER_VERSION" ]] || die "Docker 返回空的版本信息。"
if [[ ! "$COMPOSE_VERSION" =~ (^|[[:space:]])v?([0-9]+)\. ]] ||
    [[ ! "${BASH_REMATCH[2]:-}" =~ ^([2-9]|[1-9][0-9]+)$ ]]; then
    die "Docker Compose 版本无法核实或低于 v2。"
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
printf '%s\n' "$DOCKER_VERSION" "$COMPOSE_VERSION"
printf 'Compose 来源：%s\n' "$COMPOSE_SOURCE"
printf '\n'
printf '%s\n' "Docker 服务："
ok "运行正常"
printf '\n'
printf '%s\n' "============================================"
printf '%s\n' "本脚本仅负责系统依赖安装与检查。"
printf '%s\n' "============================================"
printf '\n'

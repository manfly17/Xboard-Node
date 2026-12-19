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
#   Docker Compose V2 或更高版本（必需）
#   Docker Buildx（推荐，仓库无可用版本时跳过）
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

# 每次输出按当前文件描述符判断，重定向到文件的内容保持纯文本。
ui_line() {
    local start='' reset=''
    if [[ -t 1 && "${TERM:-}" != dumb && -z "${NO_COLOR:-}" ]]; then
        start=$'\033['"$1"'m'
        reset=$'\033[0m'
    fi
    printf '  %s%s%s%s\n' "$start" "$2" "$reset" "${3-}"
}

ui_rule()    { ui_line 2 '------------------------------------------------------------'; }
ui_title()   { printf '\n'; ui_line '1;36' "$1" "${2:+    $2}"; ui_rule; }
ui_section() { ui_line '1;36' "$1" "${2:+    $2}"; }
ui_field()   { ui_line 1 "$1" "    $2"; }
info()       { ui_line 36 '[提示]' "  $*"; }
ok()         { ui_line 32 '[成功]' "  $*"; }
warn()       { ui_line '1;33' '[注意]' "  $*" >&2; }
err()        { ui_line '1;31' '[错误]' "  $*" >&2; }

ui_step() {
    printf '\n'
    ui_section "[$1/5]" "$2"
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
    err "脚本异常退出（状态码 $exit_code）"
    ui_field "出错位置" "第 $line 行，函数 $function_name" >&2
    ui_field "处理建议" "请先查看上方报错。已安装的软件包会保留。" >&2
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
    info "Debian 11 使用独立的官方归档源和缓存，系统 sources.list 保持原样。"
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
    # 仅查询推荐插件、没有安装任何 Docker 软件包时，也撤销本次临时变更。
    if (( !REPO_COMMITTED )) && [[ -n "$SOURCE_DRAFT" || -n "$KEY_DRAFT" ]]; then
        rollback_repository || warn "Docker 源回滚未完成。"
    fi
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
        err "dpkg --audit 执行失败（状态码 $audit_rc）。"
        if [[ -n "$audit_output" ]]; then
            printf '%s\n' "$audit_output" >&2
        fi
        die "无法确认 dpkg 状态，已停止安装。"
    fi

    [[ -z "$audit_output" ]] && return 0

    # 这些标题表示存在未完成安装、配置或损坏的软件包。
    # 强制 C locale，避免系统语言改变诊断标题而漏检。
    if LC_ALL=C grep -Eq '^[[:space:]]*(The following packages|These packages)' <<< "$audit_output"; then
        err "dpkg 检测到以下软件包尚未配置完成或状态异常。"
        printf '%s\n' "$audit_output" >&2
        die "请先修复上方软件包的状态，再运行本脚本。"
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
        warn "dpkg 仅报告数据库解析警告，未发现未完成安装或配置的软件包。"
        printf '%s\n' "$audit_output" >&2
        return 0
    fi

    err "无法识别 dpkg --audit 的输出，已停止安装。"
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
        info "本次运行已更新 APT 索引，跳过重复更新。"
        return 0
    fi

    local output rc=0
    info "正在更新 APT 软件包索引…"
    output="$(apt_get -o APT::Update::Error-Mode=any update 2>&1)" || rc=$?
    printf '%s\n' "$output"
    # 较早版本的 apt 可能忽略 Error-Mode。拒绝使用下载失败后沿用的旧索引。
    if (( rc != 0 )) || grep -Eq '^(Err:|E:|W: (Failed to fetch|Some index files failed))' <<< "$output"; then
        die "APT 索引更新不完整，已停止安装。请检查网络、软件源和签名。"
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

    info "正在核对 APT 模拟安装计划…"

    simulation="$(
        apt_get -s \
            --no-upgrade \
            --no-install-recommends \
            --no-remove \
            install "$@" 2>&1
    )" || {
        err "APT 无法生成安装计划，详情见下方输出。"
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
    info "APT 计划    新装 $install_count 个    升级 0 个    删除 0 个"

    if [[ "${INSTALL_DEPS_VERBOSE:-0}" == "1" ]]; then
        info "完整的 APT 模拟安装计划"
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
        info "Debian 11 使用独立软件源。dpkg 检查已通过，跳过 apt-get check。"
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

    info "准备安装以下软件包"

    printf '          - %s\n' "${packages[@]}"

    if [[ -z "$APT_GUARD_DIR" ]]; then
        APT_GUARD_DIR="$(mktemp -d /run/install-deps-plan.XXXXXXXX)" || die "无法创建 APT 校验目录。"
    fi
    local -a APT_GUARD_OPTIONS=()
    prepare_apt_guard install "$APT_SIMULATION" "$APT_GUARD_DIR" || die "无法核对模拟安装计划。"
    if ! apt_get "${APT_GUARD_OPTIONS[@]}" --no-upgrade --no-install-recommends --no-remove \
        install -y "${packages[@]}" </dev/null; then
        die "安装失败，已安装的软件包会保留。请核对安装计划和 APT、dpkg 输出。"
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
    ui_title "系统依赖安装与检查" "v${SCRIPT_VERSION}"
    cat <<EOF
  bash ${0##*/} [选项]

  不带参数运行时，检查并补装基础依赖、Docker 和 Compose v2 或更高版本。
  Buildx 为推荐插件。缺失时尝试补装，无可用版本时提示并继续。
  软件源校验、安装计划或 APT 安装失败时仍会停止。
  已有软件和 Docker 数据会保留。脚本不会主动升级或卸载软件。
  安装前核对软件来源和计划，失败时尝试撤销尚未提交的源变更。

  -h, --help              显示帮助
  -V, --version           显示版本
  INSTALL_DEPS_VERBOSE=1  显示完整的 APT 模拟安装计划（环境变量）
EOF
    exit 0
elif [[ "${1:-}" == "--version" || "${1:-}" == "-V" ]]; then
    echo "install-deps.sh ${SCRIPT_VERSION}"
    exit 0
elif (($# > 0)); then
    die "未知参数 $1。请用 --help 查看用法。"
fi

if [[ "$EUID" -ne 0 ]]; then
    die "请以 root 身份运行脚本。"
fi

if ! command_exists flock; then
    die "缺少 flock，无法防止多个安装进程同时运行。"
fi

for required in dpkg dpkg-query apt-get apt-cache awk grep sed timeout mktemp stat chmod find sha256sum; do
    command_exists "$required" || die "系统缺少命令：$required"
done
run_mode="$(stat -c %a /run)" || die "无法检查 /run。"
[[ -d /run && -O /run && ! -L /run && "$run_mode" =~ ^[0-7]{3,4}$ ]] &&
    (( (8#$run_mode & 0022) == 0 )) || die "/run 权限异常。"
if [[ -L "$SCRIPT_LOCK_FILE" || ( -e "$SCRIPT_LOCK_FILE" && ! -f "$SCRIPT_LOCK_FILE" ) ]]; then
    die "安装锁路径异常，已停止运行。请检查 $SCRIPT_LOCK_FILE 是否为普通文件。"
fi
if [[ -f "$SCRIPT_LOCK_FILE" ]]; then
    [[ -O "$SCRIPT_LOCK_FILE" && "$(stat -c %h -- "$SCRIPT_LOCK_FILE")" == 1 ]] || die "锁文件身份异常。"
fi
if ! { exec 9>>"$SCRIPT_LOCK_FILE"; } 2>/dev/null; then
    die "无法打开安装锁：$SCRIPT_LOCK_FILE"
fi
if ! flock -w 120 9; then
    die "等待安装锁超过 120 秒。请确认是否有其他安装脚本正在运行。"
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

ui_title "系统依赖安装与检查" "v${SCRIPT_VERSION}"
printf '  %s\n' '只补装缺失的依赖，保留现有软件和 Docker 数据。'
ui_step 1 "系统环境"
ui_field "系统版本" "$OS_PRETTY"
ui_field "系统架构" "$ARCH"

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
    die "发行版代号 $OS_CODENAME 含意外字符，已停止生成 APT 配置。"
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
info "正在检查 dpkg 状态…"
check_dpkg_audit

info "正在检查 APT 依赖关系…"
if [[ -n "${APT_TEMP_DIR:-}" ]]; then
    # Debian 11 隔离 lists 不包含系统原有第三方源索引，apt-get check
    # 可能误报已安装的第三方软件包（例如已有 docker-ce）不可安装。
    info "Debian 11 使用独立软件源。dpkg 初检已通过，跳过 apt-get check。"
else
    if ! apt_get check </dev/null; then
        die "系统中已有 APT 依赖问题。请修复后重试。"
    fi
fi

# ============================================================
# 7. 检测基础依赖
# ============================================================

ui_step 2 "基础依赖"

MISSING_PACKAGES=()
for package in ca-certificates curl git python3; do
    if pkg_installed "$package"; then
        if [[ "$package" != ca-certificates ]] && ! command_exists "$package"; then
            die "$package 已登记安装，但命令不可用。请先修复该软件包。"
        fi
        ui_line 32 "[已安装]" "  $package"
    else
        MISSING_PACKAGES+=("$package")
    fi
done

# ============================================================
# 8. 安装缺失的基础依赖
# ============================================================

if ((${#MISSING_PACKAGES[@]} > 0)); then

    info "将补装以下基础依赖"

    printf '          - %s\n' "${MISSING_PACKAGES[@]}"

    apt_update

    apt_install_safe "${MISSING_PACKAGES[@]}"

else

    ok "基础依赖齐全，无需安装。"

fi

# ============================================================
# 9. 验证基础依赖
# ============================================================

if ((${#MISSING_PACKAGES[@]} > 0)); then

    info "正在验证新安装的命令…"

    for command_name in curl git python3; do

        if ! command_exists "$command_name"; then
            die "基础依赖验证失败：${command_name} 命令不存在。"
        fi

    done

    ok "基础依赖安装后验证通过。"

else

    printf '          %s\n' "已跳过重复验证。"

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
        warn "未检测到 gpg。APT 将按 Signed-By 指纹和仓库签名校验密钥。"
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
        info "原 Docker 源已备份到 $SOURCE_BACKUP"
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
        die "APT 配置目录是符号链接，已停止写入。请检查 $dir"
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
    info "正在检查 Docker 官方软件源…"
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
            die "脚本管理的软件源已停用或含自定义配置。已保留原文件，请核对 $DOCKER_SOURCE"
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
        err "Docker 官方可能已调整或停止提供 Bullseye 软件包。具体原因请查看 APT 输出。"
        err "请核对当前架构的软件包供应情况，或考虑迁移至 Debian 12、13。"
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
    local package="$1" mode="$2" requirement="${3:-required}" policy candidate
    VERIFIED_VERSION=""
    policy="$(apt_cache policy "$package" 2>&1)" || die "查询 $package 的 APT 候选版本失败。"
    candidate="$(awk '$1=="Candidate:" {print $2; exit}' <<< "$policy")" ||
        die "解析 $package 的 APT 候选版本失败。"
    if [[ -z "$candidate" || "$candidate" == "(none)" ]]; then
        if [[ "$requirement" == recommended ]]; then
            # apt-cache 查不到包时可能没有输出，不能把异常输出视为正常缺包。
            if [[ -z "$policy" || "$policy" == "N: Unable to locate package $package" ]]; then
                return 1
            fi
            if [[ "$candidate" == "(none)" && ! "$policy" =~ (^|[[:space:]])[EW]: ]]; then
                return 1
            fi
            die "无法确认 $package 的 APT 候选状态，请检查软件源和索引。"
        fi
        if [[ "$mode" == distro ]]; then return 1; fi
        err_debian11_docker_eol_context
        die "$package 没有可用候选版本。"
    fi
    [[ "$candidate" =~ ^[0-9A-Za-z.+:~-]+$ ]] || die "候选版本格式异常：$package"
    candidate_origin_ok "$mode" "$candidate" "$policy" ||
        die "$package 的来源、发行代号或架构不符合要求，或存在同版本混合源。"
    VERIFIED_VERSION="$candidate"
    ok "$package $candidate 的来源已核实。"
}

# 先核实全部缺失的插件，再统一模拟并安装，避免重复配置仓库。
queue_distro_compose() {
    local package
    for package in docker-compose-v2 docker-compose; do
        verify_candidate "$package" distro || continue
        # Debian 13 的 v2 插件也可能以 docker-compose 提供，禁止安装旧版 v1。
        dpkg --compare-versions "${VERIFIED_VERSION#*:}" ge 2 || continue
        pkg_installed "$package" && die "$package 已安装但 docker compose 不可用，请检查 CLI 插件路径。"
        DOCKER_PACKAGES+=("$package=$VERIFIED_VERSION")
        COMPOSE_SOURCE="发行版 $package"
        return 0
    done
    die "发行版没有来源可验证的 Compose v2 或更新版本。"
}

# 仅无候选版本可跳过。仓库、架构或签名异常仍按原规则停止。
queue_buildx() {
    local mode="$1" package=docker-buildx-plugin
    if [[ "$mode" == distro ]]; then package=docker-buildx; fi
    if verify_candidate "$package" "$mode" recommended; then
        DOCKER_PACKAGES+=("$package=$VERIFIED_VERSION")
    else
        BUILDX_SKIP_REASON="软件源中没有可用的 $package"
        warn "$BUILDX_SKIP_REASON，跳过 Buildx，继续检查必需依赖。"
    fi
}

# 仅当 CLI 明确报告缺失，且未登记安装时，才允许补装。
# 版本未知、检查超时、已安装但不可用均保留原状，不覆盖现有插件。
probe_buildx() {
    local output rc line
    local version_re='^((github\.com/docker/buildx|[Dd]ocker [Bb]uildx|[Bb]uildx)[[:space:]]+)?(version[[:space:]]+)?(v?[0-9]+\.[0-9]+[0-9A-Za-z.+:~_-]*)([[:space:]]|$)'
    BUILDX_STATE=unavailable
    BUILDX_VERSION=""
    BUILDX_DETAIL=""
    if output="$(LC_ALL=C timeout -k 2 10 docker buildx version 2>&1)"; then
        while read -r line; do
            if [[ "$line" =~ $version_re ]]; then
                BUILDX_VERSION="${BASH_REMATCH[4]}"
                BUILDX_STATE=ready
                return 0
            fi
        done <<< "$output"
        BUILDX_DETAIL="无法核实 Buildx 版本"
        return 0
    else
        rc=$?
    fi
    if (( rc == 124 || rc >= 126 )); then
        BUILDX_DETAIL="Buildx 检查超时、中断或无法执行（退出码 $rc）"
    elif pkg_installed docker-buildx-plugin || pkg_installed docker-buildx; then
        BUILDX_DETAIL="已安装 Buildx 但无法调用，请检查插件路径和执行权限"
    else
        case "${output,,}" in
            *"buildx"*"not a docker command"*|*"unknown command"*"buildx"*|*"unknown subcommand"*"buildx"*)
                BUILDX_STATE=missing
                BUILDX_DETAIL="${BUILDX_SKIP_REASON:-未检测到 Buildx 命令}" ;;
            *) BUILDX_DETAIL="无法确认 Buildx 状态（退出码 $rc）" ;;
        esac
    fi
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

    info "正在检查 Docker 服务…"
    if timeout -k 2 10 docker info >/dev/null 2>&1; then
        ok "Docker 服务运行正常，保留现有配置和启动设置。"
        return 0
    fi

    if ! is_systemd; then
        die "当前环境不是 systemd，且 Docker 服务未运行，无法自动启动。"
    fi

    if ! timeout -k 5 100 systemctl cat docker.service >/dev/null 2>&1; then
        die "Docker 服务单元不存在。"
    fi

    info "正在启动 Docker 服务…"
    if ! timeout -k 5 100 systemctl start docker; then
        die "systemctl start docker 执行失败，请检查 systemctl status docker。"
    fi

    if ! wait_for_docker; then
        die "Docker 未在规定时间内就绪。请检查 systemctl status docker 和 journalctl -u docker。"
    fi
    ok "Docker 服务启动并通过就绪检查。"
}

# ============================================================
# 12. 检查 Docker
# ============================================================
ui_step 3 "Docker 引擎"
BUILDX_SKIP_REASON=""
BUILDX_STATE=unchecked
DOCKER_PACKAGES=()
COMPOSE_SOURCE="未判定"
DOCKER_INSTALLED_FRESH=0

# podman-docker 提供 docker 命令兼容层，但底层运行时是 Podman；不能据此认定 Docker 已安装。
# 为避免误启动/误判运行时，也避免 Docker CE 与该兼容包发生冲突，检测到时明确停止。
if pkg_installed podman-docker; then
    die "检测到 podman-docker，当前运行时为 Podman。已保留现有安装，请确认运行时后再试。"
fi

if pkg_installed docker-ce && ! command_exists docker; then
    die "已安装 docker-ce，但找不到 docker 命令。请用 dpkg --verify docker-ce 检查安装。"
fi

if pkg_installed docker-ce-cli && ! command_exists docker; then
    die "已安装 docker-ce-cli，但找不到 docker 命令。请先修复 Docker CLI。"
fi

if command_exists docker; then

    info "沿用已安装的 Docker。"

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
            warn "已安装 $package。继续前会核对 APT 计划，避免升级或删除现有软件。"
        fi
    done

    configure_docker_repository

    apt_update
    for package in docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; do
        if pkg_installed "$package"; then
            info "保留已安装的 $package。"
            continue
        fi
        if [[ "$package" == docker-buildx-plugin ]]; then
            if pkg_installed docker-buildx; then
                info "保留发行版已安装的 docker-buildx。"
            else
                queue_buildx docker
            fi
        else
            verify_candidate "$package" docker
            DOCKER_PACKAGES+=("$package=$VERIFIED_VERSION")
        fi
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
# 13. Docker Buildx 与 Compose 检查
# ============================================================
ui_step 4 "Docker Compose（必需）与 Buildx（推荐）"
if (( DOCKER_INSTALLED_FRESH )); then
    info "Docker CE 安装完成，稍后统一验证 Buildx 和 Compose。"
else
    NEED_BUILDX=0
    NEED_COMPOSE=0
    probe_buildx
    case "$BUILDX_STATE" in
        ready) ok "已检测到 Docker Buildx $BUILDX_VERSION，跳过安装。" ;;
        missing)
            if pkg_installed docker-ce-cli || pkg_installed docker.io || pkg_installed docker-cli; then
                NEED_BUILDX=1
                info "缺少推荐插件 Buildx，将检查可用版本。"
            else
                BUILDX_SKIP_REASON="无法确认 Docker CLI 安装渠道，请按原渠道安装 Buildx"
                warn "$BUILDX_SKIP_REASON。"
            fi ;;
        unavailable) warn "$BUILDX_DETAIL，本次不重装该插件。" ;;
    esac

    if timeout -k 2 10 docker compose version >/dev/null 2>&1; then
        if pkg_installed docker-compose-plugin; then
            COMPOSE_SOURCE="Docker 官方 docker-compose-plugin"
        elif pkg_installed docker-compose-v2; then
            COMPOSE_SOURCE="发行版 docker-compose-v2"
        elif pkg_installed docker-compose; then
            COMPOSE_SOURCE="发行版 docker-compose"
        else
            COMPOSE_SOURCE="现有环境中的 Compose 插件"
        fi
        ok "已检测到 Docker Compose，跳过安装。"
    else
        compose_rc=$?
        if (( compose_rc >= 124 )); then
            die "Compose 版本检查超时、中断或无法执行（退出码 $compose_rc），已停止补装。"
        fi
        if pkg_installed docker-compose-plugin || pkg_installed docker-compose-v2; then
            die "已安装 Compose 插件但无法调用，请检查现有 CLI、插件路径和权限。"
        fi
        NEED_COMPOSE=1
        info "缺少 Docker Compose v2 或更高版本，准备补装。"
    fi

    if (( NEED_BUILDX || NEED_COMPOSE )); then
        if pkg_installed docker-ce-cli; then
            configure_docker_repository
            apt_update
            if (( NEED_BUILDX )); then
                queue_buildx docker
            fi
            if (( NEED_COMPOSE )); then
                verify_candidate docker-compose-plugin docker
                DOCKER_PACKAGES+=("docker-compose-plugin=$VERIFIED_VERSION")
                COMPOSE_SOURCE="Docker 官方 docker-compose-plugin"
            fi
        else
            # 发行版 CLI 不混装 Docker CE 插件，也不替换现有引擎。
            if (( NEED_COMPOSE )) && ! is_systemd; then
                die "当前环境无法安全补装 Compose V2。"
            fi
            info "将检查发行版提供的 Docker 插件。"
            apt_update
            if (( NEED_BUILDX )); then
                queue_buildx distro
            fi
            if (( NEED_COMPOSE )); then
                queue_distro_compose
            fi
        fi
        if (( ${#DOCKER_PACKAGES[@]} )); then
            apt_install_safe "${DOCKER_PACKAGES[@]}"
        fi
    fi
fi

# ============================================================
# 14. 最终验证
# ============================================================

ui_step 5 "最终验证"
info "正在核对 dpkg 的软件包状态…"
check_dpkg_audit

info "正在验证基础命令、Docker 服务、Buildx 和 Compose 版本…"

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

# 仅跳过重复执行已失败的命令。新装、补装或原本可用的插件都要核验。
if [[ "$BUILDX_STATE" != unavailable ]]; then
    probe_buildx
fi
if [[ "$BUILDX_STATE" == ready ]]; then
    if pkg_installed docker-buildx-plugin; then
        BUILDX_SOURCE="Docker 官方 docker-buildx-plugin"
    elif pkg_installed docker-buildx; then
        BUILDX_SOURCE="发行版 docker-buildx"
    else
        BUILDX_SOURCE="现有环境中的 Buildx 插件"
    fi
fi

# ============================================================
# 15. 输出结果
# ============================================================

ui_title "检查结果" "v${SCRIPT_VERSION}"
if [[ "$BUILDX_STATE" == ready ]]; then
    ok "系统依赖安装及检查全部通过。"
else
    ok "必需依赖检查通过，Docker 和 Compose 可用。"
    if [[ "$BUILDX_STATE" == missing ]]; then
        warn "未检测到推荐插件 Buildx，本机镜像构建可能受影响。"
    else
        warn "未能验证推荐插件 Buildx，本机镜像构建可能受影响。"
    fi
fi
printf '\n'
ui_field "系统版本    " "$OS_PRETTY"
ui_field "系统架构    " "$ARCH"
ui_field "基础依赖    " "ca-certificates、curl、git、python3"
ui_field "引擎版本    " "$DOCKER_VERSION"
ui_field "Compose 版本" "$COMPOSE_VERSION"
ui_field "Compose 来源" "$COMPOSE_SOURCE"
if [[ "$BUILDX_STATE" == ready ]]; then
    ui_field "Buildx 版本 " "$BUILDX_VERSION"
    ui_field "Buildx 来源 " "$BUILDX_SOURCE"
else
    ui_field "Buildx 状态 " "$BUILDX_DETAIL"
fi
ui_field "服务状态    " "Docker 运行正常"
ui_rule
printf '\n'


#!/usr/bin/env bash
# shellcheck shell=bash
#
# Linux VPS 系统清理工具
# Version: 4.3
#
# Supported OS:
# Debian 11 / 12 / 13
# Ubuntu 20.04 / 22.04 / 24.04 / 26.04
#
# Supported architectures:
# amd64 / arm64 / armhf / ppc64el / s390x
#
# Docker:
# Independent cleanup, analysis and volume inspection
#

set -Eeuo pipefail

SCRIPT_VERSION="4.3"
SCRIPT_NAME="Linux VPS 系统清理工具"

# ==================================================
# 颜色（仅在标准输出为 TTY 时输出转义序列，避免日志文件夹带控制字符）
# ==================================================

if [[ -t 1 ]]; then
    RED='\033[31m'
    GREEN='\033[32m'
    YELLOW='\033[33m'
    CYAN='\033[36m'
    BLUE='\033[34m'
    NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' CYAN='' BLUE='' NC=''
fi

log()  { printf '%b[+]%b %s\n' "$GREEN" "$NC" "$*"; }
warn() { printf '%b[!]%b %s\n' "$YELLOW" "$NC" "$*" >&2; }
err()  { printf '%b[-]%b %s\n' "$RED" "$NC" "$*" >&2; }
info() { printf '%b[*]%b %s\n' "$CYAN" "$NC" "$*"; }

pause() {
    echo
    read -r -p "按回车键返回..." _ || true
}

confirm() {
    local answer
    # EOF（非交互管道）时按"取消"处理，避免 set -e 直接终止脚本。
    if ! read -r -p "${1:-确认执行？}[Y/n]: " answer; then
        warn "输入流已结束，按取消处理。"
        return 1
    fi
    case "${answer,,}" in
        n|no) return 1 ;;
        *) return 0 ;;
    esac
}

format_size() {
    if command -v numfmt >/dev/null 2>&1; then
        numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "${1}B"
    else
        echo "${1}B"
    fi
}

# 所有会删除系统/Docker 数据的操作共用一把锁。
# Docker 清理在预览、确认及执行期间持锁；日志清理也使用同一把锁。
CLEANUP_LOCK_FILE="/run/lock/sys-clean.lock"

run_with_cleanup_lock() (
    local lock_fd rc
    if ! command -v flock >/dev/null 2>&1; then
        err "未检测到 flock，无法保证清理任务互斥；为安全起见取消操作。"
        exit 1
    fi
    if ! mkdir -p /run/lock 2>/dev/null; then
        err "无法访问 /run/lock，取消清理操作。"
        exit 1
    fi
    if [[ -L "$CLEANUP_LOCK_FILE" || ( -e "$CLEANUP_LOCK_FILE" && ! -f "$CLEANUP_LOCK_FILE" ) ]]; then
        err "清理互斥锁路径不是普通文件或是符号链接：$CLEANUP_LOCK_FILE；为避免跟随异常路径，已取消操作。"
        exit 1
    fi
    if ! exec {lock_fd}>>"$CLEANUP_LOCK_FILE"; then
        err "无法打开清理互斥锁：$CLEANUP_LOCK_FILE"
        exit 1
    fi
    if ! flock -w 30 "$lock_fd"; then
        warn "另一项 sys-clean 清理任务正在执行，等待 30 秒后仍未取得锁；本次跳过。"
        exec {lock_fd}>&-
        exit 1
    fi

    if "$@"; then
        rc=0
    else
        rc=$?
    fi
    flock -u "$lock_fd" 2>/dev/null || true
    exec {lock_fd}>&-
    exit "$rc"
)

# ==================================================
# 基础环境检查
# ==================================================

check_root() {
    if [[ "$EUID" -ne 0 ]]; then
        err "请使用 root 权限运行脚本。"
        exit 1
    fi
}

check_system() {
    if [[ ! -r /etc/os-release ]]; then
        err "无法读取系统信息。"
        exit 1
    fi

    # shellcheck disable=SC1091
    source /etc/os-release

    case "${ID:-}" in
        debian)
            case "${VERSION_ID:-}" in
                11|12|13) ;;
                *)
                    err "不支持的 Debian 版本：${VERSION_ID:-unknown}"
                    exit 1
                    ;;
            esac
            ;;
        ubuntu)
            case "${VERSION_ID:-}" in
                20.04|22.04|24.04|26.04) ;;
                *)
                    err "不支持的 Ubuntu 版本：${VERSION_ID:-unknown}"
                    exit 1
                    ;;
            esac
            ;;
        *)
            err "不支持的系统：${ID:-unknown}"
            exit 1
            ;;
    esac

    OS_NAME="${PRETTY_NAME:-$ID}"
}

check_arch() {
    local arch

    arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"

    case "$arch" in
        amd64|arm64|armhf|ppc64el|s390x)
            ARCH="$arch"
            ;;
        x86_64)
            ARCH="amd64"
            ;;
        aarch64)
            ARCH="arm64"
            ;;
        armv7l)
            ARCH="armhf"
            ;;
        ppc64le)
            ARCH="ppc64el"
            ;;
        *)
            err "不支持的 CPU 架构：$arch"
            exit 1
            ;;
    esac
}

check_docker() {
    if ! command -v docker >/dev/null 2>&1; then
        err "没有检测到 Docker。"
        return 1
    fi

    # Docker daemon 无响应时，docker info 可能长时间阻塞；使用 coreutils timeout 限时检查。
    if ! command -v timeout >/dev/null 2>&1; then
        err "未检测到 timeout 命令，无法安全限制 Docker 检查时长。"
        return 1
    fi
    if ! timeout --kill-after=5 15 docker info >/dev/null 2>&1; then
        err "Docker 命令存在，但 Docker 服务不可用或在 15 秒内未响应。"
        warn "请检查 Docker 服务状态及 daemon 日志。"
        return 1
    fi

    return 0
}

# ==================================================
# 系统磁盘信息
# ==================================================

disk_usage() {
    df -P -h / | awk '
    NR==2 {
        printf "根分区：已用 %s / 总计 %s，使用率 %s\n", $3, $2, $5
    }'
}

get_disk_used() {
    df -P -B1 / | awk 'NR==2 {print $3}'
}

get_journal_size() {
    if command -v journalctl >/dev/null 2>&1; then
        journalctl --disk-usage 2>/dev/null || true
    else
        echo "journalctl 不可用"
    fi
}

# 获取路径占用字节数；路径不存在或无法读取时返回 0。
get_path_size_bytes() {
    local path="$1" size
    [[ -e "$path" ]] || { echo 0; return 0; }
    size="$(du -sx -B1 -- "$path" 2>/dev/null | awk 'NR==1 {print $1+0}')"
    echo "${size:-0}"
}

# 从 /proc 读取进程命令行，避免 pgrep/grep 自身匹配到关键字。
process_pattern_running() {
    local pattern="$1" proc pid cmd
    for proc in /proc/[0-9]*/cmdline; do
        [[ -r "$proc" ]] || continue
        pid="${proc#/proc/}"
        pid="${pid%/cmdline}"
        [[ "$pid" == "$$" || "$pid" == "$PPID" ]] && continue
        cmd="$(tr '\0' ' ' < "$proc" 2>/dev/null || true)"
        [[ -n "$cmd" ]] || continue
        if [[ "$cmd" =~ $pattern ]]; then
            return 0
        fi
    done
    return 1
}

is_arinode_manager_running() {
    process_pattern_running '(^|[[:space:]/])(AriNode\.sh|ari-node)([[:space:]]|$)'
}

# 基于父目录文件描述符和设备号/inode 删除目标，避免检查后路径被替换导致误删。
# 依赖 Python 3（由 install-deps 安装）；缺失或任何身份/挂载检查失败时拒绝删除。
safe_remove_tree() {
    local target="$1" identity dev ino
    [[ -d "$target" && ! -L "$target" ]] || return 1
    identity="$(stat -c '%d %i' -- "$target" 2>/dev/null)" || return 1
    read -r dev ino <<< "$identity"
    command -v python3 >/dev/null 2>&1 || { warn "缺少 python3，无法安全删除目录，已保留：$target"; return 1; }
    if python3 - "$target" "$dev" "$ino" 2>/dev/null <<'PYSAFE'
import os, sys, stat
path, expected_dev, expected_ino = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
parent, name = os.path.split(os.path.abspath(path))
if not name or name in ('.', '..'):
    raise SystemExit(2)
if not hasattr(os, 'O_NOFOLLOW'):
    raise SystemExit(2)
flags = os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0) | getattr(os, 'O_CLOEXEC', 0) | os.O_NOFOLLOW

def mount_id(fd):
    try:
        with open(f'/proc/self/fdinfo/{fd}', 'r', encoding='ascii') as info:
            for line in info:
                if line.startswith('mnt_id:'):
                    return int(line.split(':', 1)[1].strip())
    except (OSError, ValueError):
        pass
    raise RuntimeError('cannot verify mount identity')

def child_names(fd):
    with os.scandir(fd) as entries:
        return [entry.name for entry in entries]

pfd = os.open(parent, flags)
try:
    parent_mnt_id = mount_id(pfd)
    st = os.stat(name, dir_fd=pfd, follow_symlinks=False)
    if not stat.S_ISDIR(st.st_mode) or (st.st_dev, st.st_ino) != (expected_dev, expected_ino):
        raise SystemExit(3)

    tfd = os.open(name, flags, dir_fd=pfd)
    try:
        opened = os.fstat(tfd)
        current = os.stat(name, dir_fd=pfd, follow_symlinks=False)
        if (opened.st_dev, opened.st_ino) != (expected_dev, expected_ino) or (current.st_dev, current.st_ino) != (expected_dev, expected_ino):
            raise SystemExit(4)
        root_mnt_id = mount_id(tfd)
        # 目标目录本身若是挂载点（包括同设备 bind mount），绝不触碰其内容。
        if root_mnt_id != parent_mnt_id:
            raise RuntimeError('target is a mount point')

        # 先完整预检整棵目录树。发现挂载边界、特殊文件或身份变化时，
        # 在任何文件被删除之前退出，避免旧实现出现“删了一部分才发现异常”。
        def preflight(fd, root_dev, root_mnt):
            if mount_id(fd) != root_mnt:
                raise RuntimeError('mount boundary encountered')
            for child in child_names(fd):
                cst = os.stat(child, dir_fd=fd, follow_symlinks=False)
                if stat.S_ISDIR(cst.st_mode):
                    if cst.st_dev != root_dev:
                        raise RuntimeError('device boundary encountered')
                    cfd = os.open(child, flags, dir_fd=fd)
                    try:
                        opened_child = os.fstat(cfd)
                        current_child = os.stat(child, dir_fd=fd, follow_symlinks=False)
                        if (opened_child.st_dev, opened_child.st_ino) != (cst.st_dev, cst.st_ino) or (current_child.st_dev, current_child.st_ino) != (cst.st_dev, cst.st_ino):
                            raise RuntimeError('directory identity changed during preflight')
                        if mount_id(cfd) != root_mnt:
                            raise RuntimeError('nested mount point encountered')
                        preflight(cfd, root_dev, root_mnt)
                    finally:
                        os.close(cfd)
                elif not (stat.S_ISREG(cst.st_mode) or stat.S_ISLNK(cst.st_mode)):
                    raise RuntimeError('special file encountered')

        preflight(tfd, expected_dev, root_mnt_id)

        def clear_dir(fd, root_dev, root_mnt):
            if mount_id(fd) != root_mnt:
                raise RuntimeError('mount boundary encountered during deletion')
            for child in child_names(fd):
                cst = os.stat(child, dir_fd=fd, follow_symlinks=False)
                if stat.S_ISDIR(cst.st_mode):
                    if cst.st_dev != root_dev:
                        raise RuntimeError('device boundary encountered during deletion')
                    cfd = os.open(child, flags, dir_fd=fd)
                    try:
                        opened_child = os.fstat(cfd)
                        current_child = os.stat(child, dir_fd=fd, follow_symlinks=False)
                        if (opened_child.st_dev, opened_child.st_ino) != (cst.st_dev, cst.st_ino) or (current_child.st_dev, current_child.st_ino) != (cst.st_dev, cst.st_ino):
                            raise RuntimeError('directory replaced during deletion')
                        if mount_id(cfd) != root_mnt:
                            raise RuntimeError('nested mount point encountered during deletion')
                        clear_dir(cfd, root_dev, root_mnt)
                    finally:
                        os.close(cfd)
                    current_child = os.stat(child, dir_fd=fd, follow_symlinks=False)
                    if (current_child.st_dev, current_child.st_ino) != (cst.st_dev, cst.st_ino):
                        raise RuntimeError('directory replaced before removal')
                    os.rmdir(child, dir_fd=fd)
                else:
                    if not (stat.S_ISREG(cst.st_mode) or stat.S_ISLNK(cst.st_mode)):
                        raise RuntimeError('special file encountered during deletion')
                    current_child = os.stat(child, dir_fd=fd, follow_symlinks=False)
                    if (current_child.st_dev, current_child.st_ino) != (cst.st_dev, cst.st_ino):
                        raise RuntimeError('file replaced before removal')
                    os.unlink(child, dir_fd=fd)

        clear_dir(tfd, expected_dev, root_mnt_id)
    finally:
        os.close(tfd)

    current = os.stat(name, dir_fd=pfd, follow_symlinks=False)
    if (current.st_dev, current.st_ino) != (expected_dev, expected_ino):
        raise SystemExit(5)
    os.rmdir(name, dir_fd=pfd)
finally:
    os.close(pfd)
PYSAFE
    then
        return 0
    else
        warn "目录身份、挂载边界或安全删除检查失败，目标已保留/停止继续删除：$target"
        return 1
    fi
}

# 仅删除仍为空、身份未变化且不是挂载点的目录；不递归清理扫描后新出现的内容。
safe_rmdir_empty() {
    local target="$1" identity dev ino
    [[ -d "$target" && ! -L "$target" ]] || return 1
    identity="$(stat -c '%d %i' -- "$target" 2>/dev/null)" || return 1
    read -r dev ino <<< "$identity"
    command -v python3 >/dev/null 2>&1 || { warn "缺少 python3，无法安全删除空目录，已保留：$target"; return 1; }
    if python3 - "$target" "$dev" "$ino" 2>/dev/null <<'PYEMPTY'
import os, sys, stat
path, expected_dev, expected_ino = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
parent, name = os.path.split(os.path.abspath(path))
if not name or name in ('.', '..') or not hasattr(os, 'O_NOFOLLOW'):
    raise SystemExit(2)
flags = os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0) | getattr(os, 'O_CLOEXEC', 0) | os.O_NOFOLLOW

def mount_id(fd):
    with open(f'/proc/self/fdinfo/{fd}', 'r', encoding='ascii') as info:
        for line in info:
            if line.startswith('mnt_id:'):
                return int(line.split(':', 1)[1].strip())
    raise RuntimeError('cannot verify mount identity')

pfd = os.open(parent, flags)
try:
    parent_mnt = mount_id(pfd)
    current = os.stat(name, dir_fd=pfd, follow_symlinks=False)
    if not stat.S_ISDIR(current.st_mode) or (current.st_dev, current.st_ino) != (expected_dev, expected_ino):
        raise SystemExit(3)
    dfd = os.open(name, flags, dir_fd=pfd)
    try:
        opened = os.fstat(dfd)
        current = os.stat(name, dir_fd=pfd, follow_symlinks=False)
        if (opened.st_dev, opened.st_ino) != (expected_dev, expected_ino) or (current.st_dev, current.st_ino) != (expected_dev, expected_ino):
            raise SystemExit(4)
        if mount_id(dfd) != parent_mnt:
            raise RuntimeError('target is a mount point')
        with os.scandir(dfd) as entries:
            if next(entries, None) is not None:
                raise RuntimeError('directory is no longer empty')
    finally:
        os.close(dfd)
    current = os.stat(name, dir_fd=pfd, follow_symlinks=False)
    if (current.st_dev, current.st_ino) != (expected_dev, expected_ino):
        raise SystemExit(5)
    os.rmdir(name, dir_fd=pfd)
finally:
    os.close(pfd)
PYEMPTY
    then
        return 0
    else
        warn "空目录身份复核失败、目录已非空或挂载边界异常，已保留：$target"
        return 1
    fi
}

# 检查目录树是否存在近期更新：0=近期，1=无近期更新，2=无法完整检查（按近期/未知保留）。
directory_has_recent_entries() {
    local dir="${1:-}" age_minutes="${2:-1440}" result rc
    [[ -n "$dir" && -d "$dir" && ! -L "$dir" ]] || return 2
    if result="$(find "$dir" -xdev -mmin "-${age_minutes}" -print -quit 2>/dev/null)"; then
        [[ -n "$result" ]] && return 0
        return 1
    else
        rc=$?
        warn "无法完整检查目录更新时间（退出码 $rc），为安全起见保留：$dir"
        return 2
    fi
}

# AriNode Release 临时目录清单（NUL 分隔）；供预览与清理共用。
find_arinode_release_dirs() {
    local parent="${1:-/var/tmp}"
    find "$parent" -mindepth 1 -maxdepth 1 -type d -name 'arinode-release.*' -print0 2>/dev/null
}

# 崩溃报告目录清单；只列出 /var/crash 的直接子目录。
find_crash_report_dirs() {
    find /var/crash -xdev -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null
}

# 超过保留期的崩溃报告普通文件清单。
find_old_crash_report_files() {
    local age_minutes="$1"
    find /var/crash -xdev -mindepth 1 -maxdepth 1 -type f \
        \( -name '*.crash' -o -name '*.upload' -o -name '*.uploaded' \) \
        -mmin "+${age_minutes}" -print0 2>/dev/null
}

# 只清理 /var/tmp 下名称精确匹配、超过保留期且内部没有近期更新的目录。
cleanup_arinode_release_temp() {
    local age_minutes=1440 entry recent recent_rc bytes freed=0 count=0 listing=""
    local parent="/var/tmp"

    echo
    info "检查 AriNode Release 临时目录（保留 1 天）..."

    if is_arinode_manager_running; then
        warn "检测到 AriNode 管理脚本/命令正在运行，跳过临时目录清理。"
        return 0
    fi

    [[ -d "$parent" ]] || return 0
    if ! listing="$(mktemp /run/sys-clean-arinode.XXXXXX)"; then
        warn "无法创建 AriNode 临时目录扫描清单；本轮跳过。"
        return 0
    fi
    if ! create_find_listing "$listing" find "$parent" -mindepth 1 -maxdepth 1 -type d -name 'arinode-release.*' -print0; then
        warn "AriNode 临时目录扫描不完整；本轮不删除任何候选目录。"
        rm -f -- "$listing" || true
        return 0
    fi
    while IFS= read -r -d '' entry; do
        [[ -d "$entry" && ! -L "$entry" ]] || continue

        # 目录本身及其内部任一文件在 1 天内有更新，整个目录都保留。
        if directory_has_recent_entries "$entry" "$age_minutes"; then
            info "保留近期有更新的临时目录：$entry"
            continue
        else
            recent_rc=$?
            if (( recent_rc != 1 )); then
                continue
            fi
        fi
        if directory_has_open_files "$entry"; then
            info "目录内存在正在使用或无法确认状态的文件，保留：$entry"
            continue
        fi

        bytes="$(get_path_size_bytes "$entry")"
        if safe_remove_tree "$entry"; then
            count=$((count + 1))
            freed=$((freed + bytes))
            log "已清理：$entry（$(format_size "$bytes")）"
        else
            warn "清理失败：$entry"
        fi
    done <"$listing"
    rm -f -- "$listing" || true

    if (( count > 0 )); then
        log "AriNode 临时目录：清理 ${count} 项，释放 $(format_size "$freed")。"
    else
        info "没有发现符合条件的 AriNode 过期 Release 临时目录。"
    fi
}

# 只读显示目录中的大文件，不执行删除。
show_top_files() {
    local dir="$1" limit="${2:-10}" record bytes path shown=0 listing="" sorted=""
    [[ -d "$dir" ]] || return 0
    [[ "$limit" =~ ^[1-9][0-9]*$ ]] || limit=10
    echo
    info "${dir} 较大的文件（前 ${limit} 个）："

    if ! listing="$(mktemp /run/sys-clean-top-files.XXXXXX)" ||
       ! sorted="$(mktemp /run/sys-clean-top-sorted.XXXXXX)"; then
        warn "无法创建大文件检查清单，跳过该项显示。"
        [[ -z "$listing" ]] || rm -f -- "$listing" || true
        [[ -z "$sorted" ]] || rm -f -- "$sorted" || true
        return 0
    fi
    if ! create_find_listing "$listing" find "$dir" -xdev -type f -printf '%s\t%p\0'; then
        warn "${dir} 文件扫描不完整，无法可靠显示大文件列表。"
        rm -f -- "$listing" "$sorted" || true
        return 0
    fi
    if ! sort -z -t $'\t' -k1,1nr -- "$listing" >"$sorted"; then
        warn "${dir} 大文件清单排序失败。"
        rm -f -- "$listing" "$sorted" || true
        return 0
    fi

    while IFS= read -r -d '' record; do
        [[ "$record" == *$'\t'* ]] || continue
        bytes="${record%%$'\t'*}"
        path="${record#*$'\t'}"
        [[ "$bytes" =~ ^[0-9]+$ ]] || continue
        printf "  %10s  %s\n" "$(format_size "$bytes")" "$path"
        shown=$((shown + 1))
        (( shown >= limit )) && break
    done <"$sorted"
    rm -f -- "$listing" "$sorted" || true
    (( shown > 0 )) || echo "  没有发现文件。"
}

show_disk_summary() {
    echo
    echo "========== 磁盘空间 =========="
    df -hT
    echo
}

# ==================================================
# 系统垃圾清理
# ==================================================

# fuser 不存在时的提示只显示一次，避免大量重复输出。
FUSER_WARNING_SHOWN=0

warn_fuser_fallback() {
    if (( FUSER_WARNING_SHOWN == 0 )); then
        warn "fuser 不可用或检查异常：使用 /proc 辅助检查；无法证明未占用时按未知状态保留目标。"
        FUSER_WARNING_SHOWN=1
    fi
}

# 仅删除身份与预检查一致的普通文件；不跟随符号链接。
safe_unlink_file() {
    local target="$1" identity dev ino
    [[ -f "$target" && ! -L "$target" ]] || return 1
    identity="$(stat -c '%d %i' -- "$target" 2>/dev/null)" || return 1
    read -r dev ino <<< "$identity"
    command -v python3 >/dev/null 2>&1 || { warn "缺少 python3，无法安全删除文件，已保留：$target"; return 1; }
    if python3 - "$target" "$dev" "$ino" 2>/dev/null <<'PYFILE'
import os, sys, stat
path, dev, ino = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
parent, name = os.path.split(os.path.abspath(path))
if not name or name in ('.', '..') or not hasattr(os, 'O_NOFOLLOW'):
    raise SystemExit(2)
flags = os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0) | getattr(os, 'O_CLOEXEC', 0) | os.O_NOFOLLOW
pfd = os.open(parent, flags)
try:
    st = os.stat(name, dir_fd=pfd, follow_symlinks=False)
    if not stat.S_ISREG(st.st_mode) or (st.st_dev, st.st_ino) != (dev, ino):
        raise SystemExit(3)
    now = os.stat(name, dir_fd=pfd, follow_symlinks=False)
    if (now.st_dev, now.st_ino) != (dev, ino):
        raise SystemExit(4)
    os.unlink(name, dir_fd=pfd)
finally:
    os.close(pfd)
PYFILE
    then
        return 0
    else
        warn "文件身份复核或安全删除失败，已保留：$target"
        return 1
    fi
}

# 通过 /proc 文件描述符检查指定文件是否被进程打开。
# 0=正在使用，1=未发现占用，2=无法检查。
proc_fd_file_in_use() {
    local target="$1" fd opened
    [[ -d /proc && -r /proc ]] || return 2

    for fd in /proc/[0-9]*/fd/*; do
        [[ -L "$fd" ]] || continue
        if opened="$(readlink -- "$fd" 2>/dev/null)"; then
            if [[ "$opened" == "$target" || "$opened" == "$target (deleted)" ]]; then
                return 0
            fi
        fi
    done

    # /proc 扫描不是内核锁检查；无 fuser 时不把“未发现”冒充“确定未占用”。
    # 无法从 /proc 得到可证明的空闲结论，因此返回 2（未知），调用方必须保留目标。
    return 2
}

apt_is_busy() {
    local rc

    # 检查真正运行中的 APT / dpkg 软件包管理进程。
    # unattended-upgrade-shutdown --wait-for-signal 是关机等待辅助进程，不是更新进程。
    if process_pattern_running '(^|/)(apt|apt-get|dpkg|unattended-upgrade)([[:space:]]|$)'; then
        return 0
    fi

    # fuser 缺失时降级为进程扫描；提示用户检查能力有所降低。
    # 不因缺少 fuser 而阻断所有 APT 缓存清理。
    if ! command -v fuser >/dev/null 2>&1; then
        warn_fuser_fallback
        # /proc 命令行扫描不能证明内核锁文件无人持有；锁状态无法确认时必须停止。
        return 0
    fi

    if fuser -s \
        /var/lib/dpkg/lock-frontend \
        /var/lib/dpkg/lock \
        /var/lib/apt/lists/lock \
        /var/cache/apt/archives/lock \
        >/dev/null 2>&1; then
        return 0
    else
        rc=$?
    fi
    case "$rc" in
        1) return 1 ;; # 未发现占用
        *)
            warn "fuser 检查 APT 锁时发生错误（退出码 $rc）；为安全起见按忙碌处理。"
            return 0
            ;;
    esac
}

# 检查文件是否被进程打开：0=正在使用，1=未发现占用，2=无法确认。
# 优先使用 fuser；缺失或异常时降级到 /proc 文件描述符扫描。
file_in_use() {
    local rc
    if command -v fuser >/dev/null 2>&1; then
        if fuser -s "$1" >/dev/null 2>&1; then
            return 0
        else
            rc=$?
            case "$rc" in
                1) return 1 ;;
                *)
                    warn_fuser_fallback
                    proc_fd_file_in_use "$1"
                    return $?
                    ;;
            esac
        fi
    fi

    warn_fuser_fallback
    proc_fd_file_in_use "$1"
}

# 目录内只要目录本身或其内部存在正在使用/无法确认状态的文件，就整体保留。
directory_has_open_files() {
    local dir="${1:-}" file rc listing
    if [[ -z "$dir" || ! -d "$dir" || -L "$dir" ]]; then
        warn "目录参数缺失或不是普通目录；为安全起见按占用/未知处理。"
        return 0
    fi

    # 先检查目录本身，覆盖进程将目录作为 cwd 等使用场景。
    if file_in_use "$dir"; then
        return 0
    else
        rc=$?
        if (( rc != 1 )); then
            return 0
        fi
    fi

    # 先完整生成文件清单并检查 find 的退出状态。
    # 进程替换会隐藏 find 的退出码；若 find 中途失败，旧实现可能把不完整清单
    # 当成“没有打开文件”，进而删除仍在使用的目录。无法完整扫描时一律保留。
    if ! listing="$(mktemp /run/sys-clean-files.XXXXXX)"; then
        warn "无法创建目录占用检查清单；为安全起见保留目录：$dir"
        return 0
    fi
    if ! find "$dir" -xdev \( -type f -o -type d \) -print0 >"$listing" 2>/dev/null; then
        rm -f -- "$listing" || true
        warn "无法完整扫描目录中的文件；为安全起见保留目录：$dir"
        return 0
    fi

    while IFS= read -r -d '' file; do
        if file_in_use "$file"; then
            rm -f -- "$listing" || true
            return 0
        else
            rc=$?
            if (( rc != 1 )); then
                rm -f -- "$listing" || true
                return 0
            fi
        fi
    done <"$listing"
    rm -f -- "$listing" || true
    return 1
}

clean_apt() {
    echo
    info "清理 APT 下载缓存（保留软件索引及 APT 二进制缓存）..."

    if apt_is_busy; then
        warn "检测到 APT/dpkg 正在运行或锁状态无法确认，跳过 APT 缓存清理。"
        return 0
    fi

    if DEBIAN_FRONTEND=noninteractive apt-get clean; then
        log "APT 下载缓存清理完成（已清除全部可下载软件包缓存）。"
    else
        warn "APT clean 执行失败。"
    fi
}

clean_apt_autoremove_review() {
    local simulation current_simulation reviewed_removals current_removals
    echo
    info "检查 APT 不再需要的软件依赖（先模拟，不直接删除）..."

    if apt_is_busy; then
        warn "检测到 APT/dpkg 正在运行或锁状态无法确认，跳过 autoremove 检查。"
        return 0
    fi

    if ! simulation="$(apt-get -s autoremove 2>&1)"; then
        warn "无法完成 autoremove 模拟，跳过软件依赖清理。"
        printf '%s\n' "$simulation"
        return 0
    fi

    if ! grep -Eq '^(Remv|Purg) ' <<< "$simulation"; then
        log "没有发现可自动移除的软件依赖。"
        return 0
    fi

    echo "$simulation"
    warn "请检查上方软件包清单。确认后才会真正卸载。"
    if confirm "确认按照以上模拟结果执行 apt autoremove？"; then
        if apt_is_busy; then
            warn "执行前检测到 APT/dpkg 正在运行或锁状态无法确认，取消 autoremove。"
            return 0
        fi
        # 用户确认与实际执行之间可能发生软件包状态变化；重新模拟并比较删除清单。
        if ! current_simulation="$(apt-get -s autoremove 2>&1)"; then
            warn "执行前重新模拟 autoremove 失败，已取消。"
            printf '%s\n' "$current_simulation"
            return 0
        fi
        reviewed_removals="$(grep -E '^(Remv|Purg) ' <<< "$simulation" || true)"
        current_removals="$(grep -E '^(Remv|Purg) ' <<< "$current_simulation" || true)"
        if [[ "$current_removals" != "$reviewed_removals" ]]; then
            warn "确认后 APT 删除计划已发生变化，已取消 autoremove；请重新运行并检查新计划。"
            printf '%s\n' "$current_simulation"
            return 0
        fi
        if DEBIAN_FRONTEND=noninteractive apt-get -y autoremove; then
            log "无用依赖清理完成。"
        else
            warn "无用依赖清理失败，请检查 APT 输出。"
        fi
    else
        info "已跳过 APT 无用依赖清理。"
    fi
}

report_apt_index_policy() {
    echo
    info "APT 软件索引保留策略..."
    log "本版本不删除 /var/lib/apt/lists 中的软件索引，也不触发 apt-get update。"
    info "避免网络或镜像源异常时清空现有索引，影响后续 apt install / apt upgrade。"
}

review_optional_packages() {
    local pkg simulation current_simulation reviewed_removals current_removals
    local candidates=(docker-model-plugin docker-buildx-plugin)

    echo
    echo "========== 可选组件检查 =========="
    echo "以下组件不是 Docker 核心，也不是 Docker Compose。"
    echo "是否保留取决于你是否使用 Docker Model Runner 或本地构建镜像。"
    echo

    for pkg in "${candidates[@]}"; do
        if ! dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null | grep -qx installed; then
            continue
        fi

        case "$pkg" in
            docker-model-plugin) echo "检测到：$pkg（Docker Model Runner 插件）" ;;
            docker-buildx-plugin) echo "检测到：$pkg（Docker Buildx，本地构建镜像可能需要）" ;;
        esac

        if apt_is_busy; then
            warn "检测到 APT/dpkg 正在运行或锁状态无法确认，跳过 $pkg 审核。"
            continue
        fi

        if ! confirm "是否考虑卸载 $pkg？"; then
            info "保留 $pkg。"
            continue
        fi

        if ! simulation="$(apt-get -s purge "$pkg" 2>&1)"; then
            warn "$pkg 卸载模拟失败，跳过。"
            printf '%s\n' "$simulation"
            continue
        fi

        echo "$simulation"
        if grep -Eiq '^(Remv|Purg) (docker-ce|docker-ce-cli|docker.io|containerd|containerd.io|docker-compose-plugin|docker-ce-rootless-extras)(:|[[:space:]]|$)' <<< "$simulation"; then
            err "卸载计划涉及 Docker 核心或 Compose，已自动阻止。"
            continue
        fi

        if confirm "确认仅按上述 APT 计划卸载 $pkg？"; then
            if apt_is_busy; then
                warn "执行前检测到 APT/dpkg 正在运行或锁状态无法确认，取消卸载 $pkg。"
                continue
            fi
            # 再次模拟并核对删除清单，避免按过期预览执行 purge。
            if ! current_simulation="$(apt-get -s purge "$pkg" 2>&1)"; then
                warn "$pkg 执行前重新模拟失败，已取消卸载。"
                printf '%s\n' "$current_simulation"
                continue
            fi
            reviewed_removals="$(grep -E '^(Remv|Purg) ' <<< "$simulation" || true)"
            current_removals="$(grep -E '^(Remv|Purg) ' <<< "$current_simulation" || true)"
            if [[ "$current_removals" != "$reviewed_removals" ]]; then
                warn "$pkg 确认后 APT 删除计划已变化，已取消卸载。"
                printf '%s\n' "$current_simulation"
                continue
            fi
            if DEBIAN_FRONTEND=noninteractive apt-get -y purge "$pkg"; then
                log "$pkg 已卸载。"
            else
                warn "$pkg 卸载失败，请检查 APT 输出。"
            fi
        else
            info "保留 $pkg。"
        fi
    done

    echo
    info "已安装的开发组件（仅列出，不自动卸载）："
    dpkg-query -W -f='${binary:Package}\t${Version}\n' \
        'gcc*' 'g++*' 'make' 'linux-headers*' 2>/dev/null || true
    echo "GCC/G++、内核头文件可能被 DKMS、驱动编译或后续维护任务使用，因此不会自动卸载。"
}

clean_journal() {
    local days="$1"

    echo
    info "清理 systemd 历史日志..."
    echo "按时间保留最近 ${days} 天；优先保证保留期，不使用可能提前删除近期日志的总量上限。"

    if command -v journalctl >/dev/null 2>&1; then
        if journalctl --vacuum-time="${days}d"; then
            log "系统历史日志清理完成。"
        else
            warn "日志清理部分失败。"
        fi
    else
        warn "未检测到 journalctl，跳过。"
    fi
}

clean_temp() {
    echo
    info "按 systemd-tmpfiles 自身配置清理过期临时文件..."
    info "此步骤遵循系统 tmpfiles 规则，与脚本深度清理的 /tmp 排除条件分别执行。"

    if command -v systemd-tmpfiles >/dev/null 2>&1; then
        if systemd-tmpfiles --clean; then
            log "系统临时文件清理完成。"
        else
            warn "部分临时文件清理失败。"
        fi
    else
        warn "systemd-tmpfiles 不存在，跳过。"
    fi
}

# 将 find 结果完整写入临时清单；只有 find 成功退出才允许调用方读取。
# 清单使用 NUL 分隔，支持包含空格、TAB 和换行符的文件名。
create_find_listing() {
    local output_file="$1"
    shift
    : >"$output_file" || return 1
    if "$@" >"$output_file" 2>/dev/null; then
        return 0
    fi
    : >"$output_file" || true
    return 1
}

# 统一输出超过保留期限的历史轮转日志；预览与实际清理共用筛选条件。
find_old_rotated_logs() {
    local age_minutes="$1"
    find /var/log -xdev -type f \
        \( -name '*.log.[0-9]*' -o -name '*.log.old' \
           -o -name 'syslog.[0-9]*' -o -name 'syslog.old' \
           -o -name 'messages.[0-9]*' -o -name 'messages.old' \
           -o -name 'wtmp.[0-9]*' -o -name 'btmp.[0-9]*' \
           -o -name 'faillog.[0-9]*' \) \
        -mmin "+${age_minutes}" -print0 2>/dev/null
}

# 深度清理：只处理明确属于历史轮转日志的文件，不触碰正在写入的活动日志。
# 保留最近 days 天的轮转日志；活动日志（如 auth.log、btmp、syslog）始终保留。
cleanup_rotated_logs() {
    local days="${1:-3}" age_minutes=$((days * 1440))
    local file bytes freed=0 count=0 local_in_use_rc listing

    echo
    info "清理超过 ${days} 天的历史轮转日志..."
    [[ -d /var/log ]] || return 0
    if ! listing="$(mktemp /run/sys-clean-rotated.XXXXXX)"; then
        warn "无法创建历史日志清理清单；本轮不删除日志。"
        return 0
    fi
    if ! create_find_listing "$listing" find_old_rotated_logs "$age_minutes"; then
        warn "历史日志扫描未完整完成；本轮不删除任何轮转日志。"
        rm -f -- "$listing" || true
        return 0
    fi

    while IFS= read -r -d '' file; do
        [[ -f "$file" && ! -L "$file" ]] || continue
        if file_in_use "$file"; then
            info "保留仍被进程使用的轮转日志：$file"
            continue
        else
            local_in_use_rc=$?
            if (( local_in_use_rc != 1 )); then
                warn "无法确认文件占用状态，保留轮转日志：$file"
                continue
            fi
        fi
        bytes="$(stat -c '%s' -- "$file" 2>/dev/null)" || { warn "无法读取文件大小，保留：$file"; continue; }
        if safe_unlink_file "$file"; then
            count=$((count + 1)); freed=$((freed + bytes))
            log "已清理历史日志：$file（$(format_size "$bytes")）"
        else
            warn "历史日志清理失败：$file"
        fi
    done <"$listing"
    rm -f -- "$listing" || true

    if (( count > 0 )); then
        log "历史轮转日志：清理 ${count} 个文件，释放 $(format_size "$freed")。"
    else
        info "没有发现超过保留期限的历史轮转日志。"
    fi
}

# 统一输出 /tmp、/var/tmp 中符合年龄及排除规则的临时普通文件（NUL 分隔）。
# 实际清理与预览共用此函数，避免两套 find 条件逐渐产生偏差。
find_old_temp_files() {
    local dir="$1" age_minutes="${2:-1440}"
    find "$dir" -xdev -mindepth 1 -type f -mmin "+${age_minutes}" \
        -not -path '/tmp/systemd-private-*' \
        -not -path '/tmp/systemd-private-*/*' \
        -not -path '/var/tmp/systemd-private-*' \
        -not -path '/var/tmp/systemd-private-*/*' \
        -not -path '*/.X11-unix/*' \
        -not -path '*/.XIM-unix/*' \
        -not -path '*/.ICE-unix/*' \
        -not -path '*/.font-unix/*' \
        -not -path '*/sess_*' \
        -not -path '*/sess_*/*' \
        -print0 2>/dev/null
}

# 深度清理临时目录：只删除超过 1 天的普通文件和空目录。
# 不递归删除非空目录，避免误删应用仍在使用的临时工作目录。
# 显式排除 systemd-private 私有临时目录、X11/ICE 等运行时隐藏目录，
# 以及常见的会话/缓存目录，避免影响运行中服务和用户登录态。
cleanup_old_temp_files() {
    local age_minutes=1440 dir file bytes freed=0 count=0 local_in_use_rc listing

    echo
    info "检查 /tmp 和 /var/tmp 中超过 1 天的临时文件..."

    for dir in /tmp /var/tmp; do
        [[ -d "$dir" ]] || continue
        if ! listing="$(mktemp /run/sys-clean-temp.XXXXXX)"; then
            warn "无法创建临时文件清理清单；跳过 $dir。"
            continue
        fi
        if ! create_find_listing "$listing" find_old_temp_files "$dir" "$age_minutes"; then
            warn "无法完整扫描 $dir 中的临时文件；本轮不删除该目录下的文件。"
            rm -f -- "$listing" || true
            continue
        fi
        while IFS= read -r -d '' file; do
            [[ -f "$file" && ! -L "$file" ]] || continue
            if file_in_use "$file"; then
                info "保留仍被进程使用的临时文件：$file"
                continue
            else
                local_in_use_rc=$?
                if (( local_in_use_rc != 1 )); then
                    warn "无法确认文件占用状态，保留临时文件：$file"
                    continue
                fi
            fi
            bytes="$(stat -c '%s' -- "$file" 2>/dev/null)" || { warn "无法读取文件大小，保留：$file"; continue; }
            if safe_unlink_file "$file"; then
                count=$((count + 1)); freed=$((freed + bytes))
            else
                warn "临时文件清理失败：$file"
            fi
        done <"$listing"
        rm -f -- "$listing" || true

        local empty_dirs_listing empty_dir
        if ! empty_dirs_listing="$(mktemp /run/sys-clean-empty-dirs.XXXXXX)"; then
            warn "无法创建空目录检查清单；本轮不删除空临时目录。"
            continue
        fi
        if ! find "$dir" -xdev -depth -mindepth 1 -type d -empty -mmin "+${age_minutes}" \
            -not -path '/tmp/systemd-private-*' -not -path '/tmp/systemd-private-*/*' \
            -not -path '/var/tmp/systemd-private-*' -not -path '/var/tmp/systemd-private-*/*' \
            -not -path '*/.X11-unix' -not -path '*/.X11-unix/*' \
            -not -path '*/.XIM-unix' -not -path '*/.XIM-unix/*' \
            -not -path '*/.ICE-unix' -not -path '*/.ICE-unix/*' \
            -not -path '*/.font-unix' -not -path '*/.font-unix/*' \
            -not -path '*/sess_*' -not -path '*/sess_*/*' \
            -print0 >"$empty_dirs_listing" 2>/dev/null; then
            warn "无法完整扫描空临时目录；本轮不删除空目录。"
            rm -f -- "$empty_dirs_listing" || true
            continue
        fi
        while IFS= read -r -d '' empty_dir; do
            [[ -d "$empty_dir" && ! -L "$empty_dir" ]] || continue
            if directory_has_open_files "$empty_dir"; then
                info "保留正在使用或无法确认状态的空目录：$empty_dir"
                continue
            fi
            safe_rmdir_empty "$empty_dir" || warn "空临时目录清理失败或身份发生变化，已保留：$empty_dir"
        done <"$empty_dirs_listing"
        rm -f -- "$empty_dirs_listing" || true
    done

    if (( count > 0 )); then
        log "临时文件：清理 ${count} 个文件，释放 $(format_size "$freed")。"
    else
        info "没有发现超过 1 天且符合安全条件的临时文件。"
    fi
}

# 深度模式清理前只读估算：统计候选历史轮转日志、临时文件及 AriNode 临时目录。
deep_cleanup_preview() {
    local days=3 age_minutes=$((3 * 1440)) total=0 bytes path path_entry preview_rc recent_entry listing

    echo
    echo "========== 深度清理预览（只读估算） =========="

    if [[ -d /var/log ]]; then
        if listing="$(mktemp /run/sys-clean-preview.XXXXXX)" && create_find_listing "$listing" find_old_rotated_logs "$age_minutes"; then
            while IFS= read -r -d '' path; do
                if file_in_use "$path"; then continue; else preview_rc=$?; (( preview_rc == 1 )) || continue; fi
                bytes="$(stat -c '%s' -- "$path" 2>/dev/null || echo 0)"
                total=$((total + bytes))
            done <"$listing"
            rm -f -- "$listing" || true
        else
            warn "历史轮转日志扫描不完整，预览不提供估算值。"
            [[ -z "${listing:-}" ]] || rm -f -- "$listing" || true
        fi
    fi
    printf "超过 3 天的历史轮转日志：约 %s\n" "$(format_size "$total")"

    total=0
    for path in /tmp /var/tmp; do
        [[ -d "$path" ]] || continue
        listing=""
        if ! listing="$(mktemp /run/sys-clean-preview.XXXXXX)" || ! create_find_listing "$listing" find_old_temp_files "$path" 1440; then
            warn "$path 临时文件扫描不完整，预览不提供该目录估算值。"
            [[ -z "$listing" ]] || rm -f -- "$listing" || true
            continue
        fi
        while IFS= read -r -d '' path_entry; do
            if file_in_use "$path_entry"; then continue; else preview_rc=$?; (( preview_rc == 1 )) || continue; fi
            bytes="$(stat -c '%s' -- "$path_entry" 2>/dev/null || echo 0)"
            total=$((total + bytes))
        done <"$listing"
        rm -f -- "$listing" || true
    done
    printf "超过 1 天且未被占用的临时文件：约 %s\n" "$(format_size "$total")"

    total=0
    if is_arinode_manager_running; then
        info "检测到 AriNode 管理脚本/命令正在运行，预览按实际规则跳过 AriNode 临时目录。"
    else
        listing=""
        if ! listing="$(mktemp /run/sys-clean-preview-arinode.XXXXXX)" ||
           ! create_find_listing "$listing" find_arinode_release_dirs /var/tmp; then
            warn "AriNode Release 临时目录扫描不完整，预览不提供该项估算值。"
            [[ -z "$listing" ]] || rm -f -- "$listing" || true
        else
            while IFS= read -r -d '' path; do
                if ! recent_entry="$(find "$path" -mmin -1440 -print -quit 2>/dev/null)"; then
                    warn "无法检查目录更新时间，预览中跳过：$path"
                    continue
                fi
                [[ -z "$recent_entry" ]] || continue
                directory_has_open_files "$path" && continue
                bytes="$(get_path_size_bytes "$path")"
                total=$((total + bytes))
            done <"$listing"
            rm -f -- "$listing" || true
        fi
    fi
    printf "AriNode Release 临时目录候选：约 %s\n" "$(format_size "$total")"

    echo
    printf "APT 下载缓存（可清理）：约 %s\n" "$(format_size "$(get_path_size_bytes /var/cache/apt/archives)")"
    printf "APT 软件索引（保留）：约 %s\n" "$(format_size "$(get_path_size_bytes /var/lib/apt/lists)")"
    printf "APT 二进制缓存（保留）：约 %s\n" "$(format_size "$(( $(get_path_size_bytes /var/cache/apt/pkgcache.bin) + $(get_path_size_bytes /var/cache/apt/srcpkgcache.bin) ))")"
    printf "系统崩溃报告目录（仅清理过期报告文件及旧报告目录）：约 %s\n" "$(format_size "$(get_path_size_bytes /var/crash)")"
    printf "systemd 日志当前占用：\n"
    get_journal_size

    echo
    echo "深度模式还会单独询问是否执行 APT 无用依赖清理、是否卸载 Docker 可选插件。"
    echo "GCC/G++、内核头文件只检查提示，不自动卸载。"
    echo "不会删除当前内核、SSH 配置/密钥、用户数据、业务目录、Docker 容器/镜像/数据卷。"
}

clean_crash() {
    local days="${1:-7}" age_minutes=$((days * 1440))
    local entry recent recent_rc bytes freed=0 count=0 local_in_use_rc listing=""

    echo
    info "清理系统崩溃报告（保留最近 ${days} 天）..."

    if [[ ! -d /var/crash ]]; then
        log "没有发现崩溃报告目录。"
        return 0
    fi

    # 先完整构建文件清单；find 失败时不删除任何崩溃报告文件。
    if ! listing="$(mktemp /run/sys-clean-crash-files.XXXXXX)"; then
        warn "无法创建崩溃报告文件清单；本轮跳过文件清理。"
    elif ! create_find_listing "$listing" find_old_crash_report_files "$age_minutes"; then
        warn "崩溃报告文件扫描不完整；本轮不删除任何报告文件。"
        rm -f -- "$listing" || true
        listing=""
    else
        while IFS= read -r -d '' entry; do
            [[ -f "$entry" && ! -L "$entry" ]] || continue
            if file_in_use "$entry"; then
                info "保留仍被进程使用的崩溃报告：$entry"
                continue
            else
                local_in_use_rc=$?
                if (( local_in_use_rc != 1 )); then
                    warn "无法确认文件占用状态，保留崩溃报告：$entry"
                    continue
                fi
            fi

            bytes="$(stat -c '%s' -- "$entry" 2>/dev/null)" || { warn "无法读取文件大小，保留：$entry"; continue; }
            if safe_unlink_file "$entry"; then
                count=$((count + 1))
                freed=$((freed + bytes))
                log "已清理过期崩溃报告：$entry（$(format_size "$bytes")）"
            else
                warn "崩溃报告清理失败：$entry"
            fi
        done <"$listing"
        rm -f -- "$listing" || true
        listing=""
    fi

    # 先完整构建目录清单；扫描失败时保留所有候选目录。
    if ! listing="$(mktemp /run/sys-clean-crash-dirs.XXXXXX)"; then
        warn "无法创建崩溃报告目录清单；本轮跳过目录清理。"
    elif ! create_find_listing "$listing" find_crash_report_dirs; then
        warn "崩溃报告目录扫描不完整；本轮不删除任何报告目录。"
        rm -f -- "$listing" || true
        listing=""
    else
        while IFS= read -r -d '' entry; do
            [[ -d "$entry" && ! -L "$entry" ]] || continue
            if directory_has_recent_entries "$entry" "$age_minutes"; then
                info "保留近期有更新的崩溃报告目录：$entry"
                continue
            else
                recent_rc=$?
                if (( recent_rc != 1 )); then
                    continue
                fi
            fi
            if directory_has_open_files "$entry"; then
                info "目录内存在正在使用或无法确认状态的文件，保留：$entry"
                continue
            fi

            bytes="$(get_path_size_bytes "$entry")"
            if safe_remove_tree "$entry"; then
                count=$((count + 1))
                freed=$((freed + bytes))
                log "已清理过期崩溃报告目录：$entry（$(format_size "$bytes")）"
            else
                warn "崩溃报告目录清理失败：$entry"
            fi
        done <"$listing"
        rm -f -- "$listing" || true
    fi

    if (( count > 0 )); then
        log "已清理 ${count} 项过期崩溃报告，释放 $(format_size "$freed")。"
    else
        info "没有发现超过 ${days} 天且符合安全条件的崩溃报告。"
    fi
}

system_cleanup_execute() {
    local mode="$1" scheduled="${2:-0}" days="$3"
    local before after

    before="$(get_disk_used)"

    echo
    log "开始执行系统清理..."

    clean_apt
    clean_journal "$days"
    clean_temp
    if [[ "$mode" == "deep" ]]; then
        cleanup_rotated_logs 3
        cleanup_old_temp_files
        cleanup_arinode_release_temp
        clean_crash "$days"
        if [[ "$scheduled" != "1" ]]; then
            clean_apt_autoremove_review
            review_optional_packages
        else
            info "定时深度清理跳过 autoremove 和 Docker 可选插件卸载，避免无人值守卸载软件。"
        fi
        report_apt_index_policy
    else
        clean_crash "$days"
    fi

    after="$(get_disk_used)"

    echo
    echo "========== 清理结果 =========="

    if [[ "$before" =~ ^[0-9]+$ && "$after" =~ ^[0-9]+$ ]]; then
        if (( before > after )); then
            log "本次释放空间：$(format_size "$((before-after))")"
        else
            warn "磁盘占用没有明显减少。"
        fi
    fi

    disk_usage

    echo
    echo "========== 关键服务状态检查（只读） =========="
    local unit_files
    unit_files="$(systemctl list-unit-files 2>/dev/null || true)"

    if grep -q '^ssh\.service' <<< "$unit_files"; then
        echo "SSH 服务：$(systemctl is-active ssh 2>/dev/null || true)"
    elif grep -q '^sshd\.service' <<< "$unit_files"; then
        echo "SSH 服务：$(systemctl is-active sshd 2>/dev/null || true)"
    else
        info "未识别到 SSH 服务单元，跳过。"
    fi

    if grep -q '^docker\.service' <<< "$unit_files"; then
        echo "Docker 服务：$(systemctl is-active docker 2>/dev/null || true)"
    else
        info "未检测到 Docker 服务单元。"
    fi

    if grep -q '^arinode\.service' <<< "$unit_files"; then
        echo "AriNode 服务：$(systemctl is-active arinode 2>/dev/null || true)"
    else
        info "未检测到 arinode.service。"
    fi

    log "系统清理任务完成。"
}

system_cleanup() {
    local mode="$1"
    local scheduled="${2:-0}"
    local days

    if [[ "$mode" == "safe" ]]; then
        days=7

        echo
        echo "========== 安全清理系统垃圾 =========="
        echo
        echo "清理内容："
        echo "  - APT 下载缓存（保留软件索引及二进制缓存）"
        echo "  - 7 天以前的系统历史日志"
        echo "  - systemd-tmpfiles 规则认定过期的系统临时文件"
        echo "  - 仅清理超过 7 天的系统崩溃报告（保留最近 7 天）"
        echo
        echo "保留："
        echo "  - 当前运行内核"
        echo "  - Docker 容器、镜像及数据卷"
        echo "  - 用户文件及业务配置"
        echo "  - Xboard、AriNode 等项目文件"
        echo "  - 不卸载任何软件包，不清理 Docker 数据"
    else
        days=3

        echo
        echo "========== 深度清理系统垃圾 =========="
        echo
        echo "清理内容："
        echo "  - APT 下载缓存（保留软件索引及二进制缓存）"
        if [[ "$scheduled" == "1" ]]; then
            echo "  - 定时模式：不自动卸载软件依赖或 Docker 可选插件"
        else
            echo "  - 检查不再需要的软件依赖，模拟并确认后才卸载"
            echo "  - 可选 Docker 插件逐项审核，保护 Docker 核心和 Compose"
        fi
        echo "  - 清理 3 天以前的 systemd 历史日志，按时间保留最近 3 天（不以容量上限提前删除近期日志）"
        echo "  - 清理超过 3 天的历史轮转日志（不删除活动日志）"
        echo "  - 清理 /tmp、/var/tmp 中超过 1 天的普通临时文件及空目录"
        echo "  - 清理超过 1 天的 AriNode Release 临时目录"
        echo "  - 清理超过 3 天的系统崩溃报告"
        echo
        echo "明确保留："
        echo "  - 当前运行内核、系统核心文件及必要软件"
        echo "  - 活动日志、SSH 密钥、用户账户及系统网络配置"
        echo "  - AriNode、Xboard 等业务配置、证书和项目文件"
        echo "  - 所有 Docker 容器、镜像、数据卷及业务目录"
        echo "  - Docker Compose、Docker 核心、containerd"
        echo "  - GCC/G++、内核头文件不自动卸载"
        echo
        echo "说明：目标是清除系统冗余、接近干净系统状态，不是真正重装系统。"
        echo "不会清空 /usr、/etc、/var/lib，也不会删除业务程序和持久化数据。"
    fi

    echo
    if apt_is_busy; then
        warn "检测到 APT/dpkg 正在运行或锁状态无法确认。"
        warn "APT 缓存、autoremove 和 Docker 可选插件卸载会在执行前再次检查锁状态；其他清理项目仍可按各自的安全检查继续。"
    fi

    if [[ "$scheduled" == "1" ]]; then
        info "当前为 systemd 定时任务，按已保存的计划自动执行，不等待交互确认。"
    elif [[ "$mode" == "deep" ]]; then
        deep_cleanup_preview
        echo
        if ! confirm "确认执行以上深度清理？"; then
            warn "已取消。"
            return 0
        fi
    else
        if ! confirm "确认开始安全清理？"; then
            warn "已取消。"
            return 0
        fi
    fi

    run_with_cleanup_lock system_cleanup_execute "$mode" "$scheduled" "$days"
}

# ==================================================
# Docker 基础显示
# ==================================================

docker_header() {
    echo
    echo "========== Docker 垃圾清理 =========="
    docker version --format 'Docker 版本：{{.Server.Version}}' 2>/dev/null || true
    echo
}

docker_stopped_container_list() {
    local status output failed=0
    printf 'CONTAINER ID\tNAME\tIMAGE\tSTATUS\n'
    # container prune 会清理停止状态容器；逐类列出，避免只展示 exited。
    for status in created exited dead; do
        if output="$(docker ps -a --filter "status=${status}" \
            --format '{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}' 2>/dev/null)"; then
            [[ -z "$output" ]] || printf '%s\n' "$output"
        else
            warn "无法读取 Docker ${status} 状态容器列表。"
            failed=1
        fi
    done
    return "$failed"
}

docker_container_list() {
    echo
    info "将由 docker container prune 处理的停止状态容器（created / exited / dead）："
    docker_stopped_container_list
}

docker_dangling_images() {
    echo
    info "悬空镜像："
    if ! docker image ls --filter dangling=true \
        --format 'table {{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}' \
        2>/dev/null; then
        warn "无法读取悬空镜像列表。"
        return 1
    fi
}

docker_all_images() {
    echo
    info "当前全部镜像："
    if ! docker image ls \
        --format 'table {{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}' \
        2>/dev/null; then
        warn "无法读取 Docker 镜像列表。"
        return 1
    fi
}

docker_network_list() {
    echo
    info "未使用网络（Docker 报告的 dangling 网络）："
    if ! docker network ls --filter dangling=true \
        --format 'table {{.ID}}\t{{.Name}}\t{{.Driver}}' \
        2>/dev/null; then
        warn "无法读取未使用网络列表。"
        return 1
    fi
}

# ==================================================
# Docker 单项清理
# ==================================================

docker_clean_stopped_locked() {
    if ! docker_container_list; then
        warn "无法完整预览停止状态容器，取消删除。"
        return 1
    fi

    echo
    warn "删除停止状态容器会同时删除容器自身未挂载的数据。"

    if ! confirm "确认删除以上停止状态容器？"; then
        warn "已取消。"
        return 0
    fi

    if docker container prune -f; then
        log "停止状态容器清理完成。"
    else
        warn "停止状态容器清理失败。"
        return 1
    fi
}

docker_clean_stopped() {
    run_with_cleanup_lock docker_clean_stopped_locked
}

docker_clean_dangling_images_locked() {
    if ! docker_dangling_images; then
        warn "无法完整预览悬空镜像，取消清理。"
        return 1
    fi

    if ! confirm "确认清理悬空镜像？"; then
        warn "已取消。"
        return 0
    fi

    if docker image prune -f; then
        log "悬空镜像清理完成。"
    else
        warn "悬空镜像清理失败。"
        return 1
    fi
}

docker_clean_dangling_images() {
    run_with_cleanup_lock docker_clean_dangling_images_locked
}

docker_clean_unused_images_locked() {
    if ! docker_all_images; then
        warn "无法完整预览 Docker 镜像，取消清理。"
        return 1
    fi

    echo
    warn "将删除所有没有任何容器引用的镜像，包括带标签的镜像。"
    warn "以后创建容器时，可能需要重新下载这些镜像。"

    if ! confirm "确认清理未使用镜像？"; then
        warn "已取消。"
        return 0
    fi

    if docker image prune -a -f; then
        log "未使用镜像清理完成。"
    else
        warn "未使用镜像清理失败。"
        return 1
    fi
}

docker_clean_unused_images() {
    run_with_cleanup_lock docker_clean_unused_images_locked
}

docker_clean_build_cache_locked() {
    echo
    info "当前选定 Builder 的 Docker 构建缓存："
    if ! docker builder du 2>/dev/null; then
        warn "无法读取当前 Builder 的构建缓存，取消清理。"
        return 1
    fi

    warn "本操作仅针对当前选定的 Builder，不会遍历其他本地/远程 Buildx Builder。"
    if ! confirm "确认清理当前 Builder 的全部未使用构建缓存？"; then
        warn "已取消。"
        return 0
    fi

    if docker builder prune -a -f; then
        log "当前 Builder 的构建缓存清理完成。"
    else
        warn "当前 Builder 的构建缓存清理失败。"
        return 1
    fi
}

docker_clean_build_cache() {
    run_with_cleanup_lock docker_clean_build_cache_locked
}

docker_clean_network_locked() {
    if ! docker_network_list; then
        warn "无法完整预览未使用网络，取消清理。"
        return 1
    fi

    echo
    warn "仅删除没有容器连接的网络。"

    if ! confirm "确认清理未使用网络？"; then
        warn "已取消。"
        return 0
    fi

    if docker network prune -f; then
        log "未使用网络清理完成。"
    else
        warn "未使用网络清理失败。"
        return 1
    fi
}

docker_clean_network() {
    run_with_cleanup_lock docker_clean_network_locked
}

# ==================================================
# Docker 未使用数据卷检查
# ==================================================

docker_check_volumes() {
    local volumes volume mountpoint size found=0

    echo
    echo "========== 未使用 Docker 数据卷检查 =========="

    if ! volumes="$(docker volume ls -qf dangling=true 2>/dev/null)"; then
        warn "无法读取 Docker 数据卷列表；本次不作出‘没有未使用数据卷’的判断。"
        return 1
    fi

    if [[ -z "$volumes" ]]; then
        log "没有发现未使用的数据卷。"
        return
    fi

    echo
    warn "以下数据卷当前没有容器引用："
    echo

    while IFS= read -r volume; do
        [[ -z "$volume" ]] && continue

        mountpoint="$(docker volume inspect -f '{{.Mountpoint}}' "$volume" 2>/dev/null || true)"
        size="未知"

        if [[ -n "$mountpoint" && -d "$mountpoint" ]]; then
            size="$(du -sh "$mountpoint" 2>/dev/null | awk '{print $1}' || echo "未知")"
        fi

        printf "卷名称：%s\n" "$volume"
        printf "占用空间：%s\n" "$size"
        printf "存储路径：%s\n" "${mountpoint:-未知}"
        echo "----------------------------------------------"

        found=1
    done <<< "$volumes"

    if (( found == 1 )); then
        echo
        warn "以上数据卷只进行了检查，没有删除任何数据。"
        warn "未被引用不代表没有价值，可能保存着数据库或历史业务数据。"
    fi
}

# ==================================================
# Docker 综合清理预览
# ==================================================

docker_comprehensive_preview() {
    local image_id image_tag container_id container_state container_id_output image_list_output dangling_output inspect_incomplete=0 preview_failed=0
    local -a all_container_ids=()
    local -A used_ids=()

    echo
    echo "========== Docker 综合清理预览 =========="

    echo
    info "1. 待删除的停止状态容器（created / exited / dead）："
    if ! docker_stopped_container_list; then
        warn "无法完整读取停止状态容器列表。"
        preview_failed=1
    fi

    echo
    info "2. 待清理的悬空镜像："
    if dangling_output="$(docker image ls -f dangling=true --format 'table {{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}' 2>/dev/null)"; then
        printf '%s\n' "$dangling_output"
    else
        warn "无法读取悬空镜像列表。"
        preview_failed=1
    fi

    echo
    info "3. 待清理的未使用镜像："

    # 综合清理会先删除 created/exited/dead 容器。
    # 预览时检查全部容器，仅把清理后仍会保留的容器所引用镜像列为已使用。
    if container_id_output="$(docker ps -aq 2>/dev/null)"; then
        if [[ -n "$container_id_output" ]]; then
            mapfile -t all_container_ids <<< "$container_id_output"
        fi
    else
        inspect_incomplete=1
    fi

    for container_id in "${all_container_ids[@]}"; do
        [[ -n "$container_id" ]] || continue
        container_state="$(docker inspect --format '{{.State.Status}}' "$container_id" 2>/dev/null || true)"
        if [[ -z "$container_state" ]]; then
            inspect_incomplete=1
            continue
        fi
        case "$container_state" in
            created|exited|dead) continue ;;
        esac
        image_id="$(docker inspect --format '{{.Image}}' "$container_id" 2>/dev/null || true)"
        if [[ -n "$image_id" ]]; then
            used_ids["${image_id#sha256:}"]=1
        else
            inspect_incomplete=1
        fi
    done

    local unused_found=0
    if (( inspect_incomplete == 1 )); then
        warn "无法完整检查所有容器的镜像引用；为避免误报，跳过未使用镜像清单。实际清理仍由 Docker 自身判断。"
        preview_failed=1
    elif ! image_list_output="$(docker image ls --no-trunc --format '{{.ID}}{{"\t"}}{{.Repository}}:{{.Tag}}' 2>/dev/null)"; then
        warn "无法读取 Docker 镜像列表，跳过未使用镜像预览。"
        preview_failed=1
    else
        while IFS=$'\t' read -r image_id image_tag; do
            [[ -z "$image_id" ]] && continue
            image_id="${image_id#sha256:}"

            if [[ -z "${used_ids[$image_id]+x}" ]]; then
                printf "镜像：%-45s 标签：%s\n" "$image_id" "$image_tag"
                unused_found=1
            fi
        done <<< "$image_list_output"

        if (( unused_found == 0 )); then
            echo "没有发现未使用镜像。"
        fi
    fi

    echo
    info "4. 当前选定 Builder 的构建缓存："
    if ! docker builder du 2>/dev/null; then
        warn "无法读取当前 Builder 的构建缓存。"
        preview_failed=1
    fi

    echo
    info "5. 未使用网络："
    if ! docker network ls --filter dangling=true \
        --format 'table {{.ID}}\t{{.Name}}\t{{.Driver}}'; then
        warn "无法读取未使用网络列表。"
        preview_failed=1
    fi

    echo
    info "6. 数据卷："
    echo "所有数据卷均保留，不执行删除。"
    return "$preview_failed"
}

# ==================================================
# Docker 综合清理
# ==================================================

docker_comprehensive_cleanup_execute() {
    local failed=0 container_prune_ok=1

    echo
    log "开始 Docker 综合清理..."

    echo
    info "步骤 1/5：清理停止状态容器"
    if docker container prune -f; then
        log "停止状态容器清理完成。"
    else
        warn "停止状态容器清理失败。"
        failed=1
        container_prune_ok=0
    fi

    echo
    info "步骤 2/5：清理悬空镜像"
    if docker image prune -f; then
        log "悬空镜像清理完成。"
    else
        warn "悬空镜像清理失败。"
        failed=1
    fi

    echo
    info "步骤 3/5：清理未使用镜像"
    if (( container_prune_ok == 1 )); then
        if docker image prune -a -f; then
            log "未使用镜像清理完成。"
        else
            warn "未使用镜像清理失败。"
            failed=1
        fi
    else
        warn "由于停止容器清理失败，跳过未使用镜像清理，避免实际结果偏离预览。"
        failed=1
    fi

    echo
    info "步骤 4/5：清理当前选定 Builder 的构建缓存"
    if docker builder prune -a -f; then
        log "当前 Builder 的构建缓存清理完成。"
    else
        warn "当前 Builder 的构建缓存清理失败。"
        failed=1
    fi

    echo
    info "步骤 5/5：清理未使用网络"
    if docker network prune -f; then
        log "未使用网络清理完成。"
    else
        warn "未使用网络清理失败。"
        failed=1
    fi

    echo
    info "清理后的 Docker 空间情况："
    docker system df || failed=1

    if (( failed == 0 )); then
        log "Docker 综合清理全部步骤完成。"
        return 0
    fi
    warn "Docker 综合清理有步骤失败或被跳过，请检查上方日志。"
    return 1
}

docker_comprehensive_cleanup_locked() {
    echo
    echo "=================================================="
    echo "           Docker 综合清理（深度模式）"
    echo "=================================================="

    if ! docker_comprehensive_preview; then
        warn "Docker 清理预览不完整，为避免删除未充分展示的对象，已取消综合清理。"
        return 1
    fi

    echo
    warn "本次综合清理将执行以下操作："
    echo "  1. 删除停止状态容器（created / exited / dead）"
    echo "  2. 清理悬空镜像"
    echo "  3. 删除所有没有容器引用的镜像"
    echo "  4. 清理当前选定 Builder 的全部未使用构建缓存"
    echo "  5. 删除未使用网络"

    echo
    echo "以下内容绝不会删除："
    echo "  - 正在运行的容器"
    echo "  - 清理后仍被容器引用的镜像"
    echo "  - 所有 Docker 数据卷"
    echo "  - 宿主机业务目录和项目文件"

    echo
    warn "注意：未使用镜像删除后，未来可能需要重新下载。"
    warn "停止容器内部未挂载的数据也会随容器删除。"
    warn "构建缓存清理仅针对当前选定 Builder。"

    echo
    if ! confirm "确认执行 Docker 综合深度清理？"; then
        warn "已取消。"
        return 0
    fi

    docker_comprehensive_cleanup_execute
}

docker_comprehensive_cleanup() {
    run_with_cleanup_lock docker_comprehensive_cleanup_locked
}

# ==================================================
# 定时 Docker 清理（保留容器及数据卷）
# ==================================================

docker_scheduled_cleanup_execute() {
    local failed=0
    docker image prune -f || { warn "悬空镜像清理失败。"; failed=1; }
    docker builder prune -a -f || { warn "当前 Builder 的构建缓存清理失败。"; failed=1; }
    docker network prune -f || { warn "未使用网络清理失败。"; failed=1; }

    echo
    info "定时 Docker 清理后的空间情况："
    docker system df || failed=1
    if (( failed == 0 )); then
        log "定时 Docker 清理完成（保留全部容器、带标签未使用镜像及数据卷）。"
        return 0
    fi
    warn "定时 Docker 清理有步骤失败。"
    return 1
}

docker_scheduled_cleanup() {
    echo
    echo "========== 定时 Docker 清理（保留容器及数据卷） =========="
    echo "执行：悬空镜像、当前选定 Builder 的全部未使用构建缓存、未使用网络"
    echo "保留：所有容器（包括停止容器）、带标签的未使用镜像、全部数据卷"
    echo

    if ! check_docker; then
        warn "Docker 不可用，本次定时 Docker 清理未执行。"
        return 1
    fi

    run_with_cleanup_lock docker_scheduled_cleanup_execute
}

# ==================================================
# Docker 清理子菜单
# ==================================================

docker_menu() {
    while true; do
        clear 2>/dev/null || true

        echo -e "${CYAN}"
        echo "=================================================="
        echo "                 Docker 垃圾清理"
        echo "=================================================="
        echo -e "${NC}"

        echo "1. 清理已停止的容器"
        echo "   删除已经停止的容器，不影响运行中的容器。"
        echo
        echo "2. 清理悬空镜像"
        echo "   删除没有标签且没有容器使用的镜像。"
        echo
        echo "3. 清理未使用镜像"
        echo "   删除所有没有容器引用的镜像，包括带标签的镜像。"
        echo
        echo "4. 清理构建缓存"
        echo "   删除 Docker 构建过程中产生的未使用缓存。"
        echo
        echo "5. 清理未使用网络"
        echo "   删除没有任何容器连接的 Docker 网络。"
        echo
        echo "6. 检查未使用的数据卷"
        echo "   显示未被容器引用的数据卷及占用空间，只检查不删除。"
        echo
        echo "7. Docker 综合清理（深度模式）"
        echo "   综合执行 1、2、3、4、5，保留所有数据卷。"
        echo
        echo "0. 返回主菜单"
        echo
        echo "--------------------------------------------------"

        if ! read -r -p "请选择操作 [0-7]: " choice; then
            echo
            return
        fi

        case "$choice" in
            1)
                if check_docker; then docker_clean_stopped || true; fi
                pause
                ;;
            2)
                if check_docker; then docker_clean_dangling_images || true; fi
                pause
                ;;
            3)
                if check_docker; then docker_clean_unused_images || true; fi
                pause
                ;;
            4)
                if check_docker; then docker_clean_build_cache || true; fi
                pause
                ;;
            5)
                if check_docker; then docker_clean_network || true; fi
                pause
                ;;
            6)
                if check_docker; then docker_check_volumes; fi
                pause
                ;;
            7)
                if check_docker; then docker_comprehensive_cleanup || true; fi
                pause
                ;;
            0)
                return
                ;;
            *)
                warn "无效选项。"
                sleep 1
                ;;
        esac
    done
}

# ==================================================
# Docker 占用空间分析
# ==================================================

docker_space_analysis() {
    if ! check_docker; then
        return
    fi

    echo
    echo "=================================================="
    echo "              Docker 占用空间分析"
    echo "=================================================="

    echo
    info "Docker 总体空间占用："
    docker system df

    echo
    info "Docker 详细空间占用："
    docker system df -v

    echo
    info "容器占用情况："
    docker ps -a --size \
        --format 'table {{.Names}}\t{{.Status}}\t{{.Size}}'

    echo
    info "镜像占用情况："
    docker image ls \
        --format 'table {{.Repository}}\t{{.Tag}}\t{{.Size}}'

    echo
    info "数据卷列表："
    docker volume ls

    echo
    info "构建缓存占用："
    docker builder du 2>/dev/null || true

    echo
    log "Docker 空间分析完成。"
    warn "本功能只读取信息，不执行删除操作。"
}

# ==================================================
# 系统信息
# ==================================================

show_system_info() {
    clear 2>/dev/null || true

    echo
    echo "=================================================="
    echo "                系统及磁盘信息"
    echo "=================================================="

    echo
    echo "系统版本：$OS_NAME"
    echo "系统架构：$ARCH"
    echo "内核版本：$(uname -r)"
    echo "主机名称：$(hostname)"
    echo "运行时间：$(uptime -p 2>/dev/null || uptime)"

    echo
    echo "========== CPU 信息 =========="
    if command -v nproc >/dev/null 2>&1; then
        echo "CPU 核心数：$(nproc)"
    fi
    if command -v lscpu >/dev/null 2>&1; then
        lscpu | grep -E 'Model name|Architecture|CPU\(s\)|型号名称' | head -8 || true
    fi

    echo
    echo "========== 内存信息 =========="
    free -h

    echo
    echo "========== 磁盘分区 =========="
    df -hT

    echo
    echo "========== APT 缓存 =========="
    du -sh /var/cache/apt/archives 2>/dev/null || true

    echo
    echo "========== 临时目录 =========="
    du -sh /tmp /var/tmp 2>/dev/null || true

    echo
    echo "========== AriNode Release 临时目录 =========="
    du -sh /var/tmp/arinode-release.* 2>/dev/null || true

    echo
    echo "========== 根目录一级目录占用（只读） =========="
    info "正在统计根目录一级目录占用，大型磁盘可能需要一些时间..."
    du -xhd1 / 2>/dev/null | sort -h || true

    show_top_files /var/tmp 10
    show_top_files /var/log 10

    echo
    echo "========== 系统日志 =========="
    printf "systemd 日志当前占用：\n"
    get_journal_size

    echo
    echo "========== Docker 状态 =========="
    if command -v docker >/dev/null 2>&1; then
        if docker info >/dev/null 2>&1; then
            docker version --format 'Docker 版本：{{.Server.Version}}' 2>/dev/null || true
            docker system df
        else
            warn "Docker 已安装，但服务未正常运行。"
        fi
    else
        echo "未安装 Docker。"
    fi

    echo
    echo "=================================================="
}

# ==================================================
# 定时清理管理（systemd timer）
# ==================================================

SCHEDULE_UNIT_PREFIX="sys-clean-sched"
SCHEDULE_LOG_DIR="/var/log/sys-clean"

ensure_schedule_log_dir() {
    local owner
    if [[ -L "$SCHEDULE_LOG_DIR" ]]; then
        err "定时任务日志目录是符号链接，为避免写入或删除目录外文件，已停止：$SCHEDULE_LOG_DIR"
        return 1
    fi
    if [[ -e "$SCHEDULE_LOG_DIR" && ! -d "$SCHEDULE_LOG_DIR" ]]; then
        err "定时任务日志路径存在但不是普通目录：$SCHEDULE_LOG_DIR"
        return 1
    fi
    if ! mkdir -p -- "$SCHEDULE_LOG_DIR"; then
        err "无法创建定时任务日志目录：$SCHEDULE_LOG_DIR"
        return 1
    fi
    if [[ -L "$SCHEDULE_LOG_DIR" || ! -d "$SCHEDULE_LOG_DIR" ]]; then
        err "定时任务日志目录状态异常：$SCHEDULE_LOG_DIR"
        return 1
    fi
    owner="$(stat -c '%u' -- "$SCHEDULE_LOG_DIR" 2>/dev/null)" || {
        err "无法确认定时任务日志目录所有者：$SCHEDULE_LOG_DIR"
        return 1
    }
    if [[ "$owner" != "0" ]]; then
        err "定时任务日志目录必须由 root 所有，当前 UID=${owner}：$SCHEDULE_LOG_DIR"
        return 1
    fi
    if ! chmod 0750 -- "$SCHEDULE_LOG_DIR"; then
        err "无法设置定时任务日志目录权限：$SCHEDULE_LOG_DIR"
        return 1
    fi
}

validate_schedule_log_file() {
    local file="$1"
    if [[ -L "$file" || ( -e "$file" && ! -f "$file" ) ]]; then
        err "定时任务日志路径不是普通文件或是符号链接，拒绝访问：$file"
        return 1
    fi
}

schedule_script_path() {
    readlink -f -- "$0"
}

schedule_unit_exists() {
    local id="$1"
    local timer_file="/etc/systemd/system/${SCHEDULE_UNIT_PREFIX}-${id}.timer"
    local service_file="/etc/systemd/system/${SCHEDULE_UNIT_PREFIX}-${id}.service"
    [[ -e "$timer_file" || -L "$timer_file" || -e "$service_file" || -L "$service_file" ]]
}

schedule_profile_label() {
    case "$1" in
        safe) echo "安全清理" ;;
        deep) echo "深度清理（定时模式，不卸载软件）" ;;
        docker) echo "Docker 定时清理（当前 Builder 的未使用构建缓存）" ;;
        safe-docker) echo "安全清理 + Docker 定时清理（当前 Builder 的未使用构建缓存）" ;;
        deep-docker) echo "深度清理 + Docker 定时清理（当前 Builder 的未使用构建缓存）" ;;
        *) echo "未知任务类型" ;;
    esac
}

schedule_create_unit() {
    local id="$1" schedule_mode="$2" schedule_value="$3" profile="$4" persistent="$5"
    local script_path unit timer_file service_file timer_schedule bash_bin
    script_path="$(schedule_script_path)"
    bash_bin="$(command -v bash 2>/dev/null || true)"
    unit="${SCHEDULE_UNIT_PREFIX}-${id}"
    timer_file="/etc/systemd/system/${unit}.timer"
    service_file="/etc/systemd/system/${unit}.service"

    if [[ "$schedule_mode" == "interval" ]]; then
        timer_schedule="OnActiveSec=${schedule_value}\nOnUnitActiveSec=${schedule_value}"
    else
        timer_schedule="OnCalendar=${schedule_value}"
    fi

    if [[ ! "$script_path" =~ ^[a-zA-Z0-9/._+-]+$ ]]; then
        err "脚本路径包含不安全字符，无法安全写入 systemd 单元：$script_path"
        return 1
    fi
    if [[ -z "$bash_bin" ]] || ! command -v flock >/dev/null 2>&1; then
        err "未找到 bash 或 flock，无法创建定时任务。"
        return 1
    fi
    # 同时检查悬空符号链接；-e 对 dangling symlink 返回 false，不能单独使用。
    if [[ -e "$timer_file" || -L "$timer_file" || -e "$service_file" || -L "$service_file" ]]; then
        err "任务编号冲突，请重新创建。"
        return 1
    fi

    if [[ "$schedule_mode" == "interval" ]]; then
        if ! systemd-analyze timespan "$schedule_value" >/dev/null 2>&1; then
            err "systemd 无法识别该间隔，任务未创建。"
            return 1
        fi
    elif ! systemd-analyze calendar "$schedule_value" >/dev/null 2>&1; then
        err "systemd 无法识别该时间表达式，任务未创建。"
        return 1
    fi

    ensure_schedule_log_dir || return 1

    if ! cat > "$service_file" <<EOF
[Unit]
Description=Linux VPS 系统清理定时任务 ${id}
After=local-fs.target

[Service]
Type=oneshot
Environment=SYSCLEAN_TASK_ID=${id}
ExecStart=${bash_bin} ${script_path} --scheduled ${profile}
StandardOutput=null
StandardError=append:${SCHEDULE_LOG_DIR}/${id}.detail.log
EOF
    then
        rm -f -- "$service_file" "$timer_file"
        err "写入定时任务 service 单元失败，已清理不完整文件。"
        return 1
    fi

    if ! cat > "$timer_file" <<EOF
[Unit]
Description=Linux VPS 系统清理计划 ${id}

[Timer]
$(printf '%b\n' "$timer_schedule")
Persistent=${persistent}
AccuracySec=1s
RandomizedDelaySec=0
Unit=${unit}.service

[Install]
WantedBy=timers.target
EOF
    then
        rm -f -- "$service_file" "$timer_file"
        err "写入定时任务 timer 单元失败，已清理不完整文件。"
        return 1
    fi

    if ! chmod 0644 "$service_file" "$timer_file"; then
        rm -f -- "$service_file" "$timer_file"
        err "设置定时任务单元权限失败，已清理不完整文件。"
        return 1
    fi

    if ! systemctl daemon-reload; then
        rm -f -- "$timer_file" "$service_file"
        systemctl daemon-reload >/dev/null 2>&1 || true
        err "systemd 重新加载失败，已撤销本次定时任务文件。"
        return 1
    fi
    if systemctl enable --now "${unit}.timer"; then
        log "定时任务创建成功：${id}"
        if [[ "$schedule_mode" == "interval" ]]; then
            echo "执行计划：每隔 ${schedule_value} 执行一次"
        else
            echo "执行计划：$schedule_value"
        fi
        echo "清理类型：$(schedule_profile_label "$profile")"
        echo "日志文件：${SCHEDULE_LOG_DIR}/${id}.log"
        return 0
    fi

    systemctl disable --now "${unit}.timer" >/dev/null 2>&1 || true
    rm -f -- "$timer_file" "$service_file"
    systemctl daemon-reload >/dev/null 2>&1 || warn "回滚后 systemd daemon-reload 仍失败，请手动执行 systemctl daemon-reload。"
    err "定时器启动失败，已撤销本次创建。"
    return 1
}

schedule_choose_profile() {
    local choice
    echo
    echo "请选择定时清理类型："
    echo "1. 单独安全清理"
    echo "2. 单独深度清理"
    echo "3. 单独 Docker 定时清理（当前 Builder 的未使用构建缓存）"
    echo "4. 安全清理 + Docker 定时清理（当前 Builder 的未使用构建缓存）"
    echo "5. 深度清理 + Docker 定时清理（当前 Builder 的未使用构建缓存）"
    echo "0. 返回定时清理管理"
    echo
    if ! read -r -p "请选择 [0-5]: " choice; then return 1; fi
    case "$choice" in
        0) return 1 ;;
        1) SCHEDULE_PROFILE="safe" ;;
        2) SCHEDULE_PROFILE="deep" ;;
        3) SCHEDULE_PROFILE="docker" ;;
        4) SCHEDULE_PROFILE="safe-docker" ;;
        5) SCHEDULE_PROFILE="deep-docker" ;;
        *) warn "无效选项。"; return 1 ;;
    esac
}

schedule_create() {
    local kind value calendar="" persistent="true" id now target_epoch
    local schedule_mode="calendar" interval_seconds interval_number interval_unit
    if ! command -v systemd-analyze >/dev/null 2>&1 || ! command -v systemctl >/dev/null 2>&1; then
        err "当前系统未检测到 systemd，无法创建定时任务。"
        return 1
    fi
    if ! command -v flock >/dev/null 2>&1; then
        err "未检测到 flock（util-linux），无法防止多个定时任务同时执行。"
        return 1
    fi
    schedule_choose_profile || return 0
    echo
    echo "选择定时方式："
    echo "1. 指定年月日时分（仅执行一次）"
    echo "2. 每天固定时间"
    echo "3. 每周固定时间"
    echo "4. 每月固定时间"
    echo "5. 间隔时间执行"
    echo "0. 返回定时清理管理"
    echo
    if ! read -r -p "请选择 [0-5]: " kind; then return 0; fi
    [[ "$kind" == "0" ]] && return 0

    case "$kind" in
        1)
            echo "请输入未来的日期和时间，格式：YYYY-MM-DD HH:MM（24 小时制；输入 0 返回）"
            if ! read -r -p "执行时间： " value; then return 0; fi
            [[ "$value" == "0" ]] && return 0
            if [[ ! "$value" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]][0-9]{2}:[0-9]{2}$ ]]; then
                warn "日期格式不正确。"
                return 0
            fi
            if ! target_epoch="$(date -d "$value" +%s 2>/dev/null)"; then
                warn "无法识别该日期，请检查年月日时分。"
                return 0
            fi
            if [[ "$(date -d "@$target_epoch" '+%Y-%m-%d %H:%M' 2>/dev/null)" != "$value" ]]; then
                warn "日期或时间无效，请检查年月日时分。"
                return 0
            fi
            now="$(date +%s)"
            if (( target_epoch <= now )); then
                warn "指定时间必须晚于当前系统时间。"
                return 0
            fi
            calendar="${value}:00"
            ;;
        2)
            echo "请输入 24 小时制时间，例如 04:30、15:30（输入 0 返回）"
            if ! read -r -p "每天执行时间（HH:MM）： " value; then return 0; fi
            [[ "$value" == "0" ]] && return 0
            [[ "$value" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { warn "时间格式应为 00:00 至 23:59（24 小时制）。"; return 0; }
            calendar="*-*-* ${value}:00"
            ;;
        3)
            local weekday
            echo "星期：1.周一 2.周二 3.周三 4.周四 5.周五 6.周六 7.周日（输入 0 返回）"
            if ! read -r -p "请选择星期 [1-7]： " weekday; then return 0; fi
            [[ "$weekday" == "0" ]] && return 0
            case "$weekday" in
                1) weekday="Mon" ;; 2) weekday="Tue" ;; 3) weekday="Wed" ;;
                4) weekday="Thu" ;; 5) weekday="Fri" ;; 6) weekday="Sat" ;;
                7) weekday="Sun" ;; *) warn "星期选项无效。"; return 0 ;;
            esac
            echo "请输入 24 小时制时间，例如 04:30、15:30（输入 0 返回）"
            if ! read -r -p "每周执行时间（HH:MM）： " value; then return 0; fi
            [[ "$value" == "0" ]] && return 0
            [[ "$value" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { warn "时间格式应为 00:00 至 23:59（24 小时制）。"; return 0; }
            calendar="${weekday} *-*-* ${value}:00"
            ;;
        4)
            local day
            if ! read -r -p "每月几号执行 [1-31]（输入 0 返回）： " day; then return 0; fi
            [[ "$day" == "0" ]] && return 0
            [[ "$day" =~ ^([1-9]|[12][0-9]|3[01])$ ]] || { warn "日期应为 1-31。"; return 0; }
            echo "请输入 24 小时制时间，例如 04:30、15:30（输入 0 返回）"
            if ! read -r -p "每月执行时间（HH:MM）： " value; then return 0; fi
            [[ "$value" == "0" ]] && return 0
            [[ "$value" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { warn "时间格式应为 00:00 至 23:59（24 小时制）。"; return 0; }
            calendar="*-*-${day} ${value}:00"
            if (( day > 28 )); then
                warn "提示：每月 ${day} 日在没有该日期的月份不会执行（例如 2 月）。"
            fi
            ;;
        5)
            echo "支持格式：30m（30 分钟）、6h（6 小时）、1d（1 天）、7d（7 天）。"
            echo "建议间隔不少于 1 小时；最短允许 5 分钟。输入 0 返回。"
            if ! read -r -p "每隔多久执行一次： " value; then return 0; fi
            [[ "$value" == "0" ]] && return 0
            if [[ ! "$value" =~ ^([1-9][0-9]{0,5})(m|h|d)$ ]]; then
                warn "间隔格式不正确，请使用整数加 m、h 或 d，例如 30m、6h、1d。"
                return 0
            fi
            interval_number="${BASH_REMATCH[1]}"
            interval_unit="${BASH_REMATCH[2]}"
            case "$interval_unit" in
                m)
                    interval_seconds=$((interval_number * 60))
                    value="${interval_number}min"
                    ;;
                h)
                    interval_seconds=$((interval_number * 3600))
                    value="${interval_number}h"
                    ;;
                d)
                    interval_seconds=$((interval_number * 86400))
                    value="${interval_number}d"
                    ;;
            esac
            if (( interval_seconds < 300 )); then
                warn "间隔不能少于 5 分钟，以避免过于频繁地执行清理。"
                return 0
            fi
            schedule_mode="interval"
            persistent="false"
            ;;
        *) warn "无效选项。"; return 0 ;;
    esac

    id="$(date +%Y%m%d%H%M%S)"
    while schedule_unit_exists "$id"; do id="${id}x"; done
    echo
    echo "========== 定时任务确认 =========="
    if [[ "$schedule_mode" == "interval" ]]; then
        echo "执行计划：每隔 ${value} 执行一次"
        echo "首次执行：创建任务后等待一个完整间隔"
    else
        echo "执行计划：$calendar"
    fi
    echo "清理类型：$(schedule_profile_label "$SCHEDULE_PROFILE")"
    echo "时区：$(timedatectl show -p Timezone --value 2>/dev/null || date +%Z)"
    if [[ "$SCHEDULE_PROFILE" == deep || "$SCHEDULE_PROFILE" == deep-docker ]]; then
        warn "定时深度清理不会执行 autoremove 或卸载 Docker 插件。"
    fi
    if [[ "$SCHEDULE_PROFILE" == docker || "$SCHEDULE_PROFILE" == *-docker ]]; then
        warn "定时 Docker 清理悬空镜像、全部未使用构建缓存（含非悬空缓存）及未使用网络；保留停止容器、带标签镜像及所有数据卷。"
    fi
    if [[ "$schedule_mode" == "interval" ]]; then
        warn "间隔任务在 VPS 重启后会重新开始计算间隔，不会补执行停机期间错过的次数。"
    fi
    echo
    if confirm "确认创建此定时任务？"; then
        schedule_create_unit "$id" "$schedule_mode" "$([[ "$schedule_mode" == "interval" ]] && echo "$value" || echo "$calendar")" "$SCHEDULE_PROFILE" "$persistent"
    else
        info "已取消创建。"
    fi
}

schedule_list() {
    local file id service calendar profile interval_value found=0 nullglob_was_set=0
    echo
    echo "========== 已配置的定时清理任务 =========="
    shopt -q nullglob && nullglob_was_set=1
    shopt -s nullglob
    for file in /etc/systemd/system/${SCHEDULE_UNIT_PREFIX}-*.timer; do
        [[ -f "$file" && ! -L "$file" ]] || continue
        id="${file##*/}"
        id="${id#${SCHEDULE_UNIT_PREFIX}-}"
        id="${id%.timer}"
        service="/etc/systemd/system/${SCHEDULE_UNIT_PREFIX}-${id}.service"
        calendar="$(awk -F= '$1 == "OnCalendar" { sub(/^[^=]*=/, ""); print; exit }' "$file" 2>/dev/null || true)"
        if [[ -z "$calendar" ]]; then
            interval_value="$(awk -F= '$1 == "OnUnitActiveSec" { sub(/^[^=]*=/, ""); print; exit }' "$file" 2>/dev/null || true)"
            calendar="每隔 ${interval_value:-未知} 执行一次"
        fi
        echo
        echo "任务编号：$id"
        echo "执行计划：${calendar:-未知}"
        profile=""
        if [[ -f "$service" && ! -L "$service" ]]; then
            profile="$(sed -nE 's/.*--scheduled[[:space:]]+(safe-docker|deep-docker|safe|deep|docker)([[:space:]]|$).*/\1/p' "$service" 2>/dev/null | head -n1 || true)"
        fi
        if [[ -n "$profile" ]]; then
            echo "清理类型：$(schedule_profile_label "$profile")"
        else
            echo "清理类型：未知或服务文件异常"
        fi
        systemctl is-enabled "${SCHEDULE_UNIT_PREFIX}-${id}.timer" 2>/dev/null || true
        found=1
    done
    if (( nullglob_was_set == 0 )); then
        shopt -u nullglob
    fi
    if (( found == 0 )); then
        echo "目前没有已配置的定时清理任务。"
    fi
    echo
    systemctl list-timers --all --no-pager 2>/dev/null | grep "$SCHEDULE_UNIT_PREFIX" || true
}

schedule_delete() {
    local id unit
    schedule_list
    echo
    if ! read -r -p "请输入要删除的任务编号（直接回车取消）： " id; then return 0; fi
    [[ -n "$id" ]] || return 0
    [[ "$id" =~ ^[0-9]{14}x*$ ]] || { warn "任务编号格式不正确。"; return 0; }
    unit="${SCHEDULE_UNIT_PREFIX}-${id}"
    if ! schedule_unit_exists "$id"; then
        warn "没有找到该定时任务。"
        return 0
    fi
    if confirm "确认删除定时任务 ${id}？"; then
        systemctl disable --now "${unit}.timer" >/dev/null 2>&1 || true
        if ! rm -f -- "/etc/systemd/system/${unit}.timer" "/etc/systemd/system/${unit}.service"; then
            warn "删除定时任务文件失败：${unit}；请检查 /etc/systemd/system 权限。"
            return 1
        fi
        if ! systemctl daemon-reload; then
            warn "定时任务文件已删除，但 systemd 重新加载失败；请手动执行 systemctl daemon-reload。"
            return 1
        fi
        systemctl reset-failed "${unit}.timer" "${unit}.service" >/dev/null 2>&1 || true
        log "定时任务 ${id} 已删除。日志文件仍保留："
        echo "  摘要：${SCHEDULE_LOG_DIR}/${id}.log"
        echo "  详细：${SCHEDULE_LOG_DIR}/${id}.detail.log"
    fi
}

schedule_view_logs() {
    local id logfile detail choice
    if [[ -L "$SCHEDULE_LOG_DIR" || ( -e "$SCHEDULE_LOG_DIR" && ! -d "$SCHEDULE_LOG_DIR" ) ]]; then
        warn "定时任务日志路径异常，拒绝读取：$SCHEDULE_LOG_DIR"
        return 1
    fi
    schedule_list
    echo
    if ! read -r -p "请输入要查看日志的任务编号（例如：20261210021124，输入 0 返回）： " id; then return 0; fi
    [[ "$id" == "0" || -z "$id" ]] && return 0
    [[ "$id" =~ ^[0-9]{14}x*$ ]] || { warn "任务编号格式不正确。"; return 0; }
    logfile="${SCHEDULE_LOG_DIR}/${id}.log"
    detail="${SCHEDULE_LOG_DIR}/${id}.detail.log"
    validate_schedule_log_file "$logfile" || return 1
    validate_schedule_log_file "$detail" || return 1
    if [[ ! -f "$logfile" && ! -f "$detail" ]]; then
        warn "该任务尚无日志，或日志文件不存在。"
        return 0
    fi
    echo
    echo "1. 查看执行摘要（直接回车即可）"
    echo "2. 查看最近一次详细执行日志"
    echo "0. 返回"
    if ! read -r -p "请选择 [默认 1]： " choice; then return 0; fi
    # 直接回车默认查看摘要。
    choice="${choice:-1}"
    case "$choice" in
        1)
            if [[ -f "$logfile" ]]; then
                # 兼容升级前 .log 中混有完整执行过程的旧日志，只显示摘要记录块。
                if grep -q '^定时清理执行记录$' "$logfile"; then
                    awk '
                        /^定时清理执行记录$/ {
                            if (printing) print ""
                            printing=1
                            print "=================================================="
                            print
                            next
                        }
                        printing { print }
                    ' "$logfile"
                else
                    warn "暂未找到摘要记录。该文件可能只包含升级前的详细执行日志。"
                fi
            else
                warn "暂无摘要日志。"
            fi
            ;;
        2)
            if [[ -f "$detail" ]]; then
                if [[ -t 1 ]] && command -v less >/dev/null 2>&1; then
                    less -RFX "$detail" || cat "$detail"
                else
                    cat "$detail"
                fi
            else
                warn "暂无详细日志。"
            fi
            ;;
        0) return 0 ;;
        *) warn "无效选项。" ;;
    esac
}

schedule_log_task_is_active() {
    local task_id="$1"
    command -v systemctl >/dev/null 2>&1 || return 1
    systemctl is-active --quiet "${SCHEDULE_UNIT_PREFIX}-${task_id}.service" 2>/dev/null
}

schedule_log_cleanup() {
    local mode="$1"

    # 在独立子 Shell 中持锁；EXIT trap 只会在整个清理流程结束时触发，
    # 不会因 schedule_log_task_is_active 等嵌套函数返回而提前释放锁。
    (
        local file base task_id count=0 bytes=0 size cleanup_lock_fd
        local -a candidates=()

        ensure_schedule_log_dir || exit 1
        # 与手动/定时系统清理及 Docker 清理共用同一把锁。
        # 若任何清理任务正在执行，拒绝删除日志。
        if ! command -v flock >/dev/null 2>&1; then
            warn "flock 不可用，无法确认定时任务是否正在写日志；为安全起见跳过日志清理。"
            exit 1
        fi
        mkdir -p /run/lock 2>/dev/null || {
            warn "无法创建 /run/lock；为安全起见跳过日志清理。"
            exit 1
        }
        if [[ -L "$CLEANUP_LOCK_FILE" || ( -e "$CLEANUP_LOCK_FILE" && ! -f "$CLEANUP_LOCK_FILE" ) ]]; then
            warn "定时任务锁路径不是普通文件或是符号链接；为安全起见跳过日志清理。"
            exit 1
        fi
        exec {cleanup_lock_fd}>>"$CLEANUP_LOCK_FILE" || {
            warn "无法打开定时任务锁文件；为安全起见跳过日志清理。"
            exit 1
        }
        if ! flock -n "$cleanup_lock_fd"; then
            exec {cleanup_lock_fd}>&-
            warn "检测到 sys-clean 清理任务正在执行；为避免删除正在写入的日志，本次跳过。"
            exit 0
        fi
        # 子 Shell 退出时释放锁；文件描述符也会随子 Shell 自动关闭。
        trap 'flock -u "$cleanup_lock_fd" 2>/dev/null || true' EXIT

        shopt -s nullglob
        for file in "$SCHEDULE_LOG_DIR"/*.log; do
            [[ -f "$file" ]] || continue
            base="${file##*/}"
            if [[ "$base" =~ ^([0-9]{14}x*)\.(detail\.)?log$ ]]; then
                task_id="${BASH_REMATCH[1]}"
            elif [[ "$base" =~ ^manual(\.detail)?\.log$ ]]; then
                task_id="manual"
            else
                continue
            fi
            # 正在执行的定时任务，其摘要和详细日志均不得删除。
            if schedule_log_task_is_active "$task_id"; then
                continue
            fi
            case "$mode" in
                summary)
                    [[ "$base" == *.detail.log ]] && continue
                    [[ $(find "$file" -maxdepth 0 -type f -mtime +90 -print -quit 2>/dev/null) ]] && candidates+=("$file")
                    ;;
                detail)
                    [[ "$base" != *.detail.log ]] && continue
                    [[ $(find "$file" -maxdepth 0 -type f -mtime +30 -print -quit 2>/dev/null) ]] && candidates+=("$file")
                    ;;
                all) candidates+=("$file") ;;
            esac
        done
        shopt -u nullglob

        for file in "${candidates[@]}"; do
            [[ -f "$file" ]] || continue
            size="$(stat -c '%s' "$file" 2>/dev/null || echo 0)"
            if safe_unlink_file "$file"; then
                count=$((count + 1))
                [[ "$size" =~ ^[0-9]+$ ]] && bytes=$((bytes + size))
                echo "已删除：${file##*/}"
            else
                warn "删除失败：$file"
            fi
        done
        echo
        if (( count == 0 )); then
            info "没有符合条件的历史日志需要清理。"
        else
            log "日志清理完成：删除 ${count} 个文件，释放约 $(format_size "$bytes")。"
        fi
    ) || true
}

schedule_log_cleanup_menu() {
    local choice
    while true; do
        echo
        echo "=================================================="
        echo "                 清理工具历史日志"
        echo "=================================================="
        echo
        echo "1. 清理过期摘要日志（超过 90 天）"
        echo "2. 清理过期详细日志（超过 30 天）"
        echo "3. 清理全部历史日志（保留当前任务日志）"
        echo "0. 返回"
        echo
        if ! read -r -p "请选择 [0-3]： " choice; then return; fi
        case "$choice" in
            1)
                if confirm "确认删除超过 90 天的摘要日志？"; then schedule_log_cleanup summary; fi
                pause
                ;;
            2)
                if confirm "确认删除超过 30 天的详细日志？"; then schedule_log_cleanup detail; fi
                pause
                ;;
            3)
                echo "此操作会删除 sys-clean 的所有历史摘要和详细日志。"
                echo "正在执行的定时任务日志会自动保留。"
                if confirm "确认清理全部历史日志？此操作不可撤销。"; then schedule_log_cleanup all; fi
                pause
                ;;
            0) return ;;
            *) warn "无效选项。"; sleep 1 ;;
        esac
    done
}

schedule_menu() {
    local choice
    while true; do
        clear 2>/dev/null || true
        echo
        echo "=================================================="
        echo "                 定时清理管理"
        echo "=================================================="
        echo
        echo "1. 新建定时清理任务"
        echo "2. 查看已有定时任务"
        echo "3. 删除定时任务"
        echo "4. 查看任务执行日志"
        echo "5. 清理工具历史日志"
        echo "0. 返回主菜单"
        echo
        if ! read -r -p "请选择 [0-5]： " choice; then return; fi
        case "$choice" in
            1) schedule_create; pause ;;
            2) schedule_list; pause ;;
            3) schedule_delete; pause ;;
            4) schedule_view_logs; pause ;;
            5) schedule_log_cleanup_menu ;;
            0) return ;;
            *) warn "无效选项。"; sleep 1 ;;
        esac
    done
}

# ==================================================
# 主菜单
# ==================================================

main_menu() {
    while true; do
        clear 2>/dev/null || true

        echo -e "${CYAN}"
        echo "=================================================="
        echo "          Linux VPS 系统清理工具 v${SCRIPT_VERSION}"
        echo "系统：${OS_NAME}"
        echo "=================================================="
        echo -e "${NC}"

        echo "架构：$ARCH"
        echo "内核：$(uname -r)"
        disk_usage

        echo
        echo "---------------------- 主菜单 ----------------------"
        echo
        echo "1. 安全清理系统垃圾"
        echo "   保守清理 APT 缓存、过期日志和系统临时文件；不卸载软件。"
        echo
        echo "2. 深度清理系统垃圾"
        echo "   深度整理 APT 下载缓存、日志、临时文件及可选组件；保留软件索引、业务数据和系统核心文件。"
        echo
        echo "3. Docker 垃圾清理"
        echo "   清理停止的容器、无用镜像、当前 Builder 的构建缓存及未使用网络。"
        echo
        echo "4. Docker 占用空间分析"
        echo "   分析 Docker 镜像、容器、数据卷及构建缓存的空间占用。"
        echo
        echo "5. 查看系统及磁盘信息"
        echo "   查看系统资源、目录占用、临时目录及日志大文件。"
        echo
        echo "6. 定时清理管理"
        echo "   支持指定日期、每日/每周/每月固定时间及间隔执行。"
        echo
        echo "0. 退出"
        echo
        echo "----------------------------------------------------"
        echo

        if ! read -r -p "请选择操作 [0-6]: " choice; then
            echo
            log "输入流已结束，退出。"
            exit 0
        fi

        case "$choice" in
            1)
                system_cleanup safe || true
                pause
                ;;
            2)
                system_cleanup deep || true
                pause
                ;;
            3)
                docker_menu || true
                ;;
            4)
                docker_space_analysis || true
                pause
                ;;
            5)
                show_system_info || true
                pause
                ;;
            6)
                schedule_menu || true
                ;;
            0)
                log "感谢使用，再见！"
                exit 0
                ;;
            *)
                warn "无效选项，请重新选择。"
                sleep 1
                ;;
        esac
    done
}

# ==================================================
# 定时任务摘要日志（4.1.1）
# ==================================================

get_disk_used_percent() {
    df -P / | awk 'NR==2 {print $5}'
}

SYSCLEAN_SCHEDULED_SUMMARY_WRITTEN=0

scheduled_preflight_exit_summary() {
    local rc="${1:-1}" task_id="${SYSCLEAN_TASK_ID:-manual}" profile="${SYSCLEAN_SCHEDULED_PROFILE:-unknown}"
    local started="${SYSCLEAN_SCHEDULED_STARTED:-}" now logfile label reason detail_log
    (( SYSCLEAN_SCHEDULED_SUMMARY_WRITTEN == 0 )) || return 0
    ensure_schedule_log_dir >/dev/null 2>&1 || return 0
    logfile="${SCHEDULE_LOG_DIR}/${task_id}.log"
    validate_schedule_log_file "$logfile" || return 0
    now="$(date '+%Y-%m-%d %H:%M:%S %Z')"
    [[ -n "$started" ]] || started="$now"
    label="$(schedule_profile_label "$profile" 2>/dev/null || echo "$profile")"
    reason="${SYSCLEAN_SCHEDULED_FAILURE_REASON:-定时任务未正常完成}"
    detail_log="${SCHEDULE_LOG_DIR}/${task_id}.detail.log"
    {
        echo "=================================================="
        echo "定时清理执行记录"
        echo "任务编号：$task_id"
        echo "执行时间：$started"
        echo "完成时间：$now"
        echo "清理类型：$label"
        echo "脚本版本：$SCRIPT_VERSION"
        echo "执行状态：${reason}（退出码 $rc）"
        echo "实际净释放空间：未执行"
        if [[ -s "$detail_log" ]]; then
            echo "详细日志：$detail_log"
        else
            echo "详细日志：无详细执行内容（日志为空或尚未生成）"
        fi
        echo
    } >> "$logfile"
    SYSCLEAN_SCHEDULED_SUMMARY_WRITTEN=1
}

run_scheduled_profile() {
    local profile="${1:-}" task_id="${SYSCLEAN_TASK_ID:-manual}"
    local summary_log detail_log started finished before after delta status=0
    local before_pct after_pct profile_label

    SYSCLEAN_SCHEDULED_FAILURE_REASON="运行期间异常中断"
    ensure_schedule_log_dir || return 1
    summary_log="${SCHEDULE_LOG_DIR}/${task_id}.log"
    detail_log="${SCHEDULE_LOG_DIR}/${task_id}.detail.log"
    validate_schedule_log_file "$summary_log" || return 1
    validate_schedule_log_file "$detail_log" || return 1
    started="$(date '+%Y-%m-%d %H:%M:%S %Z')"
    before="$(get_disk_used)"
    before_pct="$(get_disk_used_percent)"
    profile_label="$(schedule_profile_label "$profile")"

    # 详细执行过程单独保存，只保留该任务最近一次的详细日志。
    {
        echo "执行时间：$started"
        echo "任务编号：$task_id"
        echo "清理类型：$profile_label"
        echo "脚本版本：$SCRIPT_VERSION"
        echo "=================================================="
        case "$profile" in
            safe) system_cleanup safe 1 || status=$? ;;
            deep) system_cleanup deep 1 || status=$? ;;
            docker) docker_scheduled_cleanup || status=$? ;;
            safe-docker)
                system_cleanup safe 1 || status=$?
                if (( status == 0 )); then docker_scheduled_cleanup || status=$?; fi
                ;;
            deep-docker)
                system_cleanup deep 1 || status=$?
                if (( status == 0 )); then docker_scheduled_cleanup || status=$?; fi
                ;;
            *) err "定时任务清理类型无效：$profile"; status=2 ;;
        esac
        true
    } >"$detail_log" 2>&1

    finished="$(date '+%Y-%m-%d %H:%M:%S %Z')"
    after="$(get_disk_used)"
    after_pct="$(get_disk_used_percent)"
    if [[ "$before" =~ ^[0-9]+$ && "$after" =~ ^[0-9]+$ ]]; then
        delta=$((before-after))
    else
        delta=0
    fi

    {
        echo "=================================================="
        echo "定时清理执行记录"
        echo "任务编号：$task_id"
        echo "执行时间：$started"
        echo "完成时间：$finished"
        echo "清理类型：$profile_label"
        if (( status == 0 )); then
            echo "执行状态：已完成"
        else
            echo "执行状态：异常退出（退出码 $status）"
        fi
        echo "根分区使用率：${before_pct:-未知} -> ${after_pct:-未知}"
        if (( delta > 0 )); then
            echo "实际净释放空间：$(format_size "$delta")"
        elif (( delta < 0 )); then
            echo "磁盘占用增加：$(format_size "$((-delta))")"
        else
            echo "实际净释放空间：0 B（或变化小于统计精度）"
        fi
        echo "详细日志：$detail_log"
        echo
    } >>"$summary_log"
    SYSCLEAN_SCHEDULED_SUMMARY_WRITTEN=1
    SYSCLEAN_SCHEDULED_FAILURE_REASON=""

    return "$status"
}

# ==================================================
# 主程序
# ==================================================

usage() {
    printf '用法：%s [选项]\n\n' "$(basename "$0")"
    cat <<'EOF'
无参数：进入交互菜单。
  --safe               直接执行安全清理（需要交互确认）
  --deep               直接执行深度清理（需要交互确认）
  --scheduled PROFILE  供 systemd 定时任务调用，不进行交互确认

安全策略：
  - 深度清理保留 APT 软件索引，不因网络异常清空现有索引。
  - 手动、定时及日志清理共用互斥锁。
  - Docker 构建缓存清理仅作用于当前选定 Builder。

PROFILE：
  safe          安全清理
  deep          深度清理（跳过 autoremove 和可选插件卸载）
  docker        Docker 定时清理
  safe-docker   安全清理 + Docker 定时清理
  deep-docker   深度清理 + Docker 定时清理

定时任务由菜单“定时清理管理”创建和管理。
EOF
}

main() {
    # 帮助与参数校验无需 root，优先处理。
    case "${1:-}" in
        --help|-h)
            usage
            exit 0
            ;;
        --safe)
            if (( $# != 1 )); then
                err "--safe 不接受额外参数。"
                usage
                exit 1
            fi
            ;;
        --deep)
            if (( $# != 1 )); then
                err "--deep 不接受额外参数。"
                usage
                exit 1
            fi
            ;;
        --scheduled|"")
            ;;
        *)
            err "未知参数：$1"
            usage
            exit 1
            ;;
    esac

    if [[ "${1:-}" == "--scheduled" ]]; then
        # 先验证参数；非法 profile/参数数量不应创建 manual.log 或任务摘要。
        if (( $# != 2 )); then
            err "--scheduled 参数数量不正确。"
            exit 1
        fi
        case "$2" in
            safe|deep|docker|safe-docker|deep-docker) ;;
            *)
                err "定时任务清理类型无效：$2"
                exit 1
                ;;
        esac
        if [[ ! "${SYSCLEAN_TASK_ID:-manual}" =~ ^(manual|[0-9]{14}x*)$ ]]; then
            err "定时任务编号格式无效，拒绝将日志写入非预期路径。"
            exit 1
        fi

        SYSCLEAN_SCHEDULED_PROFILE="$2"
        SYSCLEAN_SCHEDULED_STARTED="$(date '+%Y-%m-%d %H:%M:%S %Z')"
        SYSCLEAN_SCHEDULED_FAILURE_REASON="环境检查失败"
        trap 'scheduled_preflight_exit_summary "$?"' EXIT
        check_root
        check_system
        check_arch
        SYSCLEAN_SCHEDULED_FAILURE_REASON="运行期间异常中断"
        run_scheduled_profile "$2"
        return $?
    fi

    check_root
    check_system
    check_arch

    case "${1:-}" in
        --safe)
            system_cleanup safe
            ;;
        --deep)
            system_cleanup deep
            ;;
        "")
            main_menu
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi

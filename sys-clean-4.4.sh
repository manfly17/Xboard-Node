#!/usr/bin/env bash
# shellcheck shell=bash
#
# Linux VPS 系统清理工具
# Version: 4.4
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

readonly SCRIPT_VERSION="4.4"
readonly SCRIPT_NAME="Linux VPS 系统清理工具"
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin
export SYSTEMD_PAGER=cat
unset CDPATH BASH_ENV ENV PYTHONPATH PYTHONHOME APT_CONFIG GLOBIGNORE
umask 027
# 始终在受保护的位置持锁，防止 /run/lock 可写时出现路径替换。
CLEANUP_LOCK_HELD=0
SYSCLEAN_WORK=""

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
log()        { ui_line 32 '[成功]' "  $*"; }
warn()       { ui_line '1;33' '[注意]' "  $*" >&2; }
err()        { ui_line '1;31' '[错误]' "  $*" >&2; }

ui_item()    { ui_line '1;36' "[$1]" "  $2"; }

# read -p 向标准错误输出。颜色只用于终端中的输入提示。
UI_PICK='' UI_ASK='' UI_END=''
if [[ -t 2 && "${TERM:-}" != dumb && -z "${NO_COLOR:-}" ]]; then
    UI_PICK=$'\033[1;36m'
    UI_ASK=$'\033[1;33m'
    UI_END=$'\033[0m'
fi

pause() {
    echo
    read -r -p "  ${UI_PICK}按回车键返回${UI_END}  " _ || true
}

confirm() {
    local answer
    # EOF（非交互管道）时按"取消"处理，避免 set -e 直接终止脚本。
    if ! read -r -p "  ${UI_ASK}${1:-确认执行？}${UI_END} [y/N]  " answer; then
        warn "没有收到输入，已取消本次操作。"
        return 1
    fi
    case "${answer,,}" in
        y|yes) return 0 ;;
        *) return 1 ;;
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
readonly CLEANUP_LOCK_FILE="/run/sys-clean.lock"
readonly SCHEDULE_LOCK_FILE="/run/sys-clean-units.lock"

acquire_lock() {
    local file="$1" wait="$2" mode
    mode="$(stat -c %a /run)" || return 1
    [[ -O /run && "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 0022) == 0 )) ||
        { err "/run 权限异常。"; return 1; }
    if [[ -f "$file" ]]; then
        [[ -O "$file" && "$(stat -c %h -- "$file")" == 1 ]] || { err "锁文件身份异常。"; return 1; }
    fi
    [[ -d /run && ! -L /run && ! -L "$file" && ( ! -e "$file" || -f "$file" ) ]] ||
        { err "锁路径异常：$file"; return 1; }
    command -v flock >/dev/null || { err "缺少 flock，无法安全加锁。"; return 1; }
    exec {LOCK_FD}>>"$file" || { err "打开锁失败：$file"; return 1; }
    flock -w "$wait" "$LOCK_FD" || { warn "有其他任务正在执行或无法加锁，本次未执行。"; return 1; }
}

clear_work() {
    if [[ -n "$SYSCLEAN_WORK" ]]; then
        rm -rf --one-file-system -- "$SYSCLEAN_WORK" || warn "临时清单未能清理。"
    fi
}

run_with_cleanup_lock() (
    # 定时任务已在打开日志之前持锁，组合模式不能再次申请同一把锁。
    if (( !CLEANUP_LOCK_HELD )); then
        acquire_lock "$CLEANUP_LOCK_FILE" 30 || exit 1
        CLEANUP_LOCK_HELD=1
    fi
    SYSCLEAN_WORK="$(mktemp -d /run/sys-clean.XXXXXXXX)" || exit 1
    trap 'clear_work' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    local rc=0
    "$@" || rc=$?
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

    unset ID VERSION_ID PRETTY_NAME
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

# 清理脚本仅管理本机 Docker。拒绝远端环境，后续调用固定同一本地 socket。
docker_cli() {
    local limit=35
    case " $* " in
        *" prune "*|*" rm "*|*" system df "*) limit=300 ;;
    esac
    timeout -k 5 "$limit" env -u DOCKER_CONTEXT -u DOCKER_TLS_VERIFY -u DOCKER_CERT_PATH \
        DOCKER_HOST=unix:///var/run/docker.sock docker "$@"
}

check_docker() {
    local context listing
    command -v docker >/dev/null && command -v timeout >/dev/null ||
        { err "未检测到 Docker 或 timeout。"; return 1; }
    case "${DOCKER_HOST:-}" in
        ""|unix:///var/run/docker.sock|unix:///run/docker.sock) ;;
        *) err "Docker 指向其他地址，已取消本机操作。"; return 1 ;;
    esac
    [[ -z "${DOCKER_CONTEXT:-}" || "$DOCKER_CONTEXT" == default ]] ||
        { err "指定了其他 Docker context，已取消本机操作。"; return 1; }
    if ! context="$(timeout -k 2 10 docker context show 2>/dev/null)"; then
        # 旧版 CLI 没有 context show，仍须从 context ls 确认唯一活动项。
        listing="$(timeout -k 2 10 docker context ls --format '{{.Name}} {{.Current}}' 2>/dev/null)" ||
            { err "无法核实当前 Docker context。"; return 1; }
        context="$(awk '$2=="true" || $2=="*" {print $1}' <<< "$listing")" || return 1
    fi
    [[ "$context" == default ]] || { err "当前 Docker context 不是本机 default，已取消。"; return 1; }
    docker_cli info >/dev/null 2>&1 || { err "本机 Docker 不可用或未及时响应。"; return 1; }
}

builder_select() {
    local result name endpoint listing
    BUILDER_NAME=""
    if ! docker_cli buildx version >/dev/null 2>&1; then
        [[ -z "${BUILDX_BUILDER:-}" ]] || { err "无法核实指定的 Builder。"; return 1; }
        return 0
    fi
    if ! result="$(docker_cli buildx inspect --format '{{.Name}} {{range .Nodes}}{{.Endpoint}} {{end}}' 2>/dev/null)"; then
        # 部分旧版 Buildx 不支持 --format。只接受一个节点、一个本机端点。
        listing="$(LC_ALL=C docker_cli buildx inspect)" ||
            { err "无法核实当前 Builder，已保留缓存。"; return 1; }
        result="$(awk '
            $1=="Name:" && name=="" {if(NF!=2) bad=1; name=$2}
            $1=="Endpoint:" {count++; endpoint=$2; if(NF!=2) bad=1}
            END {if(name=="" || count!=1 || bad) exit 1; print name, endpoint}
        ' <<< "$listing")" || { err "无法确认单节点 Builder，已保留缓存。"; return 1; }
    fi
    [[ "$result" != *$'\n'* ]] || return 1
    read -r name endpoint <<< "$result" || return 1
    [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || return 1
    case "$endpoint" in
        default|unix:///var/run/docker.sock|unix:///run/docker.sock) BUILDER_NAME="$name" ;;
        *) err "仅支持已确认的单节点本机 Builder，保留其他构建缓存。"; return 1 ;;
    esac
}

builder_usage() {
    builder_select || return 1
    if [[ -n "$BUILDER_NAME" ]]; then
        if docker_cli buildx du --builder "$BUILDER_NAME"; then return 0; fi
        [[ "$BUILDER_NAME" == default ]] || return 1
        info "通过 Docker 空间报告核对本机默认构建缓存。"
        docker_cli system df -v
    else
        info "未检测到 Buildx，通过 Docker 空间报告查看本机默认构建缓存。"
        docker_cli system df -v
    fi
}

builder_cleanup() {
    local previous="${BUILDER_NAME-}"
    builder_select || return 1
    [[ "$BUILDER_NAME" == "$previous" ]] || { warn "Builder 已变化，保留缓存。"; return 1; }
    if [[ -n "$BUILDER_NAME" ]]; then
        docker_cli buildx prune --builder "$BUILDER_NAME" -a -f
    else
        docker_cli builder prune -a -f
    fi
}

image_state() {
    local images containers
    images="$(docker_cli image ls -a --no-trunc --format '{{.ID}} {{.Repository}} {{.Tag}}')" || return 1
    containers="$(docker_cli ps -a --no-trunc --format '{{.ID}} {{.Image}} {{.State}}')" || return 1
    # 两次枚举可能只改变行序；保留每一行及重复项，仍严格比较对象和状态。
    images="$(LC_ALL=C sort <<< "$images")" || return 1
    containers="$(LC_ALL=C sort <<< "$containers")" || return 1
    printf '%s\n---\n%s\n' "$images" "$containers"
}

remember_images() {
    REVIEWED_IMAGES="$(image_state)" || { warn "无法保存镜像预览状态。"; return 1; }
}

check_images_unchanged() {
    local state
    state="$(image_state)" && [[ "$state" == "$REVIEWED_IMAGES" ]] ||
        { warn "容器或镜像状态变化，停止清理，请重新预览。"; return 1; }
}

# ==================================================
# 系统磁盘信息
# ==================================================

disk_usage() {
    df -P -h / | awk '
    NR==2 {
        printf "  根分区      已用 %s / %s    使用率 %s\n", $3, $2, $5
    }'
}

get_disk_used() {
    df -P -B1 / | awk 'NR==2 {print $3}'
}

get_journal_size() {
    if command -v journalctl >/dev/null 2>&1; then
        timeout -k 2 30 journalctl --disk-usage 2>/dev/null || warn "无法读取日志用量。"
    else
        echo "journalctl 不可用"
    fi
}

# 获取路径占用字节数；路径不存在或无法读取时返回 0。
get_path_size_bytes() {
    local path="$1" size
    [[ -e "$path" ]] || { echo 0; return 0; }
    if size="$(timeout -k 2 60 du -sx -B1 -- "$path" 2>/dev/null)"; then
        size="${size%%$'\t'*}"
        if [[ "$size" =~ ^[0-9]+$ ]]; then printf '%s\n' "$size"; return 0; fi
    fi
    warn "无法估算该路径的占用量：$path"
    printf '0\n'
}

# 直接读 /proc 的 NUL 分隔参数，避免为每个进程启动一次 tr。
is_arinode_manager_running() {
    local file arg
    [[ -r /proc/self/cmdline ]] || return 0
    for file in /proc/[0-9]*/cmdline; do
        [[ -r "$file" ]] || continue
        while IFS= read -r -d '' arg; do
            case "${arg##*/}" in
                AriNode.sh|AriNode-*.sh|ari-node|anctl) return 0 ;;
            esac
        done 2>/dev/null <"$file" || :
    done
    return 1
}

# 普通临时文件和应用发布临时目录分别核验，只合并展示，不放宽删除规则。
scan_candidates() {
    local category="$1" days="$2" action="$3" label state part stats
    local count=0 busy=0 size=0 reported=0 failed=0 part_failed suffix="" grouped=""
    local -a parts=("$category")
    case "$category" in
        logs)  label="历史轮转日志    " ;;
        temp)  label="临时文件及目录  "; parts=(temp ari) ;;
        crash) label="系统崩溃报告    " ;;
        *) return 1 ;;
    esac
    if [[ ! -x "$(type -P python3)" ]]; then
        warn "本机没有可用的 Python 3，保留本轮需逐项核验的文件。"
        if [[ "$action" == preview ]]; then retained_categories+=" ${parts[*]}"; fi
        return 1
    fi

    for part in "${parts[@]}"; do
        # 一类预览失败不会影响另一类，执行时只跳过未通过该类预览的内容。
        if [[ "$action" == apply && " ${retained_categories:-} " == *" $part "* ]]; then
            continue
        fi
        if [[ "$part" == ari ]] && is_arinode_manager_running; then
            if [[ "$action" == preview ]]; then retained_categories+=" $part"; fi
            suffix="  （部分临时目录已保留）"
            continue
        fi
        part_failed=0
        stats="$(scan_category "$part" "$days" "$action" "$label")" || part_failed=1
        # 部分删除失败时仍计入已完成的项目。诊断信息始终走标准错误。
        if [[ "$stats" =~ ^([0-9]+)[[:space:]]([0-9]+)[[:space:]]([0-9]+)$ ]]; then
            count=$((count + BASH_REMATCH[1]))
            busy=$((busy + BASH_REMATCH[2]))
            size=$((size + BASH_REMATCH[3]))
            reported=1
        elif (( !part_failed )); then
            warn "未能核实清理统计数据。"
            part_failed=1
        fi
        if (( part_failed )); then
            if [[ "$action" == preview ]]; then retained_categories+=" $part"; fi
            failed=1
        fi
    done

    if (( reported )); then
        if [[ "$action" == preview ]]; then state="候选"; else state="已处理"; fi
        if (( failed )); then suffix="  （部分项目未完成）"; fi
        # 保持原来的千位分隔格式，不依赖终端区域设置。
        while (( ${#size} > 3 )); do
            grouped=",${size: -3}$grouped"
            size="${size:0:${#size}-3}"
        done
        printf '  %s  保留 %s 天  %s %s 项  使用中 %s 项  约 %s B%s\n' \
            "$label" "$days" "$state" "$count" "$busy" "$size$grouped" "$suffix" || {
            if [[ "$action" == preview ]]; then retained_categories+=" ${parts[*]}"; fi
            return 1
        }
    fi
    return "$failed"
}

# 预览和清理使用同一分类器。所有路径来自固定根目录，以目录描述符逐级打开。
# 扫描与占用检查全部完成后才删除，拒绝跨挂载、跟随符号链接及删除刚被替换的文件。
scan_category() {
    python3 -I -S - "$1" "$2" "$3" "$4" <<'PYSCAN'
import os
import re
import stat
import sys
import time
from contextlib import contextmanager

category, days, action, label = sys.argv[1:]
roots = {"logs": ["/var/log"], "temp": ["/tmp", "/var/tmp"],
         "ari": ["/var/tmp"], "crash": ["/var/crash"]}
if category not in roots or days not in ("1", "3", "7") or action not in ("preview", "apply"):
    sys.exit("清理范围参数错误")
cutoff = time.time_ns() - int(days)*86400*10**9
flags = os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC | os.O_NOFOLLOW
probe = os.O_PATH | os.O_CLOEXEC | os.O_NOFOLLOW
rotated = re.compile(r"(?:.+\.log|syslog|messages|wtmp|btmp|faillog)\.(?:old|[0-9]+)(?:\.(?:gz|xz|bz2|zst|lz4))?\Z")
skip_names = {".X11-unix", ".XIM-unix", ".ICE-unix", ".font-unix", ".X0-lock", ".Test-unix"}
skip_prefix = ("systemd-private-", "sess_", "arinode-release.", "xboard-apt.", "ssh-", "gpg-", "tmux-")
dirs, plans, candidates, busy = {}, [], {}, set()
rejected, failed, removed, size = 0, False, 0, 0

def warn(message, path):
    print("  [注意]  %s %s" % (message, ascii(path)), file=sys.stderr)

def identity(st):
    return st.st_dev, st.st_ino

def signature(st):
    return identity(st) + (st.st_mode, st.st_nlink, st.st_size, st.st_mtime_ns, st.st_ctime_ns)

def mount(fd):
    with open("/proc/self/fdinfo/%d" % fd, encoding="ascii") as data:
        for line in data:
            if line.startswith("mnt_id:"):
                return int(line.split()[1])
    raise OSError("找不到挂载 ID")

@contextmanager
def opened(name, mode, parent=None):
    fd = os.open(name, mode, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)

def remember(path, fd):
    s = os.fstat(fd)
    info = (identity(s), mount(fd))
    if dirs.setdefault(path, info) != info:
        raise OSError("目录已被替换")
    return info[1]

@contextmanager
def parent_for(path):
    # 不把绝对父路径直接交给 open。中间任一组件被替换为软链接时立即停止。
    fd = os.open("/", flags)
    current = ""
    try:
        for component in os.path.dirname(path).split("/"):
            if not component:
                continue
            current += "/" + component
            nxt = os.open(component, flags, dir_fd=fd)
            os.close(fd)
            fd = nxt
            remember(current, fd)
        yield fd
    finally:
        os.close(fd)

def child_info(fd, name, mnt):
    with opened(name, probe, fd) as child:
        if mount(child) != mnt:
            return None
        return os.fstat(child)

def whole_tree(fd, path, mnt, initial):
    # 保存一次完整的后序清单，执行时不递归枚举任何新出现的内容。
    nodes = []
    def walk(current, base, before):
        if before.st_uid != 0 or before.st_mode & 0o022 or before.st_mtime_ns >= cutoff:
            return False
        if remember(base, current) != mnt or signature(os.fstat(current)) != signature(before):
            return False
        with os.scandir(current) as entries:
            for entry in entries:
                child = os.path.join(base, entry.name)
                st = child_info(current, entry.name, mnt)
                if st is None or st.st_mtime_ns >= cutoff:
                    return False
                if stat.S_ISDIR(st.st_mode):
                    with opened(entry.name, flags, current) as sub:
                        if not walk(sub, child, st):
                            return False
                elif stat.S_ISREG(st.st_mode) and st.st_nlink == 1:
                    nodes.append((child, st))
                else:
                    return False
                if len(nodes) > 100000:
                    raise OSError("候选数量过多")
        nodes.append((base, before))
        return True
    if not walk(fd, path, initial):
        return []
    if category == "crash" and not any(
        stat.S_ISREG(st.st_mode) and re.fullmatch(r"(?:vmcore|kdump|dmesg|dump|core)(?:[._-].*)?|.+\.crash", os.path.basename(p))
        for p, st in nodes):
        return []
    return nodes

def add(nodes):
    if not nodes:
        return
    plans.append(nodes)
    for path, st in nodes:
        candidates[identity(st)] = path
    if len(candidates) > 100000:
        raise OSError("单项候选超过 100000，已停止以限制内存占用")

def visit(fd, base, mnt):
    with os.scandir(fd) as entries:
        for entry in entries:
            name = entry.name
            path = os.path.join(base, name)
            if category == "temp" and (name in skip_names or name.startswith(skip_prefix)):
                continue
            if category == "ari" and not re.fullmatch(r"arinode-release\.[A-Za-z0-9]{6}", name):
                continue
            try:
                st = child_info(fd, name, mnt)
                if st is None or stat.S_ISLNK(st.st_mode):
                    continue
                if stat.S_ISDIR(st.st_mode):
                    if category in ("crash", "ari"):
                        if st.st_mtime_ns < cutoff and st.st_uid == 0:
                            with opened(name, flags, fd) as sub:
                                add(whole_tree(sub, path, mnt, st))
                        continue
                    # 不进入普通用户可任意替换子路径的目录。
                    if st.st_uid != 0 or st.st_mode & 0o022:
                        continue
                    with opened(name, flags, fd) as sub:
                        if remember(path, sub) != mnt or signature(os.fstat(sub)) != signature(st):
                            raise OSError("扫描时目录发生变化")
                        if category == "temp" and st.st_mtime_ns < cutoff:
                            with os.scandir(sub) as contents:
                                if next(contents, None) is None:
                                    add([(path, st)])
                                    continue
                        visit(sub, path, mnt)
                elif stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_mtime_ns < cutoff:
                    if (category == "temp" or (category == "logs" and rotated.fullmatch(name))
                            or (category == "crash" and name.endswith((".crash", ".upload", ".uploaded")))):
                        add([(path, st)])
            except FileNotFoundError:
                # 扫描时消失的对象从未被授权删除。
                continue

def check_usage():
    # 每类只扫描一次进程表，按设备号与 inode 匹配，避免路径别名和特殊字符误判。
    if not candidates:
        return
    if not os.path.isdir("/proc/self/fd") or not os.path.isdir("/proc/1"):
        raise OSError("无法读取系统进程表")

    def mark(key):
        if key in candidates:
            busy.add(candidates[key])

    def check_link(link):
        try:
            mark(identity(os.stat(link)))
        except (FileNotFoundError, ProcessLookupError):
            # 已关闭的描述符、已退出的进程或没有 exe 的内核线程。
            pass

    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        base = "/proc/" + pid
        try:
            for entry in ("cwd", "root", "exe"):
                check_link(base + "/" + entry)
            for fd in os.listdir(base + "/fd"):
                check_link(base + "/fd/" + fd)
            # 文件关闭后可能仍被 mmap 使用。只读取映射头，不解析路径。
            with open(base + "/maps", "rb") as maps:
                for line in maps:
                    fields = line.split(None, 5)
                    if len(fields) < 5:
                        raise OSError("进程映射信息不完整")
                    if fields[4] == b"0":
                        continue
                    major, minor = fields[3].split(b":")
                    mark((os.makedev(int(major, 16), int(minor, 16)), int(fields[4])))
        except ProcessLookupError:
            continue
        except FileNotFoundError:
            # 权限不足或读失败时由上层保留该类别，仅忽略已退出的进程。
            if os.path.exists(base):
                raise OSError("无法完整核对进程 " + pid)
            continue

def verify(path, old, delete=False, tree=False):
    with parent_for(path) as fd:
        name = os.path.basename(path)
        now = child_info(fd, name, mount(fd))
        if now is None:
            raise OSError("文件跨越挂载点")
        is_dir = stat.S_ISDIR(old.st_mode)
        # 先前移除子项会更新父目录时间，此时仍只允许 rmdir 删除原来的空目录。
        if delete and tree and is_dir:
            if identity(old) != identity(now) or not stat.S_ISDIR(now.st_mode):
                raise OSError("目录已变化")
        elif signature(now) != signature(old) or now.st_mtime_ns >= cutoff:
            raise OSError("对象、时间或链接数已变化")
        if delete:
            if is_dir:
                os.rmdir(name, dir_fd=fd)
            else:
                os.unlink(name, dir_fd=fd)

try:
    for root in roots[category]:
        if not os.path.lexists(root):
            continue
        with parent_for(root+"/.") as directory:
            top = os.fstat(directory)
            if top.st_uid != 0 or (top.st_mode & 0o022 and not top.st_mode & stat.S_ISVTX):
                raise OSError("清理根目录权限不安全")
            visit(directory, root, mount(directory))
    check_usage()
except (OSError, ValueError, OverflowError, RecursionError) as exc:
    sys.exit("  [注意]  %s的扫描或占用检查未完成，已跳过。%s" % (label.strip(), repr(str(exc))))

for plan in plans:
    if any(p in busy for p, _ in plan):
        rejected += 1
        continue
    try:
        for p, st in plan:
            verify(p, st)
        if action == "apply":
            for p, st in plan:
                verify(p, st, True, len(plan)>1)
        size += sum(st.st_blocks*512 for p, st in plan if stat.S_ISREG(st.st_mode))
        removed += 1
    except OSError as exc:
        failed = True
        warn("复核或删除失败，已停止处理此项。部分子项可能已删除。", plan[-1][0])
print(removed, rejected, size)
sys.exit(int(failed))
PYSCAN
}
# 只读显示目录中的大文件，不执行删除。
show_top_files() {
    local dir="$1" count="${2:-10}" n row
    [[ -d "$dir" && ! -L "$dir" ]] || return 0
    printf '\n'
    ui_section "$dir 中的大文件" "前 $count 个"
    if [[ ! -x "$(type -P python3)" ]]; then
        # 无 Python 的精简系统沿用 find，只读输出并保留文件名边界。
        if ! timeout -k 3 90 find "$dir" -xdev -type f -printf '%s\t%p\0' |
            LC_ALL=C sort -zrn | (
                n=0
                while IFS= read -r -d '' row; do
                    if (( n < count )); then
                        printf '  %s  %q\n' "$(format_size "${row%%$'\t'*}")" "${row#*$'\t'}"
                        n=$((n+1))
                    fi
                done
            ); then
            warn "$dir 扫描超时或不完整。"
        fi
        return 0
    fi
    if ! timeout -k 3 90 python3 -I -S - "$dir" "$count" <<'PYTOP'
import heapq, os, stat, sys
root = sys.argv[1]
device = os.stat(root).st_dev

def onerror(exc):
    raise exc

def files():
    for base, dirs, names in os.walk(root, onerror=onerror):
        dirs[:] = [d for d in dirs if os.lstat(os.path.join(base, d)).st_dev == device]
        for name in names:
            path = os.path.join(base, name)
            try:
                st = os.lstat(path)
            except FileNotFoundError:
                continue
            if stat.S_ISREG(st.st_mode) and st.st_dev == device:
                yield st.st_size, path
try:
    largest = heapq.nlargest(int(sys.argv[2]), files())
    for amount, path in largest:
        value = amount
        for unit in ("B", "KiB", "MiB", "GiB", "TiB", "PiB"):
            if value < 1024 or unit == "PiB":
                break
            value /= 1024
        print(f"  {value:9.1f} {unit:3}  {path!r}")
    if not largest:
        print("  没有发现文件。")
except (OSError, RecursionError):
    sys.exit(1)
PYTOP
    then
        warn "$dir 扫描超时或不完整。"
    fi
}

# ==================================================
# 系统垃圾清理
# ==================================================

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
                # 再次拦截两种 Buildx 包名，包括带架构后缀的包。
                if (parts[1] ~ /^docker-buildx(-plugin)?$/) exit 1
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

apt_is_busy() {
    local path meta dev inode key keys=""
    # 按设备号和 inode 匹配内核锁表。锁文件即使空闲也可能长期存在。
    for path in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock; do
        [[ ! -L "$path" && ( ! -e "$path" || -f "$path" ) ]] || return 0
        [[ -f "$path" ]] || continue
        meta="$(stat -c '%d %i' -- "$path")" || return 0
        read -r dev inode <<< "$meta" || return 0
        [[ "$dev" =~ ^[0-9]+$ && "$inode" =~ ^[0-9]+$ ]] || return 0
        # 兼容尚不支持 stat %Hd / %Ld 的系统。
        printf -v key '%02x:%02x:%s' "$(( (dev >> 8) & 4095 ))" \
            "$(( (dev & 255) | ((dev >> 12) & 0xffffff00) ))" "$inode" || return 0
        keys+=" $key"
    done
    [[ -n "$keys" ]] || return 1
    [[ -r /proc/locks ]] || return 0
    # 只有成功读取且未命中才判断为空闲。最终由 apt-get 自行加锁，绝不删除锁文件。
    local result
    result="$(LC_ALL=C awk -v keys="$keys" '
        BEGIN {n=split(keys, a, " "); for(i=1;i<=n;i++) target[a[i]]=1}
        {for(i=1;i<=NF;i++) if(tolower($i) in target) {busy=1; exit}}
        END {print busy ? "busy" : "free"}
    ' /proc/locks)" || return 0
    [[ "$result" != free ]]
}

# 只接受删除动作。可选插件不得连带删除其他包，autoremove 不得触及明确保留的组件。
review_removals() {
    local simulation="$1" target="${2:-}" running
    # 单独卸载仅允许 Model Runner。自动移除仍按下方规则保护全部 Docker 包。
    [[ -z "$target" || "$target" == docker-model-plugin ]] || return 1
    running="$(uname -r)" || return 1
    LC_ALL=C awk -v target="$target" -v running="$running" '
        $1=="Inst" || $1=="Conf" { bad=1 }
        $1=="Remv" || $1=="Purg" {
            name=$2; sub(/:.*/, "", name)
            if (target!="") { if(name!=target || count>0) bad=1 }
            else if (name ~ /^(docker($|[.-])|containerd($|\.)|runc$|podman|moby-|openssh-|ssh$|linux-headers|gcc|g\+\+|make$|dkms|systemd|apt$|dpkg$|grub|initramfs|python3($|[.-])|psmisc$|util-linux$|bash$|coreutils$)/ ||
                     (index(name,"linux-")==1 && index(name,running)>0)) bad=1
            count++
        }
        END {exit (bad || !count)}
    ' <<< "$simulation"
}

execute_reviewed_removal() {
    local plan="$1"
    shift
    local -a APT_GUARD_OPTIONS=()
    [[ -n "$SYSCLEAN_WORK" ]] || return 1
    prepare_apt_guard remove "$plan" "$SYSCLEAN_WORK" || { err "删除计划不可验证，已取消。"; return 1; }
    LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=10 \
        "${APT_GUARD_OPTIONS[@]}" -y "$@" </dev/null
}
clean_apt() {
    echo
    ui_section "APT 下载缓存" "保留软件索引和二进制缓存"

    if apt_is_busy; then
        warn "APT 或 dpkg 正忙或锁状态不明，已保留下载缓存。"
        return 1
    fi

    if DEBIAN_FRONTEND=noninteractive apt-get -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache= clean </dev/null; then
        log "APT 下载缓存清理完成。"
    else
        warn "APT clean 执行失败。"
        return 1
    fi
}

clean_apt_autoremove_review() {
    local simulation current
    ui_section "无用依赖" "先模拟，再确认"
    if apt_is_busy; then warn "APT 锁忙或状态不明，本轮跳过。"; return 1; fi
    if ! simulation="$(LC_ALL=C apt-get -s autoremove 2>&1)"; then
        warn "APT 无法模拟卸载，已保留现有依赖。"
        printf '%s\n' "$simulation" >&2
        return 1
    fi
    if ! grep -Eq '^(Remv|Purg) ' <<< "$simulation"; then
        info "没有需要移除的依赖。"
        return 0
    fi
    printf '%s\n' "$simulation"
    if ! review_removals "$simulation"; then
        warn "计划涉及受保护的软件包或其他操作，已取消自动移除。"
        return 0
    fi
    confirm "确认按上述计划卸载依赖？" || { info "已跳过依赖清理。"; return 0; }
    if apt_is_busy || ! current="$(LC_ALL=C apt-get -s autoremove 2>&1)" || [[ "$current" != "$simulation" ]]; then
        warn "APT 正忙、无法模拟或卸载计划已变化，已取消卸载。"
        return 1
    fi
    execute_reviewed_removal "$current" autoremove || { warn "依赖清理未完成。"; return 1; }
    log "无用依赖清理完成。"
}

report_apt_index_policy() {
    printf '\n'
    info "已保留 /var/lib/apt/lists 中的索引，未执行 apt-get update。"
}

review_model_plugin() {
    local pkg=docker-model-plugin pkg_state rc simulation current_simulation
    if pkg_state="$(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null)"; then
        [[ "$pkg_state" == installed ]] || return 0
    else
        rc=$?
        (( rc == 1 )) && return 0
        warn "无法查询插件状态：$pkg"
        return 1
    fi

    ui_title "Docker 可选插件" "Model Runner"
    printf '  %s\n' "如需在本机运行 AI 模型，请保留 $pkg。" \
                  "Docker 核心、Buildx 和 Compose 会保留。"
    printf '\n'
    if apt_is_busy; then
        warn "APT 或 dpkg 正忙或锁状态不明，已跳过 $pkg。"
        return 1
    fi
    if ! confirm "先预览 $pkg 的卸载计划？"; then
        info "保留 $pkg。"
        return 0
    fi
    if ! simulation="$(LC_ALL=C apt-get -s purge "$pkg" 2>&1)"; then
        warn "$pkg 卸载模拟失败，已跳过。"
        printf '%s\n' "$simulation"
        return 1
    fi
    printf '%s\n' "$simulation"
    if ! review_removals "$simulation" "$pkg"; then
        warn "未能确认计划只卸载 $pkg，已取消卸载。"
        return 1
    fi
    if ! confirm "按计划卸载 $pkg 并清除软件包配置？"; then
        info "保留 $pkg。"
        return 0
    fi
    if apt_is_busy; then
        warn "APT 或 dpkg 正忙或锁状态不明，已取消卸载 $pkg。"
        return 1
    fi
    # 再次模拟并核对删除清单，避免按过期预览执行 purge。
    if ! current_simulation="$(LC_ALL=C apt-get -s purge "$pkg" 2>&1)"; then
        warn "$pkg 执行前重新模拟失败，已取消卸载。"
        printf '%s\n' "$current_simulation"
        return 1
    fi
    if [[ "$current_simulation" != "$simulation" ]]; then
        warn "$pkg 确认后 APT 删除计划已变化，已取消卸载。"
        printf '%s\n' "$current_simulation"
        return 1
    fi
    if ! execute_reviewed_removal "$current_simulation" purge "$pkg"; then
        warn "$pkg 卸载失败，请检查 APT 输出。"
        return 1
    fi
    log "$pkg 已卸载。"
}

review_optional_packages() {
    local failed=0
    review_model_plugin || failed=1
    echo
    ui_section "已安装的开发组件" "仅列出，不自动卸载"
    dpkg-query -W -f='${binary:Package}\t${Version}\n' \
        'gcc*' 'g++*' 'make' 'linux-headers*' 2>/dev/null || true
    printf '  %s\n' "驱动编译或 DKMS 可能用到 GCC、G++ 和内核头文件。"
    return "$failed"
}

clean_journal() {
    local days="$1"

    echo
    ui_section "systemd 历史日志" "保留最近 $days 天"
    printf '  %s\n' "仅按时间清理，空间占用不会缩短保留期。"

    if command -v journalctl >/dev/null 2>&1; then
        if timeout -k 5 180 journalctl --vacuum-time="${days}d"; then
            log "系统历史日志清理完成。"
        else
            warn "日志清理部分失败。"
            return 1
        fi
    else
        warn "未检测到 journalctl，跳过。"
        return 1
    fi
}

clean_temp() {
    local dir
    local -a exclude=()
    command -v systemd-tmpfiles >/dev/null || { warn "缺少 systemd-tmpfiles。"; return 1; }
    for dir in /var/tmp/{arinode-release.,xboard-apt.}* /tmp/systemd-private-* /var/tmp/systemd-private-*; do
        [[ -d "$dir" ]] || continue
        exclude+=("--exclude-prefix=$dir")
    done
    # 不能让本机 tmpfiles 规则间接删除未通过预览的文件。
    if [[ " ${retained_categories:-} " == *" logs "* ]]; then exclude+=(--exclude-prefix=/var/log); fi
    if [[ " ${retained_categories:-} " == *" crash "* || "${can_scan:-1}" == 0 ]]; then
        exclude+=(--exclude-prefix=/var/crash)
    fi
    printf '\n'
    ui_section "系统临时文件" "按本机 systemd-tmpfiles 规则处理"
    if timeout -k 5 300 systemd-tmpfiles --clean "${exclude[@]}"; then
        log "系统临时文件检查完成。"
    else
        warn "systemd-tmpfiles 执行失败。"
        return 1
    fi
}

deep_cleanup_preview() {
    ui_title "深度清理预览" "只读估算"
    local category days
    if [[ "${can_scan:-1}" == 0 || ! -x "$(type -P python3)" ]]; then
        retained_categories=" logs temp ari crash"
        warn "本机没有可用的 Python 3，以下文件会保留。"
        printf '          %s\n' "轮转日志、临时文件、临时目录和崩溃报告。" >&2
    else
        for category in logs temp crash; do
            case "$category" in logs|crash) days=3 ;; *) days=1 ;; esac
            scan_candidates "$category" "$days" preview || preview_failed=1
        done
        if [[ "${preview_failed:-0}" == 1 ]]; then
            warn "未完成预览的类别将保留，其余项目继续检查。"
        fi
    fi
    echo
    printf "  APT 下载缓存      可清理      约 %s\n" "$(format_size "$(get_path_size_bytes /var/cache/apt/archives)")"
    printf "  APT 软件索引      保留        约 %s\n" "$(format_size "$(get_path_size_bytes /var/lib/apt/lists)")"
    printf "  APT 二进制缓存    保留        约 %s\n" "$(format_size "$(( $(get_path_size_bytes /var/cache/apt/pkgcache.bin) + $(get_path_size_bytes /var/cache/apt/srcpkgcache.bin) ))")"

    printf '\n'
    ui_section "systemd 日志" "当前总占用，按时间清理"
    get_journal_size

    echo
    info "预览为当前估算，执行前会再次核验。直接回车取消清理。"
}

system_cleanup_execute() {
    local mode="$1" scheduled="${2:-0}" days="$3"
    local before after failed=0
    before="$(get_disk_used)" || before=""

    echo
    ui_section "正在清理系统文件"

    clean_apt || failed=1
    clean_journal "$days" || failed=1
    if [[ "$mode" != deep || ( "$can_scan" == 1 && " $retained_categories " != *" temp "* ) ]]; then
        clean_temp || failed=1
    fi
    if (( can_scan )); then
        if [[ "$mode" == deep ]]; then
            scan_candidates logs 3 apply || failed=1
            scan_candidates temp 1 apply || failed=1
        fi
        scan_candidates crash "$days" apply || failed=1
    elif [[ "$mode" == safe || "$scheduled" == 1 ]]; then
        warn "本机没有可用的 Python 3，保留需逐项核验的文件。"
    fi
    if (( preview_failed )); then failed=1; fi
    if [[ "$mode" == deep ]]; then
        if [[ "$scheduled" == 1 ]]; then
            info "定时任务已跳过无用依赖和 Docker 插件卸载。"
        else
            clean_apt_autoremove_review || failed=1
            review_optional_packages || failed=1
        fi
        report_apt_index_policy
    fi
    after="$(get_disk_used)" || after=""

    ui_title "清理结果"

    if [[ "$before" =~ ^[0-9]+$ && "$after" =~ ^[0-9]+$ ]]; then
        if (( before > after )); then
            log "根分区净释放 $(format_size "$((before-after))")"
        else
            ui_line 36 "[提示]" "  根分区占用没有明显减少。" >&2
        fi
    fi

    disk_usage || warn "无法读取根分区用量。"

    echo
    ui_section "服务状态" "只读检查"
    local unit_files
    unit_files="$(timeout -k 5 60 systemctl list-unit-files 2>/dev/null || true)"

    if grep -q '^ssh\.service' <<< "$unit_files"; then
        ui_field "SSH 服务    " "$(timeout -k 5 60 systemctl is-active ssh 2>/dev/null || true)"
    elif grep -q '^sshd\.service' <<< "$unit_files"; then
        ui_field "SSH 服务    " "$(timeout -k 5 60 systemctl is-active sshd 2>/dev/null || true)"
    else
        info "未找到 SSH 服务单元。"
    fi

    if grep -q '^docker\.service' <<< "$unit_files"; then
        ui_field "Docker 服务 " "$(timeout -k 5 60 systemctl is-active docker 2>/dev/null || true)"
    else
        info "未找到 Docker 服务单元。"
    fi

    if grep -q '^arinode\.service' <<< "$unit_files"; then
        ui_field "AriNode 服务" "$(timeout -k 5 60 systemctl is-active arinode 2>/dev/null || true)"
    fi

    if (( failed )); then
        warn "部分项目未完成或因安全检查未通过而跳过，请查看上方提示。"
        return 1
    fi
    if (( can_scan )); then
        log "系统清理任务完成。"
    else
        log "可执行的清理项目已完成，无法核验的文件已保留。"
    fi
}

system_cleanup() {
    local mode="$1"
    local scheduled="${2:-0}"
    # 预览和执行共用本轮保留列表，返回菜单后自动清空。
    local days retained_categories="" preview_failed=0 can_scan=1
    [[ -x "$(type -P python3)" ]] || can_scan=0

    if [[ "$mode" == "safe" ]]; then
        days=7

        ui_title "安全清理" "不卸载软件"
        ui_field "下载缓存" "清空 APT 下载缓存，保留软件索引和二进制缓存"
        ui_field "过期文件" "清理超过 7 天的 systemd 历史日志和崩溃报告"
        ui_field "临时文件" "按本机 systemd-tmpfiles 规则处理"
        printf '\n'
        ui_section "保留范围"
        printf '  %s\n' "当前内核、已安装的软件、Docker 容器、镜像和数据卷。" \
                      "不主动扫描业务目录。请将长期数据放在临时目录之外。"
    else
        days=3

        ui_title "深度清理" "系统文件"
        ui_field "下载缓存 " "清空 APT 下载缓存，保留索引和二进制缓存"
        ui_field "超过 3 天" "systemd 历史日志、轮转日志和崩溃报告"
        ui_field "超过 1 天" "/tmp 和 /var/tmp 下的普通文件、空目录及部分应用临时目录"
        ui_field "系统规则 " "系统临时文件另按本机 systemd-tmpfiles 规则处理"
        if [[ "$scheduled" == "1" ]]; then
            ui_field "软件卸载 " "定时任务不卸载软件包"
        else
            ui_field "另行确认 " "无用依赖和 Model Runner 插件先模拟，确认后才卸载"
        fi
        printf '\n'
        ui_section "保留范围"
        printf '  %s\n' "当前内核、必要软件、活动日志、SSH 密钥、账户和网络配置" \
                      "临时目录外的应用配置、证书和业务文件" \
                      "Docker 引擎、CLI、Buildx、Compose 和 containerd" \
                      "Docker 容器、镜像、数据卷和业务目录" \
                      "GCC、G++ 和内核头文件不会自动卸载。"
        ui_line '1;33' '[注意]' '  临时目录中的文件可能被删除，请先移走需要长期保存的数据。'
    fi

    if apt_is_busy; then
        warn "APT 或 dpkg 正忙，或暂时无法确认锁状态。"
        warn "处理缓存和卸载软件前会再次检查锁状态，其他项目照常检查。"
    fi

    if [[ "$scheduled" == "1" ]]; then
        info "按已保存的定时计划执行，无需交互确认。"
    elif [[ "$mode" == "deep" ]]; then
        deep_cleanup_preview || return 1
        echo
        if ! confirm "按预览执行深度清理？"; then
            ui_line 36 "[取消]" "  已返回，未执行清理。" >&2
            return 0
        fi
    else
        if ! confirm "开始安全清理？"; then
            ui_line 36 "[取消]" "  已返回，未执行清理。" >&2
            return 0
        fi
    fi

    run_with_cleanup_lock system_cleanup_execute "$mode" "$scheduled" "$days"
}

ui_container() {
    local details="${3#*$'\t'*$'\t'}"
    printf '  %s  /  %s  /  %s\n  ID    %s\n' "${details%%$'\t'*}" "$2" "${details#*$'\t'}" "$1"
}

# 只移除预览中记录的完整 ID，绝不对容器使用强制删除或 -v。
docker_stopped_container_list() {
    local rows row id status
    REVIEWED_CONTAINERS=()
    rows="$(docker_cli ps -a --no-trunc --filter status=created --filter status=exited \
        --filter status=dead --format $'{{.ID}}\t{{.State}}\t{{.Names}}\t{{.Image}}')" || return 1
    printf '  %s\n' '容器名 / 状态 / 镜像'
    while IFS= read -r row; do
        [[ -n "$row" ]] || continue
        IFS=$'\t' read -r id status _ <<< "$row"
        [[ "$id" =~ ^[a-f0-9]{64}$ && "$status" =~ ^(created|exited|dead)$ ]] || return 1
        REVIEWED_CONTAINERS+=("$id")
        ui_container "$id" "$status" "$row"
    done <<< "$rows"
}

remove_reviewed_containers() {
    local id state
    for id in "${REVIEWED_CONTAINERS[@]}"; do
        state="$(docker_cli container inspect --format '{{.State.Status}}' "$id")" || return 1
        [[ "$state" =~ ^(created|exited|dead)$ ]] || { warn "容器状态变化，停止删除。"; return 1; }
        docker_cli container rm "$id" || return 1
    done
}

docker_container_list() {
    echo
    ui_section "已停止的容器" "created / exited / dead"
    docker_stopped_container_list
}

docker_dangling_images() {
    echo
    ui_section "悬空镜像" "无标签且没有容器引用"
    if ! docker_cli image ls --filter dangling=true \
        --format 'table {{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}' \
        2>/dev/null; then
        warn "无法读取悬空镜像列表。"
        return 1
    fi
}

docker_all_images() {
    echo
    ui_section "当前全部镜像" "仅清理没有容器引用的镜像"
    if ! docker_cli image ls \
        --format 'table {{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}' \
        2>/dev/null; then
        warn "无法读取 Docker 镜像列表。"
        return 1
    fi
}

docker_network_list() {
    local ids id row full name driver scope used ingress config
    local details='{{.Name}} {{.Driver}} {{.Scope}} {{with .Containers}}{{len .}}{{else}}0{{end}} {{.Ingress}} {{.ConfigOnly}}'
    REVIEWED_NETWORKS=()
    info "仅列出空闲的本机自定义网络，保留内置、集群和纯配置网络。"
    ids="$(docker_cli network ls -q --no-trunc --filter type=custom)" || return 1
    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        [[ "$id" =~ ^[a-zA-Z0-9]{12,64}$ ]] || return 1
        # 兼容网络检查模板中的 Id / ID 两种拼写。必须与预览中的完整 ID 相同。
        if ! row="$(docker_cli network inspect --format "{{.Id}} $details" "$id" 2>/dev/null)" ||
                [[ "$row" != "$id "* ]]; then
            row="$(docker_cli network inspect --format "{{.ID}} $details" "$id")" || return 1
        fi
        read -r full name driver scope used ingress config <<< "$row" || return 1
        [[ "$full" == "$id" && "$used" =~ ^[0-9]+$ && "$ingress" =~ ^(true|false)$ &&
           "$config" =~ ^(true|false)$ && "$row" != *$'\n'* ]] || return 1
        case "$name" in bridge|none|host|ingress|docker_gwbridge) continue ;; esac
        if [[ "$scope" == local && "$used" == 0 && "$ingress" == false && "$config" == false ]]; then
            printf '  网络  %s    驱动  %s\n  ID    %s\n' "$name" "$driver" "$id"
            REVIEWED_NETWORKS+=("$id")
        fi
    done <<< "$ids"
}

remove_reviewed_networks() {
    local id
    for id in "${REVIEWED_NETWORKS[@]}"; do
        docker_cli network rm "$id" || return 1
    done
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
    warn "容器内未挂载到外部存储的数据将随容器一起删除。"

    if ! confirm "删除以上已停止的容器？"; then
        ui_line 36 "[取消]" "  已返回，未执行清理。" >&2
        return 0
    fi

    if remove_reviewed_containers; then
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
    remember_images || return 1
    if ! docker_dangling_images; then
        warn "无法完整预览悬空镜像，取消清理。"
        return 1
    fi

    if ! confirm "确认清理悬空镜像？"; then
        ui_line 36 "[取消]" "  已返回，未执行清理。" >&2
        return 0
    fi

    check_images_unchanged || return 1
    if docker_cli image prune -f; then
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
    remember_images || return 1
    if ! docker_all_images; then
        warn "无法完整预览 Docker 镜像，取消清理。"
        return 1
    fi

    echo
    warn "所有未被容器引用的镜像都将删除，包括带标签的镜像。"
    warn "下次创建容器时可能需要重新下载镜像。"

    if ! confirm "确认清理未使用镜像？"; then
        ui_line 36 "[取消]" "  已返回，未执行清理。" >&2
        return 0
    fi

    check_images_unchanged || return 1
    if docker_cli image prune -a -f; then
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
    ui_section "构建缓存" "当前选定的 Builder"
    if ! builder_usage; then
        warn "无法读取当前 Builder 的构建缓存，取消清理。"
        return 1
    fi

    warn "只处理当前选定的 Builder，其他构建器的缓存会保留。"
    if ! confirm "清理当前 Builder 的全部未使用缓存？"; then
        ui_line 36 "[取消]" "  已返回，未执行清理。" >&2
        return 0
    fi

    if builder_cleanup; then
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
    ui_line 36 "[提示]" "  只删除没有容器连接的网络。" >&2

    if ! confirm "确认清理未使用网络？"; then
        ui_line 36 "[取消]" "  已返回，未执行清理。" >&2
        return 0
    fi

    if remove_reviewed_networks; then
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
    local failed=0

    ui_title "未使用的 Docker 数据卷" "只读检查"

    if ! volumes="$(docker_cli volume ls -qf dangling=true 2>/dev/null)"; then
        warn "无法读取数据卷列表，未能确认哪些卷没有被引用。"
        return 1
    fi

    if [[ -z "$volumes" ]]; then
        log "没有发现未使用的数据卷。"
        return
    fi

    echo
    ui_line 36 "[提示]" "  以下数据卷当前没有容器引用。" >&2
    echo

    while IFS= read -r volume; do
        [[ -z "$volume" ]] && continue

        mountpoint="$(docker_cli volume inspect -f '{{.Mountpoint}}' "$volume" 2>/dev/null)" ||
            { warn "无法检查卷：$volume"; failed=1; continue; }
        size="未知"
        if [[ "$mountpoint" == /* && "$mountpoint" != / && -d "$mountpoint" && ! -L "$mountpoint" ]]; then
            size="$(timeout -k 2 60 du -shx -- "$mountpoint" 2>/dev/null)" || size="未知"
            size="${size%%$'\t'*}"
        fi

        ui_field "数据卷名" "$volume"
        ui_field "占用空间" "$size"
        ui_field "存储路径" "${mountpoint:-未知}"
        ui_rule

        found=1
    done <<< "$volumes"

    if (( found == 1 )); then
        echo
        ui_line 36 "[提示]" "  本次仅检查，所有数据卷均已保留。" >&2
        warn "没有容器引用的卷仍可能存有数据库或历史业务数据。"
    fi
    return "$failed"
}

# ==================================================
# Docker 综合清理预览
# ==================================================

docker_comprehensive_preview() {
    local image_id image_tag container_id container_state container_id_output image_list_output dangling_output inspect_incomplete=0 preview_failed=0
    local state_row
    local -a all_container_ids=()
    local -A used_ids=()

    ui_section "预览清单" "尚未执行删除"

    echo
    ui_section "[1/5]  已停止的容器" "created / exited / dead"
    if ! docker_stopped_container_list; then
        warn "无法完整读取停止状态容器列表。"
        preview_failed=1
    fi

    echo
    ui_section "[2/5]  悬空镜像"
    if dangling_output="$(docker_cli image ls -f dangling=true --format 'table {{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}' 2>/dev/null)"; then
        printf '%s\n' "$dangling_output"
    else
        warn "无法读取悬空镜像列表。"
        preview_failed=1
    fi

    echo
    ui_section "[3/5]  未使用的镜像" "按移除停止容器后的引用关系估算"

    # 综合清理会先删除 created/exited/dead 容器。
    # 预览时检查全部容器，仅把清理后仍会保留的容器所引用镜像列为已使用。
    if container_id_output="$(docker_cli ps -aq 2>/dev/null)"; then
        if [[ -n "$container_id_output" ]]; then
            mapfile -t all_container_ids <<< "$container_id_output"
        fi
    else
        inspect_incomplete=1
    fi

    for container_id in "${all_container_ids[@]}"; do
        [[ -n "$container_id" ]] || continue
        if ! state_row="$(docker_cli container inspect --format '{{.State.Status}} {{.Image}}' "$container_id")"; then
            inspect_incomplete=1
            continue
        fi
        read -r container_state image_id <<< "$state_row"
        [[ "$image_id" =~ ^sha256:[0-9a-f]{64}$ && -n "$container_state" ]] || { inspect_incomplete=1; continue; }
        case "$container_state" in
            created|exited|dead) continue ;;
        esac
        used_ids["${image_id#sha256:}"]=1
    done

    local unused_found=0
    if (( inspect_incomplete == 1 )); then
        warn "未能核实所有容器的镜像引用，无法列出待清理镜像。"
        preview_failed=1
    elif ! image_list_output="$(docker_cli image ls --no-trunc --format $'{{.ID}}\t{{.Repository}}:{{.Tag}}' 2>/dev/null)"; then
        warn "无法读取 Docker 镜像列表，跳过未使用镜像预览。"
        preview_failed=1
    else
        while IFS=$'\t' read -r image_id image_tag; do
            [[ -z "$image_id" ]] && continue
            image_id="${image_id#sha256:}"
            [[ "$image_id" =~ ^[a-f0-9]{64}$ ]] || { preview_failed=1; continue; }

            if [[ -z "${used_ids[$image_id]+x}" ]]; then
                printf '  ID    %s\n  标签  %s\n' "$image_id" "$image_tag"
                unused_found=1
            fi
        done <<< "$image_list_output"

        if (( unused_found == 0 )); then
            printf '  %s\n' "未发现可清理的镜像。"
        fi
    fi

    echo
    ui_section "[4/5]  构建缓存" "当前选定的 Builder"
    if ! builder_usage; then
        warn "无法读取当前 Builder 的构建缓存。"
        preview_failed=1
    fi

    echo
    ui_section "[5/5]  未使用的网络"
    if ! docker_network_list; then
        warn "无法读取未使用网络列表。"
        preview_failed=1
    fi

    echo
    ui_section "数据卷" "全部保留"
    return "$preview_failed"
}

# ==================================================
# Docker 综合清理
# ==================================================

docker_comprehensive_cleanup_execute() {
    local failed=0

    echo
    ui_section "开始执行 Docker 综合清理"

    echo
    ui_section "[1/5]  移除已停止的容器"
    if remove_reviewed_containers; then
        log "停止状态容器清理完成。"
    else
        warn "停止状态容器清理失败。"
        return 1
    fi

    echo
    ui_section "[2/5]  清理悬空镜像"
    if docker_cli image prune -f; then
        log "悬空镜像清理完成。"
    else
        warn "悬空镜像清理失败。"
        failed=1
    fi

    echo
    ui_section "[3/5]  清理未使用的镜像"
    if docker_cli image prune -a -f; then
        log "未使用镜像清理完成。"
    else
        warn "未使用镜像清理失败。"
        failed=1
    fi

    echo
    ui_section "[4/5]  清理当前 Builder 的未使用缓存"
    if builder_cleanup; then
        log "当前 Builder 的构建缓存清理完成。"
    else
        warn "当前 Builder 的构建缓存清理失败。"
        failed=1
    fi

    echo
    ui_section "[5/5]  清理未使用的网络"
    if remove_reviewed_networks; then
        log "未使用网络清理完成。"
    else
        warn "未使用网络清理失败。"
        failed=1
    fi

    echo
    ui_section "清理后的空间占用" "Docker"
    docker_cli system df || failed=1

    if (( failed == 0 )); then
        log "Docker 综合清理全部步骤完成。"
        return 0
    fi
    warn "Docker 综合清理有步骤失败或被跳过，请检查上方日志。"
    return 1
}

docker_comprehensive_cleanup_locked() {
    remember_images || return 1
    ui_title "Docker 综合清理" "深度模式"

    if ! docker_comprehensive_preview; then
        warn "预览不完整，综合清理已取消。"
        return 1
    fi

    printf '\n'
    ui_section "执行前确认"
    ui_field "清理范围" "已停止的容器、悬空镜像和未使用的镜像"
    printf '              %s\n' "当前 Builder 的全部未使用缓存、未使用的网络"
    ui_field "保留范围" "运行中的容器、仍被引用的镜像和所有数据卷"
    printf '              %s\n' "宿主机业务目录和项目文件"
    printf '\n'
    warn "停止容器内未挂载到外部存储的数据会随容器一起删除。"
    warn "删除镜像后，下次使用时可能需要重新下载。"
    printf '\n'
    if ! confirm "执行以上 5 项 Docker 清理？"; then
        ui_line 36 "[取消]" "  已返回，未执行清理。" >&2
        return 0
    fi

    check_images_unchanged || return 1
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
    docker_cli image prune -f || { warn "悬空镜像清理失败。"; failed=1; }
    builder_select && builder_cleanup || { warn "当前 Builder 的构建缓存清理失败。"; failed=1; }
    docker_network_list && remove_reviewed_networks || { warn "未使用网络清理失败。"; failed=1; }

    echo
    ui_section "定时清理后的空间占用" "Docker"
    docker_cli system df || failed=1
    if (( failed == 0 )); then
        log "定时 Docker 清理完成（保留全部容器、带标签未使用镜像及数据卷）。"
        return 0
    fi
    warn "定时 Docker 清理有步骤失败。"
    return 1
}

docker_scheduled_cleanup() {
    ui_title "Docker 定时清理"
    ui_field "清理范围" "悬空镜像、当前 Builder 的全部未使用缓存、未使用网络"
    ui_field "保留范围" "所有容器（含已停止的容器）、带标签的镜像和全部数据卷"
    printf '\n'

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
    local choice
    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true

        ui_title "Docker 清理" "保留全部数据卷"
        ui_section "单项清理"
        ui_item 1 "已停止的容器      删除后，容器内未挂载的数据会丢失"
        ui_item 2 "悬空镜像          清理无标签且无容器引用的镜像"
        ui_item 3 "未使用的镜像      包括带标签但无容器引用的镜像"
        ui_item 4 "构建缓存          清理当前 Builder 的未使用缓存"
        ui_item 5 "未使用的网络      仅清理无容器连接的本机自定义网络"
        printf '\n'
        ui_section "检查与综合清理"
        ui_item 6 "检查数据卷        只读查看未使用的卷、大小和路径"
        ui_item 7 "综合清理          先预览，再依次执行第 1 至 5 项"
        ui_rule
        ui_item 0 "返回主菜单"
        printf '\n'

        if ! read -r -p "  ${UI_PICK}请选择 [0-7]${UI_END} > " choice; then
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
                if check_docker; then docker_check_volumes || warn "数据卷信息不完整。"; fi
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
                warn "请输入 0 至 7 之间的编号。"
                sleep 1
                ;;
        esac
    done
}

# ==================================================
# Docker 占用空间分析
# ==================================================

docker_space_analysis() {
    local failed=0
    check_docker || return 1

    ui_title "Docker 空间分析" "只读检查"

    echo
    ui_section "空间概览"
    docker_cli system df || failed=1

    echo
    ui_section "占用明细"
    docker_cli system df -v || failed=1

    echo
    ui_section "容器"
    docker_cli ps -a --size \
        --format 'table {{.Names}}\t{{.Status}}\t{{.Size}}' || failed=1

    echo
    ui_section "镜像"
    docker_cli image ls \
        --format 'table {{.Repository}}\t{{.Tag}}\t{{.Size}}' || failed=1

    echo
    ui_section "数据卷"
    docker_cli volume ls || failed=1

    echo
    ui_section "构建缓存"
    builder_usage || failed=1

    echo
    (( !failed )) || { warn "Docker 分析有项目未能读取。"; return 1; }
    log "Docker 空间分析完成。"
    ui_line 36 "[提示]" "  本次仅统计空间占用，未删除任何数据。" >&2
}

# ==================================================
# 系统信息
# ==================================================

show_system_info() {
    [[ -t 1 ]] && clear 2>/dev/null || true

    ui_title "系统及磁盘信息" "只读检查"
    ui_field "系统版本" "$OS_NAME"
    ui_field "系统架构" "$ARCH"
    ui_field "内核版本" "$(uname -r)"
    ui_field "主机名称" "$(hostname)"
    ui_field "运行时间" "$(uptime -p 2>/dev/null || uptime)"

    echo
    ui_section "CPU"
    if command -v nproc >/dev/null 2>&1; then
        ui_field "CPU 核数" "$(nproc)"
    fi
    if command -v lscpu >/dev/null 2>&1; then
        lscpu | grep -E 'Model name|Architecture|CPU\(s\)|型号名称' | head -8 || true
    fi

    echo
    ui_section "内存"
    free -h || warn "无法读取内存信息。"

    echo
    ui_section "磁盘分区"
    df -hT

    echo
    ui_section "APT 下载缓存"
    timeout -k 3 60 du -shx /var/cache/apt/archives 2>/dev/null || true

    echo
    ui_section "临时目录"
    timeout -k 3 60 du -shx /tmp /var/tmp 2>/dev/null || true

    echo
    ui_section "根目录下的空间占用" "仅统计一级目录"
    info "正在统计目录大小，磁盘较大时可能需要稍等。"
    timeout -k 5 120 du -xhd1 / 2>/dev/null | sort -h || warn "根目录统计超时或不完整。"

    show_top_files /var/tmp 10
    show_top_files /var/log 10

    echo
    ui_section "系统日志"
    printf '  %s\n' "systemd 日志当前占用"
    get_journal_size

    echo
    ui_section "Docker 状态"
    if command -v docker >/dev/null 2>&1; then
        if check_docker; then
            docker_cli version --format 'Docker 版本：{{.Server.Version}}' 2>/dev/null || true
            docker_cli system df || warn "无法读取 Docker 空间信息。"
        else
            warn "Docker 已安装，但未能确认本机服务状态。"
        fi
    else
        info "未安装 Docker。"
    fi

    echo
    ui_rule
}

# ==================================================
# 定时清理管理（systemd timer）
# ==================================================

SCHEDULE_UNIT_PREFIX="sys-clean-sched"
SCHEDULE_LOG_DIR="/var/log/sys-clean"

ensure_schedule_log_dir() {
    local owner
    [[ -d /var/log && ! -L /var/log && ! -L /var ]] || { err "/var/log 路径异常。"; return 1; }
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
    local mode
    mode="$(stat -c %a -- "$SCHEDULE_LOG_DIR")" || return 1
    [[ "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 0022) == 0 )) ||
        { err "日志目录可由其他用户修改，已停止写入。"; return 1; }
    # 不扩大已有私有目录的权限。
    if (( (8#$mode & 0007) != 0 )); then chmod o-rwx -- "$SCHEDULE_LOG_DIR" || return 1; fi
}

validate_schedule_log_file() {
    local file="$1"
    if [[ -L "$file" || ( -e "$file" && ! -f "$file" ) ]]; then
        err "定时任务日志路径不是普通文件或是符号链接，拒绝访问：$file"
        return 1
    fi
    if [[ -e "$file" ]]; then
        local mode
        mode="$(stat -c %a -- "$file")" &&
            [[ -O "$file" && "$(stat -c %h -- "$file")" == 1 && "$mode" =~ ^[0-7]{3,4}$ ]] &&
            (( (8#$mode & 0022) == 0 )) || { err "日志所有者、权限或硬链接数量异常：$file"; return 1; }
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
        docker) echo "Docker 定时清理（悬空镜像、构建缓存及未使用网络）" ;;
        safe-docker) echo "安全清理 + Docker 定时清理（悬空镜像、构建缓存及未使用网络）" ;;
        deep-docker) echo "深度清理 + Docker 定时清理（悬空镜像、构建缓存及未使用网络）" ;;
        *) echo "未知任务类型" ;;
    esac
}

valid_script_path() {
    local file="$1" part="$1" mode
    [[ "$file" =~ ^/[a-zA-Z0-9/._+-]+$ && -f "$file" && ! -L "$file" ]] || return 1
    while [[ "$part" != / ]]; do
        [[ ! -L "$part" && -O "$part" ]] || return 1
        mode="$(stat -c %a -- "$part")" || return 1
        [[ "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 0022) == 0 )) || return 1
        part="${part%/*}"
        [[ -n "$part" ]] || break
    done
}

# 新建与删除共用单元锁。只回收本次写入的文件，删除时尽量恢复原启用/运行状态。
finish_unit_transaction() {
    local rc=$? failed=0 ext path
    trap - EXIT
    trap '' HUP TERM INT
    if (( !done_ok )); then
        if [[ "$operation" == create ]]; then
            if (( enabling )); then
                timeout -k 5 60 systemctl disable --now "$unit.timer" >/dev/null 2>&1 || failed=1
            fi
            for ext in timer service; do
                path="$unit_dir/$unit.$ext"
                if [[ -f "$stage/$unit.$ext" && "$path" -ef "$stage/$unit.$ext" && ! -L "$path" ]]; then
                    rm -f -- "$path" || failed=1
                fi
            done
        else
            for ext in service timer; do
                path="$unit_dir/$unit.$ext"
                if [[ -f "$stage/$unit.$ext" ]]; then
                    if [[ ! -e "$path" && ! -L "$path" ]]; then
                        ln -T -- "$stage/$unit.$ext" "$path" || failed=1
                    elif [[ ! "$path" -ef "$stage/$unit.$ext" || -L "$path" ]]; then
                        failed=1
                    fi
                fi
            done
        fi
        if (( changed )); then
            timeout -k 5 60 systemctl daemon-reload || failed=1
            if [[ "$operation" == delete ]]; then
                if (( was_enabled )); then timeout -k 5 60 systemctl enable "$unit.timer" || failed=1; fi
                if (( was_active )); then timeout -k 5 60 systemctl start "$unit.timer" || failed=1; fi
            fi
        fi
        (( rc != 0 )) || rc=1
    fi
    if (( failed )); then
        err "定时任务恢复未完成，保留临时文件供核查：$stage"
        rc=1
    else
        rm -f -- "$stage/$unit.service" "$stage/$unit.timer" && rmdir -- "$stage" ||
            warn "未能完全清理单元临时目录：$stage"
    fi
    exit "$rc"
}

manage_unit() (
    local operation="$1" id="$2" schedule_mode="${3:-}" schedule_value="${4:-}" profile="${5:-}" persistent="${6:-}"
    local unit_dir=/etc/systemd/system unit="$SCHEDULE_UNIT_PREFIX-$id" stage script_path timer_schedule ext path state
    local changed=0 done_ok=0 enabling=0 was_enabled=0 was_active=0
    [[ "$id" =~ ^[0-9]{14}x{0,32}$ ]] || return 1
    acquire_lock "$SCHEDULE_LOCK_FILE" 10 || return 1
    [[ -d "$unit_dir" && ! -L "$unit_dir" && -O "$unit_dir" ]] || { err "systemd 目录异常。"; return 1; }
    if [[ "$operation" == create ]]; then
        if schedule_unit_exists "$id"; then err "编号已被占用，请重新创建。"; return 1; fi
        script_path="$(schedule_script_path)" && valid_script_path "$script_path" ||
            { err "请从 root 所有且组和其他人不可写的固定目录运行脚本，例如 /root/sys-clean-4.4.sh。"; return 1; }
        [[ "$profile" =~ ^(safe|deep|docker|safe-docker|deep-docker)$ ]] || return 1
        if [[ "$schedule_mode" == interval ]]; then
            [[ "$schedule_value" =~ ^[1-9][0-9]{0,5}(min|h|d)$ && "$persistent" == false ]] || return 1
            systemd-analyze timespan "$schedule_value" >/dev/null || return 1
            printf -v timer_schedule 'OnActiveSec=%s\nOnUnitActiveSec=%s' "$schedule_value" "$schedule_value"
        else
            [[ "$schedule_value" =~ ^[A-Za-z0-9*:\ -]+$ && "$persistent" == true ]] || return 1
            systemd-analyze calendar "$schedule_value" >/dev/null || return 1
            if [[ "$schedule_value" =~ ^[0-9]{4}- ]]; then
                local epoch now
                epoch="$(date -d "$schedule_value" +%s)" && now="$(date +%s)" && (( epoch > now )) ||
                    { warn "确认期间指定时间已过，已取消。"; return 1; }
            fi
            timer_schedule="OnCalendar=$schedule_value"
        fi
        ensure_schedule_log_dir || return 1
        validate_schedule_log_file "$SCHEDULE_LOG_DIR/$id.log" && validate_schedule_log_file "$SCHEDULE_LOG_DIR/$id.detail.log" || return 1
    elif [[ "$operation" == delete ]]; then
        for ext in timer service; do
            path="$unit_dir/$unit.$ext"
            [[ -f "$path" && ! -L "$path" && -O "$path" ]] ||
                { err "单元文件不完整或路径异常，拒绝删除：$path"; return 1; }
        done
        grep -Fxq "Environment=SYSCLEAN_TASK_ID=$id" "$unit_dir/$unit.service" &&
            grep -Fxq "Unit=$unit.service" "$unit_dir/$unit.timer" ||
            { err "单元内容不符合本脚本生成格式，保留原文件。"; return 1; }
        if schedule_log_task_is_active "$id"; then warn "服务运行中或状态不明，取消删除。"; return 1; fi
        state="$(timeout -k 5 60 systemctl is-enabled "$unit.timer" 2>/dev/null)" || :
        case "$state" in enabled) was_enabled=1 ;; disabled) ;; *) err "无法确认定时器启用状态。"; return 1 ;; esac
        state="$(timeout -k 5 60 systemctl show -p ActiveState --value "$unit.timer")" || return 1
        case "$state" in active) was_active=1 ;; inactive|failed) ;; *) warn "定时器状态不稳定。"; return 1 ;; esac
    else
        return 1
    fi

    stage="$(mktemp -d "$unit_dir/.sys-clean.XXXXXXXX")" || return 1
    trap 'finish_unit_transaction' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    if [[ "$operation" == create ]]; then
        cat >"$stage/$unit.service" <<EOF || return 1
[Unit]
Description=Linux VPS 系统清理定时任务 $id
After=local-fs.target

[Service]
Type=oneshot
Environment=SYSCLEAN_TASK_ID=$id
ExecStart=/bin/bash $script_path --scheduled $profile
StandardOutput=journal
StandardError=journal
EOF
        cat >"$stage/$unit.timer" <<EOF || return 1
[Unit]
Description=Linux VPS 系统清理计划 $id

[Timer]
$timer_schedule
Persistent=$persistent
AccuracySec=1s
RandomizedDelaySec=0
Unit=$unit.service

[Install]
WantedBy=timers.target
EOF
        chmod 0644 "$stage/$unit.service" "$stage/$unit.timer" || return 1
        changed=1
        for ext in service timer; do
            ln -T -- "$stage/$unit.$ext" "$unit_dir/$unit.$ext" || return 1
        done
        timeout -k 5 60 systemctl daemon-reload || return 1
        enabling=1
        timeout -k 5 60 systemctl enable --now "$unit.timer" && timeout -k 5 60 systemctl is-active --quiet "$unit.timer" || return 1
        done_ok=1
        log "定时任务创建成功：$id"
        info "日志保存在 $SCHEDULE_LOG_DIR/$id.log"
    else
        for ext in service timer; do
            ln -T -- "$unit_dir/$unit.$ext" "$stage/$unit.$ext" || return 1
        done
        changed=1
        timeout -k 5 60 systemctl disable --now "$unit.timer" || { err "未能停用定时器。"; return 1; }
        if schedule_log_task_is_active "$id"; then warn "服务已启动，取消删除。"; return 1; fi
        for ext in timer service; do
            path="$unit_dir/$unit.$ext"
            [[ "$path" -ef "$stage/$unit.$ext" && ! -L "$path" ]] && rm -- "$path" || return 1
        done
        timeout -k 5 60 systemctl daemon-reload || return 1
        done_ok=1
        log "定时任务 $id 已删除，摘要和详细日志保留在 $SCHEDULE_LOG_DIR。"
    fi
    return 0
)

schedule_choose_profile() {
    local choice
    ui_title "新建定时任务" "1/3  选择清理类型"
    ui_item 1 "安全清理"
    ui_item 2 "深度清理"
    ui_item 3 "Docker 清理"
    ui_item 4 "安全清理 + Docker 清理"
    ui_item 5 "深度清理 + Docker 清理"
    printf '\n'
    info "定时任务不会卸载软件，也不会删除容器和数据卷。"
    info "Docker 只清理悬空镜像、当前 Builder 的未使用缓存和空闲网络。"
    ui_rule
    ui_item 0 "返回定时清理管理"
    printf '\n'
    if ! read -r -p "  ${UI_PICK}请选择 [0-5]${UI_END} > " choice; then return 1; fi
    case "$choice" in
        0) return 1 ;;
        1) SCHEDULE_PROFILE="safe" ;;
        2) SCHEDULE_PROFILE="deep" ;;
        3) SCHEDULE_PROFILE="docker" ;;
        4) SCHEDULE_PROFILE="safe-docker" ;;
        5) SCHEDULE_PROFILE="deep-docker" ;;
        *) warn "编号无效，请选择 0 至 5。"; return 1 ;;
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
    ui_title "新建定时任务" "2/3  选择执行时间"
    ui_item 1 "仅一次            指定日期和时间"
    ui_item 2 "每天              指定时间"
    ui_item 3 "每周              指定星期和时间"
    ui_item 4 "每月              指定日期和时间"
    ui_item 5 "固定间隔          按分钟、小时或天重复执行"
    ui_rule
    ui_item 0 "返回定时清理管理"
    printf '\n'
    if ! read -r -p "  ${UI_PICK}请选择 [0-5]${UI_END} > " kind; then return 0; fi
    [[ "$kind" == "0" ]] && return 0

    case "$kind" in
        1)
            info "请输入未来的时间，格式为 YYYY-MM-DD HH:MM（24 小时制，输入 0 返回）。"
            if ! read -r -p "  ${UI_PICK}执行时间${UI_END} > " value; then return 0; fi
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
            info "使用 24 小时制，例如 04:30。输入 0 返回。"
            if ! read -r -p "  ${UI_PICK}每天执行时间 [HH:MM]${UI_END} > " value; then return 0; fi
            [[ "$value" == "0" ]] && return 0
            [[ "$value" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { warn "时间格式应为 00:00 至 23:59（24 小时制）。"; return 0; }
            calendar="*-*-* ${value}:00"
            ;;
        3)
            local weekday
            printf '  %s\n' '1 周一   2 周二   3 周三   4 周四   5 周五   6 周六   7 周日' '输入 0 返回。'
            if ! read -r -p "  ${UI_PICK}选择星期 [1-7]${UI_END} > " weekday; then return 0; fi
            [[ "$weekday" == "0" ]] && return 0
            case "$weekday" in
                1) weekday="Mon" ;; 2) weekday="Tue" ;; 3) weekday="Wed" ;;
                4) weekday="Thu" ;; 5) weekday="Fri" ;; 6) weekday="Sat" ;;
                7) weekday="Sun" ;; *) warn "星期选项无效。"; return 0 ;;
            esac
            info "使用 24 小时制，例如 04:30。输入 0 返回。"
            if ! read -r -p "  ${UI_PICK}每周执行时间 [HH:MM]${UI_END} > " value; then return 0; fi
            [[ "$value" == "0" ]] && return 0
            [[ "$value" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { warn "时间格式应为 00:00 至 23:59（24 小时制）。"; return 0; }
            calendar="${weekday} *-*-* ${value}:00"
            ;;
        4)
            local day
            if ! read -r -p "  ${UI_PICK}每月执行日期 [1-31，输入 0 返回]${UI_END} > " day; then return 0; fi
            [[ "$day" == "0" ]] && return 0
            [[ "$day" =~ ^([1-9]|[12][0-9]|3[01])$ ]] || { warn "日期应为 1-31。"; return 0; }
            info "使用 24 小时制，例如 04:30。输入 0 返回。"
            if ! read -r -p "  ${UI_PICK}每月执行时间 [HH:MM]${UI_END} > " value; then return 0; fi
            [[ "$value" == "0" ]] && return 0
            [[ "$value" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { warn "时间格式应为 00:00 至 23:59（24 小时制）。"; return 0; }
            calendar="*-*-${day} ${value}:00"
            if (( day > 28 )); then
                warn "遇到没有 ${day} 日的月份，任务会自动跳过。"
            fi
            ;;
        5)
            info "输入数字和单位，例如 30m（分钟）、6h（小时）或 1d（天）。"
            info "最短间隔为 5 分钟，建议至少 1 小时。输入 0 返回。"
            if ! read -r -p "  ${UI_PICK}执行间隔${UI_END} > " value; then return 0; fi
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
                warn "执行间隔不能少于 5 分钟。"
                return 0
            fi
            schedule_mode="interval"
            persistent="false"
            ;;
        *) warn "编号无效，请选择 0 至 5。"; return 0 ;;
    esac

    id="$(date +%Y%m%d%H%M%S)"
    while schedule_unit_exists "$id"; do
        (( ${#id} < 46 )) || { err "任务编号冲突过多。"; return 1; }
        id="${id}x"
    done
    ui_title "新建定时任务" "3/3  核对计划"
    if [[ "$schedule_mode" == "interval" ]]; then
        ui_field "执行计划" "每隔 ${value} 执行一次"
        ui_field "首次执行" "创建后等待一个完整间隔"
    else
        ui_field "执行计划" "$calendar"
    fi
    ui_field "清理类型" "$(schedule_profile_label "$SCHEDULE_PROFILE")"
    ui_field "系统时区" "$(timedatectl show -p Timezone --value 2>/dev/null || date +%Z)"
    if [[ "$SCHEDULE_PROFILE" == deep || "$SCHEDULE_PROFILE" == deep-docker ]]; then
        warn "定时深度清理会跳过依赖和 Docker 插件卸载。"
    fi
    if [[ "$SCHEDULE_PROFILE" == docker || "$SCHEDULE_PROFILE" == *-docker ]]; then
        warn "将清理悬空镜像、当前 Builder 的所有未使用缓存及未使用网络。"
        printf '          %s\n' '保留所有容器、带标签的镜像和全部数据卷。' >&2
    fi
    if [[ "$schedule_mode" == "interval" ]]; then
        warn "重启后重新计时。停机期间错过的任务不会补跑。"
    fi
    echo
    if confirm "确认创建此定时任务？"; then
        if [[ "$schedule_mode" == interval ]]; then calendar="$value"; fi
        manage_unit create "$id" "$schedule_mode" "$calendar" "$SCHEDULE_PROFILE" "$persistent" ||
            { err "创建定时任务失败，请检查上方错误。"; return 1; }
    else
        info "已取消创建。"
    fi
}

schedule_list() {
    local file id service calendar profile interval_value found=0 nullglob_was_set=0
    ui_title "定时清理任务"
    shopt -q nullglob && nullglob_was_set=1
    shopt -s nullglob
    for file in /etc/systemd/system/${SCHEDULE_UNIT_PREFIX}-*.timer; do
        [[ -f "$file" && ! -L "$file" ]] || continue
        id="${file##*/}"
        id="${id#${SCHEDULE_UNIT_PREFIX}-}"
        id="${id%.timer}"
        [[ "$id" =~ ^[0-9]{14}x{0,32}$ ]] || continue
        service="/etc/systemd/system/${SCHEDULE_UNIT_PREFIX}-${id}.service"
        calendar="$(awk -F= '$1 == "OnCalendar" { sub(/^[^=]*=/, ""); print; exit }' "$file" 2>/dev/null || true)"
        if [[ -z "$calendar" ]]; then
            interval_value="$(awk -F= '$1 == "OnUnitActiveSec" { sub(/^[^=]*=/, ""); print; exit }' "$file" 2>/dev/null || true)"
            calendar="每隔 ${interval_value:-未知} 执行一次"
        fi
        echo
        ui_field "任务编号" "$id"
        ui_field "执行计划" "${calendar:-未知}"
        profile=""
        if [[ -f "$service" && ! -L "$service" ]]; then
            profile="$(sed -nE 's/.*--scheduled[[:space:]]+(safe-docker|deep-docker|safe|deep|docker)([[:space:]]|$).*/\1/p' "$service" 2>/dev/null | head -n1 || true)"
        fi
        if [[ -n "$profile" ]]; then
            ui_field "清理类型" "$(schedule_profile_label "$profile")"
        else
            ui_field "清理类型" "未知，请检查服务文件"
        fi
        timeout -k 5 60 systemctl is-enabled "${SCHEDULE_UNIT_PREFIX}-${id}.timer" 2>/dev/null || true
        found=1
    done
    if (( nullglob_was_set == 0 )); then
        shopt -u nullglob
    fi
    if (( found == 0 )); then
        info "尚未配置定时清理任务。"
    fi
    echo
    timeout -k 5 60 systemctl list-timers --all --no-pager 2>/dev/null | grep "$SCHEDULE_UNIT_PREFIX" || true
}

schedule_delete() {
    local id
    schedule_list
    echo
    if ! read -r -p "  ${UI_PICK}要删除的任务编号 [回车取消]${UI_END} > " id; then return 0; fi
    [[ -n "$id" ]] || return 0
    [[ "$id" =~ ^[0-9]{14}x{0,32}$ ]] || { warn "任务编号格式不正确。"; return 0; }

    if ! schedule_unit_exists "$id"; then
        warn "没有找到该定时任务。"
        return 0
    fi
    if confirm "确认删除定时任务 ${id}？"; then
        manage_unit delete "$id" || { err "删除定时任务失败，请检查上方错误。"; return 1; }
    fi
}

schedule_view_logs() {
    local id logfile detail choice
    if [[ -e "$SCHEDULE_LOG_DIR" || -L "$SCHEDULE_LOG_DIR" ]]; then
        ensure_schedule_log_dir || return 1
    fi
    schedule_list
    echo
    if ! read -r -p "  ${UI_PICK}查看日志的任务编号 [输入 0 或回车返回]${UI_END} > " id; then return 0; fi
    [[ "$id" == "0" || -z "$id" ]] && return 0
    [[ "$id" =~ ^[0-9]{14}x{0,32}$ ]] || { warn "任务编号格式不正确。"; return 0; }
    logfile="${SCHEDULE_LOG_DIR}/${id}.log"
    detail="${SCHEDULE_LOG_DIR}/${id}.detail.log"
    validate_schedule_log_file "$logfile" || return 1
    validate_schedule_log_file "$detail" || return 1
    if [[ ! -f "$logfile" && ! -f "$detail" ]]; then
        warn "该任务尚无日志，或日志文件不存在。"
        return 0
    fi
    ui_title "执行日志" "$id"
    ui_item 1 "查看执行摘要      默认"
    ui_item 2 "查看最近一次执行的详细日志"
    ui_rule
    ui_item 0 "返回定时清理管理"
    printf '\n'
    if ! read -r -p "  ${UI_PICK}请选择 [0-2，默认 1]${UI_END} > " choice; then return 0; fi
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
                    LESSSECURE=1 less -FX -- "$detail" || cat -- "$detail"
                else
                    cat -- "$detail"
                fi
            else
                warn "暂无详细日志。"
            fi
            ;;
        0) return 0 ;;
        *) warn "编号无效，请选择 0、1 或 2。" ;;
    esac
}

schedule_log_task_is_active() {
    local task_id="$1" state
    [[ "$task_id" != manual ]] || return 1
    # Type=oneshot 执行过程中通常显示 activating。状态不明时保留日志。
    state="$(timeout -k 5 60 systemctl show -p ActiveState --value "$SCHEDULE_UNIT_PREFIX-$task_id.service" 2>/dev/null)" ||
        return 0
    case "$state" in inactive|failed) return 1 ;; *) return 0 ;; esac
}

schedule_log_cleanup_locked() {
    local mode="$1" file base task_id limit age now stamp size count=0 bytes=0 failed=0
    ensure_schedule_log_dir || return 1
    now="$(date +%s)" || return 1
    case "$mode" in summary) limit=90 ;; detail) limit=30 ;; all) limit=0 ;; *) return 1 ;; esac
    for file in "$SCHEDULE_LOG_DIR"/*.log; do
        [[ -f "$file" ]] || continue
        base="${file##*/}"
        [[ "$base" =~ ^(manual|[0-9]{14}x{0,32})\.(detail\.)?log$ ]] || continue
        task_id="${BASH_REMATCH[1]}"
        [[ "$mode" == summary && "$base" == *.detail.log ]] && continue
        [[ "$mode" == detail && "$base" != *.detail.log ]] && continue
        validate_schedule_log_file "$file" || { failed=1; continue; }
        stamp="$(stat -c '%Y %s' -- "$file")" || { failed=1; continue; }
        read -r age size <<< "$stamp"
        if (( limit && now-age <= limit*86400 )); then continue; fi
        if schedule_log_task_is_active "$task_id"; then info "任务运行中或状态未知，保留 $base"; continue; fi
        if [[ "$(stat -c '%Y %s' -- "$file")" == "$stamp" ]] && rm -- "$file"; then
            count=$((count+1))
            bytes=$((bytes+size))
        else
            warn "未能删除日志：$base"
            failed=1
        fi
    done
    info "已删除 $count 个历史日志，合计 $(format_size "$bytes")。"
    return "$failed"
}

schedule_log_cleanup() {
    run_with_cleanup_lock schedule_log_cleanup_locked "$1" || { warn "历史日志未完全清理。"; return 1; }
}

schedule_log_cleanup_menu() {
    local choice
    while true; do
        ui_title "清理历史日志" "仅限本工具的定时任务"
        ui_item 1 "清理摘要日志      仅删除超过 90 天的记录"
        ui_item 2 "清理详细日志      仅删除超过 30 天的记录"
        ui_item 3 "清理全部日志      保留正在执行的任务日志"
        ui_rule
        ui_item 0 "返回定时清理管理"
        printf '\n'
        if ! read -r -p "  ${UI_PICK}请选择 [0-3]${UI_END} > " choice; then return; fi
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
                ui_line '1;33' "[注意]" "  将删除本工具的全部历史摘要和详细日志，无法恢复。"
                printf '          %s\n' "正在执行的任务日志会保留。"
                if confirm "确认清理全部历史日志？"; then schedule_log_cleanup all; fi
                pause
                ;;
            0) return ;;
            *) warn "请输入 0 至 3 之间的编号。"; sleep 1 ;;
        esac
    done
}

schedule_menu() {
    local choice
    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true
        ui_title "定时清理管理"
        ui_item 1 "新建任务          选择清理类型和执行时间"
        ui_item 2 "查看任务          查看任务编号、计划和启用状态"
        ui_item 3 "删除任务          保留已有的执行日志"
        printf '\n'
        ui_item 4 "查看执行日志      查看执行摘要或最近一次详情"
        ui_item 5 "清理历史日志      按保留期限或全部清理"
        ui_rule
        ui_item 0 "返回主菜单"
        printf '\n'
        if ! read -r -p "  ${UI_PICK}请选择 [0-5]${UI_END} > " choice; then return; fi
        case "$choice" in
            1) schedule_create; pause ;;
            2) schedule_list; pause ;;
            3) schedule_delete; pause ;;
            4) schedule_view_logs; pause ;;
            5) schedule_log_cleanup_menu ;;
            0) return ;;
            *) warn "请输入 0 至 5 之间的编号。"; sleep 1 ;;
        esac
    done
}

# ==================================================
# 主菜单
# ==================================================

main_menu() {
    local choice
    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true

        ui_title "$SCRIPT_NAME" "v${SCRIPT_VERSION}"
        ui_field "系统版本" "$OS_NAME"
        ui_field "系统架构" "$ARCH"
        ui_field "内核版本" "$(uname -r)"
        disk_usage || warn "无法读取磁盘用量。"

        printf '\n'
        ui_section "清理空间"
        ui_item 1 "安全清理          清理缓存和过期文件，保留所有软件"
        ui_item 2 "深度清理          先预览，卸载依赖或插件另行确认"
        ui_item 3 "Docker 清理       选择清理对象，保留全部数据卷"
        printf '\n'
        ui_section "查看与管理"
        ui_item 4 "Docker 空间分析   只读查看镜像、容器、卷和构建缓存"
        ui_item 5 "系统及磁盘信息    查看系统资源、分区和大文件"
        ui_item 6 "定时清理管理      管理清理计划和执行日志"
        ui_rule
        ui_item 0 "退出"
        printf '\n'

        if ! read -r -p "  ${UI_PICK}请选择 [0-6]${UI_END} > " choice; then
            echo
            log "输入结束，已退出。"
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
                log "已退出，感谢使用。"
                exit 0
                ;;
            *)
                warn "请输入 0 至 6 之间的编号。"
                sleep 1
                ;;
        esac
    done
}

# ==================================================
# 定时任务摘要日志
# ==================================================

get_disk_used_percent() {
    df -P / | awk 'NR==2 {print $5}'
}

SYSCLEAN_SCHEDULED_SUMMARY_WRITTEN=0
SYSCLEAN_DETAIL_DRAFT=""

scheduled_preflight_exit_summary() {
    local rc="${1:-1}" task_id="${SYSCLEAN_TASK_ID:-manual}" profile="${SYSCLEAN_SCHEDULED_PROFILE:-unknown}"
    local started="${SYSCLEAN_SCHEDULED_STARTED:-}" now logfile label reason detail_log
    [[ -z "$SYSCLEAN_DETAIL_DRAFT" ]] || rm -f -- "$SYSCLEAN_DETAIL_DRAFT" || :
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
        echo "根分区净释放空间：无法统计"
        if [[ -s "$detail_log" ]]; then
            echo "此前保存的详细日志（可能为上次记录）：$detail_log"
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
    before="$(get_disk_used)" || before=""
    before_pct="$(get_disk_used_percent)" || before_pct=""
    profile_label="$(schedule_profile_label "$profile")"

    # 先在同目录写入新日志。中断时保留原详情，正常返回后再发布本次详情。
    SYSCLEAN_DETAIL_DRAFT="$(mktemp "$SCHEDULE_LOG_DIR/.detail.XXXXXXXX")" || return 1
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
            safe-docker|deep-docker)
                # 两项独立执行，各自复核安全条件，保留任一失败状态。
                system_cleanup "${profile%-docker}" 1 || status=$?
                docker_scheduled_cleanup || status=$?
                ;;
            *) err "定时任务清理类型无效：$profile"; status=2 ;;
        esac
        printf '\n任务退出码 %s\n' "$status"
    } >"$SYSCLEAN_DETAIL_DRAFT" 2>&1 || { err "无法写入执行详情。"; return 1; }
    validate_schedule_log_file "$detail_log" &&
        mv -fT -- "$SYSCLEAN_DETAIL_DRAFT" "$detail_log" || { err "无法保存执行详情。"; return 1; }
    SYSCLEAN_DETAIL_DRAFT=""

    finished="$(date '+%Y-%m-%d %H:%M:%S %Z')"
    after="$(get_disk_used)" || after=""
    after_pct="$(get_disk_used_percent)" || after_pct=""
    if [[ "$before" =~ ^[0-9]+$ && "$after" =~ ^[0-9]+$ ]]; then
        delta=$((before-after))
    else
        delta=""
    fi

    {
        echo "=================================================="
        echo "定时清理执行记录"
        echo "任务编号：$task_id"
        echo "执行时间：$started"
        echo "完成时间：$finished"
        echo "脚本版本：$SCRIPT_VERSION"
        echo "清理类型：$profile_label"
        if (( status == 0 )); then
            echo "执行状态：已完成"
        else
            echo "执行状态：异常退出（退出码 $status）"
        fi
        echo "根分区使用率：${before_pct:-未知} -> ${after_pct:-未知}"
        if [[ -z "$delta" ]]; then
            echo "根分区净变化：无法统计"
        elif (( delta > 0 )); then
            echo "根分区净释放空间：$(format_size "$delta")"
        elif (( delta < 0 )); then
            echo "磁盘占用增加：$(format_size "$((-delta))")"
        else
            echo "根分区净释放空间：0 B（或变化小于统计精度）"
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
    ui_title "$SCRIPT_NAME" "v${SCRIPT_VERSION}"
    printf '  bash %s [选项]\n\n' "${0##*/}"
    cat <<'EOF'
  不带参数运行时，进入主菜单。

  常用选项
    -h, --help            显示帮助
    -V, --version         显示版本
    --safe                安全清理，确认后执行
    --deep                深度清理，先预览再确认
    --scheduled PROFILE   供 systemd 调用，按计划执行，无需交互确认

  定时任务类型（PROFILE）
    safe          安全清理
    deep          深度清理，跳过依赖和可选插件卸载
    docker        清理悬空镜像、未使用的构建缓存和网络
    safe-docker   安全清理 + Docker 定时清理
    deep-docker   深度清理 + Docker 定时清理

  操作说明
    主菜单第 6 项可管理定时任务。定时清理不卸载软件。
    确认时输入 y 或 yes 继续，直接回车选择否。
    手动、定时和日志清理共用一把锁。深度清理保留 APT 索引。
    系统通过 /proc 核对占用。没有 Python 3 时保留需逐项核验的文件。
    深度清理保留 Buildx 和 Compose，仅可单独卸载 Model Runner 插件。
    只操作本机默认 Docker 服务和可核实的本机 Builder。
EOF
}

main() {
    # 帮助与参数校验无需 root，优先处理。
    case "${1:-}" in
        --version|-V)
            (( $# == 1 )) || exit 1
            printf '%s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
            exit 0
            ;;
        --help|-h)
            (( $# == 1 )) || exit 1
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
        --scheduled) ;;
        "") (( $# == 0 )) || { err "不能传入空参数。"; exit 1; } ;;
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
        if [[ ! "${SYSCLEAN_TASK_ID:-manual}" =~ ^(manual|[0-9]{14}x{0,32})$ ]]; then
            err "定时任务编号格式无效，拒绝将日志写入非预期路径。"
            exit 1
        fi

        SYSCLEAN_SCHEDULED_PROFILE="$2"
        SYSCLEAN_SCHEDULED_STARTED="$(date '+%Y-%m-%d %H:%M:%S %Z')"
        SYSCLEAN_SCHEDULED_FAILURE_REASON="环境检查失败"
        check_root
        acquire_lock "$CLEANUP_LOCK_FILE" 30 || exit 1
        CLEANUP_LOCK_HELD=1
        trap 'scheduled_preflight_exit_summary "$?"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        trap 'exit 129' HUP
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

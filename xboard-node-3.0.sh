#!/usr/bin/env bash
# Xboard-Node 安装与管理脚本
# 安装后使用：xbnode
# 适用：Debian、Ubuntu
# 依赖：Docker Engine、Docker Compose V2、Python3
set -Eeuo pipefail
umask 077
# Python 使用隔离模式。避免环境变量意外影响解析及归档。
unset CDPATH TAR_OPTIONS PYTHONPATH PYTHONHOME
readonly SCRIPT_VERSION="3.0"
# DNS 函数通过变量返回开关状态，避免命令替换吞掉交互提示。
CUSTOM_DNS_ENABLED="no"
REPO_URL="https://github.com/cedar2025/xboard-node.git"
REPO_BRANCH="compose"
IMAGE="ghcr.io/cedar2025/xboard-node:latest"
SERVICE="xboard-node"
CONTAINER="xboard-node"
DEFAULT_DIR="/root/xboard-node"
MANAGER_BIN="/usr/local/bin/xbnode"
MANAGER_CONFIG="/etc/xboard-node-manager.conf"
PROJECT_DIR="$DEFAULT_DIR"
SELF_PATH="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || realpath "${BASH_SOURCE[0]}")"
# -------------------- 基础函数 --------------------
# 仅用于终端显示，输入提示不插入颜色控制符。
ui_tty() { [[ -t 1 && ${TERM:-} != dumb && -z ${NO_COLOR:-} ]]; }
ui_text() {
    if [[ -n "$1" ]] && ui_tty; then
        printf '\033[%sm%s\033[0m' "$1" "$2"
    else
        printf '%s' "$2"
    fi
}
green()  { ui_text 32 "$*"; printf '\n'; }
yellow() { ui_text 33 "$*"; printf '\n'; }
red()    { { ui_text 31 "$*"; printf '\n'; } >&2; }
blue()   { ui_text 36 "$*"; printf '\n'; }

ui_heading() {
    ui_text "1;${2:-36}" "  $1"
    printf '\n'
    ui_text "${2:-36}" '  ────────────────────────────────────'
    printf '\n'
}
ui_field() {
    printf '  %s  ' "$1"
    ui_text "${3:-}" "$2"
    printf '\n'
}
ui_item() {
    local number
    printf -v number '  %2s.' "$1"
    ui_text '1;97' "$number"
    printf '%s\n' "$2"
}
# 两个汉字或四个英文字符的标签，续行与正文对齐。
ui_note() {
    local tone="$1" line
    ui_text "1;$tone" "  $2"
    ui_text "$tone" "  $3"
    printf '\n'
    shift 3
    for line in "$@"; do
        ui_text "$tone" "        $line"
        printf '\n'
    done
}
ui_main_items() {
    echo
    ui_item 1 "安装 / 初始化节点"
    ui_item 2 "启动节点"
    ui_item 3 "停止节点"
    ui_item 4 "重启节点"
    ui_item 5 "查看运行状态"
    ui_item 6 "查看实时日志"
    ui_item 7 "查看节点配置"
    ui_item 8 "编辑节点配置"
    ui_item 9 "自定义 DNS 解锁 IP"
    ui_item 10 "高级功能"
    ui_item 11 "卸载 $1"
    ui_item 0 "退出"
    echo
}
pause() {
    echo
    read -r -p "  按回车键继续…" _ || true
}

confirm_yes_default_yes() {
    local prompt="$1" answer
    read -r -p "  $prompt [Y/n]： " answer || return 2
    case "$answer" in
        ""|[Yy]|[Yy][Ee][Ss]) return 0 ;;
        [Nn]|[Nn][Oo]) return 1 ;;
        *) return 2 ;;
    esac
}

require_root() {
    if [[ "$EUID" -ne 0 ]]; then
        red "请使用 root 用户运行。"
        exit 1
    fi
}

require_docker() {
    command -v docker >/dev/null 2>&1 || {
        red "未检测到 Docker。"
        return 1
    }
    timeout --kill-after=5s 15s docker compose version >/dev/null 2>&1 || {
        red "未检测到 Docker Compose V2。"
        return 1
    }
    timeout --kill-after=5s 20s docker info >/dev/null 2>&1 || { red "Docker 服务不可用。"; return 1; }
}

# -------------------- 统一依赖检查 --------------------
require_tools() {
    local missing=()
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if ((${#missing[@]})); then
        red "缺少依赖：${missing[*]}"
        echo "请在使用相关操作前安装缺失的依赖。" >&2
        return 1
    fi
    return 0
}

check_dependencies() {
    require_tools git python3 openssl flock mktemp timeout || return 1
    require_docker || return 1
    green "依赖检查通过。"
    return 0
}

check_manager_config_file() {
    local file="$1" owner mode
    [[ -e "$file" || -L "$file" ]] || return 0
    if [[ -L "$file" || ! -f "$file" ]]; then
        red "管理器配置不是普通文件或为符号链接：$file"
        return 1
    fi
    owner="$(stat -c '%u' -- "$file" 2>/dev/null)" || return 1
    mode="$(stat -c '%a' -- "$file" 2>/dev/null)" || return 1
    if [[ "$owner" != 0 || ! "$mode" =~ ^[0-7]{3,4}$ || "$(stat -c '%h' -- "$file")" != 1 ]] || (( (8#$mode & 07177) != 0 )); then
        red "管理器配置必须由 root 所有且权限不宽于 600：$file"
        return 1
    fi
}

load_manager_config() {
    if [[ -e "$MANAGER_CONFIG" || -L "$MANAGER_CONFIG" ]]; then
        check_manager_config_file "$MANAGER_CONFIG" || return 1
        require_tools python3 || return 1
        PROJECT_DIR="$(python3 -I - "$MANAGER_CONFIG" <<'PY_MANAGER'
import pathlib, shlex, sys
try:
    values = shlex.split(pathlib.Path(sys.argv[1]).read_text(), comments=True, posix=True)
    if len(values) != 1 or not values[0].startswith("PROJECT_DIR="):
        raise ValueError("仅允许 PROJECT_DIR 配置")
    print(values[0].split("=", 1)[1])
except Exception as exc:
    sys.exit("管理器配置无效：" + str(exc))
PY_MANAGER
)" || return 1
    fi
    validate_project_path
}

save_manager_config() {
    local dir tmp
    dir="$(dirname "$MANAGER_CONFIG")"
    mkdir -p "$dir" || return 1
    [[ ! -L "$dir" && ! -L "$MANAGER_CONFIG" ]] || { red "拒绝写入符号链接管理器配置路径。"; return 1; }
    tmp="$(mktemp "$dir/.xboard-node-manager.XXXXXXXX")" || return 1
    if ! python3 -I -c 'import shlex,sys; print("PROJECT_DIR="+shlex.quote(sys.argv[1]))' "$PROJECT_DIR" > "$tmp" || ! chmod 600 "$tmp" || ! mv -fT -- "$tmp" "$MANAGER_CONFIG"; then
        rm -f -- "$tmp"
        red "保存管理器配置失败。"
        return 1
    fi
}

require_interactive_tty() {
    if [[ ! -t 0 ]] || ! ( : </dev/tty >/dev/tty ) 2>/dev/null; then
        red "此操作需要交互式终端（/dev/tty）；请直接在 SSH/终端会话中运行，不要使用无终端管道、CI 或 nohup。"
        return 1
    fi
}

compose() {
    (
        cd "$PROJECT_DIR" || exit 1
        if [[ "$1" == logs ]]; then
            docker compose -f compose.yml "$@"
        else
            timeout --kill-after=10s 180s docker compose -f compose.yml "$@"
        fi
    )
}

# 拒绝链接、管道、设备及其他用户可写的受管文件。
safe_regular() {
    local owner mode links
    [[ -f "$1" && ! -L "$1" ]] || return 1
    read -r owner mode links < <(stat -c '%u %a %h' -- "$1") || return 1
    [[ "$owner" == 0 && "$links" == 1 && "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 0022) == 0 ))
}

validate_project_path() {
    [[ "$PROJECT_DIR" == /* && "$PROJECT_DIR" != / && "$PROJECT_DIR" != *[[:cntrl:]]* ]] || {
        red "项目路径必须为非根绝对目录。"; return 1;
    }
    local canonical
    canonical="$(realpath -m -- "$PROJECT_DIR")" || return 1
    [[ "$canonical" == "$PROJECT_DIR" ]] || { red "项目路径包含符号链接或非规范路径：$PROJECT_DIR"; return 1; }
    # 不能把通用系统目录当成项目目录。
    case "$PROJECT_DIR" in /root|/etc|/usr|/var|/home|/opt|/tmp|/run|/bin|/sbin|/lib|/lib64|/dev|/proc|/sys) red "不安全的项目路径"; return 1;; esac
    local parent="$PROJECT_DIR" owner mode
    while [[ "$parent" != / ]]; do
        if [[ -e "$parent" ]]; then
            [[ -d "$parent" ]] || return 1
            read -r owner mode < <(stat -c '%u %a' -- "$parent") || return 1
            if [[ "$owner" != 0 || ! "$mode" =~ ^[0-7]{3,4}$ ]] || (( (8#$mode & 0022) != 0 )); then
                red "项目目录或上级路径非 root 所有或可被其他用户写入：$parent"
                return 1
            fi
        fi
        parent="$(dirname -- "$parent")" || return 1
    done
}

# Refuse nested mounts before recursively copying/removing content.
check_no_submounts() {
    python3 -I - "$1" <<'PY_NO_MOUNTS'
import pathlib,re,sys
root=pathlib.Path(sys.argv[1])
try:
    for line in pathlib.Path("/proc/self/mountinfo").read_text().splitlines():
        path=pathlib.Path(re.sub(r"\\([0-7]{3})",lambda m:chr(int(m[1],8)),line.split()[4]))
        if root == path or root in path.parents:
            raise SystemExit("拒绝操作独立挂载点："+str(path))
except OSError as exc: raise SystemExit(str(exc))
PY_NO_MOUNTS
}

# Docker name is not proof of ownership. Use immutable ID and Compose labels.
managed_container_id() {
    local id info
    id="$(timeout --kill-after=3s 15s docker inspect -f '{{.Id}}' "$CONTAINER" 2>/dev/null)" || {
        local names
        names="$(timeout --kill-after=3s 15s docker ps -a --format '{{.Names}}')" || return 1
        if grep -Fxq "$CONTAINER" <<< "$names"; then return 1; fi
        return 0
    }
    [[ "$id" =~ ^[a-f0-9]{64}$ ]] || return 1
    info="$(timeout --kill-after=3s 15s docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}|{{index .Config.Labels "com.docker.compose.service"}}' "$id")" || return 1
    [[ "$info" == "$PROJECT_DIR|$SERVICE" ]] || { red "同名容器不属于本项目，拒绝操作。"; return 1; }
    printf '%s\n' "$id"
}

check_service_definition() {
    compose config --format json | python3 -I -c 'import json,sys
try:
    s=json.load(sys.stdin)["services"][sys.argv[1]]
    if s.get("container_name")!=sys.argv[2] or s.get("image")!=sys.argv[3]:
        raise ValueError("非本脚本管理的容器名或镜像")
    if s.get("privileged") or s.get("volumes_from") or s.get("entrypoint") is not None or s.get("build") or s.get("devices") or s.get("depends_on"):
        raise ValueError("存在非预期的权限、设备、服务依赖或启动入口")
    if s.get("command") not in (None,["-c","/etc/xboard-node/config.yml"]):
        raise ValueError("服务未按预期加载受管配置")
    mounts=s.get("volumes") or []
    targets=[v.get("target") for v in mounts]
    if len(targets)!=len(set(targets)): raise ValueError("重复挂载目标")
    if targets.count("/etc/xboard-node")!=1: raise ValueError("缺少唯一的节点配置目录挂载")
    import pathlib
    root=pathlib.Path(sys.argv[4])
    allowed={"/etc/xboard-node":{str(root/"config")},"/etc/resolv.conf":{"/etc/resolv.conf",str(root/"config/unlock-resolv.conf")},"/etc/xboard-node/sing_origin.json":{str(root/"sing_origin.json")}}
    for m in mounts:
        target=m.get("target")
        if target not in allowed and (not target or target in ("/","/etc") or target.startswith("/etc/xboard-node/") or m.get("source") in ("/","/var/run/docker.sock","/run/docker.sock")):
            raise ValueError("存在冲突或不安全的额外挂载")
        if target in allowed and (m.get("type")!="bind" or m.get("source") not in allowed[target] or (target!="/etc/xboard-node" and m.get("read_only") is not True)):
            raise ValueError("非预期的管理挂载："+str(target))
except Exception as exc: sys.exit("Compose 服务检查失败："+str(exc))' "$SERVICE" "$CONTAINER" "$IMAGE" "$PROJECT_DIR"
}

check_managed_paths() {
    validate_project_path || return 1
    local item
    for item in "$@"; do
        local path="$PROJECT_DIR/$item" owner mode
        if [[ -L "$path" ]]; then
            red "拒绝符号链接：$path"; return 1
        fi
        [[ -e "$path" ]] || continue
        case "$item" in
            config|backup)
                [[ -d "$path" ]] || { red "目录类型异常：$path"; return 1; }
                read -r owner mode < <(stat -c '%u %a' -- "$path") || return 1
                [[ "$owner" == 0 && "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 0022)==0 )) || { red "目录归属或权限异常：$path"; return 1; } ;;
            *) safe_regular "$path" || { red "文件类型、归属、链接或权限异常：$path"; return 1; } ;;
        esac
    done
    return 0
}

check_project() {
    check_managed_paths config compose.yml config/config.yml config/sing_origin.json config/xray_origin.json config/unlock-resolv.conf sing_origin.json || return 1
    [[ -d "$PROJECT_DIR" ]] || {
        red "项目目录不存在：$PROJECT_DIR"
        return 1
    }
    [[ -f "$PROJECT_DIR/compose.yml" ]] || {
        red "没有找到 compose.yml。"
        return 1
    }
    [[ -d "$PROJECT_DIR/config" ]] || {
        red "没有找到 config 目录。"
        return 1
    }
    if [[ "${1:-}" == configured ]]; then
        config_state || { red "config.yml 未配置或结构异常，请先检查配置。"; return 1; }
    fi
}

xb_locked() (
    require_tools flock || return 1
    local lock=/run/xboard-node-manager.lock
    [[ ! -e "$lock" ]] || safe_regular "$lock" || { red "管理锁文件不安全。"; return 1; }
    [[ ! -L "$lock" && ( ! -e "$lock" || -f "$lock" ) ]] || { red "管理锁路径异常"; return 1; }
    exec 8>>"$lock" || return 1
    flock -n 8 || { red "其他管理操作正在运行"; return 1; }
    "$@"
)

tx_patch() {
    python3 -I - "$PROJECT_DIR" "$work" "$@" <<'PY_TX_PATCH'
import os,sys,pathlib,stat,hashlib,json,tempfile,shutil
root,work=map(pathlib.Path,sys.argv[1:3])
mode=sys.argv[3]; journal=work/'changes.json'; old=work/'old'
def safe(p):
    for q in [p,*p.parents]:
        if q==root.parent: break
        if q.is_symlink(): raise ValueError('链接路径：'+str(q))
def stamp(p):
    safe(p)
    try: st=p.stat()
    except FileNotFoundError:return None
    if not stat.S_ISREG(st.st_mode) or st.st_nlink!=1: raise ValueError('非独立普通文件：'+str(p))
    h=hashlib.sha256()
    with p.open('rb') as f:
        for b in iter(lambda:f.read(1024*1024),b''):h.update(b)
    return [h.hexdigest(),stat.S_IMODE(st.st_mode),st.st_uid,st.st_gid]
def listing(base,names):
    out=set()
    for name in names:
        p=base/name
        if p.is_symlink():raise ValueError('链接路径')
        if p.is_dir():
            for q in p.rglob('*'):
                if q.is_symlink() or not(q.is_file() or q.is_dir()):raise ValueError('异常路径：'+str(q))
                if q.is_file():out.add(str(q.relative_to(base)))
        elif p.exists():out.add(name)
    return out
def replace(src,dst):
    safe(dst)
    if src is None:
        try: dst.unlink()
        except FileNotFoundError: pass
        return
    dst.parent.mkdir(parents=True,exist_ok=True)
    fd,tmp=tempfile.mkstemp(prefix='.'+dst.name+'.txn.',dir=dst.parent);os.close(fd)
    try:
        shutil.copy2(src,tmp); st=src.stat();os.chown(tmp,st.st_uid,st.st_gid)
        os.replace(tmp,dst)
    finally:
        if os.path.exists(tmp):os.unlink(tmp)
def record(data,dest=journal):
    fd,tmp=tempfile.mkstemp(dir=work)
    with os.fdopen(fd,'w') as f:json.dump(data,f);f.flush();os.fsync(f.fileno())
    os.replace(tmp,dest)
try:
    if mode in ('precheck','commit'):
        stage=pathlib.Path(sys.argv[4]); names=sys.argv[5:]
        if journal.exists():raise ValueError('事务已开始')
        changes=[]
        paths=listing(old,names)|listing(root,names)
        if mode=='commit':paths.update(listing(stage,names))
        for rel in sorted(paths):
            before=stamp(old/rel)
            if stamp(root/rel)!=before:raise ValueError('外部配置已修改，未提交：'+rel)
            if mode=='precheck':continue
            after=stamp(stage/rel)
            if before!=after:changes.append([rel,before,after])
        if mode=='precheck':sys.exit(0)
        if changes:record(changes)
        for index,(rel,before,after) in enumerate(changes,1):
            if stamp(root/rel)!=before:raise ValueError('提交时发现外部修改：'+rel)
            record(index,work/'applied')
            replace(stage/rel if after is not None else None,root/rel)
    elif mode in ('rollback','verify-rollback'):
        if not journal.exists():sys.exit(0)
        changes=json.loads(journal.read_text())
        mark=work/'applied'
        depth=json.loads(mark.read_text()) if mark.exists() else 0
        if type(depth) is not int or not 0<=depth<=len(changes):raise ValueError('变更记录不完整')
        changes=changes[:depth]
        for rel,before,after in changes:
            if stamp(root/rel) not in (before,after):raise ValueError('拒绝覆盖外部修改：'+rel)
        if mode=='verify-rollback':sys.exit(0)
        for rel,before,after in reversed(changes):
            current=stamp(root/rel)
            if current==before:continue
            if current!=after:raise ValueError('回滚期间发生外部修改：'+rel)
            replace(old/rel if before is not None else None,root/rel)
    else:raise ValueError('无效事务阶段')
except Exception as e:sys.exit('配置事务失败：'+str(e))
PY_TX_PATCH
}
tx_stage() {
    mkdir "$1" && cp -a "$work/old/." "$1/" && mkdir -p "$1/config"
}
verify_original_container() {
    local current_id state
    if current_id="$(managed_container_id)" && [[ "$current_id" == "$original_id" ]]; then
        [[ -n "$current_id" ]] || return 0
        if state="$(timeout --kill-after=3s 15s docker inspect -f '{{.State.Status}}' "$current_id")"; then
            if [[ "$runtime_dirty" == no && "$state" == "$original" ]]; then return 0; fi
            if [[ "$runtime_dirty" == yes && "$state" == exited ]]; then return 0; fi
        fi
    fi
    if [[ "$runtime_dirty" == yes ]]; then instance_conflict=yes; fi
    red "容器实例或运行状态已变化或无法确认，取消操作。"
    return 1
}
tx_stop_original() {
    if [[ "$original" == running && "$runtime_dirty" == no ]]; then
        verify_original_container || return 1
        runtime_dirty=yes
        timeout --kill-after=10s 90s docker stop "$original_id" || return 1
    fi
}

# 快照仅在本次变更期间存在。恢复失败时保护唯一可用副本。
transaction() (
    local work rc=0 item old_image="" original_image="" original=absent runtime_dirty=no
    local instance_conflict=no original_id="" rollback_id="" original_tag="" upgraded=no expected_tag="" tag_touched=no current_tag=""
    require_tools flock mktemp cp find python3 || return 1
    # 序列化管理脚本对同一项目的写入。
    validate_project_path || return 1
    exec 9<"$PROJECT_DIR" || return 1
    flock -n 9 || { red "其他管理操作正在运行"; return 1; }
    local -a files=(compose.yml config)
    # 恢复时可能写入或移除根目录的旧版 DNS 文件，回滚时须恢复原状态。
    if [[ "$1" == restore_files ]]; then files+=(sing_origin.json); fi
    check_managed_paths config config/sing_origin.json config/xray_origin.json config/unlock-resolv.conf sing_origin.json || return 1
    check_managed_paths "${files[@]}" config/config.yml || return 1
    [[ ! -e "$PROJECT_DIR/compose.yml" || -f "$PROJECT_DIR/compose.yml" ]] || return 1
    if [[ -d "$PROJECT_DIR/config" ]]; then
        check_no_submounts "$PROJECT_DIR/config" || return 1
        local unsafe
        unsafe="$(find "$PROJECT_DIR/config" \( -type l -o \( ! -type f ! -type d \) -o -type f -links +1 \) -print -quit)" || return 1
        [[ -z "$unsafe" ]] || { red "配置目录存在链接或特殊文件：$unsafe"; return 1; }
    elif [[ "$1" != restore_files || -e "$PROJECT_DIR/config" ]]; then
        return 1
    fi
    require_docker || return 1
    original_id="$(managed_container_id)" || return 1
    if [[ -f "$PROJECT_DIR/compose.yml" && ( "${fresh_clone:-no}" != yes || -n "$original_id" ) ]]; then check_service_definition || return 1; fi
    if [[ -n "$original_id" ]]; then
        original="$(timeout --kill-after=3s 15s docker inspect -f '{{.State.Status}}' "$original_id")" || return 1
        original_image="$(timeout --kill-after=3s 15s docker inspect -f '{{.Image}}' "$original_id")" || return 1
        case "$original" in running|exited|created) ;; *) red "容器状态不稳定：$original"; return 1;; esac
        [[ -f "$PROJECT_DIR/compose.yml" ]] || { red "已有容器但缺少原 compose.yml，无法可靠回滚；请先恢复原 Compose 文件。"; return 1; }
    fi
    original_tag="$(timeout --kill-after=3s 15s docker image ls --no-trunc --format '{{.ID}}' "$IMAGE")" || return 1
    [[ -z "$original_tag" || "$original_tag" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    expected_tag="$original_tag"
    work="$(mktemp -d "$PROJECT_DIR/.rollback.XXXXXXXX")" || return 1
    finish_change() {
        local status=$?
        trap - EXIT
        trap '' INT TERM HUP
        if ((status != 0)) && [[ -f "$work/changes.json" || "$runtime_dirty" == yes || "$upgraded" == yes ]]; then
            if [[ "$instance_conflict" == yes ]]; then
                red "原实例停止后容器身份发生变化，未干预新容器。请核查 $work 中的恢复材料。"
                exit 1
            fi
            red "操作失败，正在回滚。"
            current_tag="$(timeout --kill-after=3s 15s docker image ls --no-trunc --format '{{.ID}}' "$IMAGE")" || { red "镜像状态不可查询，恢复材料：$work"; exit 1; }
            if [[ "$current_tag" != "$expected_tag" ]]; then
                red "镜像标签发生未确认的外部变更，恢复材料：$work"; exit 1
            fi
            tx_patch verify-rollback || { red "配置已被外部更改，未停止容器；恢复材料：$work"; exit 1; }
            if [[ "$runtime_dirty" == yes ]]; then
                rollback_id="$(managed_container_id)" || { red "无法确认容器归属，回滚材料保留在：$work/old"; exit 1; }
                if [[ -n "$rollback_id" ]]; then
                    local state
                    state="$(timeout --kill-after=3s 15s docker inspect -f '{{.State.Status}}' "$rollback_id")" || { red "无法核实容器状态：$work"; exit 1; }
                    if [[ "$state" == restarting || ( "$state" == running && ( "$rollback_id" != "$original_id" || "$original" != running || -f "$work/changes.json" ) ) ]]; then
                        timeout --kill-after=10s 90s docker stop "$rollback_id" || { red "无法停止容器，回滚材料保留在：$work/old"; exit 1; }
                    elif [[ "$state" != running && "$state" != exited && "$state" != created ]]; then
                        red "容器暂态不稳定，恢复材料：$work"; exit 1
                    fi
                fi
            fi
            tx_patch rollback || { red "存在回滚冲突，恢复材料：$work"; exit 1; }
            # Restore the exact previous runtime image; never re-pull during rollback.
            if [[ "$runtime_dirty" == yes && -n "$original_image" && "$rollback_id" != "$original_id" ]]; then
                timeout --kill-after=5s 30s docker image tag "$original_image" "$IMAGE" || rc=1
                tag_touched=yes
            fi
            if ((rc)); then red "文件或镜像回滚失败；唯一恢复材料保留在：$work/old"; exit 1; fi
            if [[ "$runtime_dirty" == yes ]]; then
                case "$original" in
                    running)
                        if [[ "$rollback_id" == "$original_id" ]]; then
                            timeout --kill-after=10s 90s docker start "$original_id" && wait_container_stable "$original_image" || rc=1
                        else
                            compose up -d --no-deps --force-recreate --pull never "$SERVICE" && wait_container_stable "$original_image" || rc=1
                            yellow "旧容器已替换，仅按现存配置和旧镜像恢复，无法保证历史容器状态。"
                        fi ;;
                    exited|created)
                        if [[ "$rollback_id" != "$original_id" ]]; then
                            compose create --force-recreate --pull never "$SERVICE" || rc=1
                            yellow "已尝试恢复旧容器的停止状态（无法恢复历史容器 ID）。"
                        fi ;;
                    absent)
                        rollback_id="$(managed_container_id)" || rc=1
                        if [[ -n "$rollback_id" ]]; then timeout --kill-after=5s 90s docker rm -f "$rollback_id" || rc=1; fi ;;
                esac
                if [[ -n "$original_image" && "$original" != absent ]]; then
                    rollback_id="$(managed_container_id)" || rc=1
                    [[ -n "$rollback_id" && "$(timeout --kill-after=3s 15s docker inspect -f '{{.Image}}' "$rollback_id")" == "$original_image" ]] || rc=1
                fi
            fi
            if [[ "$upgraded" == yes || "$tag_touched" == yes ]]; then
                current_tag="$(timeout --kill-after=3s 15s docker image ls --no-trunc --format '{{.ID}}' "$IMAGE")" || rc=1
                if ((rc==0)) && [[ "$current_tag" != "$original_tag" ]]; then
                    if [[ -n "$original_tag" ]]; then timeout --kill-after=5s 30s docker image tag "$original_tag" "$IMAGE" || rc=1
                    elif [[ -n "$current_tag" ]]; then timeout --kill-after=5s 30s docker image rm "$IMAGE" || rc=1; fi
                fi
            fi
            if ((rc)); then
                red "配置文件已回滚，但容器状态恢复失败；请检查 Docker，并从以下目录保留的快照手动恢复：$work/old"
                exit 1
            fi
        fi
        rm -rf -- "$work"
        exit "$status"
    }
    trap finish_change EXIT
    trap 'exit 130' INT TERM HUP
    mkdir "$work/old" || exit 1
    case "$1" in
        configure_install|restore_files|change_dns)
            for item in "${files[@]}"; do
                if [[ -e "$PROJECT_DIR/$item" ]]; then cp -a "$PROJECT_DIR/$item" "$work/old/" || exit 1; fi
            done ;;
    esac
    "$@" || exit 1
    exit 0
)

apply_container() {
    check_compose_mounts || return 1
    verify_original_container || return 1
    runtime_dirty=yes
    local result=0
    if [[ -n "$expected_tag" ]]; then compose up -d --no-deps --force-recreate --pull never "$SERVICE" || result=$?
    else
        compose up -d --no-deps --force-recreate "$SERVICE" || result=$?
        expected_tag="$(timeout --kill-after=3s 15s docker image ls --no-trunc --format '{{.ID}}' "$IMAGE")" || return 1
        [[ -z "$expected_tag" ]] || tag_touched=yes
    fi
    ((result==0)) || return 1
    wait_container_stable
}

wait_container_stable() {
    # 允许启动时短暂重启，要求连续四次观测正常且重启次数不再增长。
    local state previous="" stable=0 attempt id deadline=$((SECONDS+120))
    id="$(managed_container_id)" || return 1
    [[ -n "$id" ]] || return 1
    local wanted="${1:-${expected_tag:-}}" actual
    if [[ -n "$wanted" ]]; then
        actual="$(timeout --kill-after=2s 8s docker inspect -f '{{.Image}}' "$id")" || return 1
        [[ "$actual" == "$wanted" ]] || { red "运行容器与预期镜像 ID 不符。"; return 1; }
    fi
    for ((attempt=0; attempt<45 && SECONDS<deadline; attempt++)); do
        state="$(timeout --kill-after=2s 8s docker inspect -f '{{.State.Status}}:{{.RestartCount}}:{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id" 2>/dev/null)" || state=""
        if [[ "$state" =~ ^running:[0-9]+:(none|healthy)$ ]]; then
            if [[ "$state" == "$previous" ]]; then stable=$((stable+1)); else stable=1; fi
            if ((stable>=4)); then
                [[ "$state" != *:none ]] || yellow "容器进程稳定（无 Healthcheck，未验证节点流量）。"
                return 0
            fi
        else
            stable=0
        fi
        previous="$state"
        sleep 1
    done
    red "容器未稳定运行，最后状态为 ${state:-无法读取}（无 Healthcheck 时仅验证容器进程状态）。"
    return 1
}

# 只认脚本开头的解释器和标题，不在无关程序的正文中查找标记。
is_manager_script() {
    local first line file="$1" parent owner mode
    # 用户用 ln -sfn 安装的管理入口只做身份核验。卸载始终只移除入口。
    if [[ "$file" == "$MANAGER_BIN" && -L "$file" ]]; then
        [[ "$(stat -c '%u' -- "$file")" == 0 ]] || return 1
        file="$(readlink -e -- "$file")" || return 1
        parent="${file%/*}"
        while [[ -n "$parent" ]]; do
            read -r owner mode < <(stat -c '%u %a' -- "$parent") || return 1
            [[ "$owner" == 0 && "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 0022) == 0 )) || return 1
            parent="${parent%/*}"
        done
    fi
    safe_regular "$file" || return 1
    {
        IFS= read -r first || return 1
        # 旧版 Xboard-Node 的解释器行前可能有一个空行。
        if [[ -z "$first" ]]; then IFS= read -r first || return 1; fi
        IFS= read -r line || return 1
    } < "$file" || return 1
    [[ "$first" == '#!/usr/bin/env bash' || "$first" == '#!/bin/bash' ]] || return 1
    [[ "$line" == '# Xboard-Node 安装与管理脚本' ]]
}

install_manager_command() {
    if [[ -e "$MANAGER_BIN" || -L "$MANAGER_BIN" ]]; then
        is_manager_script "$MANAGER_BIN" || { red "管理命令路径已被其他程序占用。"; return 1; }
    fi
    if [[ ! "$SELF_PATH" -ef "$MANAGER_BIN" ]]; then
        [[ -f "$SELF_PATH" ]] || {
            red "无法定位当前脚本文件：$SELF_PATH"
            return 1
        }
        local draft
        draft="$(mktemp "${MANAGER_BIN}.new.XXXXXXXX")" || return 1
        if ! install -m 755 "$SELF_PATH" "$draft" || ! bash -n "$draft"; then rm -f -- "$draft"; return 1; fi
        local previous
        previous="$(mktemp -d /run/xb-manager.XXXXXXXX)" || { rm -f -- "$draft"; return 1; }
        if [[ -f "$MANAGER_BIN" ]]; then cp -a -- "$MANAGER_BIN" "$previous/old" || { rm -rf -- "$previous"; rm -f -- "$draft"; return 1; }; fi
        if ! mv -fT -- "$draft" "$MANAGER_BIN"; then rm -rf -- "$previous"; rm -f -- "$draft"; return 1; fi
        if ! save_manager_config; then
            if [[ -f "$previous/old" || -L "$previous/old" ]]; then
                cp -a -- "$previous/old" "$draft" && mv -fT -- "$draft" "$MANAGER_BIN" || { red "管理命令恢复失败：$previous"; return 1; }
            else rm -f -- "$MANAGER_BIN" || { red "管理命令清理失败：$previous"; return 1; }; fi
            rm -rf -- "$previous"; return 1
        fi
        rm -rf -- "$previous"
    else
        [[ -x "$SELF_PATH" ]] || chmod u+x "$SELF_PATH" || return 1
        save_manager_config || return 1
    fi
    green "全局管理命令安装成功。"
    green "以后输入 xbnode 即可打开管理菜单。"
}

# -------------------- 生成 Compose 文件 --------------------
write_compose_file() (
    local use_custom_dns="${1:-no}"
    local tmp
    tmp="$(mktemp "$PROJECT_DIR/.compose.XXXXXXXX")" || return 1
    trap 'rm -f -- "$tmp"' EXIT
    {
        cat <<'YAML'
services:
  xboard-node:
    image: ghcr.io/cedar2025/xboard-node:latest
    container_name: xboard-node
    network_mode: host
    restart: unless-stopped
    volumes:
      - ./config:/etc/xboard-node
YAML
        if [[ "$use_custom_dns" == legacy ]]; then
            echo '      - ./sing_origin.json:/etc/xboard-node/sing_origin.json:ro'
        elif [[ "$use_custom_dns" == "yes" ]]; then
            echo '      - ./config/unlock-resolv.conf:/etc/resolv.conf:ro'
        else
            echo '      - /etc/resolv.conf:/etc/resolv.conf:ro'
        fi
        cat <<'YAML'
    command: ["-c", "/etc/xboard-node/config.yml"]
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
YAML
    } > "$tmp" || return 1
    chmod 644 "$tmp" || return 1
    mv -fT -- "$tmp" "$PROJECT_DIR/compose.yml" || return 1
    case "$use_custom_dns" in
        legacy) green "compose.yml 已生成（旧版 Sing-box DNS 挂载，未覆盖容器 resolv.conf）。" ;;
        yes) green "compose.yml 已生成（自定义 DNS 已启用）。" ;;
        no) green "compose.yml 已生成（使用宿主机 /etc/resolv.conf）。" ;;
    esac
)

# 只有包含有效内核与至少一个节点的配置才视为已初始化。
# 空文件、空对象、空实例及仓库模板均视为尚未配置；非空但结构损坏则单独报错。
config_state() {
    local config_result=0
    python3 -I - "${1:-$PROJECT_DIR/config/config.yml}" <<'PY_CONFIG_STATE' || config_result=$?
import json, pathlib, re, sys, urllib.parse
def unique_pairs(pairs):
    result={}
    for key,value in pairs:
        if key in result: raise ValueError("重复配置字段："+key)
        result[key]=value
    return result
def finite_float(value):
    import math
    n=float(value)
    if not math.isfinite(n): raise ValueError("非有限 JSON 数值")
    return n
def invalid_constant(value):
    raise ValueError("无效数值："+value)
p=pathlib.Path(sys.argv[1])
if p.is_symlink() or (p.exists() and not p.is_file()):
    print("配置路径不是普通文件。", file=sys.stderr)
    raise SystemExit(2)
if not p.exists() or p.stat().st_size == 0:
    raise SystemExit(10)
try:
    raw=p.read_text(encoding="utf-8")
except Exception as exc:
    print("无法读取 config.yml："+str(exc), file=sys.stderr)
    raise SystemExit(2)
try:
    data=json.loads(raw,object_pairs_hook=unique_pairs,parse_constant=invalid_constant,parse_float=finite_float)
except json.JSONDecodeError:
    # 无 YAML 库时也能识别 compose 分支的默认文件。逐行严格匹配，
    # 仅跳过空行和整行注释，不忽略缩进、额外字段或修改过的凭据。
    lines=[s.rstrip(" \t") for s in raw.split("\n") if s.strip(" \t") and not s.lstrip(" \t").startswith("#")]
    if not lines or lines == [
        'panel:', '  url: "https://panel.example.com"', '  token: "your-server-token"', '  node_id: 1',
        'kernel:', '  type: "singbox"', '  config_dir: "/etc/xboard-node"', '  log_level: "warn"',
        'cert:', '  cert_mode: "none"', 'log:', '  level: "info"', '  output: "stdout"',
    ]:
        raise SystemExit(10)
    try:
        import yaml
        class UniqueLoader(yaml.SafeLoader): pass
        def mapping(loader,node,deep=False):
            loader.flatten_mapping(node)
            result={}
            for key_node,value_node in node.value:
                key=loader.construct_object(key_node,deep=deep)
                if key in result: raise ValueError("重复 YAML 字段："+str(key))
                result[key]=loader.construct_object(value_node,deep=deep)
            return result
        UniqueLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG,mapping)
        data=yaml.load(raw,Loader=UniqueLoader)
    except ImportError:
        try:
            from ruamel.yaml import YAML
            data=YAML(typ="safe").load(raw)
        except ImportError:
            print("无法识别现有 YAML：请安装 python3-yaml 或 python3-ruamel.yaml。", file=sys.stderr)
            raise SystemExit(2)
        except Exception as exc:
            print("YAML 配置解析失败："+type(exc).__name__, file=sys.stderr)
            raise SystemExit(2)
    except Exception as exc:
        print("配置文件解析失败："+type(exc).__name__, file=sys.stderr)
        raise SystemExit(2)
except ValueError as exc:
    print("配置格式错误："+str(exc),file=sys.stderr); raise SystemExit(2)

# 官方 compose 分支的 config/config.yml 模板会填入看似有效的 node_id=1、
# kernel.type=singbox，但 panel URL/token 仍是占位值，不能据此认定已初始化。
try: json.dumps(data,allow_nan=False)
except (TypeError,ValueError,RecursionError):
    print("配置中含非有限数值、循环引用或无效 YAML 类型。",file=sys.stderr)
    raise SystemExit(2)
if data is None or data == {}:
    raise SystemExit(10)
if not isinstance(data, dict):
    print("config.yml 顶层结构不是对象。", file=sys.stderr)
    raise SystemExit(2)

PLACEHOLDER_TOKENS={
    "token", "your-token", "your-api-key", "your-server-token",
    "replace-with-token", "replace_with_token", "replace-with-api-key",
    "replace_with_api_key", "api-key-1", "machine-token-2", "changeme",
    "change-me", "your_xboard_server_token", "your-xboard-server-token",
}
PLACEHOLDER_HOSTS={"example.com", "example.net", "example.org", "example.invalid"}

def is_placeholder_host(host):
    host=(host or "").lower().rstrip(".")
    return host in PLACEHOLDER_HOSTS or any(host.endswith("."+d) for d in PLACEHOLDER_HOSTS)

def classify_panel(panel):
    if panel is None: return 1
    if not isinstance(panel, dict): return 2
    if any(v is not None and not isinstance(v,str) for v in (panel.get("url"),panel.get("token"))): return 2
    url=(panel.get("url") or "").strip()
    token=(panel.get("token") or "").strip()
    env=panel.get("token_env") if panel.get("token_env") is not None else ""
    if not isinstance(env,str): return 2
    if not token and panel.get("token"): return 2
    if not token and env: token=env.strip()
    # 未填写凭据，或仍使用官方示例域名/Token：尚未初始化。
    if not url and not token:
        return 1
    if not url or not token:
        return 2
    try:
        parsed=urllib.parse.urlsplit(url)
        host=parsed.hostname or ""
        valid_url=parsed.scheme.lower() in ("http", "https") and bool(host) and not parsed.netloc.endswith(":") and chr(92) not in url and not (parsed.username is not None or parsed.password is not None or "?" in url or "#" in url or any(c.isspace() or ord(c)<32 or ord(c)==127 for c in url)) and (parsed.port is None or 1<=parsed.port<=65535)
    except Exception:
        valid_url=False
        host=""
    token_norm=token.strip().lower()
    token_placeholder=(token_norm in PLACEHOLDER_TOKENS or
        token_norm.startswith(("replace_with_", "replace-with-", "your_", "your-")) or
        token_norm in {"<token>", "<your-token>", "xxxxxxxx", "xxxx"})
    if not valid_url: return 2
    if is_placeholder_host(host) and token_placeholder: return 1
    if is_placeholder_host(host) or token_placeholder: return 2
    return 0

def positive_id(value):
    return type(value) is int and 0 < value <= 9223372036854775807

def classify_instance(obj, parent=None):
    if not isinstance(obj, dict): return 2
    parent=parent or {}
    for layer in (obj,parent):
        for group,strings,numbers in (
            ("log",("level","output"),()),
            ("runtime",("gomemlimit",),("gogc",)),
            ("ws",(),("status_interval","handshake_timeout","backoff_initial","backoff_max","discovery_interval")),
            ("node",(),("track_interval","device_report_interval")),
        ):
            values=layer.get(group)
            if values is None: continue
            if not isinstance(values,dict): return 2
            if any(values.get(f) is not None and not isinstance(values[f],str) for f in strings): return 2
            for f in numbers:
                v=values.get(f)
                if v is not None and (type(v) is not int or not -(2**63)<=v<2**63): return 2
        if layer.get("health_port") is not None and (type(layer["health_port"]) is not int or not 0<=layer["health_port"]<=65535): return 2
        intervals=layer.get("node")
        if intervals is not None:
            if not isinstance(intervals,dict): return 2
            for key in ("push_interval","pull_interval"):
                if key in intervals and (type(intervals[key]) is not int or not 0<=intervals[key]<=2**63-1): return 2
    root_kernel=parent.get("kernel") or {}
    kernel=obj.get("kernel")
    if kernel is None: kernel={}
    if not isinstance(kernel,dict) or not isinstance(root_kernel,dict): return 2
    for k in (kernel,root_kernel):
        for field in ("type","config_dir","geo_data_dir","log_level","custom_config"):
            if field in k and k[field] is not None and not isinstance(k[field],str): return 2
        for field in ("custom_outbound","custom_route"):
            if field in k and k[field] is not None and (not isinstance(k[field],list) or any(not isinstance(v,dict) for v in k[field])): return 2
    kind=kernel.get("type") or root_kernel.get("type") or "singbox"
    if kind not in ("singbox","xray"): return 2
    parent_panel=parent.get("panel") or {}
    panel=obj.get("panel")
    if panel is None: panel={}
    if not isinstance(panel,dict) or not isinstance(parent_panel,dict): return 2
    # 后端不会继承顶层 panel。
    if any(k in panel and panel[k] is not None and not isinstance(panel[k],str) for k in ("url","token","token_env")): return 2
    if "node_id" in panel and (type(panel["node_id"]) is not int or not 0<=panel["node_id"]<=9223372036854775807): return 2
    if "node_type" in panel and not isinstance(panel["node_type"],str): return 2
    def cert_ok(c):
        if c is None: return True
        if not isinstance(c,dict): return False
        for f in ("domain","email","cert_file","key_file","cert_dir","cert_mode","dns_provider","cert_content","key_content"):
            if f in c and c[f] is not None and not isinstance(c[f],str): return False
        if "auto_tls" in c and type(c["auto_tls"]) is not bool: return False
        if "http_port" in c and (type(c["http_port"]) is not int or not 0<=c["http_port"]<=65535): return False
        if "dns_env" in c and c["dns_env"] is not None and (not isinstance(c["dns_env"],dict) or any(not isinstance(v,str) for v in c["dns_env"].values())): return False
        if c.get("cert_mode") and c["cert_mode"].strip().lower() not in {"none","self","dns","file","content","http"}: return False
        if c.get("mode") and not c.get("cert_mode"): return False
        if c.get("auto_tls") and not c.get("domain") and not (isinstance(parent.get("cert"),dict) and parent["cert"].get("domain")): return False
        return True
    if not cert_ok(obj.get("cert")) or not cert_ok(parent.get("cert")): return 2
    state=classify_panel(panel)
    nodes=obj.get("nodes")
    machine=obj.get("machine")
    standalone=obj.get("standalone")
    if standalone is not None:
        # 本脚本不负责创建 standalone 配置，但不能覆盖已有后端配置。
        return 2
    if machine is not None:
        if not isinstance(machine,dict) or not positive_id(machine.get("machine_id")) or nodes: return 2
        state=classify_panel({"url":panel.get("url"),"token":machine.get("token"),"token_env":machine.get("token_env")})
        return 0 if state==0 else 2
    if nodes is not None and not isinstance(nodes,list): return 2
    if nodes:
        if any(not isinstance(n,dict) or not positive_id(n.get("node_id")) for n in nodes): return 2
        for n in nodes:
            if "node_type" in n and not isinstance(n["node_type"],str): return 2
            override=n.get("kernel")
            if override is not None and (not isinstance(override,dict) or any(v is not None and not isinstance(v,str) for key,v in override.items() if key in ("config_dir","geo_data_dir","custom_config","log_level"))): return 2
            if not cert_ok(n.get("cert")): return 2
        ids=[n["node_id"] for n in nodes]
        if len(set(ids))!=len(ids): return 2
    if state==0:
        return 0 if nodes or positive_id(panel.get("node_id")) else 2
    if state==2: return 2
    # 示例凭据本身不足以证明整份文件可替换。只放行已知的默认字段和值。
    if set(obj)-{"panel","kernel","cert","log","nodes","instances"}: return 2
    if nodes or obj.get("instances"): return 2
    if set(panel)-{"url","token","node_id"}: return 2
    if panel.get("node_id") not in (None,0,1): return 2
    if panel.get("url") or panel.get("token"):
        if (panel.get("url") or "").rstrip("/")!="https://panel.example.com": return 2
        if (panel.get("token") or "").lower() not in PLACEHOLDER_TOKENS: return 2
    elif panel.get("node_id"): return 2
    defaults={"type":"singbox","config_dir":"/etc/xboard-node","log_level":"warn"}
    if any(k not in defaults or v!=defaults[k] for k,v in kernel.items()): return 2
    if obj.get("cert",{}) not in ({},{"cert_mode":"none"}): return 2
    log=obj.get("log",{})
    if not isinstance(log,dict) or any({"level":"info","output":"stdout"}.get(k)!=v or k not in ("level","output") for k,v in log.items()): return 2
    return 1

instances=data.get("instances")
if instances is not None and not isinstance(instances,list): raise SystemExit(2)
if instances:
    states=[classify_instance(item,data) for item in instances]
    if all(state==0 for state in states):
        import posixpath
        bindings=set()
        ports=set()
        folders=set()
        for inst in instances:
            parsed=urllib.parse.urlsplit(inst["panel"]["url"])
            machine=inst.get("machine")
            targets=[machine["machine_id"]] if machine else [n["node_id"] for n in inst.get("nodes") or []] or [inst["panel"]["node_id"]]
            for target in targets:
                key=(parsed.scheme,parsed.netloc.lower(),parsed.path.rstrip("/"),bool(machine),target)
                if key in bindings:
                    print("存在重复的面板与节点绑定。",file=sys.stderr)
                    raise SystemExit(2)
                bindings.add(key)
            port=inst.get("health_port")
            directory=(inst.get("kernel") or {}).get("config_dir")
            if port:
                if port in ports:
                    print("多个实例共用 health_port。",file=sys.stderr)
                    raise SystemExit(2)
                ports.add(port)
            if directory:
                folder=posixpath.normpath(posixpath.join("/etc/xboard-node",directory))
                if folder in folders:
                    print("多个实例共用 config_dir。",file=sys.stderr)
                    raise SystemExit(2)
                folders.add(folder)
        raise SystemExit(0)
    # 非空实例列表可能包含用户的其他设置，不能自动覆盖。
    print("instances 中存在未完成或异常的配置项。",file=sys.stderr)
    raise SystemExit(2)
if not any(k in data for k in ("panel","kernel","nodes")):
    raise SystemExit(10 if set(data)=={"instances"} and instances==[] else 2)
state=classify_instance(data)
raise SystemExit(10 if state==1 else state)
PY_CONFIG_STATE
    case "$config_result" in
        0) return 0 ;;
        10) return 1 ;;
        *) return 2 ;;
    esac
}

# -------------------- 安装项目 --------------------
clone_project_checked() (
    local draft
    draft="$(mktemp -d "$(dirname -- "$PROJECT_DIR")/.xb-clone.XXXXXXXX")" || return 1
    trap 'rm -rf -- "$draft"' EXIT
    timeout --kill-after=15s 300s git clone -b "$REPO_BRANCH" --depth 1 "$REPO_URL" "$draft" || return 1
    [[ ! -L "$draft/config" && -d "$draft/config" && ! -L "$draft/compose.yml" ]] || { red "下载的项目含异常目录或链接。"; return 1; }
    [[ ! -L "$draft/config/config.yml" && ! -L "$draft/config/config.yml.example" ]] || return 1
    [[ -f "$draft/config/config.yml.example" || -f "$draft/config/config.yml" ]] || return 1
    if [[ -d "$PROJECT_DIR" ]]; then rmdir -- "$PROJECT_DIR" || return 1; fi
    mv -T -- "$draft" "$PROJECT_DIR"
)

install_project() {
    check_dependencies || return 1
    validate_project_path || return 1
    echo
    ui_heading "Xboard-Node 安装 / 初始化"
    ui_field "固定目录" "$PROJECT_DIR"
    [[ ! -L "$PROJECT_DIR/.git" ]] || { red "拒绝符号链接仓库。"; return 1; }
    check_managed_paths config compose.yml config/config.yml config/config.yml.example || return 1
    if [[ -d "$PROJECT_DIR/.git" ]]; then
        local origin
        origin="$(git -C "$PROJECT_DIR" remote get-url origin)" || return 1
        [[ "$origin" == "$REPO_URL" || "$origin" == "${REPO_URL%.git}" ]] || { red "现有 Git 仓库不是预期项目。"; return 1; }
        yellow "检测到已有 Git 项目，保留现有仓库，不自动拉取更新。"
    elif [[ -d "$PROJECT_DIR" && -z "$(ls -A "$PROJECT_DIR" 2>/dev/null)" ]]; then
        clone_project_checked || return 1
        fresh_clone=yes
    elif [[ -e "$PROJECT_DIR" ]]; then
        red "目录已经存在且不是空目录，也不是 Git 项目。"
        red "为避免覆盖已有文件，请更换目录或先自行处理。"
        return 1
    else
        mkdir -p "$(dirname "$PROJECT_DIR")" || return 1
        clone_project_checked || return 1
        fresh_clone=yes
    fi
    # 既有仓库已核验来源。配置和示例均丢失时由原向导重建。
    # 首次克隆仍在 clone_project_checked 中验证仓库结构。
    mkdir -p "$PROJECT_DIR/config" || return 1
}

install_flow() { xb_locked _install_flow "$@"; }
_install_flow() {
    local fresh_clone=no
    install_project || return 1
    transaction configure_install "$1"
}

configure_install() {
    local regen=no config_choice
    local config_rc=0
    config_state "$work/old/config/config.yml" || config_rc=$?
    case "$config_rc" in
        0)
            echo
            ui_heading "检测到有效的节点配置"
            ui_item 1 "保留现有配置，仅检查或修复运行配置"
            ui_item 2 "重新生成节点配置"
            echo
            read -r -p "  请选择 [1]： " config_choice || return 1
            config_choice="${config_choice:-1}"
            case "$config_choice" in
                1) regen=no ;;
                2) regen=yes ;;
                *) red "无效选择，请输入 1 或 2。"; return 1 ;;
            esac
            ;;
        1)
            green "当前没有有效节点配置，将进入新配置向导。"
            regen=yes
            ;;
        *)
            red "现有 config.yml 含未完成设置或格式异常。为避免覆盖现有数据，已停止初始化。"
            red "请先检查配置文件，或确认后手动移走该文件再重新初始化。"
            return 1
            ;;
    esac

    if [[ "$regen" == no ]]; then
        tx_patch precheck "$work/old" compose.yml config/config.yml config/sing_origin.json config/xray_origin.json config/unlock-resolv.conf || return 1
        if [[ ! -f "$PROJECT_DIR/compose.yml" ]]; then
            local stage="$work/staged"
            tx_stage "$stage" || return 1
            if [[ -f "$PROJECT_DIR/sing_origin.json" ]]; then cp -a -- "$PROJECT_DIR/sing_origin.json" "$stage/" || return 1; fi
            ( PROJECT_DIR="$stage"; repair_compose ) || return 1
            tx_patch commit "$stage" compose.yml config/unlock-resolv.conf || return 1
        fi
        check_compose_mounts || { red "原配置和挂载不一致，请先通过菜单 9 核对。"; return 1; }
        yellow "已保留原配置和挂载。"
    else
        local stage="$work/staged"
        tx_stage "$stage" || return 1
        if [[ -f "$PROJECT_DIR/sing_origin.json" && ! -L "$PROJECT_DIR/sing_origin.json" ]]; then cp -a -- "$PROJECT_DIR/sing_origin.json" "$stage/" || return 1; fi
        ( PROJECT_DIR="$stage"; generate_config "$config_rc" ) || return 1
        tx_patch precheck "$stage" compose.yml config || return 1
        tx_stop_original || return 1
        tx_patch commit "$stage" compose.yml config || return 1
    fi

    echo
    ui_heading "初始化完成，正在启动节点"
    ui_field "配置文件" "$PROJECT_DIR/config/config.yml"
    ui_field "运行方式" "Docker Compose"
    # 初始化成功即应用配置并启动容器，不再二次询问；失败时由外层事务回滚。
    apply_container || return 1
    green "Xboard-Node 已启动并通过运行状态检查。"

    install_manager_command || return 1
}
# 2.1 的根目录文件仅用于兼容旧挂载和旧备份。
legacy_dns_mount() {
    [[ -f "$1/compose.yml" ]] || return 1
    python3 -I - "$1/compose.yml" <<'PY_LEGACY'
import sys,pathlib,re
lines=pathlib.Path(sys.argv[1]).read_text().splitlines()
try:
    import yaml
    data=yaml.safe_load("\n".join(lines))
    volumes=data["services"]["xboard-node"]["volumes"]
    for v in volumes:
        if isinstance(v,str) and v=="./sing_origin.json:/etc/xboard-node/sing_origin.json:ro": sys.exit(0)
        if isinstance(v,dict) and v.get("source")=="./sing_origin.json" and v.get("target")=="/etc/xboard-node/sing_origin.json" and v.get("read_only"): sys.exit(0)
    sys.exit(1)
except ImportError: pass
except (KeyError,TypeError,ValueError): sys.exit(1)
# Offline fallback accepts only unambiguous generated short syntax.
def body(rows,key):
    clean=lambda line:line.split("#",1)[0].rstrip()
    found=[i for i in rows if clean(lines[i])]
    if not found: return range(0)
    indent=lambda i:len(lines[i])-len(lines[i].lstrip())
    level=min(map(indent,found))
    heads=[i for i in found if indent(i)==level and clean(lines[i]).strip()==key+":"]
    if len(heads)!=1: return range(0)
    start=heads[0]; end=next((i for i in found if i>start and indent(i)<=level),rows.stop)
    return range(start+1,end)
for i in body(body(body(range(len(lines)),"services"),"xboard-node"),"volumes"):
    v=lines[i].split("#",1)[0].strip()
    if v.startswith("- ") and v[2:].strip().strip(chr(34)+chr(39))=="./sing_origin.json:/etc/xboard-node/sing_origin.json:ro": sys.exit(0)
sys.exit(1)
PY_LEGACY
}

dns_value() {
    check_managed_paths config compose.yml config/config.yml config/sing_origin.json config/xray_origin.json config/unlock-resolv.conf sing_origin.json || return 1
    local legacy=no
    if legacy_dns_mount "$PROJECT_DIR"; then legacy=yes; fi
    python3 -I - "$PROJECT_DIR" "$1" "$legacy" <<'DNSREAD'
import ipaddress,json,pathlib,sys
def unique_dns_fields(pairs):
    fields=dict(pairs)
    if len(fields)!=len(pairs): raise SystemExit("DNS 相关 JSON 存在重复字段，请先核对文件。")
    return fields
def read_config(path):
    raw=path.read_text()
    try: return json.loads(raw,object_pairs_hook=unique_dns_fields)
    except ValueError:
        try:
            import yaml
            return yaml.safe_load(raw)
        except ImportError:
            try:
                from ruamel.yaml import YAML
                return YAML(typ="safe").load(raw)
            except ImportError: sys.exit("手写 YAML 请安装 python3-yaml 或 python3-ruamel.yaml。脚本生成的 JSON 无需此依赖。")
            except Exception: sys.exit("YAML 解析失败，原文件未改动。")
        except Exception: sys.exit("配置格式错误，请检查 JSON 或 YAML。")
root=pathlib.Path(sys.argv[1])
base=root/"config"
repair=sys.argv[2]=="repair"
def parse(value):
    if isinstance(value,dict):
        value=value.get("server") or value.get("address")
    if not isinstance(value,str) or "%" in value: raise ValueError
    return str(ipaddress.ip_address(value.strip()))
def read_native(path):
    data=json.loads(path.read_text(),object_pairs_hook=unique_dns_fields)
    servers=data["dns"]["servers"]
    if not isinstance(servers,list) or len(servers)!=1: raise ValueError
    return parse(servers[0])
errors=(OSError,KeyError,IndexError,ValueError,TypeError,AttributeError)
names={"singbox":"sing_origin.json","xray":"xray_origin.json"}
legacy=sys.argv[3]=="yes"
refs=[]
labels=[]
def conflict(reason):
    detail="，".join(labels)
    print(reason+("。"+detail if detail else ""),file=sys.stderr)
    if not legacy and (root/"sing_origin.json").is_file() and not (base/"sing_origin.json").exists():
        print(f"检测到旧版文件 {root/'sing_origin.json'}，当前 Compose 未启用该挂载。请核对旧版挂载或通过菜单 9 重新设置。",file=sys.stderr)
    if repair: sys.exit("未重建挂载，请先检查上述 DNS 配置。")
    sys.exit(2)
if not (base/"config.yml").exists() and not repair:
    print("unconfigured")
    sys.exit()
try:
    cfg=read_config(base/"config.yml")
    if not isinstance(cfg,dict):
        conflict("config.yml 顶层必须是配置对象。")
    instances=cfg.get("instances")
    if instances is not None and not isinstance(instances,list):
        conflict("instances 必须是实例列表。")
    if not instances:
        if not isinstance(cfg.get("kernel",{}),dict):
            conflict("顶层 kernel 无效。")
        instances=[cfg]
    for index,inst in enumerate(instances,1):
        if not isinstance(inst,dict) or not isinstance(inst.get("kernel",{}),dict):
            conflict(f"实例 {index} 缺少有效的 kernel 配置。")
        k={**(cfg.get("kernel") or {}), **{key:value for key,value in inst.get("kernel",{}).items() if value not in ("",None)}}
        k["type"]=k.get("type") or "singbox"
        if k.get("type") not in ("singbox","xray"):
            conflict(f"实例 {index} 的 kernel.type 缺失或不受支持。")
        kind=k["type"]
        name=names[kind]
        ref=k.get("custom_config")
        labels.append(f"实例 {index} ({kind}) "+(name if ref else "系统 DNS"))
        for n in inst.get("nodes") or []:
            if (n.get("kernel") or {}).get("custom_config"):
                conflict(f"实例 {index} 的节点 {n.get('node_id','?')} 存在独立 DNS 配置")
        if ref and ref!="/etc/xboard-node/"+name:
            conflict(f"实例 {index} 使用外部 custom_config")
        refs.append(name if ref else None)
except errors:
    conflict("现有配置无法安全识别")
if any(refs) and not all(refs):
    conflict("系统 DNS 和自定义 DNS 混用")
if not any(refs):
    if legacy: conflict("旧版 DNS 挂载尚未关闭")
    print("system")
    sys.exit()
if not (root/"compose.yml").exists() and set(refs)=={"sing_origin.json"}:
    legacy=not (base/refs[0]).exists() and (root/refs[0]).is_file()
if legacy and set(refs)!={"sing_origin.json"}:
    conflict("旧版挂载与实例配置不一致")
resolver=base/"unlock-resolv.conf"
address=None
if not legacy:
    try:
        values=[parse(line.split()[1]) for line in resolver.read_text().splitlines()
                if line.split()[:1]==["nameserver"]]
        if len(values)!=1: raise ValueError
        address=values[0]
    except errors:
        if not repair or resolver.exists(): conflict("unlock-resolv.conf 缺少唯一有效的 nameserver，未覆盖现有文件。")
        print("警告：unlock-resolv.conf 不完整，将按一致的内核 DNS 重建。",file=sys.stderr)
ips=set()
for i,name in enumerate(refs):
    try:
        path=(root if legacy else base)/name
        ip=read_native(path)
        labels[i]+="="+ip
        ips.add(ip)
    except errors:
        reason="文件不存在" if not path.is_file() else "无法读取唯一有效的 DNS IP"
        conflict(f"实例 {i+1} 的 {path} {reason}")
if not ips:
    conflict("没有可用的内核 DNS 地址")
if len(ips)>1:
    conflict("各实例的内核 DNS 地址不一致")
ip=ips.pop()
if address and address!=ip:
    reason=f"unlock-resolv.conf ({address}) 与内核 DNS ({ip}) 不一致"
    conflict(reason+"，未覆盖现有文件。")
print("legacy" if legacy and sys.argv[2]!="prompt" else ip)
DNSREAD
}

normalize_dns_ip() {
    python3 -I - "$1" <<'PY_DNS_VALIDATE'
import ipaddress, sys
try:
    if "%" in sys.argv[1]:
        raise ValueError("scope")
    print(ipaddress.ip_address(sys.argv[1]))
except ValueError:
    raise SystemExit(1)
PY_DNS_VALIDATE
}

choose_install_dns() {
    local answer current
    ui_heading "自定义 DNS 解锁 IP"
    ui_note 36 "默认" "新装默认启用自定义 DNS，地址为 1.1.1.1。" \
                     "回车后可修改地址，输入 n 使用系统 DNS。"
    echo
    read -r -p "  是否启用自定义 DNS？[Y/n]： " answer || return 1
    answer="${answer:-y}"
    case "$answer" in
        [Yy]|[Yy][Ee][Ss])
            local cfg_rc=0
            config_state || cfg_rc=$?
            if ((cfg_rc==1)); then current="1.1.1.1"; else
                current="$(dns_value prompt)" || current=""
            fi
            if [[ -z "$current" ]]; then
                read -r -p "  当前 DNS 配置不一致，请明确输入新的 DNS IP： " DNS_IP || return 1
                [[ -n "$DNS_IP" ]] || return 1
            else
                [[ "$current" =~ ^[0-9a-fA-F:.]+$ ]] || current="1.1.1.1"
                read -r -p "  请输入 DNS 解锁 IP [${current}]： " DNS_IP || return 1
                DNS_IP="${DNS_IP:-$current}"
            fi
            DNS_IP="$(normalize_dns_ip "$DNS_IP")" || {
                red "DNS IP 无效，请输入有效的 IPv4 或 IPv6 地址。"
                return 1
            }
            CUSTOM_DNS_ENABLED=yes
            green "已选择自定义 DNS，地址为 ${DNS_IP}。"
            ;;
        [Nn]|[Nn][Oo])
            DNS_IP=""
            CUSTOM_DNS_ENABLED=no
            yellow "已选择系统 DNS，可在主菜单第 9 项修改。"
            ;;
        *)
            red "请输入 y 或 n，直接回车默认启用自定义 DNS。"
            return 1
            ;;
    esac
}

repair_compose() (
    local target tmp
    target="$(dns_value repair)" || return 1
    case "$target" in
        system) write_compose_file no ;;
        legacy) write_compose_file legacy ;;
        *)
            if [[ ! -e "$PROJECT_DIR/config/unlock-resolv.conf" ]]; then
                tmp="$(mktemp "$PROJECT_DIR/config/.resolver.XXXXXXXX")" || return 1
                trap 'rm -f -- "$tmp"' EXIT
                printf 'nameserver %s\n' "$target" > "$tmp" && mv -fT -- "$tmp" "$PROJECT_DIR/config/unlock-resolv.conf" || return 1
            fi
            write_compose_file yes ;;
    esac
)

update_dns_mount() {
    local mode=$1 file="$PROJECT_DIR/compose.yml"
    [[ ! -L "$file" ]] || { red "拒绝修改符号链接 compose.yml"; return 1; }
    if [[ ! -s "$file" || "${fresh_clone:-no}" == yes ]]; then write_compose_file "$mode"; return; fi
    python3 -I - "$file" "$mode" <<'MOUNT'
import os,sys,pathlib,tempfile,stat,re
p=pathlib.Path(sys.argv[1])
lines=p.read_text().splitlines(keepends=True)
system='/etc/resolv.conf:/etc/resolv.conf:ro'
custom='./config/unlock-resolv.conf:/etc/resolv.conf:ro'
legacy='./sing_origin.json:/etc/xboard-node/sing_origin.json:ro'
def clean(line):return line.split('#',1)[0].rstrip()
def indent(line):return len(line)-len(line.lstrip())
def block(parent,key):
    found=[i for i in parent if clean(lines[i])]
    if not found: sys.exit('Compose 结构不完整，已停止修改。')
    level=min(indent(lines[i]) for i in found)
    heads=[i for i in found if indent(lines[i])==level and clean(lines[i]).strip()==key+':']
    if len(heads)!=1:sys.exit('无法唯一定位 Compose '+key+'，原文件不变。')
    start=heads[0]
    end=next((i for i in found if i>start and indent(lines[i])<=level),parent.stop)
    return range(start+1,end)
rows=block(block(block(range(len(lines)),'services'),'xboard-node'),'volumes')
anchors=[]; managed=[]
for i in rows:
    line=clean(lines[i]).strip()
    if not line: continue
    if not line.startswith('- '):sys.exit('发现长格式或多行挂载，未修改 Compose。')
    value=line[2:].strip().strip('"').strip("'")
    if value=='./config:/etc/xboard-node':anchors.append(i)
    elif value in (system,custom,legacy):managed.append(i)
    elif '/etc/resolv.conf' in value or '/etc/xboard-node/sing_origin.json' in value:
        sys.exit('已有其他 DNS 挂载，停止修改。')
if len(anchors)!=1 or len(managed)>1:sys.exit('配置目录挂载不唯一或 DNS 挂载冲突。')
target=custom if sys.argv[2]=='yes' else system
if managed:
    i=managed[0]
    old=clean(lines[i]).strip()[2:].strip().strip('"').strip("'")
    lines[i]=lines[i].replace(old,target,1)
else:
    i=anchors[0]
    lines[i]=lines[i].rstrip('\n')+'\n'+' '*indent(lines[i])+'- '+target+'\n'
fd,tmp=tempfile.mkstemp(dir=p.parent,prefix='.compose.')
try:
    with os.fdopen(fd,'w') as stream:
        stream.writelines(lines)
        os.fchmod(stream.fileno(),stat.S_IMODE(p.stat().st_mode))
        stream.flush();os.fsync(stream.fileno())
    os.replace(tmp,p)
finally:
    if os.path.exists(tmp):os.unlink(tmp)
MOUNT
}

sync_dns() {
    local previous="${work:+$work/old/config/config.yml}"
    # 已确认的空文件和初始模板没有受管 DNS 引用，不能再次按手写 YAML 解析。
    if [[ "${1:-0}" == 1 ]]; then previous=""; fi
    python3 -I - "$PROJECT_DIR/config" "$DNS_IP" "$previous" <<'DNSPY' || return 1
import sys, pathlib, json, os, tempfile
def unique_dns_fields(pairs):
    fields=dict(pairs)
    if len(fields)!=len(pairs): raise SystemExit("DNS 相关 JSON 存在重复字段，请先核对文件。")
    return fields
base=pathlib.Path(sys.argv[1])
ip=sys.argv[2]
cfg=base/"config.yml"
yaml_codec=None
try:
    data=json.loads(cfg.read_text(),object_pairs_hook=unique_dns_fields)
except OSError: sys.exit("无法读取 config.yml。")
except ValueError:
    try:
        from ruamel.yaml import YAML
        yaml_codec=YAML(typ="rt")
        yaml_codec.preserve_quotes=True
        data=yaml_codec.load(cfg.read_text())
    except ImportError: sys.exit("为保留手写 YAML 和注释，修改其 DNS 需要 python3-ruamel.yaml。原配置未修改。")
    except Exception: sys.exit("YAML 解析失败，原配置未修改。")
if not isinstance(data,dict):
    sys.exit("config.yml 顶层必须是配置对象。")
instances=data.get("instances")
if instances is not None and not isinstance(instances,list):
    sys.exit("instances 必须是实例列表。")
# 与后端 NormalizeInstances 一致，空列表仅在有顶层内核配置时回退。
if not instances:
    if not isinstance(data.get("kernel",{}),dict):
        sys.exit("顶层 kernel 无效。")
    instances=[data]

def write(path,text):
    fd,tmp=tempfile.mkstemp(dir=base)
    try:
        with os.fdopen(fd,"w") as f:
            f.write(text+"\n")
        os.replace(tmp,path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
names={"singbox":"sing_origin.json","xray":"xray_origin.json"}
prefix="/etc/xboard-node/"
used=set()
referenced=set()
parent_kernel=data.get("kernel") or {}
if not isinstance(parent_kernel,dict): sys.exit("顶层 kernel 无效")
parent_ref=parent_kernel.get("custom_config")
if parent_ref and parent_ref not in [prefix+n for n in names.values()]: sys.exit("顶层存在外部 custom_config")
for index,inst in enumerate(instances,1):
    if not isinstance(inst,dict) or not isinstance(inst.get("kernel",{}),dict):
        sys.exit(f"实例 {index} 缺少有效的 kernel 配置。")
    k=inst.setdefault("kernel",{})
    kind=k.get("type") or parent_kernel.get("type") or "singbox"
    if not isinstance(kind,str) or kind not in names:
        sys.exit(f"实例 {index} 的 kernel.type 缺失或不受支持。")
    nodes=inst.get("nodes")
    if nodes is not None and not isinstance(nodes,list):
        sys.exit(f"实例 {index} 的 nodes 必须为列表。")
    for node in nodes or []:
        if not isinstance(node,dict):
            sys.exit(f"实例 {index} 的节点配置格式错误。")
        override=node.get("kernel")
        if override is not None and (not isinstance(override,dict) or override.get("custom_config")):
            sys.exit("节点 %s 的 kernel 覆盖与统一 DNS 冲突，保持原配置" % node.get("node_id","?"))
    if k.get("custom_config") and k["custom_config"] not in [prefix+n for n in names.values()]:
        sys.exit("检测到外部 custom_config，已停止以避免覆盖")
    original_ref=k.get("custom_config") or parent_ref
    if original_ref in [prefix+n for n in names.values()]: referenced.add(pathlib.Path(original_ref).name)
    # 只对明确引用的脚本路径进行变更。
    k.pop("custom_config",None)
    if ip:
        used.add(kind)
        k["custom_config"]=prefix+names[kind]
if instances and instances[0] is not data: parent_kernel.pop("custom_config",None)
# During regeneration the previous config is in the existing transaction snapshot.
if len(sys.argv)>3 and sys.argv[3] and pathlib.Path(sys.argv[3]).is_file():
    old_text=pathlib.Path(sys.argv[3]).read_text()
    try: old_cfg=json.loads(old_text,object_pairs_hook=unique_dns_fields)
    except ValueError:
        try:
            from ruamel.yaml import YAML
            old_cfg=YAML(typ="safe").load(old_text)
        except ImportError:
            import yaml
            old_cfg=yaml.safe_load(old_text)
    if isinstance(old_cfg,dict):
        for old in old_cfg.get("instances") or [old_cfg]:
            if not isinstance(old,dict): continue
            old_k=old.get("kernel") or {}; root_k=old_cfg.get("kernel") or {}
            ref=old_k.get("custom_config") or root_k.get("custom_config")
            if ref in [prefix+n for n in names.values()]: referenced.add(pathlib.Path(ref).name)
# 写入或删除前先检查两个内核文件，避免丢失手工添加的分流、缓存或上游规则。
for kind,name in names.items():
    path=base/name
    if path.is_symlink():
        sys.exit(f"DNS 文件为符号链接，未覆盖：{path}")
    if not path.exists():
        continue
    if name not in referenced:
        if kind in used: sys.exit(f"{path} 未被原配置引用，拒绝覆盖用户文件。")
        continue
    try:
        previous=json.loads(path.read_text(),object_pairs_hook=unique_dns_fields)
        dns=previous["dns"]
        servers=dns["servers"]
        if not isinstance(servers,list) or len(servers)!=1:
            raise ValueError
        item=servers[0]
        import ipaddress
        actual=(item.get("server") or item.get("address")) if isinstance(item,dict) else item
        if not isinstance(actual,str) or "%" in actual: raise ValueError
        ipaddress.ip_address(actual)
        if kind=="xray":
            if not isinstance(item,str) or set(previous)!={"dns"} or set(dns)-{"servers","disableFallback"}:
                raise ValueError
            if dns.get("disableFallback",True) is not True:
                raise ValueError
        else:
            if set(previous)-{"dns","route"} or previous.get("route",{}) not in ({},{"default_domain_resolver":"unlock-dns"}):
                raise ValueError
            if set(dns)-{"servers","final","strategy"} or dns.get("final","unlock-dns")!="unlock-dns" or dns.get("strategy","ipv4_only")!="ipv4_only":
                raise ValueError
            if not isinstance(item,dict) or item.get("tag")!="unlock-dns":
                raise ValueError
            if not (set(item)=={"tag","address"} or (set(item)=={"type","tag","server"} and item["type"]=="udp")):
                raise ValueError
    except (OSError,ValueError,TypeError,KeyError):
        sys.exit(f"{path} 含额外规则或格式异常，已停止修改，请先核对文件。")
if (base/"unlock-resolv.conf").is_symlink(): sys.exit("解析文件为符号链接")
if (base/"unlock-resolv.conf").exists() and referenced:
    import ipaddress
    rows=(base/"unlock-resolv.conf").read_text().split()
    try:
        if len(rows)!=2 or rows[0]!="nameserver": raise ValueError
        ipaddress.ip_address(rows[1])
    except ValueError: sys.exit("解析文件含自定义内容或格式异常，拒绝覆盖。")
if (base/"unlock-resolv.conf").exists() and not referenced and ip:
    sys.exit("解析文件未被当前或旧配置引用，拒绝覆盖。")
if ip:
    write(base/"unlock-resolv.conf","nameserver "+ip)
else:
    if not pathlib.Path("/etc/resolv.conf").is_file(): sys.exit("缺少系统 resolv.conf")
    if referenced and (base/"unlock-resolv.conf").exists(): (base/"unlock-resolv.conf").unlink()
for kind,name in names.items():
    path=base/name
    if kind in used:
        native=({"dns":{"servers":[{"type":"udp","tag":"unlock-dns","server":ip}],"final":"unlock-dns"},
                 "route":{"default_domain_resolver":"unlock-dns"}} if kind=="singbox" else
                {"dns":{"servers":[ip],"disableFallback":True}})
        write(path,json.dumps(native,indent=2))
    elif path.is_file() and name in referenced: path.unlink()
if yaml_codec:
    import io
    buf=io.StringIO()
    yaml_codec.dump(data,buf)
    write(cfg,buf.getvalue())
else: write(cfg,json.dumps(data,ensure_ascii=False,indent=2,allow_nan=False))
DNSPY
    update_dns_mount "$CUSTOM_DNS_ENABLED" || return 1
    check_compose_mounts >/dev/null || return 1
}

generate_config() {
    [[ -d "$PROJECT_DIR/config" ]] || { red "找不到 config 目录"; return 1; }

    echo
    ui_heading "选择运行内核"
    ui_item 1 "Sing-box"
    ui_item 2 "Xray"
    local kernel_choice kernel
    echo
    read -r -p "  请选择运行内核 [1]： " kernel_choice || return 1
    kernel_choice="${kernel_choice:-1}"
    case "$kernel_choice" in
        1) kernel="singbox" ;;
        2) kernel="xray" ;;
        *) red "无效内核选择，请输入 1 或 2。"; return 1 ;;
    esac
    choose_install_dns || return 1
    echo
    ui_heading "Xboard 面板及节点配置"
    ui_note 36 "向导" "依次填写面板地址、Token、节点 ID 和证书配置。"
    echo
    if ! node_config_python "$kernel"; then
        red "配置生成失败。"
        return 1
    fi
    sync_dns "${1:-0}" || return 1
    python3 -I -m json.tool "$PROJECT_DIR/config/config.yml" >/dev/null || return 1
    green "配置生成完成。"
}

node_config_python() {
    python3 -I - "$PROJECT_DIR" "$1" <<'PY'
import os, sys, json, shutil, pathlib, subprocess, tempfile, hashlib, ipaddress
import urllib.parse, urllib.request, urllib.error

def ui_tint(text, code):
    if code and sys.stdout.isatty() and os.environ.get("TERM") != "dumb" and not os.environ.get("NO_COLOR"):
        return f"\033[{code}m{text}\033[0m"
    return str(text)

def ui_item(number, label):
    print("  " + ui_tint(f"{number:>2}.", "1;97") + label)

def ui_heading(label):
    print(ui_tint("  " + label, "1;36"))
    print(ui_tint("  ────────────────────────────────────", "36"))
# Python 脚本由 heredoc 提供，交互输入改为从终端读取
try:
    if sys.argv[2]!="check": sys.stdin = open("/dev/tty", "r")
except OSError:
    print("无法访问终端，无法进行交互配置。", file=sys.stderr)
    sys.exit(1)
project = pathlib.Path(sys.argv[1])
kernel = sys.argv[2]
config_dir = project / "config"
cert_dir = config_dir / "certs"
if cert_dir.is_symlink(): sys.exit("证书目录不能是符号链接")
if kernel!="check": cert_dir.mkdir(parents=True, exist_ok=True)

def ask(prompt, default=None):
    try:
        value = input(prompt).strip()
    except EOFError:
        raise SystemExit("终端输入已结束，已取消配置生成。")
    return value if value else default

# 证书名只在当前节点的 TLS / 协议字段和节点地址内查找。
# 不搜索 HTTP Host、插件、路由、面板地址及 REALITY 的伪装目标。
SNI_KEYS = ("server_name", "serverName", "sni", "SNI", "servername",
            "server_name_indication", "serverNameIndication")
TLS_KEYS = ("tls_settings", "tlsSettings", "tls")


def name_metadata(key, value):
    # 嵌套名称只是证书提示，不能代替顶层 tls 开关或 REALITY 参数。
    if key not in TLS_KEYS or not isinstance(value, dict):
        return False
    for k, v in value.items():
        if k in SNI_KEYS and (v is None or isinstance(v, str)):
            continue
        if k in ("allow_insecure", "allowInsecure") and type(v) is bool:
            continue  # 嵌套的宽松验证标志不改变后端的顶层校验策略。
        if k == "alpn" and (isinstance(v, str) or (isinstance(v, list) and all(isinstance(x, str) for x in v))):
            continue
        return False
    return True


def nested_tls(data):
    return any(isinstance(data.get(key), dict) and any(data[key].get(k) for k in TLS_KEYS)
               for key in ("protocol_settings", "protocolSettings"))


def node_hostname(value):
    import re
    if not isinstance(value, str) or not value or len(value) > 320:
        return ""
    name = value.strip().lower()
    if not name or not name.isascii() or any(ord(c) < 33 or ord(c) == 127 for c in name):
        return ""
    if any(c in name for c in "/\\?#@%"):
        return ""
    try:
        return str(ipaddress.ip_address(name))
    except ValueError:
        pass
    if ":" in name:
        try:
            addr = urllib.parse.urlsplit("//" + name)
            if not addr.hostname or name.endswith(":") or addr.port == 0:
                return ""
            name = addr.hostname
        except ValueError:
            return ""
    if name.endswith("."):
        name = name[:-1]
    try:
        return str(ipaddress.ip_address(name))
    except ValueError:
        pass
    if len(name) > 253 or "." not in name or name.rsplit(".", 1)[-1].isdigit():
        return ""
    if all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", x) for x in name.split(".")):
        return name
    return ""


def is_ip_name(name):
    try:
        ipaddress.ip_address(name)
        return True
    except ValueError:
        return False


def panel_names(data):
    proto = str(data.get("protocol") or data.get("node_type") or "").lower()
    keys = ("protocol_settings", "protocolSettings", proto + "_settings", proto + "Settings")
    roots = [data] + [data[k] for k in keys if isinstance(data.get(k), dict)]

    def find_name(obj, depth=0):
        if not isinstance(obj, dict) or depth > 4:
            return ""
        for key in SNI_KEYS:
            name = node_hostname(obj.get(key))
            if name:
                return name
        for key in TLS_KEYS:
            name = find_name(obj.get(key), depth + 1)
            if name:
                return name
        return ""

    for root in roots:
        for key in TLS_KEYS:
            name = find_name(root.get(key))
            if name:
                return name, name
        for key in SNI_KEYS:
            name = node_hostname(root.get(key))
            if name:
                return name, name
    # 地址是 IP 时仍保留文件证书的 IP SAN 检查，但优先使用明确给出的域名。
    address = ""
    for root in roots:
        for key in ("host", "address", "domain", "server", "cert_domain", "certDomain"):
            name = node_hostname(root.get(key))
            if name and not is_ip_name(name):
                return "", name
            address = address or name
    cert = data.get("cert_config")
    if isinstance(cert, dict):
        name = node_hostname(cert.get("domain"))
        if name and not is_ip_name(name):
            return "", name
    return "", address


def same_endpoint(primary, extra):
    return (primary.get("protocol") and all(primary.get(k) == extra.get(k)
            for k in ("protocol", "server_port", "version", "tls", "network")))


def reserve_listener(used, node_id, protocol, data, listen="::"):
    """只比较同批节点的入站监听，不比较转发目标、跳跃端口或 ACME 验证端口。"""
    port = data["server_port"]
    if protocol == "shadowsocks":
        nets = ("TCP", "UDP")
    elif protocol in ("hysteria", "hysteria2", "hy2", "tuic"):
        nets = ("UDP",)
    elif protocol == "mieru":
        nets = (str(data.get("transport") or "tcp").strip().upper(),)
    else:
        nets = ("TCP",)
    try:
        bind = ipaddress.ip_address(str(listen or "::").strip("[]"))
    except ValueError:
        raise ValueError(f"节点 {node_id} 的监听地址不是有效的 IP 地址。") from None
    bind = getattr(bind, "ipv4_mapped", None) or bind
    label = {"shadowsocks": "Shadowsocks", "tuic": "TUIC", "hysteria": "Hysteria"}.get(protocol, protocol)
    for old_port, old_nets, old_ip, old_id, old_label in used:
        if port != old_port:
            continue
        other = ipaddress.ip_address(old_ip)
        if bind != other and not (bind.is_unspecified or other.is_unspecified):
            continue
        if bind.version != other.version and "::" not in (str(bind), str(other)):
            continue
        shared = [n for n in nets if n in old_nets]
        if shared:
            raise ValueError(f"端口冲突：节点 {old_id}（{old_label}，{old_ip}）与节点 {node_id}（{label}，{bind}）"
                             f"同时监听 {'/'.join(shared)} {port}。请在 Xboard 更改其中一个节点的服务端口"
                             "（server_port）后重试。正式配置未修改。")
    used.append([port, nets, str(bind), node_id, label])


def check_payload(obj,nid):
    if obj.get("node_id") is not None and (type(obj["node_id"]) is not int or obj["node_id"]!=int(nid)):
        raise ValueError("面板响应节点 ID 不匹配或类型错误")
    port=obj.get("server_port")
    if type(port) is not int or not 1<=port<=65535:
        raise ValueError("面板 server_port 必须为 1–65535 的整数")
    for k in ("tls","version","up_mbps","down_mbps"):
        if obj.get(k) is not None and type(obj[k]) is not int:
            raise ValueError("面板 "+k+" 必须为 JSON 整数")
    for k in ("protocol","network","server_name","host","cipher","server_key","transport"):
        if obj.get(k) is not None and not isinstance(obj[k],str):
            raise ValueError("面板 "+k+" 必须为字符串")
    if obj.get("network") and (obj["network"]!=obj["network"].strip() or not obj["network"].strip()):
        raise ValueError("面板 network 包含额外空格")
    if obj.get("tls") not in (None,0,1,2):
        raise ValueError("面板 tls 只能是 0、1 或 2")
    if obj.get("protocol") in ("shadowsocks","ss"):
        cipher=(obj.get("cipher") or "").strip()
        if not cipher: raise ValueError("Shadowsocks 缺少 cipher")
        if cipher.startswith("2022-") and not (obj.get("server_key") or "").strip():
            raise ValueError("Shadowsocks 2022 缺少 server_key")
    cert=obj.get("cert_config")
    if cert is None: return
    if not isinstance(cert,dict): raise ValueError("cert_config 必须是对象")
    for key in ("cert_mode","mode","domain","cert_file","key_file","cert_content","key_content","dns_provider","email"):
        if cert.get(key) is not None and not isinstance(cert[key],str):
            raise ValueError("cert_config."+key+" 必须为字符串")
    env=cert.get("dns_env")
    if env is not None and (not isinstance(env,dict) or any(not isinstance(v,str) or "\x00" in v or not k or "=" in k or "\x00" in k for k,v in env.items())):
        raise ValueError("cert_config.dns_env 必须为有效的字符串映射")

def validate_panel_url(panel_url):
    try:
        parsed=urllib.parse.urlsplit(panel_url)
        if (parsed.scheme not in ("http","https") or not parsed.hostname or parsed.netloc.endswith(":")
            or parsed.username is not None or parsed.password is not None or "?" in panel_url
            or "#" in panel_url or chr(92) in panel_url or any(c.isspace() or ord(c)<32 or ord(c)==127 for c in panel_url)
            or (parsed.port is not None and not 1<=parsed.port<=65535)):
            raise ValueError
    except ValueError:
        raise ValueError("面板地址无效，请检查域名、端口和路径。") from None

def get_node_config(panel_url, token, node_id, node_type=None, *, timeout=20):
    """从 Xboard 获取节点真实配置，不在错误时猜测。"""
    validate_panel_url(panel_url)
    url = panel_url.rstrip("/") + "/api/v1/server/UniProxy/config"
    params = urllib.parse.urlencode({
        "node_id": str(node_id),
        "token": token
    })
    if not url.startswith(("http://","https://")) or not urllib.parse.urlsplit(url).hostname:
        raise ValueError("面板地址无效")
    if node_type: params += "&"+urllib.parse.urlencode({"node_type":node_type})
    request = urllib.request.Request(
        url + "?" + params,
        headers={"Accept": "application/json"}
    )
    import signal
    def expire(*_): raise TimeoutError("面板查询超时")
    previous=signal.signal(signal.SIGALRM,expire)
    signal.setitimer(signal.ITIMER_REAL,min(35, 2 * timeout))
    try:
        class SafeRedirect(urllib.request.HTTPRedirectHandler):
            def redirect_request(self,req,fp,code,msg,headers,newurl):
                a,b=urllib.parse.urlsplit(req.full_url),urllib.parse.urlsplit(newurl)
                if (a.scheme,a.hostname,a.port)!=(b.scheme,b.hostname,b.port):
                    raise ValueError("面板跳转到不同来源，拒绝请求")
                return super().redirect_request(req,fp,code,msg,headers,newurl)
        with urllib.request.build_opener(SafeRedirect()).open(request, timeout=timeout) as response:
            raw=response.read(4*1024*1024+1)
            if len(raw)>4*1024*1024: raise ValueError("面板响应超过 4 MiB")
            result = json.loads(raw.decode("utf-8"))
    except urllib.error.HTTPError as e:
        raise ValueError(f"节点 {node_id} API 请求失败，HTTP {e.code}")
    except urllib.error.URLError as e:
        raise ValueError(f"节点 {node_id} API 网络连接失败") from None
    except Exception as e:
        raise ValueError(f"节点 {node_id} API 返回数据异常或超时（{type(e).__name__}）") from None
    finally:
        signal.setitimer(signal.ITIMER_REAL,0)
        signal.signal(signal.SIGALRM,previous)
    if not isinstance(result, dict):
        raise ValueError(f"节点 {node_id} API 返回格式错误")
    if result.get("status") == "fail":
        raise ValueError(
            f"节点 {node_id} 查询被面板拒绝"
        )
    check_payload(result,node_id)
    for field in ("networkSettings","tls_settings","base_config"):
        if result.get(field) is not None and not isinstance(result[field],dict):
            raise ValueError(field+" 必须为对象")
    for field in ("plugin","plugin_opts"):
        if result.get(field) is not None and not isinstance(result[field],str):
            raise ValueError(field+" 必须为字符串")
    if result.get("auto_tls") is not None and type(result["auto_tls"]) is not bool:
        raise ValueError("auto_tls 须为 JSON 布尔类型")
    for wrong,right in (("tlsSettings","tls_settings"),("certConfig","cert_config"),("network_settings","networkSettings")):
        if wrong == "tlsSettings" and result.get("tls") != 2 and not result.get(right) and name_metadata(wrong, result.get(wrong)):
            continue
        if result.get(wrong) and result.get(wrong)!=result.get(right):
            raise ValueError("后端需要顶层 "+right+"，请核对 "+wrong)
    if result.get("cert_config") is not None:
        port=result["cert_config"].get("http_port")
        if port is not None and (type(port) is not int or not 0<=port<=65535):
            raise ValueError("面板 http_port 必须是 0–65535 的整数")
    protocol = str(result.get("protocol", "")).lower()
    if not protocol:
        raise ValueError(f"节点 {node_id} 未返回 protocol 字段")
    return result

def _get_sni(config):
    return panel_names(config)[1]

def select_kernel(cfg, preferred):
    net=str(cfg.get("network") or "")
    if net.lower().strip() in ("xhttp","splithttp"):
        if net not in ("xhttp","splithttp") or cfg["protocol"] not in ("vmess","vless","trojan"):
            raise ValueError("请使用小写 network=xhttp/splithttp，搭配 VMess、VLESS 或 Trojan")
        print("XHTTP 传输，自动使用 Xray")
        return "xray"
    return preferred

# 注意：Xray 虽有 SOCKS/HTTP 构建函数，但没有在 Protocols() 注册；
# Sing-box 虽注册 hysteria2 字符串，但 buildInbound 实际只处理 protocol=hysteria。
KERNEL_PROTOCOLS = {
    "singbox": {
        "vmess", "vless", "trojan", "shadowsocks", "hysteria",
        "tuic", "naive", "socks", "http", "anytls", "mieru",
    },
    "xray": {
        "vmess", "vless", "trojan", "shadowsocks", "hysteria",
    },
}

# Xboard-Node 1.13 internal/cert/dnsproviders 的注册名称及兼容别名。
PANEL_DNS_PROVIDERS = {
    "alidns", "aliyun", "azure", "bunny", "cloudflare", "cf", "desec",
    "digitalocean", "do", "duckdns", "gandi", "godaddy",
    "googleclouddns", "gcp", "gcloud", "hetzner", "huaweicloud", "huawei",
    "linode", "namecheap", "namesilo", "netlify", "ovh", "porkbun",
    "route53", "aws", "tencentcloud", "tencent", "vultr",
}

def _domain_covers_sni(cert_domain, sni):
    """检查单域名或一级通配符域名是否覆盖节点 SNI。"""
    domain = str(cert_domain or "").strip().lower().rstrip(".")
    server_name = str(sni or "").strip().lower().rstrip(".")
    if not domain or not server_name:
        return not server_name
    if domain == server_name:
        return True
    if domain.startswith("*."):
        suffix = domain[1:]  # .example.com
        if server_name.endswith(suffix):
            prefix = server_name[:-len(suffix)]
            return bool(prefix) and "." not in prefix
    return False

def _panel_cert_mode(cert, *, local=False):
    if not isinstance(cert,dict):
        raise ValueError("证书配置必须为对象")
    value=cert.get("cert_mode")
    if not local and value in (None,""):
        value=cert.get("mode")
    if value is not None and not isinstance(value,str):
        raise ValueError("证书模式必须为字符串")
    mode=(value or "").strip().lower()
    if mode: return mode
    if local and cert.get("auto_tls") is True: return "http"
    if cert.get("cert_content") and cert.get("key_content"): return "content"
    if cert.get("cert_file") and cert.get("key_file"): return "file"
    return ""

def check_domain(domain,mode):
    import re
    if not isinstance(domain,str) or not domain or domain!=domain.strip():
        raise ValueError("证书域名为空或包含多余空格")
    name=domain.rstrip(".")
    wildcard=name.startswith("*.")
    if wildcard:
        if mode=="http": raise ValueError("HTTP-01 不支持通配符")
        name=name[2:]
    try: ipaddress.ip_address(name)
    except ValueError:
        if (len(name)>253 or (mode in ("http","dns") and "." not in name)
            or not all(re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?",label) for label in name.split("."))):
            raise ValueError("证书域名格式无效")
    else:
        if wildcard or mode!="self": raise ValueError("当前自动申请方式需要域名，请核对 IP 或 SNI")

def check_provider(provider,env):
    if not isinstance(env,dict) or any(not k.strip() or not isinstance(v,str) or not v.strip() for k,v in env.items()):
        raise ValueError("DNS 凭据格式无效")
    if provider in ("cf","cloudflare") and not any(env.get(k) for k in ("CLOUDFLARE_DNS_API_TOKEN","CF_API_TOKEN","CLOUDFLARE_API_TOKEN")):
        raise ValueError("Cloudflare 缺少有效 API Token")
    if provider in ("alidns","aliyun"):
        for suffix in ("ACCESS_KEY_ID","ACCESS_KEY_SECRET"):
            if not any(env.get(prefix+suffix) for prefix in ("ALICLOUD_","ALI_","ALIYUN_")):
                raise ValueError("AliDNS 缺少 AccessKey ID 或 Secret")

def _active_panel_cert(config, sni="",*,local=False):
    """
    检查 Xboard 是否下发了后端 1.13 可识别且字段完整的 cert_config。
    面板证书优先于本地证书；若面板配置无效，必须停止，不能假装本地证书会覆盖它。
    """
    if "cert_config" not in config or config.get("cert_config") is None:
        return False, ""
    cert = config.get("cert_config")
    mode = _panel_cert_mode(cert,local=local)
    if not mode:
        raise ValueError("该入站需要 TLS 证书。请填写有效的 cert_config.cert_mode，或移除 cert_config 并在本地配置证书。")
    if mode=="none":
        raise ValueError("该入站需要 TLS 证书，不能使用 cert_mode=none。请配置有效证书，或移除 cert_config 并在本地配置证书。")
    domain = str(cert.get("domain") or "").strip()
    if mode in ("http","dns","self"): check_domain(cert.get("domain"),mode)
    if mode == "self":
        if not domain:
            raise ValueError("面板 cert_config 使用 self，但没有填写 domain；后端会默认生成 localhost 证书")
        if sni and not _domain_covers_sni(domain, sni):
            raise ValueError(
                f"面板自签证书域名 {domain} 不覆盖节点 SNI {sni}，请先修正 Xboard 节点证书配置"
            )
        return True, mode
    if mode == "http":
        if not domain:
            raise ValueError("面板 cert_config 使用 http，但缺少 domain")
        if sni and not _domain_covers_sni(domain, sni):
            raise ValueError(
                f"面板 HTTP-01 证书域名 {domain} 不覆盖节点 SNI {sni}，请先修正 Xboard 节点证书配置"
            )
        return True, mode
    if mode == "dns":
        provider = str(cert.get("dns_provider") or "").strip().lower()
        if not domain or not provider:
            raise ValueError("面板 cert_config 使用 dns，但缺少 domain 或 dns_provider")
        if provider not in PANEL_DNS_PROVIDERS:
            raise ValueError(
                f"面板 cert_config 的 DNS 服务商 {provider!r} 不在 Xboard-Node 1.13 支持列表中"
            )
        check_provider(provider,cert.get("dns_env") or {})
        if sni and not _domain_covers_sni(domain, sni):
            raise ValueError(
                f"面板 DNS-01 证书域名 {domain} 不覆盖节点 SNI {sni}，请先修正 Xboard 节点证书配置"
            )
        return True, mode
    if mode == "file":
        if not str(cert.get("cert_file") or "").strip() or not str(cert.get("key_file") or "").strip():
            raise ValueError("面板 cert_config 使用 file，但 cert_file/key_file 不完整")
        return True, mode
    if mode == "content":
        if not str(cert.get("cert_content") or "").strip() or not str(cert.get("key_content") or "").strip():
            raise ValueError("面板 cert_config 使用 content，但 cert_content/key_content 不完整")
        return True, mode
    raise ValueError(
        f"面板 cert_config 的模式 {mode!r} 不被 Xboard-Node 1.13 识别；"
        "支持 none/http/dns/self/file/content。请先修正面板配置"
    )

def validate_pair(crt,key,sni,min_seconds=0):
    if not all(p.is_file() and not p.is_symlink() for p in (crt,key)) or crt.samefile(key):
        raise ValueError("证书和私钥必须为两个独立的普通文件")
    def run(*args):
        p=subprocess.run(["openssl",*map(str,args)],stdin=subprocess.DEVNULL,
                         stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=10,
                         env=dict(os.environ,LC_ALL="C"))
        if p.returncode: raise ValueError("证书或私钥不可读、已过期或临近过期")
        return p.stdout.strip()
    if run("x509","-in",crt,"-pubkey","-noout") != run("pkey","-in",key,"-passin","pass:","-pubout"):
        raise ValueError("证书与私钥不匹配")
    run("x509","-in",crt,"-noout","-checkend",min_seconds)
    import ssl,time
    start=run("x509","-in",crt,"-noout","-startdate").decode().split("=",1)[1]
    if ssl.cert_time_to_seconds(start)>time.time(): raise ValueError("证书尚未生效")
    if not sni:
        print("未提供 SNI，仅验证密钥及有效期。")
        return
    try:
        ipaddress.ip_address(sni)
        flag="-checkip"
    except ValueError:
        flag="-checkhost"
    # OpenSSL 的 -checkhost 在不匹配时也可能返回 0。
    try:
        entries=ssl._ssl._test_decode_cert(str(crt)).get("subjectAltName",())
    except (AttributeError, OSError, ValueError, ssl.SSLError) as exc:
        raise ValueError("无法解析证书的结构化 SAN") from exc
    entries=[(kind,value) for kind,value in entries if kind in ("DNS","IP Address") and "\x00" not in value]
    if flag=="-checkip":
        match=False
        for kind,value in entries:
            if kind=="IP Address":
                try: match=match or ipaddress.ip_address(value)==ipaddress.ip_address(sni)
                except ValueError: pass
    else:
        match=any(kind=="DNS" and _domain_covers_sni(value,sni) for kind,value in entries)
    if not match: raise ValueError("证书 SAN 不覆盖当前域名或 IP："+sni)

def check_panel_pair(c,mode,sni):
    if mode=="content":
        with tempfile.TemporaryDirectory() as tmp:
            paths=[pathlib.Path(tmp)/n for n in ("cert","key")]
            for p,k in zip(paths,("cert_content","key_content")): p.write_text(c[k])
            validate_pair(*paths,sni)
    elif mode=="file":
        paths=[]
        for k in ("cert_file","key_file"):
            rel=pathlib.Path(c[k])
            if rel.is_absolute(): rel=rel.relative_to("/etc/xboard-node")
            if ".." in rel.parts: raise ValueError("证书路径越出配置目录")
            path=config_dir/rel
            path.resolve().relative_to(config_dir.resolve())
            if path.resolve()!=path.absolute(): raise ValueError("拒绝证书符号链接")
            paths.append(path)
        validate_pair(*paths,sni)

def decide_certificate(config, kernel):
    """
    按 Xboard-Node 1.13 实际协议注册表、入站构建逻辑和 TLS 校验规则决策。
    NEED_CERT：需要普通 TLS 证书。
    NO_CERT：不需要本地普通 TLS 证书。
    UNKNOWN：字段不足、内核不支持或无法安全判断。
    """
    if not isinstance(config, dict):
        return "UNKNOWN", "节点 API 配置不是 JSON 对象"
    kernel = str(kernel or "").strip().lower()
    if kernel not in KERNEL_PROTOCOLS:
        return "UNKNOWN", f"未知内核：{kernel!r}"
    protocol = str(config.get("protocol") or "").strip().lower()
    if not protocol:
        return "UNKNOWN", "API 缺少 protocol 字段"
    if protocol not in KERNEL_PROTOCOLS[kernel]:
        supported = ", ".join(sorted(KERNEL_PROTOCOLS[kernel]))
        return (
            "UNKNOWN",
            f"{kernel} 内核不支持协议 {protocol!r}；"
            f"该内核在 Xboard-Node 1.13 中注册的协议为：{supported}"
        )
    if config.get("protocol") != protocol:
        return "UNKNOWN","protocol 必须与后端注册名一致"
    for key in ("protocol_settings","protocolSettings"):
        nested=config.get(key)
        if isinstance(nested,dict):
            for field in ("tls","tls_settings","version","network","cert_config","plugin","plugin_opts"):
                if name_metadata(field, nested.get(field)):
                    continue
                if field in nested and nested[field] is not None and nested[field]!=config.get(field):
                    return "UNKNOWN",f"请核对顶层 {field} 与 {key}，后端直接读取顶层字段"
    network=config.get("network") or "tcp"
    if protocol in ("vmess","vless","trojan") and (not isinstance(network,str) or network not in (("tcp","ws","grpc","httpupgrade","http","h2","xhttp","splithttp") if kernel=="xray" else ("tcp","ws","grpc","httpupgrade","http","h2"))):
        return "UNKNOWN","该内核不支持当前传输方式"
    tls=config.get("tls")
    if tls is None: tls=0
    if type(tls) is not int or tls not in (0,1,2): return "UNKNOWN","tls 必须为整数 0/1/2"
    if tls==2:
        if protocol != "vless":
            return "UNKNOWN","按当前 Xboard 订阅兼容规则，仅 VLESS 支持此 REALITY 配置"
        t=config.get("tls_settings")
        if not isinstance(t,dict): return "UNKNOWN","REALITY tls_settings 必须是对象"
        ok=lambda key: isinstance(t.get(key),str) and bool(t[key]) and t[key]==t[key].strip()
        if not ok("private_key") or not ok("server_name"):
            return "UNKNOWN","REALITY 缺少有效 private_key 或 server_name"
        import re
        try: check_domain(t["server_name"],"http")
        except ValueError: return "UNKNOWN","REALITY server_name 无效"
        port=str(t.get("server_port",443))
        if not re.fullmatch(r"[0-9]{1,5}",port) or not 1<=int(port)<=65535:
            return "UNKNOWN","REALITY server_port 无效"
        if "dest" in t:
            if not ok("dest") or any(ch.isspace() for ch in t["dest"]): return "UNKNOWN","REALITY dest 无效"
            dest=t["dest"]
            if ":" in dest:
                host,_,dp=dest.rpartition(":")
                if not host or not re.fullmatch(r"[0-9]{1,5}",dp) or not 1<=int(dp)<=65535 or (kernel=="singbox" and ":" in host):
                    return "UNKNOWN","REALITY dest 端口或主机格式无效"
            elif kernel=="xray": return "UNKNOWN","Xray 的 dest 需要包含端口"
        elif kernel=="xray" and int(port)!=443:
            return "UNKNOWN","Xray 未指定 dest 时固定使用 443，请在面板核对目标端口"
        import base64,re
        try:
            pk=t["private_key"].strip()
            if not re.fullmatch(r"[A-Za-z0-9_-]{43}",pk) or len(base64.urlsafe_b64decode(pk.rstrip("=")+"="))!=32: raise ValueError
            short=t.get("short_id","")
            ids=short if isinstance(short,list) else [short]
            if not ids or any(not isinstance(v,str) or not re.fullmatch(r"(?:[0-9a-fA-F]{2}){0,8}",v) for v in ids): raise ValueError
        except (ValueError,TypeError): return "UNKNOWN","REALITY private_key 或 short_id 格式无效"
        return "NO_CERT","REALITY 不需要普通 TLS 证书"
    if protocol=="shadowsocks":
        if tls: return "UNKNOWN","Shadowsocks 原生入站不支持普通 TLS"
        plugin=str(config.get("plugin") or "").strip().lower()
        options=str(config.get("plugin_opts") or "").strip()
        if plugin not in ("","none","null","false","0","off") or options not in ("","{}","[]"):
            return "UNKNOWN","双内核不启动 Shadowsocks 插件，请先核对面板插件及外部服务"
        return "NO_CERT","Shadowsocks 原生入站无需证书"
    if protocol in ("socks","mieru"):
        if tls: return "UNKNOWN",protocol+" 入站不支持 TLS，不能按明文静默部署"
        return "NO_CERT",protocol+" 原生入站无需证书"
    if protocol=="hysteria":
        v=config.get("version")
        if type(v) is not int or v not in (1,2) or (kernel=="xray" and v!=2):
            return "UNKNOWN","请核对 Hysteria version，Xray 仅实现 v2"
        return "NEED_CERT",f"Hysteria v{v} 需要 TLS"
    if protocol=="tuic" and config.get("version") not in (None,0,5):
        return "UNKNOWN","请核对 TUIC 版本，当前内核使用 v5"
    if protocol in ("tuic","anytls","trojan"):
        return "NEED_CERT",protocol+" 需要 TLS"
    if protocol in ("vmess","vless","naive","http"):
        if config.get("tls") is None and (config.get("cert_config") or config.get("auto_tls") or config.get("tls_settings") or config.get("tlsSettings") or nested_tls(config)):
            return "UNKNOWN","返回了证书或 TLS 参数但缺少 tls 开关"
        return ("NEED_CERT" if tls else "NO_CERT"),f"{protocol} tls={tls}"
    return "UNKNOWN","不支持的组合"

def requires_local_cert(config, kernel):
    result, detail = decide_certificate(config, kernel)
    print("  TLS 证书  " + ui_tint({"NEED_CERT":"需要","NO_CERT":"无需普通证书","UNKNOWN":"无法判断"}.get(result,result), "33" if result=="UNKNOWN" else "36"))
    print("  判断依据  " + str(detail))
    if result == "UNKNOWN":
        raise ValueError("无法安全判断证书需求：" + detail)
    sni = _get_sni(config)
    if result == "NO_CERT":
        c=config.get("cert_config")
        try:
            mode=_panel_cert_mode(c) if c is not None else ""
        except ValueError as exc:
            raise ValueError(f'该入站无需证书，但面板配置无效：{exc}。请移除 cert_config，或将其设为 {{"cert_mode":"none"}}。') from exc
        if mode not in ("","none") or (not mode and c and (c.get("cert_file") or c.get("cert_content"))):
            raise ValueError("该入站无需证书，但面板下发了启用的 cert_config，请先移除以防后端额外申请")
        if c is not None and "cert_mode" in c and not mode:
            print('提示：cert_config.cert_mode 为空。该节点无需证书，将继续配置。建议移除 cert_config 或将 cert_mode 设为 "none"。', file=sys.stderr)
        return False,sni
    # 面板 cert_config 优先于本地 cert 配置，必须确认字段完整且域名匹配。
    panel_cert, panel_mode = _active_panel_cert(config, sni)
    if panel_cert:
        c=config["cert_config"]
        if config.get("protocol")=="vmess" and panel_mode=="self": raise ValueError("VMess 不使用自签证书")
        check_panel_pair(c,panel_mode,sni or c.get("domain",""))
        print(ui_tint(f"  面板证书配置已核对（{panel_mode}），跳过本地申请。","36"))
        print("  实际签发结果需在启动后验证。")
        return False, sni
    return True, sni

def _ask_cert_domain(default_domain, mode):
    if not default_domain:
        print("面板未返回可用的证书域名，请填写当前节点的域名，或在 Xboard 设置 TLS 的 server_name。")
    while True:
        domain = ask(f"  证书域名 [{default_domain or '必填'}]： ", default_domain)
        if not domain:
            print("证书域名不能为空，请重新输入。按 Ctrl+C 可取消。")
            continue
        try:
            check_domain(domain, mode)
        except ValueError as exc:
            print(f"{exc}，请重新输入。")
            continue
        if default_domain and not _domain_covers_sni(domain, default_domain):
            print(
                f"域名不匹配：证书域名 {domain} 无法覆盖节点 SNI {default_domain}。"
                "请填写与节点 SNI 一致的域名，或能覆盖该 SNI 的一级通配符域名。"
            )
            continue
        return domain

def make_cert(node_id, default_domain="",protocol="",explicit_sni=""):
    # 只提示已有证书，须由用户明确选择后才使用。
    existing_dir = cert_dir / str(node_id)
    existing_cert = existing_dir / "fullchain.pem"
    existing_key = existing_dir / "privkey.pem"
    if default_domain and existing_cert.is_file() and existing_key.is_file():
        try:
            validate_pair(existing_cert,existing_key,default_domain,86400)
        except (ValueError, OSError, subprocess.SubprocessError):
            print("  现有证书未通过校验，请重新配置。\n  请核对证书与私钥是否匹配、有效期和 SNI。")
        else:
            print(f"  节点 {node_id} 已有符合 SNI 的证书，不会自动复用。\n  如需使用，请选择 4 并指定文件。")
    print()
    ui_heading(f"节点 {node_id} 的证书设置")
    ui_item(1, "HTTP-01 自动申请")
    print(ui_tint("     域名须指向本机，公网 TCP 80 须能访问验证服务。", "36"))
    ui_item(2, "DNS-01 自动申请（Cloudflare / AliDNS）")
    print(ui_tint("     需提供 DNS 服务商的 API 凭据，无需开放 80 端口。", "36"))
    ui_item(3, "自签名证书")
    print(ui_tint("     Xboard 的 VMess 订阅需受信任证书，请选 1、2 或 4。" if protocol == "vmess" else
                  "     严格校验时，客户端须事先信任该证书。", "36"))
    ui_item(4, "使用已有证书和私钥文件")
    print(ui_tint("     请填写配套证书和私钥的绝对路径。", "36"))
    while True:
        mode = ask("  请选择证书方式 [1]： ", "1")
        if mode in {"1", "2"} and is_ip_name(default_domain):
            if explicit_sni:
                print("面板 SNI 为 IP，自动申请需要域名。请选用已有 IP 证书，或先在 Xboard 设置 TLS 的 server_name。")
                continue
            print("面板只返回了 IP。请手动填写域名，并确认客户端使用该域名作为 SNI。")
            default_domain = ""
        if mode in {"1", "2", "3", "4"}:
            break
        print("输入无效，请输入 1、2、3 或 4。")
    if mode == "1":
        domain = _ask_cert_domain(default_domain, "http")
        email = ask("  证书通知邮箱（可留空）：", "")
        port = ask("  HTTP 验证端口 [80]： ", "80")
        if not port.isascii() or not port.isdecimal() or len(port)>5 or not (1 <= int(port) <= 65535):
            raise ValueError("HTTP 验证端口无效")
        cert = {
            "cert_mode": "http",
            "auto_tls": True,
            "domain": domain,
            "http_port": int(port)
        }
        if email:
            cert["email"] = email
        return cert
    if mode == "2":
        domain = _ask_cert_domain(default_domain, "dns")
        email = ask("  证书通知邮箱（可留空）：", "")
        ui_heading("DNS 服务商")
        ui_item(1, "Cloudflare")
        ui_item(2, "AliDNS")
        provider = ask("  请选择 [1]： ", "1")
        if provider == "1":
            provider_name = "cloudflare"
            env = {
                "CLOUDFLARE_DNS_API_TOKEN": ask("  Cloudflare API Token：")
            }
        elif provider == "2":
            provider_name = "alidns"
            env = {
                "ALICLOUD_ACCESS_KEY_ID": ask("  AliDNS AccessKey ID："),
                "ALICLOUD_ACCESS_KEY_SECRET": ask("  AliDNS AccessKey Secret：")
            }
        else:
            raise ValueError("不支持的 DNS 服务商")
        if not domain or any(not v for v in env.values()):
            raise ValueError("DNS-01 的域名和 API 凭据不能为空")
        cert = {
            "cert_mode": "dns",
            "auto_tls": True,
            "domain": domain,
            "dns_provider": provider_name,
            "dns_env": env
        }
        if email:
            cert["email"] = email
        return cert
    if mode == "3":
        if protocol=="vmess": raise ValueError("VMess 订阅采用严格证书校验，请选择受信任证书。")
        domain = _ask_cert_domain(default_domain, "self")
        return {
            "cert_mode": "self",
            "domain": domain
        }
    if mode == "4":
        source_cert = ask("  宿主机证书文件完整路径：")
        source_key = ask("  宿主机私钥文件完整路径：")
        if not source_cert or not source_key:
            raise ValueError("证书和私钥路径不能为空")
        cert_src = pathlib.Path(source_cert)
        key_src = pathlib.Path(source_key)
        if not cert_src.is_absolute() or not key_src.is_absolute():
            raise ValueError("证书和私钥均须使用宿主机绝对路径（以 / 开头）")
        if not cert_src.is_file() or not key_src.is_file():
            raise ValueError("证书或私钥文件不存在")
        validate_pair(cert_src,key_src,default_domain)
        target = cert_dir / str(node_id)
        target.mkdir(parents=True, exist_ok=True)
        cert_target = target / "fullchain.pem"
        key_target = target / "privkey.pem"
        for source,dest in ((cert_src,cert_target),(key_src,key_target)):
            if source.resolve()!=dest.resolve():
                shutil.copyfile(source,dest)
        cert_target.chmod(0o644)
        key_target.chmod(0o600)
        validate_pair(cert_target,key_target,default_domain)
        print("文件证书为当前副本；原证书续期后需通过原证书配置流程更新。")
        return {
            "cert_mode": "file",
            "cert_file": f"/etc/xboard-node/certs/{node_id}/fullchain.pem",
            "key_file": f"/etc/xboard-node/certs/{node_id}/privkey.pem"
        }
    raise ValueError("无效的证书方式")
def read_config(path):
    raw=path.read_text()
    try: return json.loads(raw)
    except ValueError:
        try:
            import yaml
            return yaml.safe_load(raw)
        except ImportError:
            try:
                from ruamel.yaml import YAML
                return YAML(typ="safe").load(raw)
            except ImportError: sys.exit("手写 YAML 请安装 python3-yaml 或 python3-ruamel.yaml。脚本生成的 JSON 无需此依赖。")
            except Exception: sys.exit("YAML 解析失败，原文件未改动。")
        except Exception: sys.exit("配置格式错误，请检查 JSON 或 YAML。")
def effective_cert(cfg,inst,node):
    if node.get("cert") is not None: return dict(node["cert"])
    local=dict(inst.get("cert") or {})
    if inst is cfg: return local
    explicit=any(local.get(k) for k in ("cert_mode","cert_file","cert_content"))
    for k,v in (cfg.get("cert") or {}).items():
        if k=="cert_dir" or (k=="auto_tls" and explicit): continue
        if not local.get(k): local[k]=v
    return local
def status_check():
    cfg=read_config(config_dir/"config.yml")
    if not isinstance(cfg,dict): raise ValueError("config.yml 顶层必须是对象")
    groups=cfg.get("instances")
    if groups is not None and not isinstance(groups,list): raise ValueError("instances 必须是实例列表。")
    failed=0
    listeners = []
    for idx,inst in enumerate(groups or [cfg],1):
        if not isinstance(inst,dict) or not isinstance(inst.get("kernel",{}),dict): raise ValueError(f"实例 {idx} kernel 无效")
        kind=(inst.get("kernel") or {}).get("type") or (cfg.get("kernel") or {}).get("type") or "singbox"
        panel=inst.get("panel") or {}
        if not isinstance(panel,dict): raise ValueError("panel 应为对象")
        nodes=inst.get("nodes")
        if nodes is not None and not isinstance(nodes,list): raise ValueError("nodes 应为列表")
        for n in nodes or [{}]:
            if not isinstance(n,dict): raise ValueError("无效节点")
            nid=n.get("node_id",panel.get("node_id"))
            cert=effective_cert(cfg,inst,n)
            try:
                local_mode=_panel_cert_mode(cert,local=True)
                print()
                ui_heading(f"实例 {idx}  节点 {nid}")
                print(f"  运行内核  {kind}\n  本地证书  {local_mode or '未指定'}")
                if local_mode in ("file","content"): check_panel_pair(cert,local_mode,cert.get("domain",""))
                if not nid or not panel.get("url") or not panel.get("token"):
                    print("未取得普通节点面板凭据或节点 ID，仅完成本地检查；无法确认远端。")
                    failed+=1
                    continue
                remote=get_node_config(panel["url"],panel["token"],nid,n.get("node_type") if nodes else panel.get("node_type"))
                actual=select_kernel(remote,kind)
                if actual!=kind: raise ValueError("XHTTP 需要切换到 Xray")
                print("当前面板协议",remote.get("protocol"),"TLS",remote.get("tls","默认"))
                need,sni=requires_local_cert(remote,actual)
                reserve_listener(listeners, nid, remote["protocol"], remote,
                                 remote.get("listen_ip") if actual == "xray" else "::")
                pc=remote.get("cert_config") or {}
                if decide_certificate(remote,actual)[0]=="NO_CERT":
                    if local_mode not in ("","none"): raise ValueError("无需普通证书，但本地仍启用了证书")
                    continue
                active=cert if need else pc
                mode=_panel_cert_mode(active,local=need)
                if need:
                    _active_panel_cert({"cert_config":cert},sni,local=True)
                    check_panel_pair(cert,mode,sni or cert.get("domain",""))
                print("证书来源", "本地" if need else "面板",mode,"校验名称",sni or active.get("domain") or "未指定")
                if mode in ("self","http","dns"):
                    cache=cert.get("cert_dir")
                    if not cache:
                        base=(inst.get("kernel") or {}).get("config_dir")
                        if not base and groups and len(groups)>1: raise ValueError("未显式指定多实例缓存目录，不能安全推断路径")
                        base=pathlib.Path(base or "/etc/xboard-node")
                        if n.get("cert") is not None and n.get("kernel") is None: base=base/f"node-{nid}"
                        cache=str(pathlib.Path((n.get("kernel") or {}).get("config_dir") or base)/"certs")
                    sub=pathlib.Path(cache)
                    if sub.is_absolute(): sub=sub.relative_to("/etc/xboard-node")
                    folder=(config_dir/sub).resolve()
                    folder.relative_to(config_dir.resolve())
                    pair=[folder/"cert.pem",folder/"key.pem"]
                    if any(p.exists() for p in pair):
                        validate_pair(*pair,sni or active.get("domain",""))
                        print("缓存证书与私钥、有效期及指定名称校验通过。")
                    else:
                        print("没有可核对的缓存证书，请在节点启动后确认实际签发结果。")
                        failed+=1
            except Exception as exc:
                failed+=1
                print(f"节点 {nid} 检查未通过：{exc}",file=sys.stderr)
    if failed: raise ValueError(f"{failed} 个节点需要核对，未修改配置。")

if kernel=="check":
    try: status_check()
    except Exception as e: sys.exit(str(e))
    sys.exit(0)

try:
    kernels=[]
    # 每次重新生成配置时，面板地址和 Token 均由用户重新输入。
    panel_url = ask("  请输入面板地址：")
    if not panel_url or not panel_url.startswith(("http://", "https://")):
        raise ValueError("面板地址必须以 http:// 或 https:// 开头")
    validate_panel_url(panel_url)
    panel_token = ask("  请输入面板 Token：")
    if not panel_token:
        raise ValueError("Token 不能为空")
    # 节点数量默认 1，不再读取旧配置中的节点数量。
    count_text = ask("  请输入节点数量 [1]： ", "1")
    if not count_text.isascii() or not count_text.isdecimal() or len(count_text)>2 or not (1 <= int(count_text) <= 30):
        raise ValueError("节点数量必须为 1–30")
    count = int(count_text)
    node_ids = []
    nodes = []
    listeners = []
    for i in range(count):
        while True:
            node_text = ask(f"  请输入第 {i+1} 个节点 ID：")
            if not node_text or not node_text.isascii() or not node_text.isdecimal() or len(node_text)>19 or not 0 < int(node_text) <= 2**63-1:
                print("节点 ID 必须为正整数。")
                continue
            node_id = int(node_text)
            if node_id in node_ids:
                print("节点 ID 不能重复。")
                continue
            break
        node_ids.append(node_id)
        node = {"node_id": node_id}
        print(ui_tint(f"\n  正在从 Xboard 查询节点 {node_id} 配置……","36"))
        node_config = get_node_config(panel_url, panel_token, node_id)
        chosen=select_kernel(node_config,kernel)
        kernels.append(chosen)
        need_cert, default_sni = requires_local_cert(node_config, chosen)
        reserve_listener(listeners, node_id, node_config["protocol"], node_config,
                         node_config.get("listen_ip") if chosen == "xray" else "::")
        explicit_sni = panel_names(node_config)[0]
        if need_cert and not explicit_sni and (not default_sni or is_ip_name(default_sni)):
            # 部分面板在带 node_type 的同节点响应内才包含 SNI，补查一次，只读取名称。
            try:
                hint = get_node_config(panel_url, panel_token, node_id, node_config["protocol"], timeout=4)
            except ValueError:
                hint = {}
            if same_endpoint(node_config, hint):
                name, fallback = panel_names(hint)
                if fallback and not is_ip_name(fallback):
                    explicit_sni, default_sni = name, fallback
        panel_cert=node_config.get("cert_config") or {}
        if need_cert and node_config.get("auto_tls") is True and node_config.get("domain"):
            domain=node_config["domain"]
            check_domain(domain,"http")
            if not _domain_covers_sni(domain,default_sni) or domain.startswith("*."):
                raise ValueError("auto_tls 域名与 SNI 不符或为通配符")
            cert={"cert_mode":"http","domain":domain}
        else:
            cert=make_cert(node_id,default_sni,node_config.get("protocol"),explicit_sni) if need_cert else {}
        # 后端 applyNodeCert 从本地继承 cert_dir。只隔离缓存，不复制面板凭据或指定本地签发方式。
        identity=cert if need_cert else panel_cert
        mode=_panel_cert_mode(identity)
        if need_cert or mode in {"self","http","dns","file","content"}:
            fields=[panel_url.rstrip("/"),node_id,default_sni,identity.get("domain"),
                    mode,identity.get("cert_file")]
            digest=hashlib.sha256(json.dumps(fields).encode()).hexdigest()[:20]
            cert=dict(cert,cert_dir=f"/etc/xboard-node/certs/runtime/{node_id}/{digest}")
            if mode in ("self","http","dns"):
                cache=config_dir/"certs"/"runtime"/str(node_id)/digest
                if any(q.is_symlink() for q in (cert_dir,cert_dir/"runtime",cache.parent,cache,cache/"cert.pem",cache/"key.pem")):
                    raise ValueError("拒绝使用符号链接证书缓存")
                if (cache/"cert.pem").exists() or (cache/"key.pem").exists():
                    try:
                        validate_pair(cache/"cert.pem",cache/"key.pem",default_sni or identity["domain"],86400 if mode=="self" else 0)
                    except (ValueError,subprocess.SubprocessError):
                        print("缓存密钥、有效期或域名校验失败，清理该节点的运行缓存。")
                        for name in ("cert.pem","key.pem"):
                            if (cache/name).is_file(): (cache/name).unlink()
            node["cert"]=cert
        nodes.append(node)

    def instance(kind,items):
        obj={"panel":{"url":panel_url.rstrip("/"),"token":panel_token},
             "kernel":{"type":kind,"config_dir":"/etc/xboard-node","log_level":"warn"}}
        if len(items)==1:
            n=items[0]
            obj["panel"]["node_id"]=n["node_id"]
            if n.get("cert"): obj["cert"]=n["cert"]
            # 混合内核拆分为独立实例，按节点隔离 config_dir。
            if count>1: obj["kernel"]["config_dir"]+=f"/node-{n['node_id']}"
        else:
            obj["nodes"]=items
        return obj
    if len(set(kernels))==1:
        data=instance(kernels[0],nodes)
    else:
        data={"instances":[instance(k,[n]) for k,n in zip(kernels,nodes)]}

    output = config_dir / "config.yml"
    # JSON 是 YAML 语法的合法子集；先写临时文件，完整成功后原子替换。
    import tempfile
    fd, tmp_name = tempfile.mkstemp(prefix="config.yml.", suffix=".tmp", dir=str(config_dir))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2, allow_nan=False)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp_name, 0o600)
        os.replace(tmp_name, output)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    print("\n节点配置草稿已生成。")
    print("节点 ID：", ", ".join(map(str, node_ids)))
except Exception as e:
    print(f"\n配置生成失败：{e}", file=sys.stderr)
    sys.exit(1)
PY
}

# -------------------- 备份功能 --------------------
backup_all() { xb_locked _backup_all "$@"; }
_backup_all() (
    require_tools tar date flock mktemp ln python3 || return 1
    exec 9<"$PROJECT_DIR" || return 1
    flock -n 9 || { red "项目正在变更，请稍后再备份。"; return 1; }
    check_project || return 1
    config_state || { red "配置无效，拒绝生成不可恢复的备份。"; return 1; }
    check_local_cert_refs "$PROJECT_DIR/config/config.yml" || yellow "本地文件证书存在异常；备份用于人工修复，不代表可直接运行。"
    check_no_submounts "$PROJECT_DIR/config" || return 1
    local unsafe_entry
    unsafe_entry="$(find "$PROJECT_DIR/config" \( -type l -o \( ! -type f ! -type d \) -o -type f -links +1 \) -print -quit)" || return 1
    [[ -z "$unsafe_entry" ]] || { red "配置目录存在符号链接、硬链接或特殊文件：$unsafe_entry；请先处理后再备份。"; return 1; }
    local stamp archive draft
    stamp="$(date +%Y%m%d-%H%M%S-%N)" || return 1
    archive="$PROJECT_DIR/backup/xboard-node-backup-${stamp}.tar.gz"
    check_managed_paths backup sing_origin.json || return 1
    mkdir -p "$PROJECT_DIR/backup" && chmod 700 "$PROJECT_DIR/backup" || return 1
    local -a backup_items=(compose.yml config)
    if legacy_dns_mount "$PROJECT_DIR"; then
        [[ -f "$PROJECT_DIR/sing_origin.json" ]] || { red "缺少旧版 DNS 挂载文件"; return 1; }
        backup_items+=(sing_origin.json)
    fi
    draft="$(mktemp "$PROJECT_DIR/backup/.partial.XXXXXXXX")" || return 1
    trap 'rm -f -- "$draft"' EXIT
    trap 'exit 130' INT TERM HUP
    timeout --kill-after=10s 600s tar -czf "$draft" -C "$PROJECT_DIR" "${backup_items[@]}" &&
        validate_backup_archive "$draft" create >/dev/null &&
        timeout --kill-after=5s 120s tar -xOzf "$draft" compose.yml | cmp -s - "$PROJECT_DIR/compose.yml" &&
        timeout --kill-after=5s 120s tar -xOzf "$draft" config/config.yml | cmp -s - "$PROJECT_DIR/config/config.yml" && chmod 600 "$draft" || {
            red "备份写入或校验失败，未生成正式备份包。"; return 1;
        }
    # 同目录创建硬链接，归档完整后才对恢复菜单可见，同名文件不会被覆盖。
    ln -T -- "$draft" "$archive" || { red "无法保存备份，请检查文件系统及同名文件。"; return 1; }
    green "备份完成："
    echo "$archive"
    echo
    ui_heading "备份内容"
    echo "  compose.yml"
    echo "  config/（包括配置文件、证书及 DNS）"
    if legacy_dns_mount "$PROJECT_DIR"; then echo "  sing_origin.json（旧版挂载）"; fi
)

# -------------------- DNS 管理 --------------------
dns_status() {
    local current
    current="$(dns_value current)" || { red "无法读取当前 DNS 配置。"; return 1; }
    if [[ "$current" != unconfigured ]] && ! check_compose_mounts >/dev/null; then
        red "  DNS 配置与 Compose 挂载不一致。"; return 1
    fi
    if [[ "$current" == unconfigured ]]; then
        ui_field "DNS 配置" "尚未配置" 33
    elif [[ "$current" == system ]]; then
        ui_field "DNS 配置" "自定义 DNS 已停用，目标为宿主机系统 DNS"
    elif [[ "$current" == legacy ]]; then
        ui_field "DNS 配置" "旧版 Sing-box 挂载，请选择 1 迁移" 33
    else
        ui_field "DNS 配置" "已启用自定义 DNS" 32
        ui_field "当前地址" "$current" 1
    fi
}

set_custom_dns() { xb_locked _set_custom_dns "$@"; }
_set_custom_dns() {
    local current
    if ! current="$(dns_value prompt)"; then
        yellow "当前 DNS 配置不一致。请明确输入新 IP；不会自动采用默认值。"
        read -r -p "  请输入 DNS 解锁 IP： " DNS_IP || return 1
        [[ -n "$DNS_IP" ]] || return 1
    else
        [[ "$current" =~ ^[0-9a-fA-F:.]+$ ]] || current="1.1.1.1"
        read -r -p "  请输入 DNS 解锁 IP [${current}]： " DNS_IP || return 1
        DNS_IP="${DNS_IP:-$current}"
    fi
    DNS_IP="$(normalize_dns_ip "$DNS_IP")" || {
        red "DNS IP 无效，请输入有效的 IPv4 或 IPv6 地址。"
        return 1
    }
    CUSTOM_DNS_ENABLED=yes
    transaction change_dns
}

disable_custom_dns() { xb_locked _disable_custom_dns "$@"; }
_disable_custom_dns() {
    DNS_IP=""
    CUSTOM_DNS_ENABLED=no
    transaction change_dns
}

manage_custom_dns() {
    local choice
    check_project configured || return 1
    require_tools python3 cmp || return 1
    require_docker || return 1
    while true; do
        echo
        ui_heading "自定义 DNS 解锁 IP"
        dns_status || true
        echo
        ui_note 36 "说明" "仅显示本地配置，未验证实际 DNS 流量。" \
                         "只修改在用内核的 DNS（Sing-box / Xray）。" \
                         "不会改写宿主机的 /etc/resolv.conf。"
        ui_note 33 "生效" "修改后需重建节点容器。"
        echo
        ui_item 1 "设置或修改 DNS 解锁 IP（自动识别内核）"
        ui_item 2 "停用并切换到宿主机系统 DNS"
        ui_item 0 "返回主菜单"
        echo
        read -r -p "  请选择 [0-2]： " choice || return 1
        case "$choice" in
            1) set_custom_dns || red "DNS 设置失败。"; pause ;;
            2) disable_custom_dns || red "停用 DNS 失败。"; pause ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

change_dns() {
    local expected=/etc/resolv.conf
    if ! check_compose_mounts >/dev/null; then
        yellow "原挂载检查未通过，将尝试重新生成。若操作失败，回滚后仍需检查原挂载。"
    fi
    local stage="$work/staged" apply=no
    tx_stage "$stage" || return 1
    if [[ -f "$PROJECT_DIR/sing_origin.json" && ! -L "$PROJECT_DIR/sing_origin.json" ]]; then cp -a -- "$PROJECT_DIR/sing_origin.json" "$stage/" || return 1; fi
    ( PROJECT_DIR="$stage"; sync_dns ) || return 1
    local -a items=(compose.yml config/config.yml config/sing_origin.json config/xray_origin.json config/unlock-resolv.conf)
    local answer=0
    confirm_yes_default_yes "是否立即重建节点容器使 DNS 设置生效？" || answer=$?
    if ((answer==0)); then
        apply=yes
        tx_patch precheck "$stage" "${items[@]}" || return 1
        tx_stop_original || return 1
    elif ((answer!=1)); then
        red "确认输入中断或无效，未保存 DNS 修改。"
        return 1
    fi
    tx_patch commit "$stage" "${items[@]}" || return 1
    if [[ "$apply" == yes ]]; then
        apply_container || return 1
        if [[ "$CUSTOM_DNS_ENABLED" == yes ]]; then expected="$PROJECT_DIR/config/unlock-resolv.conf"; fi
        local id
        id="$(managed_container_id)" || return 1
        [[ -n "$id" ]] || return 1
        cp -- "$expected" "$work/resolv.expected" || return 1
        timeout --kill-after=3s 15s docker exec "$id" cat /etc/resolv.conf > "$work/resolv.actual" || return 1
        if ! python3 -I - "$work/resolv.expected" "$work/resolv.actual" <<'PY_RESOLV_COMPARE'
import ipaddress,sys,pathlib
def parse(p):
    rows=[]
    for line in pathlib.Path(p).read_text().splitlines():
        row=line.split('#',1)[0].split(';',1)[0].split()
        if not row:continue
        if row[0]=='nameserver':
            if len(row)!=2:raise ValueError('无效 nameserver')
            row[1]=str(ipaddress.ip_address(row[1]))
        rows.append(row)
    return rows
sys.exit(0 if parse(sys.argv[1])==parse(sys.argv[2]) else 1)
PY_RESOLV_COMPARE
        then
            if [[ "$CUSTOM_DNS_ENABLED" == no ]] && ! cmp -s "$expected" "$work/resolv.expected"; then
                yellow "宿主机 resolver 在检测期间变化，请重新核对 DNS 运行状态。"
                return 0
            fi
            red "容器内 resolv.conf 与目标不一致"; return 1
        fi
        green "DNS 配置已应用，容器内 resolv.conf 与目标文件一致。"
        ui_note 36 "说明" "实际使用的上游 DNS 仍需通过节点流量验证。"
    else
        ui_note 33 "待办" "配置已保存，尚未验证运行状态。" \
                         "请通过菜单 4 重建容器。本次不保留自动备份。"
    fi
}

# -------------------- 高级功能 --------------------
show_version() {
    ui_field "脚本版本" "Xboard-Node ${SCRIPT_VERSION}"
    if command -v docker >/dev/null 2>&1; then
        local image_name image_id
        image_name="$(timeout --kill-after=2s 5s docker inspect --format '{{.Config.Image}}' "$CONTAINER" 2>/dev/null || true)"
        ui_field "容器镜像" "${image_name:-未运行/未创建}"
        if image_id="$(timeout --kill-after=2s 5s docker inspect "$CONTAINER" --format '{{.Image}}' 2>/dev/null)" && [[ -n "$image_id" ]]; then
            printf '  运行容器镜像 ID\n    %s\n' "$image_id"
        fi
        if image_id="$(timeout --kill-after=2s 5s docker image inspect "$IMAGE" --format '{{.Id}}' 2>/dev/null)" && [[ -n "$image_id" ]]; then
            printf '  本地标签镜像 ID\n    %s\n' "$image_id"
        fi
    fi
}

list_backups() {
    local backup_dir="$PROJECT_DIR/backup"
    check_managed_paths backup || return 1
    ui_field "备份目录" "$backup_dir"
    if [[ ! -d "$backup_dir" ]]; then
        yellow "尚无备份目录。"
        return 0
    fi
    local listing
    listing="$(find "$backup_dir" -maxdepth 1 -type f -name 'xboard-node-backup-*.tar.gz' ! -name '*[[:cntrl:]]*' \
        -printf '%TY-%Tm-%Td %TH:%TM  %s bytes  %f\n' | sort -r)" || return 1
    if [[ -n "$listing" ]]; then printf '%s\n' "$listing"; else yellow "尚无备份。"; fi
}

validate_backup_archive() {
    timeout --kill-after=10s 600s python3 -I - "$@" <<'PY_BACKUP_VALIDATE'
import pathlib,sys,tarfile,shutil
from pathlib import PurePosixPath
path=sys.argv[1]
creating=len(sys.argv)>2 and sys.argv[2]=="create"
allowed=lambda n: n in ('compose.yml','config','sing_origin.json') or n.startswith('config/')
seen=set(); required={'compose.yml','config/config.yml'}
try:
    with tarfile.open(path,'r:gz') as tf:
        members=[]; total=0; free=shutil.disk_usage(pathlib.Path(path).parent).free
        for member in tf:
            total+=member.size
            if len(members)>=100000 or (not creating and total>free): raise ValueError('归档数量或解压空间超限')
            members.append(member)
        if not members: raise ValueError('备份包为空')
        for m in members:
            q=PurePosixPath(m.name)
            if m.size<0 or any(ord(c)<32 or ord(c)==127 for c in m.name): raise ValueError("无效归档条目")
            if q.is_absolute() or '..' in q.parts: raise ValueError('不安全路径：'+m.name)
            name=str(q)
            if name in ('','.'):
                if not m.isdir() or name in seen: raise ValueError('无效或重复归档根路径')
                seen.add(name)
                continue
            if not allowed(name): raise ValueError('备份包含非管理文件：'+m.name)
            if name in seen: raise ValueError('备份包含重复路径：'+m.name)
            seen.add(name)
            if not (m.isfile() or m.isdir()): raise ValueError('备份包含链接或特殊文件：'+m.name)
        regular={str(PurePosixPath(m.name)) for m in members if m.isfile()}
        if any(any(str(parent) in regular for parent in PurePosixPath(name).parents) for name in seen): raise ValueError("归档文件与目录路径冲突")
        if not required.issubset(seen): raise ValueError('备份缺少 compose.yml 或 config/config.yml')
        for name in required:
            item=next((m for m in members if str(PurePosixPath(m.name))==name),None)
            if item is None or not item.isfile(): raise ValueError('必需文件不是普通文件：'+name)
    print('备份包路径及文件类型校验通过。')
except Exception as exc:
    print('备份包校验失败：'+str(exc),file=sys.stderr)
    sys.exit(1)
PY_BACKUP_VALIDATE
}

restore_backup() { xb_locked _restore_backup "$@"; }
_restore_backup() {
    local choice confirm f; local -a archives=()
    validate_project_path || return 1
    [[ -d "$PROJECT_DIR" ]] || return 1
    check_managed_paths config compose.yml || return 1
    require_tools tar python3 find sort || return 1
    local backup_dir="$PROJECT_DIR/backup"
    check_managed_paths backup || return 1
    [[ -d "$backup_dir" ]] || { yellow "没有备份目录。"; return 1; }
    local file base
    local -a candidates=()
    for file in "$backup_dir"/xboard-node-backup-*.tar.gz; do
        [[ -f "$file" && ! -L "$file" ]] || continue
        base="${file##*/}"
        [[ "$base" != *[[:cntrl:]]* ]] || { red "备份文件名含控制字符，停止恢复。"; return 1; }
        candidates+=("$base")
    done
    local i
    for ((i=${#candidates[@]}-1; i>=0; i--)); do archives+=("${candidates[i]}"); done
    ((${#archives[@]})) || { yellow "没有找到完整备份包。"; return 1; }
    ui_heading "可用备份"
    local i=1
    for f in "${archives[@]}"; do ui_item "$i" "$f"; ((i+=1)); done
    read -r -p "  请输入备份编号（输入 0 取消，不能留空）： " choice || return 1
    [[ "$choice" =~ ^[0-9]{1,9}$ ]] || { red "请输入 1 至 9 位数字，输入 0 可取消恢复。"; return 1; }
    choice=$((10#$choice))
    # 返回 2 表示用户主动取消；上层菜单不应再额外 pause。
    if ((choice==0)); then return 2; fi
    ((choice<=${#archives[@]})) || { red "备份编号超出范围。"; return 1; }
    local archive="$backup_dir/${archives[$((choice-1))]}"
    safe_regular "$archive" || { red "备份文件类型、归属、链接或权限异常。"; return 1; }
    local selected_stamp
    selected_stamp="$(stat -c '%d:%i:%s:%y:%z' -- "$archive")" || return 1
    validate_backup_archive "$archive" || return 1
    read -r -p "  恢复将覆盖当前 compose/config/DNS 文件，输入 RESTORE 确认： " confirm || return 1
    [[ "$confirm" == "RESTORE" ]] || return 2
    require_docker || return 1
    transaction restore_files "$archive" "$selected_stamp"
}

restore_files() {
    local tmp="$work/extracted" answer
    mkdir "$tmp" || return 1
    if ! safe_regular "$1" || [[ "$(stat -c '%d:%i:%s:%y:%z' -- "$1")" != "$2" ]] ||
       ! timeout --kill-after=10s 600s cp --no-dereference -- "$1" "$work/restore.tar.gz" ||
       ! safe_regular "$work/restore.tar.gz" ||
       [[ "$(stat -c '%d:%i:%s:%y:%z' -- "$1")" != "$2" ]]; then
        red "所选备份已变化或复制失败，取消恢复。"
        return 1
    fi
    validate_backup_archive "$work/restore.tar.gz" || return 1
    timeout --kill-after=10s 600s tar --extract --gzip --file="$work/restore.tar.gz" --directory="$tmp" --no-same-owner --no-same-permissions || return 1
    [[ -f "$tmp/compose.yml" && -f "$tmp/config/config.yml" ]] || return 1
    [[ -z "$(find "$tmp" -type l -print -quit)" ]] || return 1
    validate_config_file "$tmp/config/config.yml" >/dev/null && check_local_cert_refs "$tmp/config/config.yml" || return 1
    ( PROJECT_DIR="$tmp"; check_compose_mounts ) || return 1
    read -r -p "  是否立即重建容器？[y/N]： " answer || { red "输入中断，未恢复备份。"; return 1; }
    case "$answer" in
        ""|[Yy]|[Yy][Ee][Ss]|[Nn]|[Nn][Oo]) ;;
        *) red "输入无效，未恢复备份。"; return 1 ;;
    esac
    if [[ "$original" == running ]]; then
        if [[ ! "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]; then
            yellow "运行中的节点不能安全地延迟恢复。请先停止节点，或确认立即重建。未修改文件。"
            return 0
        fi
    fi
    local -a items=(compose.yml config)
    if legacy_dns_mount "$tmp"; then
        [[ -f "$tmp/sing_origin.json" ]] || return 1
        if [[ -e "$PROJECT_DIR/sing_origin.json" ]] && ! legacy_dns_mount "$PROJECT_DIR"; then red "旧版 DNS 目标含非管理文件"; return 1; fi
        items+=(sing_origin.json)
    elif legacy_dns_mount "$PROJECT_DIR"; then
        items+=(sing_origin.json)
        rm -f -- "$tmp/sing_origin.json" || return 1
    fi
    if [[ "$original" == running ]]; then
        tx_patch precheck "$tmp" "${items[@]}" || return 1
        tx_stop_original || return 1
    else
        verify_original_container || return 1
    fi
    tx_patch commit "$tmp" "${items[@]}" || return 1
    compose config -q || return 1
    if [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]; then apply_container || return 1; fi
    if [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]; then green "备份文件已恢复，容器运行状态已检查。"
    else yellow "备份文件已恢复，尚未启动验证。"; fi
}

certificate_status_check() {
    check_project configured || return 1
    require_tools python3 openssl || return 1
    local cfg="$PROJECT_DIR/config/config.yml"
    [[ -f "$cfg" ]] || { yellow "尚未生成配置。"; return 1; }
    node_config_python check || {
        yellow "未通过全部检查。请核对面板后，通过菜单 1 重新生成配置并重建容器。"
        return 1
    }

}

check_image_update() {
    require_docker || return 1
    ui_field "镜像标签" "$IMAGE"
    if timeout --kill-after=5s 60s docker manifest inspect "$IMAGE" >/dev/null 2>&1; then
        green "远端镜像清单可访问：$IMAGE"
        ui_note 36 "提示" "选择 2 可拉取并应用最新镜像。"
        return 0
    fi
    if timeout --kill-after=5s 60s docker buildx imagetools inspect "$IMAGE" >/dev/null 2>&1; then
        green "远端镜像清单可访问：$IMAGE"
        ui_note 36 "提示" "选择 2 可拉取并应用最新镜像。"
        return 0
    fi
    red "无法读取远端镜像清单，请检查网络、镜像仓库访问权限或镜像标签。"
    return 1
}

version_upgrade_menu() {
    local choice
    while true; do
        echo
        ui_heading "版本与升级管理"
        show_version
        echo
        ui_item 1 "检查远端镜像仓库"
        ui_item 2 "升级节点后端"
        ui_item 0 "返回高级功能"
        echo
        read -r -p "  请选择 [0-2]： " choice || return 1
        case "$choice" in
            1) check_image_update || red "版本检查失败。"; pause ;;
            2) update_image || red "升级失败。"; pause ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

backup_menu() {
    local rc sub
    while true; do
        echo
        ui_heading "备份与恢复管理"
        ui_item 1 "创建配置与证书备份"
        ui_item 2 "查看已有备份"
        ui_item 3 "恢复配置与证书备份"
        ui_item 0 "返回高级功能"
        echo
        read -r -p "  请选择 [0-3]： " sub || return 1
        case "$sub" in
            1) backup_all || red "备份失败。"; pause ;;
            2) list_backups || red "备份列表读取失败。"; pause ;;
            3)
                if restore_backup; then
                    pause
                else
                    rc=$?
                    if ((rc != 2)); then
                        red "恢复失败。"
                        pause
                    fi
                fi
                ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

advanced_menu() {
    local choice
    while true; do
        echo
        ui_heading "高级功能"
        ui_item 1 "版本与升级管理"
        ui_item 2 "备份与恢复管理"
        ui_item 3 "协议 / TLS / 证书状态检查"
        ui_item 0 "返回主菜单"
        echo
        read -r -p "  请选择 [0-3]： " choice || return 1
        case "$choice" in
            1) version_upgrade_menu || return $? ;;
            2) backup_menu || return $? ;;
            3) certificate_status_check || red "协议 / TLS / 证书检查未通过。"; pause ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

# -------------------- Docker 管理功能 --------------------
start_node() { xb_locked _start_node "$@"; }
_start_node() {
    check_project configured || return 1
    require_docker || return 1
    check_compose_mounts || return 1
    transaction start_runtime
}

stop_node() { xb_locked _stop_node "$@"; }
_stop_node() {
    validate_project_path || return 1
    require_docker || return 1
    local id
    id="$(managed_container_id)" || return 1
    [[ -z "$id" ]] || timeout --kill-after=10s 90s docker stop "$id"
}

restart_node() { xb_locked _restart_node "$@"; }
_restart_node() {
    check_project configured || return 1
    require_docker || return 1
    check_compose_mounts || return 1
    transaction restart_runtime
}
start_runtime() {
    verify_original_container || return 1
    runtime_dirty=yes
    local result=0
    if [[ -n "$expected_tag" ]]; then compose up -d --no-deps --pull never "$SERVICE" || result=$?
    else
        compose up -d --no-deps "$SERVICE" || result=$?
        expected_tag="$(timeout --kill-after=3s 15s docker image ls --no-trunc --format '{{.ID}}' "$IMAGE")" || return 1
        [[ -z "$expected_tag" ]] || tag_touched=yes
    fi
    ((result==0)) || return 1
    wait_container_stable
}
restart_runtime() {
    verify_original_container || return 1
    runtime_dirty=yes
    compose up -d --no-deps --force-recreate --pull never "$SERVICE" || return 1
    wait_container_stable
}

status_node() {
    require_docker || return 1
    local id
    id="$(managed_container_id)" || return 1
    if [[ -z "$id" ]]; then yellow "未找到当前项目管理的节点容器。"; return 1; fi
    echo
    timeout --kill-after=3s 15s docker ps -a --filter "id=$id"
}

logs_node() {
    require_docker || return 1
    local id rc=0 interrupted=0
    id="$(managed_container_id)" || return 1
    [[ -n "$id" ]] || { red "未找到当前项目管理的节点容器。"; return 1; }
    ui_note 36 "日志" "按 Ctrl+C 退出实时日志。"
    # interrupted 每次调用都初始化为 0，由 SIGINT 设置。Compose 对 Ctrl+C
    # 可能返回非 130，因此同时检查信号标志和退出码，其余错误原样返回。
    trap 'interrupted=1' INT
    docker logs -f --tail=200 "$id" || rc=$?
    trap - INT
    if ((interrupted || rc==130)); then
        printf '\n已退出日志查看。\n'
        return 0
    fi
    return "$rc"
}

update_image() { xb_locked _update_image "$@"; }
_update_image() {
    check_project || return 1
    require_docker || return 1
    echo
    ui_note 33 "升级" "即将拉取最新镜像" "$IMAGE"
    config_state || return 1
    read -r -p "  确认更新？[y/N]： " confirm || return 1
    [[ "$confirm" =~ ^[Yy]([Ee][Ss])?$ ]] || return 0
    transaction upgrade_image
}

upgrade_image() {
    old_image="$original_tag"
    [[ -n "$old_image" ]] || old_image="$original_image"
    [[ -n "$old_image" ]] || {
        red "未找到可回滚的本地旧镜像，拒绝执行升级。请先通过菜单 2 启动节点并确认当前镜像存在。"
        return 1
    }
    check_compose_mounts || return 1
    local initial_files
    initial_files="$(stat -c '%d:%i:%s:%y:%z' -- "$PROJECT_DIR/compose.yml" "$PROJECT_DIR/config/config.yml")" || return 1
    upgraded=yes
    local result=0
    ( cd "$PROJECT_DIR" && timeout --kill-after=15s 600s docker compose -f compose.yml pull "$SERVICE" ) || result=$?
    expected_tag="$(timeout --kill-after=3s 15s docker image ls --no-trunc --format '{{.ID}}' "$IMAGE")" || return 1
    # A failed pull cannot establish ownership of a changed tag.
    if ((result)); then
        if [[ "$expected_tag" != "$original_tag" ]]; then expected_tag="$original_tag"; fi
        return 1
    fi
    [[ -n "$expected_tag" ]] || return 1
    if [[ "$(stat -c '%d:%i:%s:%y:%z' -- "$PROJECT_DIR/compose.yml" "$PROJECT_DIR/config/config.yml")" != "$initial_files" ]]; then
        red "镜像拉取期间配置发生变化，取消应用并保留外部修改。"
        return 1
    fi
    verify_original_container || return 1
    if [[ "$original" == running && "$expected_tag" == "$original_image" ]]; then
        green "运行容器已使用当前镜像。"
        return 0
    fi
    if [[ "$original" != running ]]; then
        green "镜像已更新，原节点保持未运行；下次启动生效。"
        return 0
    fi
    runtime_dirty=yes
    compose up -d --no-deps --force-recreate --pull never "$SERVICE" || return 1
    wait_container_stable
}

# Recreating the container is handled by the existing restart operation.

validate_config_file() {
    config_state "$1" || { red "配置结构不完整或异常。"; return 1; }
}
# Validate local file-mode references without contacting a panel.
check_local_cert_refs() {
    python3 -I - "$1" "${2:-}" <<'PY_CERT_REFS'
import json,pathlib,ssl,sys,time
def effective_cert(cfg,inst,node):
    if node.get("cert") is not None: return dict(node["cert"])
    local=dict(inst.get("cert") or {})
    if inst is cfg: return local
    explicit=any(local.get(k) for k in ("cert_mode","cert_file","cert_content"))
    for k,v in (cfg.get("cert") or {}).items():
        if k=="cert_dir" or (k=="auto_tls" and explicit): continue
        if not local.get(k): local[k]=v
    return local
p=pathlib.Path(sys.argv[1]); root=pathlib.Path(sys.argv[2]) if sys.argv[2] else p.parent
def check_san(decoded,name):
    if not name: return
    import ipaddress
    host=name.strip().strip('[]').lower().rstrip('.')
    try: ip=ipaddress.ip_address(host)
    except ValueError: ip=None
    for typ,value in decoded.get("subjectAltName",()):
        if not value or '\x00' in value: continue
        if ip is not None:
            if typ=="IP Address" and ipaddress.ip_address(value)==ip: return
        elif typ=="DNS":
            pattern=value.lower().rstrip('.')
            if pattern==host or (pattern.startswith('*.') and host.endswith(pattern[1:]) and host.count('.')==pattern.count('.')): return
    raise ValueError("文件证书 SAN 不覆盖配置的域名或 IP")
def validate_local_pair(crt,key,name):
    context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(str(crt),str(key),password="")
    d=ssl._ssl._test_decode_cert(str(crt))
    if not ssl.cert_time_to_seconds(d['notBefore'])<=time.time()<ssl.cert_time_to_seconds(d['notAfter']):
        raise ValueError('证书不在有效期内')
    check_san(d,name)
try:
 try:cfg=json.loads(p.read_text())
 except ValueError:
  try:import yaml;cfg=yaml.safe_load(p.read_text())
  except ImportError:
   from ruamel.yaml import YAML
   cfg=YAML(typ='safe').load(p.read_text())
 def readpath(v):
  if not isinstance(v,str) or not v: raise ValueError('证书路径缺失')
  q=pathlib.Path(v)
  if q.is_absolute():q=q.relative_to('/etc/xboard-node')
  if '..' in q.parts:raise ValueError('不安全证书路径')
  r=root/q
  if r.resolve()!=r.absolute(): raise ValueError('证书或私钥路径含符号链接')
  r.resolve().relative_to(root.resolve())
  if not r.is_file():raise ValueError('证书/私钥引用文件缺失：'+str(q))
  return r
 for inst in cfg.get('instances') or [cfg]:
  for node in inst.get('nodes') or [{}]:
   cert=effective_cert(cfg,inst,node)
   mode=str(cert.get('cert_mode') or '').strip().lower()
   if not mode:
    if cert.get('auto_tls'): mode='http'
    elif cert.get('cert_content') and cert.get('key_content'): mode='content'
    elif cert.get('cert_file') or cert.get('key_file'): mode='file'
    elif cert.get('cert_content') or cert.get('key_content'): raise ValueError('内联证书不完整')
   if mode=='content':
    import tempfile
    with tempfile.TemporaryDirectory() as folder:
     crt,key=[pathlib.Path(folder)/item for item in ('crt','key')]
     crt.write_text(cert.get('cert_content') or '')
     key.write_text(cert.get('key_content') or '')
     validate_local_pair(crt,key,cert.get('domain'))
   elif mode=='file':
    validate_local_pair(readpath(cert.get('cert_file')),readpath(cert.get('key_file')),cert.get('domain'))
except Exception as e:sys.exit('本地证书检查失败：'+str(e))
PY_CERT_REFS
}

edit_config() { xb_locked _edit_config "$@"; }
_edit_config() {
    check_project || return 1
    require_tools python3 mktemp || return 1
    [[ -f "$PROJECT_DIR/config/config.yml" ]] || {
        red "配置文件不存在，请先生成配置。"
        return 1
    }
    ( exec 9<"$PROJECT_DIR" || exit 1
      flock -n 9 || { red "其他管理操作正在运行"; exit 1; }
      edit_checked
    )
}

edit_checked() (
    local draft before current
    before="$(sha256sum "$PROJECT_DIR/config/config.yml")" || return 1
    draft="$(mktemp "$PROJECT_DIR/.edit.XXXXXXXX")" || return 1
    trap 'rm -f -- "$draft"' EXIT
    cp "$PROJECT_DIR/config/config.yml" "$draft" || return 1
    local -a editor
    local parsed
    parsed="$(python3 -I -c 'import shlex,sys
try: args=shlex.split(sys.argv[1])
except ValueError: sys.exit("EDITOR 引号不匹配")
if any(any(c in s for c in "\n\r\0") for s in args): sys.exit("EDITOR 参数包含控制字符")
print("\n".join(args))' "${EDITOR:-nano}")" || return 1
    mapfile -t editor <<< "$parsed"
    if ! command -v "${editor[0]:-}" >/dev/null 2>&1; then editor=(vi); fi
    require_tools "${editor[0]}" || return 1
    "${editor[@]}" "$draft" || return 1
    if ! safe_regular "$draft" || ! validate_config_file "$draft" >/dev/null; then
        red "配置文件格式检查失败。原配置未修改。"
        return 1
    fi
    check_local_cert_refs "$draft" "$PROJECT_DIR/config" || return 1
    safe_regular "$PROJECT_DIR/config/config.yml" || { red "原配置类型或归属已变化。"; return 1; }
    current="$(sha256sum "$PROJECT_DIR/config/config.yml")" || return 1
    [[ "$current" == "$before" ]] || { red "编辑期间原配置已变化，未覆盖。"; return 1; }
    if cmp -s -- "$draft" "$PROJECT_DIR/config/config.yml"; then green "配置未变化。"; return 0; fi
    chmod 600 "$draft" && mv -fT -- "$draft" "$PROJECT_DIR/config/config.yml" || return 1
    green "配置文件格式检查通过。"
    yellow "已保存配置，尚未验证运行。请通过菜单 4 重建容器应用修改；本次仅保存文件，不保留自动备份。"
)

show_config() {
    check_project || return 1
    [[ -f "$PROJECT_DIR/config/config.yml" ]] || return 1
    check_managed_paths config/sing_origin.json config/xray_origin.json sing_origin.json || return 1
    ui_note 33 "注意" "配置中可能含有面板 Token 和 API 密钥。"
    read -r -p "  确认查看明文配置？[y/N]： " confirm || return 1
    [[ "$confirm" =~ ^[Yy]([Ee][Ss])?$ ]] || return 0
    cat "$PROJECT_DIR/config/config.yml" || return 1
    local file
    for file in "$PROJECT_DIR/config/sing_origin.json" "$PROJECT_DIR/config/xray_origin.json"; do
        if [[ -f "$file" ]]; then
            ui_heading "$(basename "$file")"
            cat "$file" || return 1
        fi
    done
    if legacy_dns_mount "$PROJECT_DIR" && [[ -f "$PROJECT_DIR/sing_origin.json" ]]; then
        cat "$PROJECT_DIR/sing_origin.json" || return 1
    fi
}

check_compose_mounts() {
    check_project configured || return 1
    require_tools python3 || return 1
    check_service_definition || return 1
    local legacy=no
    if legacy_dns_mount "$PROJECT_DIR"; then legacy=yes; fi
    python3 -I - "$PROJECT_DIR" "$legacy" <<'CHECK' || return 1
import json,sys,pathlib
def read_config(path):
    raw=path.read_text()
    try: return json.loads(raw)
    except ValueError:
        try:
            import yaml
            return yaml.safe_load(raw)
        except ImportError:
            try:
                from ruamel.yaml import YAML
                return YAML(typ="safe").load(raw)
            except ImportError: sys.exit("手写 YAML 请安装 python3-yaml 或 python3-ruamel.yaml。脚本生成的 JSON 无需此依赖。")
            except Exception: sys.exit("YAML 解析失败，原文件未改动。")
        except Exception: sys.exit("配置格式错误，请检查 JSON 或 YAML。")
p=pathlib.Path(sys.argv[1])
try:
    d=read_config(p/"config/config.yml")
except (OSError,ValueError):
    sys.exit("无法读取配置，请检查 config.yml 及 JSON 格式。")
if not isinstance(d,dict):
    sys.exit("config.yml 顶层必须是配置对象。")
instances=d.get("instances")
if instances is not None and not isinstance(instances,list):
    sys.exit("instances 必须是实例列表。")
if not instances:
    if not isinstance(d.get("kernel",{}),dict):
        sys.exit("顶层 kernel 无效。")
    instances=[d]
lines=(p/"compose.yml").read_text().splitlines()
def clean(line): return line.split("#",1)[0].rstrip()
def indent(line): return len(line)-len(line.lstrip())
def block(parent,key):
    found=[i for i in parent if clean(lines[i])]
    if not found: sys.exit("Compose 结构不完整")
    level=min(indent(lines[i]) for i in found)
    heads=[i for i in found if indent(lines[i])==level and clean(lines[i]).strip()==key+":"]
    if len(heads)!=1: sys.exit("无法唯一定位 Compose "+key)
    start=heads[0]
    end=next((i for i in found if i>start and indent(lines[i])<=level),parent.stop)
    return range(start+1,end)
vols=block(block(block(range(len(lines)),"services"),"xboard-node"),"volumes")
mounts=[]
for i in vols:
    line=clean(lines[i]).strip()
    if not line: continue
    if not line.startswith("- "): sys.exit("无法核对长格式挂载")
    mounts.append(line[2:].strip().strip(chr(34)+chr(39)))
if len(mounts)!=len(set(mounts)): sys.exit("Compose 存在重复挂载")
if "./config:/etc/xboard-node" not in mounts:
    sys.exit("缺少 config 目录挂载")
legacy="./sing_origin.json:/etc/xboard-node/sing_origin.json:ro" in mounts
if legacy != (sys.argv[2]=="yes"): sys.exit("旧版挂载位置不匹配")
custom="./config/unlock-resolv.conf:/etc/resolv.conf:ro" in mounts
system="/etc/resolv.conf:/etc/resolv.conf:ro" in mounts
if sum((legacy,custom,system))!=1:
    enabled=[name for flag,name in ((legacy,"旧版 Sing-box"),(custom,"自定义 DNS"),(system,"系统 DNS")) if flag]
    sys.exit("DNS 挂载必须且只能启用一种，当前检测到："+("、".join(enabled) or "无"))
for index,inst in enumerate(instances,1):
    if not isinstance(inst,dict) or not isinstance(inst.get("kernel",{}),dict):
        sys.exit(f"实例 {index} 缺少有效的 kernel 配置。")
    k={**(d.get("kernel") or {}),**{key:value for key,value in inst.get("kernel",{}).items() if value not in ("",None)}}
    k["type"]=k.get("type") or "singbox"
    if k.get("type") not in ("singbox","xray"):
        sys.exit(f"实例 {index} 的 kernel.type 缺失或不受支持。")
    f=k.get("custom_config")
    if f is not None and not isinstance(f,str):
        sys.exit(f"实例 {index} 的 custom_config 应为路径字符串。")
    if f=="/etc/xboard-node/sing_origin.json" and legacy and k["type"]=="singbox":
        if not (p/"sing_origin.json").is_file(): sys.exit("缺少旧版 DNS 文件")
        print("旧版 Sing-box DNS 挂载")
        continue
    if f:
        if f != "/etc/xboard-node/"+({"singbox":"sing_origin.json","xray":"xray_origin.json"}[k["type"]]): sys.exit("内核与 DNS 文件路径不一致")
        if not (p/"config"/pathlib.Path(f).name).is_file() or not custom or not (p/"config/unlock-resolv.conf").is_file():
            sys.exit("DNS 文件或挂载不匹配，请通过菜单 9 重新设置")
    elif not system:
        sys.exit("请通过菜单 9 同步系统 DNS")
    print(k["type"],f or "系统 DNS")
CHECK
    check_local_cert_refs "$PROJECT_DIR/config/config.yml" || return 1
    dns_value current >/dev/null || return 1
    green "Compose 配置及挂载检查通过。"
    echo
    return 0
}

# -------------------- 卸载功能 --------------------
remove_managed_container() {
    local id
    id="$(managed_container_id)" || return 1
    [[ "$id" == "${1-$id}" ]] || { red "等待确认期间容器实例已变化，取消移除。"; return 1; }
    if [[ -n "$id" ]]; then timeout --kill-after=10s 90s docker rm -f "$id" || return 1; fi
    id="$(managed_container_id)" || return 1
    [[ -z "$id" ]] || { red "本项目容器仍存在。"; return 1; }
}

remove_container_only() { xb_locked _remove_container_only "$@"; }
_remove_container_only() {
    local selected_id confirm
    require_docker || return 1
    selected_id="$(managed_container_id)" || return 1
    echo
    yellow "此操作只删除 Docker 容器，不删除配置和项目文件。"
    read -r -p "  确认停止并移除容器？[y/N]： " confirm || return 1
    [[ "$confirm" =~ ^[Yy]([Ee][Ss])?$ ]] || return 0
    remove_managed_container "$selected_id" || { red "无法确认容器已移除"; return 1; }
    green "容器已移除，项目文件和管理命令保留。"
}

check_uninstall_files() {
    check_manager_config_file "$MANAGER_CONFIG" || return 1
    if [[ -e "$MANAGER_BIN" || -L "$MANAGER_BIN" ]]; then
        is_manager_script "$MANAGER_BIN" || { red "管理命令身份不匹配，拒绝卸载。"; return 1; }
    fi
}

full_uninstall() { xb_locked _full_uninstall "$@"; }
_full_uninstall() {
    local offline delete_confirm selected_id
    check_uninstall_files || return 1
    echo
    ui_heading "卸载 Xboard-Node" 31 >&2
    ui_note 33 "移除" "将移除节点容器和 xbnode 管理命令。" \
                     "是否删除项目目录需单独确认。"
    if ! require_docker; then
        yellow "无法确认容器状态。保留项目目录、节点配置和证书。"
        read -r -p "  仅删除 xbnode 管理命令和管理配置？[y/N]： " offline || return 1
        [[ "$offline" =~ ^[Yy]([Ee][Ss])?$ ]] || return 2
        check_uninstall_files || return 1
        rm -f -- "$MANAGER_BIN" "$MANAGER_CONFIG" || return 1
        green "已移除管理命令和管理配置，未处理容器。"
        return 0
    fi
    echo
    selected_id="$(managed_container_id)" || return 1
    ui_note 33 "注意" "回车保留目录，仍会移除容器和管理命令。"
    read -r -p "  是否删除整个项目目录 $PROJECT_DIR？[y/N]： " delete_confirm || return 1
    case "$delete_confirm" in
        ""|[Nn]|[Nn][Oo]|[Yy]|[Yy][Ee][Ss]) ;;
        *) yellow "输入无效，已取消卸载。"; return 2 ;;
    esac
    if [[ "$delete_confirm" =~ ^[Yy]([Ee][Ss])?$ ]]; then
        validate_project_path && check_no_submounts "$PROJECT_DIR" || return 1
        if [[ -d "$PROJECT_DIR" ]]; then
            local origin=""
            if [[ -d "$PROJECT_DIR/.git" ]]; then origin="$(git -C "$PROJECT_DIR" remote get-url origin 2>/dev/null || true)"; fi
            if [[ "$origin" != "$REPO_URL" && "$origin" != "${REPO_URL%.git}" ]]; then
                [[ -f "$PROJECT_DIR/compose.yml" ]] && check_service_definition || { red "无法确认项目目录归属，停止卸载。"; return 1; }
            fi
        fi
    fi
    check_uninstall_files || return 1
    remove_managed_container "$selected_id" || { red "容器移除失败，保留项目及管理命令。"; return 1; }
    if [[ "$delete_confirm" =~ ^[Yy]([Ee][Ss])?$ ]]; then
        validate_project_path && check_no_submounts "$PROJECT_DIR" || return 1
        case "$PROJECT_DIR" in
            /root/xboard-node|/opt/xboard-node|/home/*/xboard-node)
                if [[ "$PROJECT_DIR" =~ ^(/root|/opt|/home/[^/]+)/xboard-node$ && -d "$PROJECT_DIR" && ! -L "$PROJECT_DIR" ]]; then
                    rm -rf -- "$PROJECT_DIR" || return 1
                    green "项目目录已删除。"
                else
                    yellow "项目目录不存在或是符号链接，未执行目录删除。"
                fi
                ;;
            *) red "项目目录不在允许自动删除的路径范围内，已保留：$PROJECT_DIR" ;;
        esac
    else
        yellow "未输入 Y，项目目录保留：$PROJECT_DIR"
    fi
    rm -f -- "$MANAGER_BIN" "$MANAGER_CONFIG" || return 1
    green "全局管理命令已卸载。"
    echo "Docker 容器已移除。"
    echo
    yellow "注意：Docker 镜像没有自动删除。"
    echo "如需释放镜像空间，可自行执行：docker image rm $IMAGE"
}

uninstall_menu() {
    local choice
    while true; do
        echo
        ui_heading "卸载 Xboard-Node"
        ui_note 36 "保留" "选择 1 会保留项目目录、配置、证书和备份。"
        ui_note 33 "注意" "选择 2 后，脚本会单独询问是否删除目录。"
        echo
        ui_item 1 "仅停止并移除节点容器"
        ui_item 2 "卸载管理命令并移除节点容器"
        ui_item 0 "返回主菜单"
        echo
        read -r -p "  请选择 [0-2]： " choice || return 1
        case "$choice" in
            1) remove_container_only || red "运行实例移除失败。"; pause ;;
            2) if full_uninstall; then return 2; else
                    local un_rc=$?
                    if ((un_rc!=2)); then red "卸载未完成。"; pause; fi
               fi ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

# -------------------- 管理菜单 --------------------
show_menu() {
    if [[ -t 1 && ${TERM:-} != dumb ]]; then clear 2>/dev/null || true; fi
    blue '================================================='
    ui_text '1;36' "           Xboard-Node 节点管理面板${SCRIPT_VERSION}"
    printf '\n'
    blue '================================================='
    ui_field "项目目录" "$PROJECT_DIR"
    ui_field "配置文件" "$PROJECT_DIR/config/config.yml"
    ui_field "备份目录" "$PROJECT_DIR/backup"
    local cmd
    local -a missing=()
    for cmd in python3 openssl flock cmp tar git docker; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if ((${#missing[@]})); then ui_field "缺少工具" "${missing[*]}（部分操作不可用）" 33; fi
    local cfg_rc=0
    config_state >/dev/null 2>&1 || cfg_rc=$?
    if ((cfg_rc==0)); then ui_field "配置状态" "已配置" 32
    elif ((cfg_rc==1)); then ui_field "配置状态" "待初始化" 33
    else ui_field "配置状态" "异常，请检查 config.yml" 31 >&2; fi
    local overview
    if overview="$(timeout --kill-after=1s 3s docker container inspect -f '{{.State.Status}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}|{{index .Config.Labels "com.docker.compose.service"}}' "$CONTAINER" 2>/dev/null)"; then
        if [[ "$overview" != *"|$PROJECT_DIR|$SERVICE" ]]; then ui_field "服务状态" "同名容器归属不符" 33
        elif [[ "$overview" == running\|* ]]; then ui_field "服务状态" "运行中" 32
        else ui_field "服务状态" "${overview%%|*}" 33; fi
    elif overview="$(timeout --kill-after=1s 3s docker ps -a --format '{{.Names}}' 2>/dev/null)" && ! grep -Fxq "$CONTAINER" <<<"$overview"; then
        ui_field "服务状态" "未运行" 33
    else
        ui_field "服务状态" "无法查询 Docker" 33
    fi
    ui_main_items "Xboard-Node"
}

main_menu() {
    local choice
    load_manager_config || exit 1
    while true; do
        show_menu
        read -e -r -p "  请输入操作编号 [0-11]： " choice || exit 0
        case "$choice" in
            1)
                install_flow menu || red "初始化未完成。"
                pause ;;
            2) start_node || red "启动失败。"; pause ;;
            3) stop_node || red "停止失败。"; pause ;;
            4) restart_node || red "重启失败。"; pause ;;
            5) status_node || red "状态查询失败。"; pause ;;
            6) logs_node || red "日志查看失败。"; pause ;;
            7) show_config || red "查看配置失败。"; pause ;;
            8) edit_config || red "编辑或校验配置失败。"; pause ;;
            # DNS 管理菜单内部已对实际操作和错误输入 pause；返回主菜单时不再重复暂停。
            9) manage_custom_dns || red "自定义 DNS 操作失败。" ;;
            10) advanced_menu || red "操作失败" ;;
            11)
                if uninstall_menu; then :; else
                    local un_rc=$?
                    if ((un_rc==2)); then exit 0; else red "卸载未完成"; fi
                fi ;;
            0) exit 0 ;;
            *) red "无效选项，请输入 0–11。"; pause ;;
        esac
    done
}

# -------------------- 入口 --------------------
require_root

case "${1:-menu}" in
    install|menu) require_interactive_tty || exit 1 ;;
esac

case "${1:-menu}" in
    install)
        load_manager_config || exit 1
        install_flow install || exit 1
        ;;
    menu)
        main_menu
        ;;
    *)
        echo "用法："
        echo "  bash ${0##*/}          打开管理菜单"
        echo "  bash ${0##*/} install  安装 / 初始化项目"
        exit 1
        ;;
esac

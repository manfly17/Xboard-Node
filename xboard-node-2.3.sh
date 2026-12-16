#!/usr/bin/env bash
# Xboard-Node 安装与管理脚本
# 安装后使用：xbnode
# 适用：Debian、Ubuntu
# 依赖：Docker Engine、Docker Compose V2、Python3
set -Eeuo pipefail
umask 077
readonly SCRIPT_VERSION="2.3"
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
green()  { printf '\033[32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
red()    { printf '\033[31m%s\033[0m\n' "$*" >&2; }
blue()   { printf '\033[36m%s\033[0m\n' "$*"; }
pause() {
    echo
    read -r -p "按回车键继续..." _ || true
}

confirm_yes_default_yes() {
    local prompt="$1" answer
    read -r -p "$prompt [Y/n]: " answer || return 1
    [[ -z "$answer" || "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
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
    docker compose version >/dev/null 2>&1 || {
        red "未检测到 Docker Compose V2。"
        return 1
    }
    docker info >/dev/null 2>&1 || { red "Docker 服务不可用。"; return 1; }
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
    require_tools git python3 openssl flock mktemp || return 1
    require_docker || return 1
    green "依赖检查通过。"
    return 0
}

check_manager_config_file() {
    local file="$1" owner mode
    [[ -e "$file" ]] || return 0
    if [[ -L "$file" || ! -f "$file" ]]; then
        red "管理器配置不是普通文件或为符号链接：$file"
        return 1
    fi
    owner="$(stat -c '%u' -- "$file" 2>/dev/null)" || return 1
    mode="$(stat -c '%a' -- "$file" 2>/dev/null)" || return 1
    if [[ "$owner" != 0 ]] || (( (8#$mode & 077) != 0 )); then
        red "管理器配置必须由 root 所有且权限不宽于 600：$file"
        return 1
    fi
}

load_manager_config() {
    if [[ -e "$MANAGER_CONFIG" || -L "$MANAGER_CONFIG" ]]; then
        check_manager_config_file "$MANAGER_CONFIG" || return 1
        # 仅加载 root 所有且不可被组/其他用户修改的管理器配置。
        # shellcheck disable=SC1090
        source "$MANAGER_CONFIG"
    fi
    if [[ "$PROJECT_DIR" != /* || "$PROJECT_DIR" == "/" || "$PROJECT_DIR" == *$'\n'* ]]; then
        red "管理器配置中的 PROJECT_DIR 必须是有效的绝对目录路径。"
        return 1
    fi
}

save_manager_config() {
    local dir tmp
    dir="$(dirname "$MANAGER_CONFIG")"
    mkdir -p "$dir" || return 1
    [[ ! -L "$dir" && ! -L "$MANAGER_CONFIG" ]] || { red "拒绝写入符号链接管理器配置路径。"; return 1; }
    tmp="$(mktemp "$dir/.xboard-node-manager.XXXXXXXX")" || return 1
    if ! printf 'PROJECT_DIR=%q\n' "$PROJECT_DIR" > "$tmp" || ! chmod 600 "$tmp" || ! mv -fT -- "$tmp" "$MANAGER_CONFIG"; then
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
        docker compose -f compose.yml "$@"
    )
}

check_managed_paths() {
    local item
    for item in "$@"; do
        if [[ -L "$PROJECT_DIR/$item" ]]; then
            red "不支持符号链接：$PROJECT_DIR/$item。请确认实际路径后再操作。"
            return 1
        fi
    done
    return 0
}

check_project() {
    check_managed_paths config compose.yml config/config.yml || return 1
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
    if [[ "${1:-}" == configured && ! -f "$PROJECT_DIR/config/config.yml" ]]; then
        red "缺少 config/config.yml，请先通过菜单 1 生成配置。"
        return 1
    fi
}

# 快照仅在本次变更期间存在。恢复失败时保护唯一可用副本。
transaction() (
    local work rc=0 item old_image="" restart=no dirty=no
    require_tools flock mktemp cp find || return 1
    # 序列化管理脚本对同一项目的写入。
    exec 9<"$PROJECT_DIR" || return 1
    flock -n 9 || { red "其他管理操作正在运行"; return 1; }
    local -a files=(compose.yml config)
    # 恢复时可能写入或移除根目录的旧版 DNS 文件，回滚时须恢复原状态。
    if [[ "$1" == restore_files ]]; then files+=(sing_origin.json); fi
    check_managed_paths "${files[@]}" config/config.yml || return 1
    work="$(mktemp -d "$PROJECT_DIR/.rollback.XXXXXXXX")" || return 1
    finish_change() {
        local status=$?
        trap - EXIT
        trap '' INT TERM HUP
        if ((status != 0)) && [[ "$dirty" == yes ]]; then
            red "操作失败，正在回滚。"
            for item in "${files[@]}"; do
                if [[ -d "$work/old/$item" ]]; then
                    mkdir -p "$PROJECT_DIR/$item" && find "$PROJECT_DIR/$item" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + &&
                    cp -a "$work/old/$item/." "$PROJECT_DIR/$item/" || rc=1
                else
                    rm -rf -- "$PROJECT_DIR/$item" || rc=1
                    if [[ -e "$work/old/$item" ]]; then
                        cp -a "$work/old/$item" "$PROJECT_DIR/" || rc=1
                    fi
                fi
            done
            if [[ -n "$old_image" ]]; then
                docker image tag "$old_image" "$IMAGE" || rc=1
            fi
            if ((rc)); then red "文件或镜像回滚失败；唯一恢复材料保留在：$work/old"; exit 1; fi
            if [[ "$restart" == yes ]]; then
                apply_container || rc=1
            elif [[ "$restart" == remove ]]; then
                compose rm -sf "$SERVICE" || rc=1
                if docker inspect "$CONTAINER" >/dev/null 2>&1; then rc=1; fi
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
    for item in "${files[@]}"; do
        if [[ -e "$PROJECT_DIR/$item" ]]; then
            cp -a "$PROJECT_DIR/$item" "$work/old/" || exit 1
        fi
    done
    dirty=yes
    "$@" || exit 1
    exit 0
)

apply_container() {
    if docker inspect "$CONTAINER" >/dev/null 2>&1; then
        restart=yes
    else
        restart=remove
    fi
    compose up -d --force-recreate "$SERVICE" || return 1
    # 允许启动时短暂重启，要求连续四次观测正常且重启次数不再增长。
    local state previous="" stable=0 attempt
    for ((attempt=0; attempt<45; attempt++)); do
        state="$(docker inspect -f '{{.State.Status}}:{{.RestartCount}}:{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$CONTAINER" 2>/dev/null)" || state=""
        if [[ "$state" =~ ^running:[0-9]+:(none|healthy)$ ]]; then
            if [[ "$state" == "$previous" ]]; then stable=$((stable+1)); else stable=1; fi
            if ((stable>=4)); then return 0; fi
        else
            stable=0
        fi
        previous="$state"
        sleep 1
    done
    red "容器未稳定运行，最后状态为 ${state:-无法读取}"
    return 1
}

install_manager_command() {
    if [[ "$SELF_PATH" != "$MANAGER_BIN" ]]; then
        [[ -f "$SELF_PATH" ]] || {
            red "无法定位当前脚本文件：$SELF_PATH"
            return 1
        }
        install -m 755 "$SELF_PATH" "$MANAGER_BIN" || return 1
    fi
    save_manager_config || return 1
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
    python3 - "$PROJECT_DIR/config/config.yml" <<'PY_CONFIG_STATE'
import json, pathlib, sys
p=pathlib.Path(sys.argv[1])
if not p.is_file() or p.stat().st_size == 0:
    raise SystemExit(1)
raw=p.read_text(encoding="utf-8")
try:
    data=json.loads(raw)
except Exception:
    try:
        import yaml
        data=yaml.safe_load(raw)
    except ImportError:
        try:
            from ruamel.yaml import YAML
            data=YAML(typ="safe").load(raw)
        except ImportError:
            raise SystemExit(2)
        except Exception:
            raise SystemExit(2)
    except Exception:
        raise SystemExit(2)
if not isinstance(data,dict) or not data:
    raise SystemExit(1)
instances=data.get("instances")
if instances is None:
    if not isinstance(data.get("kernel"),dict):
        raise SystemExit(2)
    instances=[data]
elif not isinstance(instances,list):
    raise SystemExit(2)
if not instances:
    raise SystemExit(1)
for inst in instances:
    if not isinstance(inst,dict):
        raise SystemExit(2)
    kernel=inst.get("kernel")
    if not isinstance(kernel,dict):
        raise SystemExit(2)
    if kernel.get("type") not in ("singbox","xray"):
        raise SystemExit(2)
    nodes=inst.get("nodes")
    if nodes is None:
        # 单节点配置由 panel.node_id 表示
        panel=inst.get("panel")
        if not isinstance(panel,dict) or not panel.get("node_id"):
            raise SystemExit(1)
    elif not isinstance(nodes,list):
        raise SystemExit(2)
    elif not nodes:
        raise SystemExit(1)
    elif any(not isinstance(n,dict) or not n.get("node_id") for n in nodes):
        raise SystemExit(2)
raise SystemExit(0)
PY_CONFIG_STATE
}

# -------------------- 安装项目 --------------------
install_project() {
    check_dependencies || return 1
    PROJECT_DIR="$DEFAULT_DIR"
    echo
    blue "项目固定安装目录：$PROJECT_DIR"
    if [[ -d "$PROJECT_DIR/.git" ]]; then
        yellow "检测到已有 Git 项目，保留现有仓库，不自动拉取更新。"
    elif [[ -d "$PROJECT_DIR" && -z "$(ls -A "$PROJECT_DIR" 2>/dev/null)" ]]; then
        git clone -b "$REPO_BRANCH" --depth 1 "$REPO_URL" "$PROJECT_DIR" || return 1
        fresh_clone=yes
    elif [[ -e "$PROJECT_DIR" ]]; then
        red "目录已经存在且不是空目录，也不是 Git 项目。"
        red "为避免覆盖已有文件，请更换目录或先自行处理。"
        return 1
    else
        mkdir -p "$(dirname "$PROJECT_DIR")"
        git clone -b "$REPO_BRANCH" --depth 1 "$REPO_URL" "$PROJECT_DIR" || return 1
        fresh_clone=yes
    fi
    [[ -f "$PROJECT_DIR/config/config.yml.example" || \
       -f "$PROJECT_DIR/config/config.yml" ]] || {
        red "未找到官方配置模板，请检查项目目录。"
        return 1
    }
    mkdir -p "$PROJECT_DIR/config" || return 1
}

install_flow() {
    local fresh_clone=no
    install_project || return 1
    transaction configure_install "$1"
}

configure_install() {
    local regen=no config_choice
    local config_rc=0
    config_state || config_rc=$?
    case "$config_rc" in
        0)
            echo
            yellow "检测到有效的节点配置。"
            echo "1. 保留现有配置，仅检查 / 修复运行配置"
            echo "2. 重新生成节点配置"
            read -r -p "请选择 [1]： " config_choice || return 1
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
            red "检测到 config.yml 非空但格式或结构异常。为避免覆盖现有数据，已停止初始化。"
            red "请先检查配置文件，或确认后手动移走该文件再重新初始化。"
            return 1
            ;;
    esac

    if [[ "$regen" == no ]]; then
        if [[ ! -f "$PROJECT_DIR/compose.yml" ]]; then
            repair_compose || return 1
        fi
        compose config -q || return 1
        yellow "已保留原配置和挂载。"
    else
        # 到 DNS 选择完成前不写入配置，取消时无需还原目录。
        generate_config || return 1
    fi

    echo
    blue "========== 初始化完成，正在启动节点 =========="
    echo "配置文件：$PROJECT_DIR/config/config.yml"
    echo "运行方式：Docker Compose"
    # 初始化成功即应用配置并启动容器，不再二次询问；失败时由外层事务回滚。
    apply_container || return 1
    green "Xboard-Node 已启动并通过运行状态检查。"

    install_manager_command || return 1
}
# 2.1 的根目录文件仅用于兼容旧挂载和旧备份。
legacy_dns_mount() {
    # 对脚本生成的短格式卷挂载逐行匹配，忽略注释，兼容离线备份。
    grep -Eq "^[[:space:]]*-[[:space:]]*['\"]?\\./sing_origin\\.json:/etc/xboard-node/sing_origin\\.json:ro['\"]?[[:space:]]*(#.*)?$" "$1/compose.yml" 2>/dev/null
}

dns_value() {
    local legacy=no
    if legacy_dns_mount "$PROJECT_DIR"; then legacy=yes; fi
    python3 - "$PROJECT_DIR" "$1" "$legacy" <<'DNSREAD'
import ipaddress,json,pathlib,sys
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
root=pathlib.Path(sys.argv[1])
base=root/"config"
repair=sys.argv[2]=="repair"
def parse(value):
    if isinstance(value,dict):
        value=value.get("server") or value.get("address")
    if not isinstance(value,str) or "%" in value: raise ValueError
    return str(ipaddress.ip_address(value.strip()))
def read_native(path):
    data=json.loads(path.read_text())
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
    sys.exit(0)
if not (base/"config.yml").exists() and not repair:
    print("1.1.1.1")
    sys.exit()
try:
    cfg=read_config(base/"config.yml")
    if not isinstance(cfg,dict):
        conflict("config.yml 顶层必须是配置对象。")
    instances=cfg.get("instances")
    if instances is not None and not isinstance(instances,list):
        conflict("instances 必须是实例列表。")
    if not instances:
        if not isinstance(cfg.get("kernel"),dict):
            conflict("instances 为空且缺少顶层 kernel。")
        instances=[cfg]
    for index,inst in enumerate(instances,1):
        if not isinstance(inst,dict) or not isinstance(inst.get("kernel"),dict):
            conflict(f"实例 {index} 缺少有效的 kernel 配置。")
        if inst["kernel"].get("type") not in ("singbox","xray"):
            conflict(f"实例 {index} 的 kernel.type 缺失或不受支持。")
        k=inst["kernel"]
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
    print("system" if repair else "1.1.1.1")
    sys.exit()
if not (root/"compose.yml").exists() and set(refs)=={"sing_origin.json"}:
    legacy=not (base/refs[0]).exists() and (root/refs[0]).is_file()
if legacy and set(refs)!={"sing_origin.json"}:
    conflict("旧版挂载与实例配置不一致")
resolver=base/"unlock-resolv.conf"
address=None
if not legacy and resolver.exists():
    try:
        values=[parse(line.split()[1]) for line in resolver.read_text().splitlines()
                if line.split()[:1]==["nameserver"]]
        if len(values)!=1: raise ValueError
        address=values[0]
    except errors:
        action="内核 DNS 一致时将据此重建" if repair else "尝试读取内核 DNS"
        print(f"警告：unlock-resolv.conf 缺少唯一有效的 nameserver，{action}。",file=sys.stderr)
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
    if not repair: conflict(reason)
    print(f"警告：{reason}，将按内核 DNS 重建解析文件。",file=sys.stderr)
print("legacy" if repair and legacy else ip)
DNSREAD
}

choose_install_dns() {
    local answer current
    blue "========== 自定义 DNS 解锁 IP =========="
    echo "新安装默认启用自定义 DNS。"
    echo "直接回车将启用自定义 DNS，并采用默认地址 1.1.1.1。"
    read -r -p "是否启用自定义 DNS？[Y/n]： " answer || return 1
    answer="${answer:-y}"
    case "$answer" in
        y|Y|yes|YES|Yes)
            current="$(dns_value current)" || return 1
            [[ "$current" =~ ^[0-9a-fA-F:.]+$ ]] || current="1.1.1.1"
            read -r -p "请输入 DNS 解锁 IP [${current}]： " DNS_IP || return 1
            DNS_IP="${DNS_IP:-$current}"
            DNS_IP="$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_address(sys.argv[1]))' "$DNS_IP" 2>/dev/null)" || {
                red "DNS IP 无效，请输入有效的 IPv4 或 IPv6 地址。"
                return 1
            }
            CUSTOM_DNS_ENABLED=yes
            green "已启用自定义 DNS：${DNS_IP}"
            ;;
        n|N|no|NO|No)
            DNS_IP=""
            CUSTOM_DNS_ENABLED=no
            yellow "已选择系统 DNS。"
            ;;
        *)
            red "输入无效，请输入 y 或 n；直接回车默认启用自定义 DNS。"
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
            tmp="$(mktemp "$PROJECT_DIR/config/.resolver.XXXXXXXX")" || return 1
            trap 'rm -f -- "$tmp"' EXIT
            printf 'nameserver %s\n' "$target" > "$tmp" && mv -fT -- "$tmp" "$PROJECT_DIR/config/unlock-resolv.conf" || return 1
            write_compose_file yes ;;
    esac
)

update_dns_mount() {
    local mode=$1 file="$PROJECT_DIR/compose.yml"
    [[ ! -L "$file" ]] || { red "拒绝修改符号链接 compose.yml"; return 1; }
    if [[ ! -s "$file" || "${fresh_clone:-no}" == yes ]]; then write_compose_file "$mode"; return; fi
    python3 - "$file" "$mode" <<'MOUNT'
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
    python3 - "$PROJECT_DIR/config" "$DNS_IP" <<'DNSPY' || return 1
import sys, pathlib, json, os, tempfile
base=pathlib.Path(sys.argv[1])
ip=sys.argv[2]
cfg=base/"config.yml"
yaml_codec=None
try:
    data=json.loads(cfg.read_text())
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
    if not isinstance(data.get("kernel"),dict):
        sys.exit("instances 为空且缺少顶层 kernel。")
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
for index,inst in enumerate(instances,1):
    if not isinstance(inst,dict) or not isinstance(inst.get("kernel"),dict):
        sys.exit(f"实例 {index} 缺少有效的 kernel 配置。")
    k=inst["kernel"]
    kind=k.get("type")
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
    k.pop("custom_config",None)
    if ip:
        used.add(kind)
        k["custom_config"]=prefix+names[kind]
# 写入或删除前先检查两个内核文件，避免丢失手工添加的分流、缓存或上游规则。
for kind,name in names.items():
    path=base/name
    if path.is_symlink():
        sys.exit(f"DNS 文件为符号链接，未覆盖：{path}")
    if not path.exists():
        continue
    try:
        previous=json.loads(path.read_text())
        dns=previous["dns"]
        servers=dns["servers"]
        if not isinstance(servers,list) or len(servers)!=1:
            raise ValueError
        item=servers[0]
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
if ip:
    write(base/"unlock-resolv.conf","nameserver "+ip)
else:
    if not pathlib.Path("/etc/resolv.conf").is_file(): sys.exit("缺少系统 resolv.conf")
    if (base/"unlock-resolv.conf").exists(): (base/"unlock-resolv.conf").unlink()
for kind,name in names.items():
    path=base/name
    if kind in used:
        native=({"dns":{"servers":[{"type":"udp","tag":"unlock-dns","server":ip}],"final":"unlock-dns"},
                 "route":{"default_domain_resolver":"unlock-dns"}} if kind=="singbox" else
                {"dns":{"servers":[ip],"disableFallback":True}})
        write(path,json.dumps(native,indent=2))
    elif path.is_file(): path.unlink()
if yaml_codec:
    import io
    buf=io.StringIO()
    yaml_codec.dump(data,buf)
    write(cfg,buf.getvalue())
else: write(cfg,json.dumps(data,ensure_ascii=False,indent=2))
DNSPY
    update_dns_mount "$CUSTOM_DNS_ENABLED" || return 1
    check_compose_mounts >/dev/null || return 1
}

generate_config() {
    [[ -d "$PROJECT_DIR/config" ]] || { red "找不到 config 目录"; return 1; }

    echo
    blue "========== Xboard-Node 配置生成 =========="
    echo "请选择内核："
    echo "1. Sing-box"
    echo "2. Xray"
    local kernel_choice kernel
    read -r -p "请选择运行内核 [1]： " kernel_choice
    kernel_choice="${kernel_choice:-1}"
    case "$kernel_choice" in
        1) kernel="singbox" ;;
        2) kernel="xray" ;;
        *) red "无效选择。"; return 1 ;;
    esac
    choose_install_dns || return 1
    echo
    blue "========== 面板及节点配置 =========="
    echo "接下来输入面板地址、Token、节点 ID 和证书配置。"
    echo
    if ! node_config_python "$kernel"; then
        red "配置生成失败。"
        return 1
    fi
    sync_dns || return 1
    python3 -m json.tool "$PROJECT_DIR/config/config.yml" >/dev/null || return 1
    green "配置生成完成。"
    echo "配置文件：$PROJECT_DIR/config/config.yml"
}

node_config_python() {
    python3 - "$PROJECT_DIR" "$1" <<'PY'
import os, sys, json, shutil, pathlib, subprocess, tempfile, hashlib, ipaddress
import urllib.parse, urllib.request, urllib.error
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
if kernel!="check": cert_dir.mkdir(parents=True, exist_ok=True)

def ask(prompt, default=None):
    value = input(prompt).strip()
    return value if value else default

def get_node_config(panel_url, token, node_id):
    """从 Xboard 获取节点真实配置，不在错误时猜测。"""
    url = panel_url.rstrip("/") + "/api/v1/server/UniProxy/config"
    params = urllib.parse.urlencode({
        "node_id": str(node_id),
        "token": token
    })
    if not url.startswith(("http://","https://")) or not urllib.parse.urlsplit(url).hostname:
        raise ValueError("面板地址无效")
    request = urllib.request.Request(
        url + "?" + params,
        headers={"Accept": "application/json"}
    )
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            raw=response.read(4*1024*1024+1)
            if len(raw)>4*1024*1024: raise ValueError("面板响应超过 4 MiB")
            result = json.loads(raw.decode("utf-8"))
    except urllib.error.HTTPError as e:
        raise ValueError(f"节点 {node_id} API 请求失败，HTTP {e.code}")
    except urllib.error.URLError as e:
        raise ValueError(f"节点 {node_id} API 网络连接失败：{e.reason}")
    except Exception as e:
        raise ValueError(f"节点 {node_id} API 返回数据异常：{e}")
    if not isinstance(result, dict):
        raise ValueError(f"节点 {node_id} API 返回格式错误")
    if result.get("status") == "fail":
        raise ValueError(
            f"节点 {node_id} 查询失败：{result.get('message', '未知错误')}"
        )
    protocol = str(result.get("protocol", "")).lower()
    if not protocol:
        raise ValueError(f"节点 {node_id} 未返回 protocol 字段")
    return result

def _as_int(value):
    try:
        if isinstance(value, bool):
            return int(value)
        return int(str(value).strip())
    except (TypeError, ValueError):
        return None

def _get_sni(config):
    settings = config.get("tls_settings") or {}
    for obj in (settings, config):
        for key in ("server_name","serverName","sni"):
            value=obj.get(key)
            if isinstance(value,str) and value.strip():
                return value.strip().lower().rstrip(".")
    # HTTP Host、插件 host 和 Reality 伪装域名均不能当作普通 TLS 的 SNI。
    return str(config.get("domain") or "").strip().lower().rstrip(".")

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

def _panel_cert_mode(cert):
    # 普通节点 REST 的 mapstructure 解码按 cert_mode 取值。
    if not isinstance(cert,dict):
        raise ValueError("面板 cert_config 必须为 JSON 对象")
    value=cert.get("cert_mode")
    if value is not None and not isinstance(value,str):
        raise ValueError("cert_config.cert_mode 必须是字符串")
    mode=(value or "").strip().lower()
    if not mode and "mode" in cert:
        if "cert_mode" in cert:
            raise ValueError("cert_config.cert_mode 为空，mode 别名无法替代它")
        raise ValueError("cert_config 缺少 cert_mode 字段，请将 mode 改为 cert_mode")
    return mode

def _active_panel_cert(config, sni=""):
    """
    检查 Xboard 是否下发了后端 1.13 可识别且字段完整的 cert_config。
    面板证书优先于本地证书；若面板配置无效，必须停止，不能假装本地证书会覆盖它。
    """
    if "cert_config" not in config or config.get("cert_config") is None:
        return False, ""
    cert = config.get("cert_config")
    mode = _panel_cert_mode(cert)
    if not mode:
        raise ValueError("该入站需要 TLS 证书。请填写有效的 cert_config.cert_mode，或移除 cert_config 并在本地配置证书。")
    if mode=="none":
        raise ValueError("该入站需要 TLS 证书，不能使用 cert_mode=none。请配置有效证书，或移除 cert_config 并在本地配置证书。")
    domain = str(cert.get("domain") or "").strip()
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
    result=run("x509","-in",crt,"-noout",flag,sni)
    if not result.endswith(b" does match certificate"):
        raise ValueError("证书不覆盖当前域名或 IP："+sni)

def check_panel_pair(c,mode,sni):
    if mode=="content":
        with tempfile.TemporaryDirectory() as tmp:
            paths=[pathlib.Path(tmp)/n for n in ("cert","key")]
            for p,k in zip(paths,("cert_content","key_content")): p.write_text(c[k])
            validate_pair(*paths,sni)
    elif mode=="file":
        paths=[]
        for k in ("cert_file","key_file"):
            rel=pathlib.Path(c[k]).relative_to("/etc/xboard-node")
            path=(config_dir/rel).resolve()
            path.relative_to(config_dir.resolve())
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
                if field in nested and nested[field] is not None and nested[field]!=config.get(field):
                    return "UNKNOWN",f"请核对顶层 {field} 与 {key}，后端直接读取顶层字段"
    tls=_as_int(config.get("tls",0))
    if tls not in (0,1,2): return "UNKNOWN","tls 必须为 0/1/2"
    if tls==2:
        if protocol not in ("vless","trojan") and not (kernel=="xray" and protocol=="vmess"):
            return "UNKNOWN","当前协议或内核不支持该 REALITY 配置"
        t=config.get("tls_settings") or {}
        ok=lambda key: isinstance(t.get(key),str) and t[key].strip()
        if not ok("private_key") or not (ok("server_name") or ok("dest")):
            return "UNKNOWN","REALITY 缺少 tls_settings.private_key 或 server_name/dest"
        return "NO_CERT","REALITY 不需要普通 TLS 证书"
    if protocol=="shadowsocks":
        plugin=str(config.get("plugin") or "").strip().lower()
        options=str(config.get("plugin_opts") or "").strip()
        if plugin not in ("","none","null","false","0","off") and options not in ("","{}","[]"):
            return "UNKNOWN","双内核不启动 Shadowsocks 插件，请先核对面板插件及外部服务"
        return "NO_CERT","Shadowsocks 原生入站无需证书"
    if protocol in ("socks","mieru"):
        if tls: return "UNKNOWN",protocol+" 入站不支持 TLS，不能按明文静默部署"
        return "NO_CERT",protocol+" 原生入站无需证书"
    if protocol=="hysteria":
        v=_as_int(config.get("version"))
        if v not in (1,2) or (kernel=="xray" and v!=2):
            return "UNKNOWN","请核对 Hysteria version，Xray 仅实现 v2"
        return "NEED_CERT",f"Hysteria v{v} 需要 TLS"
    if protocol in ("tuic","anytls","trojan"):
        return "NEED_CERT",protocol+" 需要 TLS"
    if protocol in ("vmess","vless","naive","http"):
        if "tls" not in config and (config.get("cert_config") or config.get("auto_tls") or config.get("tls_settings")):
            return "UNKNOWN","返回了证书或 TLS 参数但缺少 tls 开关"
        return ("NEED_CERT" if tls else "NO_CERT"),f"{protocol} tls={tls}"
    return "UNKNOWN","不支持的组合"

def requires_local_cert(config, kernel):
    result, detail = decide_certificate(config, kernel)
    print(f"证书决策：{result}；{detail}")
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
        print(
            f"节点已包含字段完整的面板 cert_config（模式：{panel_mode}），"
            "后端将优先使用面板证书，跳过本地证书申请。"
        )
        c=config["cert_config"]
        check_panel_pair(c,panel_mode,sni or c.get("domain",""))
        if panel_mode=="http" and c["domain"].startswith("*."):
            raise ValueError("HTTP-01 不支持通配符")
        return False, sni
    return True, sni

def _ask_cert_domain(prompt, default_domain=""):
    while True:
        domain = ask(prompt, default_domain or None)
        if not domain:
            raise ValueError("证书域名不能为空")
        if default_domain and not _domain_covers_sni(domain, default_domain):
            print(
                f"域名不匹配：证书域名 {domain} 无法覆盖节点 SNI {default_domain}。"
                "请填写与节点 SNI 一致的域名，或能覆盖该 SNI 的一级通配符域名。"
            )
            continue
        return domain

def make_cert(node_id, default_domain=""):
    # 优先复用该节点已有且匹配 SNI 的证书；无效/过期/不匹配时再进入申请流程。
    existing_dir = cert_dir / str(node_id)
    existing_cert = existing_dir / "fullchain.pem"
    existing_key = existing_dir / "privkey.pem"
    if default_domain and existing_cert.is_file() and existing_key.is_file():
        try:
            validate_pair(existing_cert,existing_key,default_domain,86400)
        except (ValueError, OSError, subprocess.SubprocessError):
            pass
        else:
            print(f"检测到节点 {node_id} 已有有效证书，且与 SNI {default_domain or '(未指定)'} 匹配，自动复用。")
            return {
                "cert_mode": "file",
                "cert_file": f"/etc/xboard-node/certs/{node_id}/fullchain.pem",
                "key_file": f"/etc/xboard-node/certs/{node_id}/privkey.pem"
            }
        print("检测到已有证书，但证书/私钥、有效期或 SNI 校验未通过，需要重新配置。")
    print(f"\n--- 节点 ID {node_id} 的证书设置 ---")
    print("1. HTTP-01 自动申请")
    print("2. DNS-01 自动申请（Cloudflare / AliDNS）")
    print("3. 自签名证书")
    print("4. 使用已有证书文件")
    while True:
        mode = ask("请选择证书方式 [1]: ", "1")
        if mode in {"1", "2", "3", "4"}:
            break
        print("输入无效，请输入 1、2、3 或 4。")
    if mode == "1":
        domain = _ask_cert_domain(f"证书域名 [{default_domain or '必填'}]: ", default_domain)
        email = ask("证书通知邮箱（可留空）：", "")
        if not domain or domain.startswith("*."):
            raise ValueError("HTTP-01 必须填写非通配符域名")
        port = ask("HTTP 验证端口 [80]: ", "80")
        if not port.isdigit() or not (1 <= int(port) <= 65535):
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
        domain = _ask_cert_domain(f"证书域名 [{default_domain or '必填'}]: ", default_domain)
        email = ask("证书通知邮箱（可留空）：", "")
        print("DNS 服务商：1. Cloudflare  2. AliDNS")
        provider = ask("请选择 [1]: ", "1")
        if provider == "1":
            provider_name = "cloudflare"
            env = {
                "CLOUDFLARE_DNS_API_TOKEN": ask("Cloudflare API Token：")
            }
        elif provider == "2":
            provider_name = "alidns"
            env = {
                "ALICLOUD_ACCESS_KEY_ID": ask("AliDNS AccessKey ID："),
                "ALICLOUD_ACCESS_KEY_SECRET": ask("AliDNS AccessKey Secret：")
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
        domain = _ask_cert_domain(f"证书域名 [{default_domain or '必填'}]: ", default_domain)
        return {
            "cert_mode": "self",
            "domain": domain
        }
    if mode == "4":
        source_cert = ask("宿主机证书文件完整路径：")
        source_key = ask("宿主机私钥文件完整路径：")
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
def status_check():
    cfg=read_config(config_dir/"config.yml")
    if not isinstance(cfg,dict): raise ValueError("config.yml 顶层必须是对象")
    groups=cfg.get("instances")
    if groups is not None and not isinstance(groups,list): raise ValueError("instances 必须是实例列表。")
    failed=0
    for idx,inst in enumerate(groups or [cfg],1):
        if not isinstance(inst,dict) or not isinstance(inst.get("kernel"),dict): raise ValueError(f"实例 {idx} 缺少 kernel")
        kind=inst["kernel"].get("type")
        panel=inst.get("panel") or {}
        if not isinstance(panel,dict): raise ValueError("panel 应为对象")
        nodes=inst.get("nodes")
        if nodes is not None and not isinstance(nodes,list): raise ValueError("nodes 应为列表")
        for n in nodes or [{}]:
            if not isinstance(n,dict): raise ValueError("无效节点")
            nid=n.get("node_id",panel.get("node_id"))
            cert=n.get("cert",inst.get("cert")) or {}
            try:
                local_mode=_panel_cert_mode(cert)
                print(f"\n实例 {idx}，节点 {nid}，内核 {kind}，本地证书 {local_mode or '未指定'}")
                if local_mode=="file": check_panel_pair(cert,"file",cert.get("domain",""))
                if not nid or not panel.get("url") or not panel.get("token"):
                    print("未配置完整的普通节点面板参数，仅完成本地检查。")
                    continue
                remote=get_node_config(panel["url"],panel["token"],nid)
                actual=select_kernel(remote,kind)
                if actual!=kind: raise ValueError("XHTTP 需要切换到 Xray")
                print("当前面板协议",remote.get("protocol"),"TLS",remote.get("tls","默认"))
                need,sni=requires_local_cert(remote,actual)
                pc=remote.get("cert_config") or {}
                if decide_certificate(remote,actual)[0]=="NO_CERT":
                    if local_mode not in ("","none"): raise ValueError("无需普通证书，但本地仍启用了证书")
                    continue
                active=cert if need else pc
                mode=_panel_cert_mode(active)
                if need:
                    _active_panel_cert({"cert_config":cert},sni)
                    check_panel_pair(cert,mode,sni or cert.get("domain",""))
                print("证书来源", "本地" if need else "面板",mode,"校验名称",sni or active.get("domain") or "未指定")
                if mode in ("self","http","dns"):
                    cache=cert.get("cert_dir")
                    if not cache: raise ValueError("未指定独立证书缓存目录，请重新生成配置")
                    folder=(config_dir/pathlib.Path(cache).relative_to("/etc/xboard-node")).resolve()
                    folder.relative_to(config_dir.resolve())
                    pair=[folder/"cert.pem",folder/"key.pem"]
                    if any(p.exists() for p in pair):
                        validate_pair(*pair,sni or active.get("domain",""))
                        print("缓存证书与私钥、有效期及指定名称校验通过。")
                    else: print("没有可核对的缓存证书，请在节点启动后确认实际签发结果。")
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
    panel_url = ask("请输入面板地址：")
    if not panel_url or not panel_url.startswith(("http://", "https://")):
        raise ValueError("面板地址必须以 http:// 或 https:// 开头")
    panel_token = ask("请输入面板 Token：")
    if not panel_token:
        raise ValueError("Token 不能为空")
    # 节点数量默认 1，不再读取旧配置中的节点数量。
    count_text = ask("请输入节点数量 [1]: ", "1")
    if not count_text.isdigit() or not (1 <= int(count_text) <= 30):
        raise ValueError("节点数量必须为 1–30")
    count = int(count_text)
    node_ids = []
    nodes = []
    for i in range(count):
        while True:
            node_text = ask(f"请输入第 {i+1} 个节点 ID：")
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
        print(f"\n正在从 Xboard 查询节点 {node_id} 配置……")
        node_config = get_node_config(panel_url, panel_token, node_id)
        chosen=select_kernel(node_config,kernel)
        kernels.append(chosen)
        need_cert, default_sni = requires_local_cert(node_config, chosen)
        panel_cert=node_config.get("cert_config") or {}
        if need_cert and str(node_config.get("auto_tls")).lower() in ("1","true") and node_config.get("domain"):
            domain=node_config["domain"]
            if not _domain_covers_sni(domain,default_sni) or domain.startswith("*."):
                raise ValueError("auto_tls 域名与 SNI 不符或为通配符")
            cert={"cert_mode":"http","domain":domain}
        else:
            cert=make_cert(node_id,default_sni) if need_cert else {}
        # 后端 applyNodeCert 从本地继承 cert_dir。只隔离缓存，不复制面板凭据或指定本地签发方式。
        identity=cert if need_cert else panel_cert
        mode=_panel_cert_mode(identity)
        if need_cert or mode in {"self","http","dns","file","content"}:
            fields=[panel_url.rstrip("/"),node_id,default_sni,identity.get("domain"),
                    identity.get("cert_mode"),identity.get("cert_file")]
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
            json.dump(data, f, ensure_ascii=False, indent=2)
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
    print("\n配置生成成功：", output)
    print("节点 ID：", ", ".join(map(str, node_ids)))
except Exception as e:
    print(f"\n配置生成失败：{e}", file=sys.stderr)
    sys.exit(1)
PY
}

# -------------------- 备份功能 --------------------
backup_all() (
    require_tools tar date flock mktemp ln || return 1
    exec 9<"$PROJECT_DIR" || return 1
    flock -n 9 || { red "项目正在变更，请稍后再备份。"; return 1; }
    check_project configured || return 1
    local unsafe_entry
    unsafe_entry="$(find "$PROJECT_DIR/config" \( -type l -o \( ! -type f ! -type d \) -o -type f -links +1 \) -print -quit)" || return 1
    [[ -z "$unsafe_entry" ]] || { red "配置目录存在符号链接、硬链接或特殊文件：$unsafe_entry；请先处理后再备份。"; return 1; }
    local stamp archive draft
    stamp="$(date +%Y%m%d-%H%M%S-%N)" || return 1
    archive="$PROJECT_DIR/backup/xboard-node-backup-${stamp}.tar.gz"
    mkdir -p "$PROJECT_DIR/backup" || return 1
    local -a backup_items=(compose.yml config)
    if legacy_dns_mount "$PROJECT_DIR"; then
        [[ -f "$PROJECT_DIR/sing_origin.json" ]] || { red "缺少旧版 DNS 挂载文件"; return 1; }
        backup_items+=(sing_origin.json)
    fi
    draft="$(mktemp "$PROJECT_DIR/backup/.partial.XXXXXXXX")" || return 1
    trap 'rm -f -- "$draft"' EXIT
    trap 'exit 130' INT TERM HUP
    tar -czf "$draft" -C "$PROJECT_DIR" "${backup_items[@]}" &&
        tar -tzf "$draft" >/dev/null && chmod 600 "$draft" || {
            red "备份写入或校验失败，未生成正式备份包。"; return 1;
        }
    # 同目录创建硬链接，归档完整后才对恢复菜单可见，同名文件不会被覆盖。
    ln -T -- "$draft" "$archive" || { red "无法保存备份，请检查文件系统及同名文件。"; return 1; }
    green "备份完成："
    echo "$archive"
    echo
    echo "备份内容："
    echo "  compose.yml"
    echo "  config/（包括配置文件、证书及 DNS）"
    if legacy_dns_mount "$PROJECT_DIR"; then echo "  sing_origin.json（旧版挂载）"; fi
)

# -------------------- DNS 管理 --------------------
dns_status() {
    local current
    current="$(dns_value current)" || { red "无法读取当前 DNS 配置。"; return 1; }
    if [[ "$current" == system ]]; then
        yellow "DNS 管理状态：已停用自定义 DNS（使用宿主机系统 DNS）。"
    elif [[ "$current" == legacy ]]; then
        yellow "DNS 管理状态：检测到旧版 Sing-box DNS 挂载，请通过设置/修改迁移。"
    else
        green "DNS 管理状态：已启用自定义 DNS（${current}）。"
    fi
}

set_custom_dns() {
    local current
    current="$(dns_value current)" || return 1
    [[ "$current" =~ ^[0-9a-fA-F:.]+$ ]] || current="1.1.1.1"
    read -r -p "请输入 DNS 解锁 IP [${current}]： " DNS_IP || return 1
    DNS_IP="${DNS_IP:-$current}"
    DNS_IP="$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_address(sys.argv[1]))' "$DNS_IP" 2>/dev/null)" || {
        red "DNS IP 无效，请输入有效的 IPv4 或 IPv6 地址。"
        return 1
    }
    CUSTOM_DNS_ENABLED=yes
    transaction change_dns
}

disable_custom_dns() {
    DNS_IP=""
    CUSTOM_DNS_ENABLED=no
    transaction change_dns
}

manage_custom_dns() {
    check_project configured || return 1
    require_tools python3 cmp || return 1
    require_docker || return 1
    while true; do
        echo
        blue "========== 自定义 DNS 解锁 IP 管理 =========="
        dns_status || true
        echo
        echo "1. 设置 / 修改 DNS 解锁 IP（自动识别 Sing-box / Xray）"
        echo "2. 停用自定义 DNS（使用系统 DNS）"
        echo "说明：只修改当前配置实际使用的内核 DNS 字段；不会覆盖宿主机 /etc/resolv.conf。"
        echo "0. 返回主菜单"
        read -r -p "请选择 [0-2]： " choice || return 1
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
    sync_dns || return 1
    if confirm_yes_default_yes "是否立即重建节点容器使 DNS 设置生效？"; then
        apply_container || return 1
        if [[ "$CUSTOM_DNS_ENABLED" == yes ]]; then expected="$PROJECT_DIR/config/unlock-resolv.conf"; fi
        docker exec "$CONTAINER" cat /etc/resolv.conf | cmp -s - "$expected" || {
            red "容器内 resolv.conf 与目标不一致"; return 1;
        }
        green "DNS 配置已应用，容器内 resolv.conf 与目标文件一致。实际上游解析仍需通过节点流量验证。"
    else
        yellow "DNS 配置已保存；请稍后重启节点使其生效。"
    fi
}

# -------------------- 高级功能 --------------------
show_version() {
    echo "脚本版本：Xboard-Node manager ${SCRIPT_VERSION}"
    if command -v docker >/dev/null 2>&1; then
        local image_name
        image_name="$(docker inspect --format '{{.Config.Image}}' "$CONTAINER" 2>/dev/null || true)"
        echo "当前容器镜像：${image_name:-未运行/未创建}"
        docker image inspect "$IMAGE" --format '本地镜像 ID：{{.Id}}' 2>/dev/null || true
    fi
}

list_backups() {
    local backup_dir="$PROJECT_DIR/backup"
    echo "备份目录：$backup_dir（仅手动备份）"
    if [[ ! -d "$backup_dir" ]]; then
        yellow "尚无备份目录。"
        return 0
    fi
    find "$backup_dir" -maxdepth 1 -type f -name 'xboard-node-backup-*.tar.gz' \
        -printf '%TY-%Tm-%Td %TH:%TM  %s bytes  %f\n' 2>/dev/null | sort -r || return 1
}

validate_backup_archive() {
    python3 - "$1" <<'PY_BACKUP_VALIDATE'
import pathlib,sys,tarfile
from pathlib import PurePosixPath
path=sys.argv[1]
allowed=lambda n: n in ('compose.yml','config','sing_origin.json') or n.startswith('config/')
seen=set(); required={'compose.yml','config/config.yml'}
try:
    with tarfile.open(path,'r:gz') as tf:
        members=tf.getmembers()
        if not members: raise ValueError('备份包为空')
        for m in members:
            q=PurePosixPath(m.name)
            if q.is_absolute() or '..' in q.parts: raise ValueError('不安全路径：'+m.name)
            name=str(q)
            if name in ('','.'): continue
            if not allowed(name): raise ValueError('备份包含非管理文件：'+m.name)
            if name in seen: raise ValueError('备份包含重复路径：'+m.name)
            seen.add(name)
            if not (m.isfile() or m.isdir()): raise ValueError('备份包含链接或特殊文件：'+m.name)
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

restore_backup() {
    check_project || return 1
    require_tools tar python3 find sort || return 1
    local backup_dir="$PROJECT_DIR/backup"
    [[ -d "$backup_dir" ]] || { yellow "没有备份目录。"; return 1; }
    mapfile -t archives < <(find "$backup_dir" -maxdepth 1 -type f -name 'xboard-node-backup-*.tar.gz' -printf '%f\n' | sort -r)
    ((${#archives[@]})) || { yellow "没有找到完整备份包。"; return 1; }
    echo "可用备份："
    local i=1
    for f in "${archives[@]}"; do printf ' %2d. %s\n' "$i" "$f"; ((i+=1)); done
    read -r -p "请输入备份编号（输入 0 取消，不能留空）： " choice || return 1
    [[ "$choice" =~ ^[0-9]{1,9}$ ]] || { red "请输入 1 至 9 位数字，输入 0 可取消恢复。"; return 1; }
    choice=$((10#$choice))
    # 返回 2 表示用户主动取消；上层菜单不应再额外 pause。
    if ((choice==0)); then return 2; fi
    ((choice<=${#archives[@]})) || { red "备份编号超出范围。"; return 1; }
    local archive="$backup_dir/${archives[$((choice-1))]}"
    validate_backup_archive "$archive" || return 1
    read -r -p "恢复将覆盖当前 compose/config/DNS 文件，输入 RESTORE 确认： " confirm || return 1
    [[ "$confirm" == "RESTORE" ]] || return 2
    require_docker || return 1
    transaction restore_files "$archive"
}

restore_files() {
    local tmp="$work/extracted" answer
    mkdir "$tmp" || return 1
    validate_backup_archive "$1" || return 1
    tar --extract --gzip --file="$1" --directory="$tmp" --no-same-owner --no-same-permissions || return 1
    [[ -f "$tmp/compose.yml" && -f "$tmp/config/config.yml" ]] || return 1
    [[ -z "$(find "$tmp" -type l -print -quit)" ]] || return 1
    validate_config_file "$tmp/config/config.yml" >/dev/null || return 1
    (cd "$tmp" && docker compose -f compose.yml config -q) || return 1
    read -r -p "是否立即重建容器？[y/N]: " answer || return 1
    cp -a "$tmp/compose.yml" "$PROJECT_DIR/" || return 1
    find "$PROJECT_DIR/config" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + || return 1
    cp -a "$tmp/config/." "$PROJECT_DIR/config/" || return 1
    if legacy_dns_mount "$tmp"; then
        [[ -f "$tmp/sing_origin.json" ]] || { red "备份缺少旧版 DNS 文件"; return 1; }
        cp -a "$tmp/sing_origin.json" "$PROJECT_DIR/" || return 1
    else
        rm -f -- "$PROJECT_DIR/sing_origin.json" || return 1
    fi
    compose config -q || return 1
    if [[ "$answer" =~ ^[Yy]$ ]]; then apply_container || return 1; fi
    green "备份恢复完成。"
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
    echo "当前镜像标签：$IMAGE"
    if docker manifest inspect "$IMAGE" >/dev/null 2>&1; then
        green "远端镜像清单可访问：$IMAGE"
        echo "如需拉取并应用最新镜像，请选择本菜单第 2 项。"
        return 0
    fi
    if docker buildx imagetools inspect "$IMAGE" >/dev/null 2>&1; then
        green "远端镜像清单可访问：$IMAGE"
        echo "如需拉取并应用最新镜像，请选择本菜单第 2 项。"
        return 0
    fi
    red "无法读取远端镜像清单，请检查网络、镜像仓库访问权限或镜像标签。"
    return 1
}

version_upgrade_menu() {
    while true; do
        echo
        blue "========== 版本与升级管理 =========="
        show_version
        echo
        echo "1. 检查远端版本 / 镜像"
        echo "2. 升级节点后端"
        echo "0. 返回高级功能"
        read -r -p "请选择 [0-2]： " choice || return 1
        case "$choice" in
            1) check_image_update || red "版本检查失败。"; pause ;;
            2) update_image || red "升级失败。"; pause ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

backup_menu() {
    local rc
    while true; do
        echo
        blue "========== 备份与恢复管理 =========="
        echo "1. 手动创建配置与证书备份"
        echo "2. 查看已有备份"
        echo "3. 恢复配置与证书备份"
        echo "0. 返回高级功能"
        read -r -p "请选择 [0-3]： " sub || return 1
        case "$sub" in
            1) backup_all || red "备份失败。"; pause ;;
            2) list_backups; pause ;;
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
    while true; do
        echo
        blue "================ 节点管理高级功能 ================"
        echo "1. 版本与升级管理"
        echo "2. 备份与恢复管理"
        echo "3. 协议 / TLS / 证书检查"
        echo "0. 返回主菜单"
        echo
        read -r -p "请选择 [0-3]： " choice || return 1
        case "$choice" in
            1) version_upgrade_menu ;;
            2) backup_menu ;;
            3) certificate_status_check || red "协议 / TLS / 证书检查未通过。"; pause ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

# -------------------- Docker 管理功能 --------------------
start_node() {
    check_project configured || return 1
    require_docker || return 1
    compose up -d
}

stop_node() {
    check_project || return 1
    require_docker || return 1
    compose stop
}

restart_node() {
    check_project configured || return 1
    require_docker || return 1
    compose restart
}

status_node() {
    check_project || return 1
    require_docker || return 1
    echo
    compose ps || return 1
    echo
    docker ps -a --filter "name=^/${CONTAINER}$"
}

logs_node() {
    check_project || return 1
    require_docker || return 1
    local rc=0 interrupted=0
    echo "按 Ctrl+C 退出日志。"
    # interrupted 每次调用都初始化为 0，由 SIGINT 设置。Compose 对 Ctrl+C
    # 可能返回非 130，因此同时检查信号标志和退出码，其余错误原样返回。
    trap 'interrupted=1' INT
    compose logs -f --tail=200 "$SERVICE" || rc=$?
    trap - INT
    if ((interrupted || rc==130)); then
        printf '\n已退出日志查看。\n'
        return 0
    fi
    return "$rc"
}

update_image() {
    check_project || return 1
    require_docker || return 1
    echo
    yellow "即将拉取最新镜像：$IMAGE"
    read -r -p "确认更新？[y/N]: " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || return 0
    transaction upgrade_image
}

upgrade_image() {
    old_image="$(docker inspect -f '{{.Image}}' "$CONTAINER" 2>/dev/null || true)"
    if [[ -z "$old_image" ]]; then
        old_image="$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null || true)"
    fi
    [[ -n "$old_image" ]] || {
        red "未找到可回滚的本地旧镜像，拒绝执行升级。请先通过菜单 2 启动节点并确认当前镜像存在。"
        return 1
    }
    compose pull "$SERVICE" || return 1
    apply_container
}

recreate_node() {
    check_project || return 1
    require_docker || return 1
    [[ -f "$PROJECT_DIR/config/config.yml" ]] || {
        red "未找到 config/config.yml，请先生成配置。"
        return 1
    }
    echo
    yellow "重新创建容器不会删除宿主机的 config、证书和 DNS 文件。"
    read -r -p "确认重新创建容器？[y/N]: " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || return 0
    compose config -q || return 1
    compose up -d --force-recreate "$SERVICE"
}

validate_config_file() {
    python3 - "$1" <<'VALIDATE'
import json,pathlib,sys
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
if not isinstance(read_config(pathlib.Path(sys.argv[1])),dict):sys.exit("配置顶层必须是对象")
VALIDATE
}

edit_config() {
    check_project configured || return 1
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
    local draft
    draft="$(mktemp "$PROJECT_DIR/.edit.XXXXXXXX")" || return 1
    trap 'rm -f -- "$draft"' EXIT
    cp "$PROJECT_DIR/config/config.yml" "$draft" || return 1
    local editor="${EDITOR:-nano}"
    command -v "$editor" >/dev/null 2>&1 || editor="vi"
    "$editor" "$draft" || return 1
    if ! validate_config_file "$draft" >/dev/null; then
        red "配置文件格式检查失败。原配置未修改。"
        return 1
    fi
    chmod 600 "$draft" && mv -f -- "$draft" "$PROJECT_DIR/config/config.yml" || return 1
    green "配置文件格式检查通过。"
    yellow "已保存配置。运行中的节点请通过菜单 4 重启后应用修改。"
)

show_config() {
    check_project configured || return 1
    yellow "配置文件包含面板 Token 和可能的 DNS API 凭据。"
    read -r -p "确认查看明文配置？[y/N]: " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || return 0
    cat "$PROJECT_DIR/config/config.yml"
    local file
    for file in "$PROJECT_DIR/config/sing_origin.json" "$PROJECT_DIR/config/xray_origin.json"; do
        if [[ -f "$file" ]]; then
            echo "========== $(basename "$file") =========="
            cat "$file"
        fi
    done
    if legacy_dns_mount "$PROJECT_DIR" && [[ -f "$PROJECT_DIR/sing_origin.json" ]]; then
        cat "$PROJECT_DIR/sing_origin.json"
    fi
}

check_compose_mounts() {
    check_project configured || return 1
    require_tools python3 || return 1
    compose config -q || return 1
    local legacy=no
    if legacy_dns_mount "$PROJECT_DIR"; then legacy=yes; fi
    python3 - "$PROJECT_DIR" "$legacy" <<'CHECK' || return 1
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
    if not isinstance(d.get("kernel"),dict):
        sys.exit("instances 为空且缺少顶层 kernel。")
    instances=[d]
mounts=set()
for raw in (p/"compose.yml").read_text().splitlines():
    line=raw.split("#",1)[0].strip()
    if len(line)>1 and line[0]=="-" and line[1].isspace():
        mounts.add(line[1:].strip().strip(chr(34)+chr(39)))
if "./config:/etc/xboard-node" not in mounts:
    sys.exit("缺少 config 目录挂载")
legacy=sys.argv[2]=="yes"
custom="./config/unlock-resolv.conf:/etc/resolv.conf:ro" in mounts
system="/etc/resolv.conf:/etc/resolv.conf:ro" in mounts
if sum((legacy,custom,system))!=1:
    enabled=[name for flag,name in ((legacy,"旧版 Sing-box"),(custom,"自定义 DNS"),(system,"系统 DNS")) if flag]
    sys.exit("DNS 挂载必须且只能启用一种，当前检测到："+("、".join(enabled) or "无"))
for index,inst in enumerate(instances,1):
    if not isinstance(inst,dict) or not isinstance(inst.get("kernel"),dict):
        sys.exit(f"实例 {index} 缺少有效的 kernel 配置。")
    k=inst["kernel"]
    if k.get("type") not in ("singbox","xray"):
        sys.exit(f"实例 {index} 的 kernel.type 缺失或不受支持。")
    f=k.get("custom_config")
    if f is not None and not isinstance(f,str):
        sys.exit(f"实例 {index} 的 custom_config 应为路径字符串。")
    if f=="/etc/xboard-node/sing_origin.json" and legacy:
        if not (p/"sing_origin.json").is_file(): sys.exit("缺少旧版 DNS 文件")
        print("旧版 Sing-box DNS 挂载")
        continue
    if f:
        if not (p/"config"/pathlib.Path(f).name).is_file() or not custom or not (p/"config/unlock-resolv.conf").is_file():
            sys.exit("DNS 文件或挂载不匹配，请通过菜单 9 重新设置")
    elif not system:
        sys.exit("请通过菜单 9 同步系统 DNS")
    print(k["type"],f or "系统 DNS")
CHECK
    green "Compose 配置及挂载检查通过。"
    echo
    return 0
}

# -------------------- 卸载功能 --------------------
remove_managed_container() {
    local names
    if [[ -f "$PROJECT_DIR/compose.yml" ]]; then
        compose down || return 1
    else
        names="$(docker ps -a --format '{{.Names}}')" || return 1
        if grep -Fxq "$CONTAINER" <<< "$names"; then
            docker rm -f "$CONTAINER" || return 1
        fi
    fi
    names="$(docker ps -a --format '{{.Names}}')" || return 1
    if grep -Fxq "$CONTAINER" <<< "$names"; then red "同名容器仍存在"; return 1; fi
    return 0
}

remove_container_only() {
    require_docker || return 1
    echo
    yellow "此操作只删除 Docker 容器，不删除配置和项目文件。"
    read -r -p "确认停止并移除容器？[y/N]: " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || return 0
    remove_managed_container || { red "无法确认容器已移除"; return 1; }
    green "容器已移除，项目文件和管理命令保留。"
}

full_uninstall() {
    local offline delete_confirm
    echo
    red "========== 完整卸载 =========="
    yellow "此操作将移除节点容器；是否删除项目目录将在后续步骤单独确认。"
    if ! require_docker; then
        yellow "无法确认容器状态。保留项目目录、节点配置和证书。"
        read -r -p "仅删除 xbnode 管理命令和管理配置？[y/N]: " offline || return 1
        [[ "$offline" =~ ^[Yy]$ ]] || return 0
        rm -f -- "$MANAGER_BIN" "$MANAGER_CONFIG" || return 1
        green "已移除管理命令和管理配置，未处理容器。"
        return 0
    fi
    remove_managed_container || { red "容器移除失败，保留项目及管理命令。"; return 1; }
    echo
    read -r -p "是否删除整个项目目录 $PROJECT_DIR？[y/N，默认保留]： " delete_confirm
    if [[ "$delete_confirm" =~ ^[Yy]$ ]]; then
        case "$PROJECT_DIR" in
            /root/xboard-node|/opt/xboard-node|/home/*/xboard-node)
                if [[ -d "$PROJECT_DIR" && ! -L "$PROJECT_DIR" ]]; then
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
    while true; do
        echo
        blue "========== 卸载选项 =========="
        echo "1. 停止并删除 Docker 容器（保留程序、配置和手动备份）"
        echo "2. 卸载 Xboard-Node 管理程序及容器（配置和备份默认保留）"
        echo "0. 返回主菜单"
        echo
        read -r -p "请选择 [0-2]： " choice || return 1
        case "$choice" in
            1) remove_container_only || red "运行实例移除失败。"; pause ;;
            2) full_uninstall || red "卸载未完成。"; pause; [[ ! -f "$MANAGER_CONFIG" ]] && return 0 ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

# -------------------- 管理菜单 --------------------
show_menu() {
    clear 2>/dev/null || true
    echo
    blue "=================================================="
    blue "             Xboard-Node 节点管理面板 ${SCRIPT_VERSION}"
    blue "=================================================="
    echo "项目目录：$PROJECT_DIR"
    echo "配置文件：$PROJECT_DIR/config/config.yml"
    echo "备份目录：$PROJECT_DIR/backup"
    local cmd
    local -a missing=()
    for cmd in python3 openssl flock cmp tar git docker; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if ((${#missing[@]})); then yellow "缺少工具：${missing[*]}（部分操作不可用）"; fi
    local cfg_rc=0
    config_state >/dev/null 2>&1 || cfg_rc=$?
    if ((cfg_rc==0)); then green "安装状态：已配置"
    elif ((cfg_rc==1)); then yellow "安装状态：未配置"
    else red "安装状态：配置异常（请检查 config.yml）"; fi
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER"; then
        green "服务状态：运行中"
    else
        yellow "服务状态：未运行"
    fi
    echo
    echo " 1. 安装 / 初始化节点"
    echo " 2. 启动节点"
    echo " 3. 停止节点"
    echo " 4. 重启节点"
    echo " 5. 查看运行状态"
    echo " 6. 查看实时日志"
    echo " 7. 查看节点配置"
    echo " 8. 编辑节点配置"
    echo " 9. 自定义 DNS 解锁 IP"
    echo "10. 高级功能"
    echo "11. 卸载 Xboard-Node"
    echo " 0. 退出"
    echo
}

main_menu() {
    require_root
    load_manager_config || exit 1
    while true; do
        show_menu
        read -e -r -p "请输入操作编号 [0-11]： " choice || exit 0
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
                uninstall_menu || red "卸载未完成"
                [[ ! -f "$MANAGER_CONFIG" ]] && exit 0 ;;
            0) exit 0 ;;
            *) red "无效选项。"; pause ;;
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

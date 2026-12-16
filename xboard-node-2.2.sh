#!/usr/bin/env bash
# Xboard-Node 安装与管理脚本
# 安装后使用：xbnode
# 适用：Debian、Ubuntu
# 依赖：Docker Engine、Docker Compose V2、Python3
set -Eeuo pipefail
umask 077
readonly SCRIPT_VERSION="2.2"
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
    read -r -p "按回车键继续..." _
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

load_manager_config() {
    if [[ -f "$MANAGER_CONFIG" ]]; then
        # shellcheck disable=SC1090
        source "$MANAGER_CONFIG"
    fi
}

save_manager_config() {
    local tmp="${MANAGER_CONFIG}.tmp.$$"
    mkdir -p "$(dirname "$MANAGER_CONFIG")"
    printf 'PROJECT_DIR=%q\n' "$PROJECT_DIR" > "$tmp"
    chmod 600 "$tmp"
    mv -f -- "$tmp" "$MANAGER_CONFIG"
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
            if ((rc)); then red "回滚失败，请从 $work/old 恢复。"; exit 1; fi
            if [[ "$restart" == yes ]]; then
                compose up -d --force-recreate "$SERVICE" || red "配置已回滚，容器恢复失败。"
            elif [[ "$restart" == remove ]]; then
                compose rm -sf "$SERVICE" || red "请检查容器状态。"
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
    elif [[ -e "$PROJECT_DIR" ]]; then
        red "目录已经存在且不是空目录，也不是 Git 项目。"
        red "为避免覆盖已有文件，请更换目录或先自行处理。"
        return 1
    else
        mkdir -p "$(dirname "$PROJECT_DIR")"
        git clone -b "$REPO_BRANCH" --depth 1 "$REPO_URL" "$PROJECT_DIR" || return 1
    fi
    [[ -f "$PROJECT_DIR/config/config.yml.example" || \
       -f "$PROJECT_DIR/config/config.yml" ]] || {
        red "未找到官方配置模板，请检查项目目录。"
        return 1
    }
    mkdir -p "$PROJECT_DIR/config" || return 1
}

install_flow() {
    install_project || return 1
    transaction configure_install "$1"
}

configure_install() {
    local regen=y
    if [[ -f "$PROJECT_DIR/config/config.yml" ]]; then
        read -r -p "已有配置，是否重新生成？[Y/n]: " regen || return 1
    fi
    if [[ "$regen" =~ ^[Nn]$ ]]; then
        if [[ ! -f "$PROJECT_DIR/compose.yml" ]]; then
            repair_compose || return 1
        fi
        compose config -q || return 1
        yellow "已保留原配置和挂载。"
    else
        # 到 DNS 选择完成前不写入配置，取消时无需还原目录。
        local cancelled=no
        generate_config || return 1
        if [[ "$cancelled" == yes ]]; then return 0; fi
    fi
    local start_confirm
    if [[ "$1" == menu ]] && docker inspect "$CONTAINER" >/dev/null 2>&1 && [[ ! "$regen" =~ ^[Nn]$ ]]; then
        read -r -p "是否立即重建容器应用新配置？[y/N]: " start_confirm || return 1
        if [[ "$start_confirm" =~ ^[Yy]$ ]]; then apply_container || return 1; else yellow "尚未应用变更，请用菜单 2 启动或更新容器。"; fi
    fi
    if [[ "$1" == install ]]; then
        read -r -p "是否立即启动 Xboard-Node？[y/N]: " start_confirm || return 1
        if [[ "$start_confirm" =~ ^[Yy]$ ]]; then apply_container || return 1; else yellow "尚未应用变更，请用菜单 2 启动或更新容器。"; fi
    fi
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
    cfg=json.loads((base/"config.yml").read_text())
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

choose_dns() {
    local answer current prompt
    blue "========== Sing-box / Xray DNS =========="
    echo "1. 设置 / 修改 DNS 解锁 IP"
    echo "2. 停用自定义 DNS（读取宿主机 /etc/resolv.conf）"
    echo "0. 取消"
    if [[ "${1:-0}" == 2 ]]; then echo "直接回车将停用自定义 DNS，使用宿主机 DNS。"; fi
    read -r -p "请选择 [${1:-0}]: " answer || return 1
    case "${answer:-${1:-0}}" in
        1|y|Y)
            current="$(dns_value current)" || return 1
            if [[ -n "$current" ]]; then
                prompt="请输入 DNS IP [回车使用 $current]："
            else
                prompt="无可用默认值，请输入 DNS IP："
            fi
            read -r -p "$prompt" DNS_IP || return 1
            [[ -n "${DNS_IP:-$current}" ]] || { red "未输入 IP，未修改 DNS。"; return 1; }
            DNS_IP="$(python3 -c 'import ipaddress,sys;print(ipaddress.ip_address(sys.argv[1] if "%" not in sys.argv[1] else ""))' "${DNS_IP:-$current}" 2>/dev/null)" || { red "无效 IP"; return 1; }
            CUSTOM_DNS_ENABLED=yes ;;
        2|n|N) DNS_IP=""; CUSTOM_DNS_ENABLED=no ;;
        0) return 2 ;;
        *) red "无效选择"; return 1 ;;
    esac
}

sync_dns() {
    python3 - "$PROJECT_DIR/config" "$DNS_IP" <<'DNSPY' || return 1
import sys, pathlib, json, os, tempfile
base=pathlib.Path(sys.argv[1])
ip=sys.argv[2]
cfg=base/"config.yml"
try:
    data=json.loads(cfg.read_text())
except (OSError,ValueError):
    sys.exit("无法读取 config.yml，请检查文件及 JSON 格式。")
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
write(cfg,json.dumps(data,ensure_ascii=False,indent=2))
DNSPY
    write_compose_file "$CUSTOM_DNS_ENABLED" || return 1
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
    read -r -p "请选择 [1]: " kernel_choice
    kernel_choice="${kernel_choice:-1}"
    case "$kernel_choice" in
        1) kernel="singbox" ;;
        2) kernel="xray" ;;
        *) red "无效选择。"; return 1 ;;
    esac
    local code
    choose_dns 2 || {
        code=$?
        if ((code==2)); then
            cancelled=yes
            yellow "已取消配置生成，未修改节点配置或挂载。"
            return 0
        fi
        return 1
    }
    echo
    blue "========== 面板及节点配置 =========="
    echo "接下来输入面板地址、Token、节点 ID 和证书配置。"
    echo
    if ! python3 - "$PROJECT_DIR" "$kernel" <<'PY'
import os, sys, json, shutil, pathlib, subprocess, tempfile, hashlib, ipaddress
import urllib.parse, urllib.request, urllib.error
# Python 脚本由 heredoc 提供，交互输入改为从终端读取
try:
    sys.stdin = open("/dev/tty", "r")
except OSError:
    print("无法访问终端，无法进行交互配置。", file=sys.stderr)
    sys.exit(1)
project = pathlib.Path(sys.argv[1])
kernel = sys.argv[2]
config_dir = project / "config"
cert_dir = config_dir / "certs"
cert_dir.mkdir(parents=True, exist_ok=True)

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
    request = urllib.request.Request(
        url + "?" + params,
        headers={"Accept": "application/json"}
    )
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            result = json.loads(response.read().decode("utf-8"))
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
        if plugin not in ("","none","null","false","0","off"):
            print("警告：1.13 双内核均不启动 Shadowsocks 插件。插件 TLS 须由外部服务处理。")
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
            if mode=="self":
                cache=config_dir/"certs"/"runtime"/str(node_id)/digest
                if (cache/"cert.pem").exists() or (cache/"key.pem").exists():
                    try:
                        validate_pair(cache/"cert.pem",cache/"key.pem",default_sni or identity["domain"],86400)
                    except (ValueError,subprocess.SubprocessError):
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
    then
        red "配置生成失败。"
        return 1
    fi
    sync_dns || return 1
    python3 -m json.tool "$PROJECT_DIR/config/config.yml" >/dev/null || {
        red "配置文件格式检查失败。"
        return 1
    }
    green "配置生成完成。"
    echo "配置文件：$PROJECT_DIR/config/config.yml"
}

# -------------------- 备份功能 --------------------
backup_all() (
    require_tools tar date flock mktemp ln || return 1
    exec 9<"$PROJECT_DIR" || return 1
    flock -n 9 || { red "项目正在变更，请稍后再备份。"; return 1; }
    check_project configured || return 1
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
manage_custom_dns() {
    check_project configured || return 1
    require_tools python3 cmp || return 1
    require_docker || return 1
    local code
    choose_dns 0 || {
        code=$?
        if ((code==2)); then yellow "已取消，DNS 未修改。"; return 0; fi
        return 1
    }
    transaction change_dns
}

change_dns() {
    local expected=/etc/resolv.conf
    if ! check_compose_mounts >/dev/null; then
        yellow "原挂载检查未通过，将尝试重新生成。若操作失败，回滚后仍需检查原挂载。"
    fi
    sync_dns || return 1
    apply_container || return 1
    if [[ "$CUSTOM_DNS_ENABLED" == yes ]]; then expected="$PROJECT_DIR/config/unlock-resolv.conf"; fi
    docker exec "$CONTAINER" cat /etc/resolv.conf | cmp -s - "$expected" || {
        red "容器内 resolv.conf 与目标不一致"; return 1;
    }
    green "DNS 已更新，容器解析配置与目标文件一致。"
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
    read -r -p "请输入备份编号（输入 0 取消，不能留空）： " choice
    [[ "$choice" =~ ^[0-9]{1,9}$ ]] || { red "请输入 1 至 9 位数字，输入 0 可取消恢复。"; return 1; }
    choice=$((10#$choice))
    if ((choice==0)); then return 0; fi
    ((choice<=${#archives[@]})) || { red "备份编号超出范围。"; return 1; }
    local archive="$backup_dir/${archives[$((choice-1))]}"
    tar -tzf "$archive" >/dev/null || { red "备份包校验失败。"; return 1; }
    read -r -p "恢复将覆盖当前 compose/config/DNS 文件，输入 RESTORE 确认： " confirm
    [[ "$confirm" == "RESTORE" ]] || return 0
    require_docker || return 1
    transaction restore_files "$archive"
}

restore_files() {
    local tmp="$work/extracted" answer
    mkdir "$tmp" || return 1
    tar -xzf "$1" -C "$tmp" || return 1
    [[ -f "$tmp/compose.yml" && -f "$tmp/config/config.yml" ]] || return 1
    [[ -z "$(find "$tmp" -type l -print -quit)" ]] || return 1
    python3 -m json.tool "$tmp/config/config.yml" >/dev/null || return 1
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
    python3 - "$cfg" "$PROJECT_DIR/config/certs" <<'PYCERT' || return 1
import json,sys,pathlib,subprocess
try:
    cfg=json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
except (OSError,ValueError):
    sys.exit("无法读取 config.yml，请检查文件及 JSON 格式。")
if not isinstance(cfg,dict):
    sys.exit("config.yml 顶层必须是配置对象。")
instances=cfg.get("instances")
if instances is not None and not isinstance(instances,list):
    sys.exit("instances 必须是实例列表。")
if not instances:
    if not isinstance(cfg.get("kernel"),dict):
        sys.exit("instances 为空且缺少顶层 kernel。")
    instances=[cfg]
root=pathlib.Path(sys.argv[2])
nodes=[]
for index,inst in enumerate(instances,1):
    if not isinstance(inst,dict) or not isinstance(inst.get("kernel"),dict):
        sys.exit(f"实例 {index} 缺少有效的 kernel 配置。")
    panel=inst.get("panel",{})
    items=inst.get("nodes")
    if not isinstance(panel,dict) or (items is not None and (not isinstance(items,list) or not all(isinstance(n,dict) for n in items))):
        sys.exit(f"实例 {index} 的 panel 或 nodes 格式无效。")
    print("内核：",inst.get("kernel",{}).get("type","未知"),"节点",panel.get("node_id","多节点"))
    nodes.extend(inst.get("nodes") or [{"node_id":panel.get("node_id"),"cert":inst.get("cert")}])
for n in nodes:
    nid=n.get("node_id","未知")
    cert=n.get("cert")
    if cert is not None and not isinstance(cert,dict): sys.exit(f"节点 {nid} 的 cert 格式无效。")
    print(f"\n节点 {nid}:")
    if cert and cert.get("cert_dir") and not cert.get("cert_mode"):
        print("  面板管理证书，本地仅指定缓存目录",cert["cert_dir"])
        continue
    if not cert or not cert.get("cert_mode"):
        print("  配置中没有本地证书条目（需结合面板协议判断是否正常）")
        continue
    mode=cert.get("cert_mode","")
    print("  证书模式：",mode)
    if mode=="file":
        cf=cert.get("cert_file","").replace("/etc/xboard-node/certs/",str(root)+"/")
        kf=cert.get("key_file","").replace("/etc/xboard-node/certs/",str(root)+"/")
        cp,kp=pathlib.Path(cf),pathlib.Path(kf)
        print("  证书文件：",cp, "存在" if cp.is_file() else "缺失")
        print("  私钥文件：",kp, "存在" if kp.is_file() else "缺失")
        if cp.is_file() and kp.is_file() and subprocess.run(["openssl","x509","-in",str(cp),"-noout"],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode==0:
            print("  证书格式：有效")
        else: print("  证书格式：无法验证")
    elif mode in ("http","dns"):
        print("  自动 TLS 域名：",cert.get("domain","未配置"))
        print("  自动申请模式：",mode)
    else:
        print("  证书域名：",cert.get("domain","未配置"))
PYCERT
    echo
    yellow "说明：此项检查本地配置和证书文件；要重新判定面板当前协议，请重新生成配置并从 Xboard 拉取最新节点数据。"
}

advanced_menu() {
    while true; do
        echo
        blue "================ Xboard-Node 高级功能 ================"
        echo "1. 版本与升级管理"
        echo "2. 备份与恢复管理"
        echo "3. 协议 / TLS / 证书检查"
        echo "0. 返回主菜单"
        echo
        read -r -p "请选择 [0-3]： " choice
        case "$choice" in
            1) show_version; update_image ;;
            2)
                echo "1. 创建完整备份"
                echo "2. 从备份恢复"
                echo "0. 返回"
                read -r -p "请选择 [0-2]： " sub
                case "$sub" in 1) backup_all ;; 2) restore_backup ;; 0) ;; *) red "无效选择。" ;; esac
                ;;
            3) certificate_status_check ;;
            0) return 0 ;;
            *) red "无效选择。" ;;
        esac
        pause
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
    compose ps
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
    old_image="$(docker inspect -f '{{.Image}}' "$CONTAINER" 2>/dev/null || docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null || true)"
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

edit_config() {
    check_project configured || return 1
    require_tools python3 mktemp || return 1
    [[ -f "$PROJECT_DIR/config/config.yml" ]] || {
        red "配置文件不存在，请先生成配置。"
        return 1
    }
    edit_checked
}

edit_checked() (
    local draft
    draft="$(mktemp "$PROJECT_DIR/.edit.XXXXXXXX")" || return 1
    trap 'rm -f -- "$draft"' EXIT
    cp "$PROJECT_DIR/config/config.yml" "$draft" || return 1
    local editor="${EDITOR:-nano}"
    command -v "$editor" >/dev/null 2>&1 || editor="vi"
    "$editor" "$draft" || return 1
    if ! python3 -m json.tool "$draft" >/dev/null; then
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
p=pathlib.Path(sys.argv[1])
try:
    d=json.loads((p/"config/config.yml").read_text())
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
    yellow "卸载不会自动备份。若要删除项目，请先手动备份并将备份移出项目目录。"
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
    echo
    blue "========== 卸载选项 =========="
    echo "1. 仅停止并移除容器（保留所有文件和管理命令）"
    echo "2. 完整卸载（不自动备份）"
    echo "0. 返回"
    echo
    read -r -p "请选择 [0-2]： " choice
    case "$choice" in
        1) remove_container_only ;;
        2) full_uninstall ;;
        0) return 0 ;;
        *) red "无效选择。" ;;
    esac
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
    if [[ -f "$PROJECT_DIR/config/config.yml" ]]; then green "安装状态：已配置"; else yellow "安装状态：未配置"; fi
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER"; then
        green "服务状态：运行中"
    else
        yellow "服务状态：未运行"
    fi
    echo
    echo " 1. 安装 Xboard-Node"
    echo " 2. 启动节点"
    echo " 3. 停止节点"
    echo " 4. 重启节点"
    echo " 5. 查看运行状态"
    echo " 6. 查看实时日志"
    echo " 7. 查看 config.yml"
    echo " 8. 编辑 config.yml"
    echo " 9. 自定义 DNS 解锁 IP"
    echo "10. 高级功能"
    echo "11. 卸载 Xboard-Node"
    echo " 0. 退出"
    echo
}

main_menu() {
    require_root
    load_manager_config
    while true; do
        show_menu
        read -r -p "请输入操作编号 [0-11]： " choice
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
            9) manage_custom_dns || red "自定义 DNS 操作失败。"; pause ;;
            10) advanced_menu || red "操作失败" ;;
            11)
                uninstall_menu || red "卸载未完成"
                [[ ! -f "$MANAGER_CONFIG" ]] && exit 0
                pause ;;
            0) exit 0 ;;
            *) red "无效选项。"; pause ;;
        esac
    done
}

# -------------------- 入口 --------------------
require_root

case "${1:-menu}" in
    install)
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

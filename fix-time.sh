#!/bin/bash
# ================================================================
# VPS 永久自动校时工具
# Version: 3.0.0
#
# 默认时区：Asia/Shanghai
#
# 功能：
#   1. 启用永久自动校时
#   2. 取消永久自动校时
#   3. 立即校准一次时间
#
# 策略：
#   NTP 优先 / HTTPS 多源备用
#   chrony 不可用时自动降级
#   每 15 分钟检查 / HTTPS 成功后间隔 12 小时
#
# 环境：Bash / Python >= 3.8 / systemd
# 编码：UTF-8 / Unix LF
# ================================================================

set -u
set -o pipefail

export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
export LC_ALL=C

unset TZ

umask 077

if (( EUID != 0 )); then
    printf '\n  [错误] 请使用 root 权限运行此脚本。\n\n' >&2
    exit 1
fi

if [[ ! -x /usr/bin/python3 ]]; then
    printf '\n  [错误] 未找到 Python 3。\n' >&2
    printf '  [信息] Debian / Ubuntu：apt install python3 ca-certificates tzdata\n' >&2
    printf '  [信息] RHEL 系列：dnf install python3 ca-certificates tzdata\n\n' >&2
    exit 1
fi

exec /usr/bin/python3 -I -X utf8 -c '
import os
import sys

if sys.version_info < (3, 8):
    sys.exit("  [错误] 需要 Python 3.8 或更高版本。")

with os.fdopen(3, "r", encoding="utf-8") as stream:
    SOURCE = stream.read()

exec(compile(SOURCE, "fix-time.sh", "exec"))
' "$@" 3<<'PYTHON'
import os
import sys
import re
import ssl
import json
import time
import stat
import math
import fcntl
import signal
import shutil
import hashlib
import tempfile
import subprocess
import http.client

from pathlib import Path
from datetime import datetime, timezone
from contextlib import contextmanager
from email.utils import parsedate_to_datetime


# ================================================================
# 基础配置
# ================================================================

VERSION = "3.0.0"

DEFAULT_ZONE = "Asia/Shanghai"
TARGET_ZONE = DEFAULT_ZONE

OWNER = "Managed by fix-time.sh / 3.0.0"

STATE_DIR = Path("/var/lib/fix-time-http")
MANIFEST = STATE_DIR / "managed.json"
LAST_SUCCESS = STATE_DIR / "last-success"

HELPER = Path("/usr/local/sbin/fix-time-http-sync")

UNIT_DIR = Path("/etc/systemd/system")

SERVICE = UNIT_DIR / "fix-time-http.service"
TIMER = UNIT_DIR / "fix-time-http.timer"

SERVICE_NAME = SERVICE.name
TIMER_NAME = TIMER.name

LOCK_FILE = Path("/run/fix-time-v3.lock")

PROGRAM_FILES = (
    HELPER,
    SERVICE,
    TIMER,
)

ALL_FILES = (
    HELPER,
    SERVICE,
    TIMER,
    LAST_SUCCESS,
    MANIFEST,
)

CHRONY_UNITS = (
    "chrony.service",
    "chronyd.service",
)

OTHER_NTP_UNITS = (
    "systemd-timesyncd.service",
    "ntp.service",
    "ntpd.service",
    "ntpsec.service",
    "openntpd.service",
)

TIME_SOURCES = (
    ("Cloudflare", "www.cloudflare.com"),
    ("Google", "www.google.com"),
    ("Microsoft", "www.microsoft.com"),
    ("Baidu", "www.baidu.com"),
)

# 是否允许在没有其他 NTP 服务时尝试安装 chrony。
AUTO_INSTALL_CHRONY = True

# HTTPS 成功检查后，12 小时内不重复请求。
HTTP_INTERVAL = 43200

# HTTPS 请求超时。
HTTP_TIMEOUT = 6

# 单个时间源允许的最大往返时间。
MAX_SOURCE_RTT = 5.0

# 不同 HTTPS 时间来源允许的最大偏差。
MAX_SOURCE_DIFF = 3.0

# 后台自动调整系统时间的最大幅度。
MAX_AUTO_CHANGE = 300

# 偏差小于此值时不修改系统时间。
MIN_CHANGE = 2.0

# 首次等待 NTP 同步的时间。
NTP_WAIT = 30

MAX_FILE_SIZE = 2 * 1024 * 1024

IS_WORKER = sys.argv[1:] == ["--tick"]

os.umask(0o077)

os.environ["PATH"] = "/usr/sbin:/usr/bin:/sbin:/bin"
os.environ["LC_ALL"] = "C"
os.environ["SYSTEMD_PAGER"] = "cat"
os.environ["SYSTEMD_COLORS"] = "0"

os.environ.pop("TZ", None)

if hasattr(time, "tzset"):
    time.tzset()


# ================================================================
# 异常类型
# ================================================================

class AppError(Exception):
    pass


class BusyError(AppError):
    pass


class Cancelled(Exception):
    pass


# ================================================================
# 终端配色
# ================================================================

USE_COLOR = (
    sys.stdout.isatty()
    and not IS_WORKER
    and "NO_COLOR" not in os.environ
    and os.environ.get("TERM", "") not in ("", "dumb")
)


def color(value):
    return f"\033[{value}m" if USE_COLOR else ""


RESET = color("0")
BOLD = color("1")

CYAN = color("96")
GREEN = color("92")
YELLOW = color("93")
RED = color("91")
BLUE = color("94")
GRAY = color("90")


# ================================================================
# 终端输出
# ================================================================

def out(text=""):
    print(text, flush=True)


def message(label, text, shade):
    out(f"  {shade}[{label}]{RESET} {text}")


def info(text):
    message("信息", text, CYAN)


def success(text):
    message("完成", text, GREEN)


def warn(text):
    message("提醒", text, YELLOW)


def error(text):
    print(
        f"  {RED}[错误]{RESET} {text}",
        file=sys.stderr,
        flush=True,
    )


def line():
    columns = shutil.get_terminal_size((64, 24)).columns
    width = max(28, min(60, columns - 4))

    out(f"  {GRAY}{'─' * width}{RESET}")


def title(text):
    out()
    line()
    out(f"  {CYAN}{BOLD}{text}{RESET}")
    line()


def step(number, total, text):
    out(
        f"\n  {BLUE}{BOLD}[{number}/{total}]{RESET} "
        f"{BOLD}{text}{RESET}"
    )


def field(label, value, shade=""):
    out(f"  {label}：{shade}{value}{RESET}")


def confirm(text):
    if not sys.stdin.isatty():
        raise AppError(
            "当前不是交互式终端，无法获取操作确认。"
        )

    try:
        answer = input(
            f"\n  {YELLOW}{text}{RESET} [y/N]："
        ).strip()

    except EOFError:
        raise Cancelled("输入已结束。")

    return answer.lower() in ("y", "yes")


def pause():
    if not sys.stdin.isatty():
        return

    try:
        input(
            f"\n  {GRAY}按 Enter 键返回主菜单…{RESET}"
        )

    except EOFError:
        pass


def format_time(epoch=None):
    if epoch is None:
        epoch = time.time()

    return datetime.fromtimestamp(
        epoch
    ).astimezone().strftime(
        "%Y-%m-%d %H:%M:%S"
    )


def zone_label(zone):
    if zone == "Asia/Shanghai":
        return "Asia/Shanghai（北京时间）"

    return zone


# ================================================================
# 外部命令执行
# ================================================================

def run(*args, check=True, timeout=40, env=None):
    try:
        result = subprocess.run(
            list(args),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
            check=False,
            env=env,
        )

    except subprocess.TimeoutExpired:
        raise AppError(
            f"命令执行超时：{' '.join(args)}"
        )

    except OSError as exc:
        raise AppError(
            f"命令执行失败：{args[0]}：{exc}"
        )

    if check and result.returncode != 0:
        detail = (
            result.stderr.strip()
            or result.stdout.strip()
            or f"退出码 {result.returncode}"
        )

        raise AppError(
            f"{' '.join(args)}：{detail[:500]}"
        )

    return result


def systemctl(*args, check=True, timeout=60):
    return run(
        "systemctl",
        "--no-pager",
        *args,
        check=check,
        timeout=timeout,
    )


def has_systemd():
    return (
        shutil.which("systemctl") is not None
        and Path("/run/systemd/system").is_dir()
    )


def require_systemd():
    if not has_systemd():
        raise AppError(
            "当前系统未运行 systemd，无法执行此操作。"
        )

    systemctl(
        "show",
        "--property=Version",
        "--value",
        timeout=10,
    )


# ================================================================
# systemd 服务状态
# ================================================================

def unit_info(unit):
    result = systemctl(
        "show",
        unit,
        "--property=Id",
        "--property=LoadState",
        "--property=ActiveState",
        "--property=UnitFileState",
        "--property=FragmentPath",
        "--property=DropInPaths",
        "--property=Result",
        check=False,
        timeout=12,
    )

    data = {}

    for row in result.stdout.splitlines():
        key, separator, value = row.partition("=")

        if separator:
            data[key] = value

    load = data.get("LoadState")

    if load == "not-found":
        return {
            "Id": unit,
            "LoadState": "not-found",
            "ActiveState": "inactive",
            "UnitFileState": "",
            "FragmentPath": "",
            "DropInPaths": "",
        }

    if result.returncode != 0 or not load:
        raise AppError(
            f"无法查询服务状态：{unit}"
        )

    return data


def unit_exists(unit):
    return unit_info(unit)["LoadState"] == "loaded"


def unit_active(unit):
    return unit_info(unit).get("ActiveState") == "active"


def unit_enabled(unit):
    return unit_info(unit).get("UnitFileState") == "enabled"


def snapshot_unit(unit):
    data = unit_info(unit)

    if data["LoadState"] == "not-found":
        return {
            "exists": False,
            "active": False,
            "enabled": False,
        }

    if data["LoadState"] != "loaded":
        raise AppError(
            f"{unit} 状态异常：{data['LoadState']}"
        )

    activity = data.get("ActiveState", "")
    startup = data.get("UnitFileState", "")

    if activity not in ("active", "inactive", "failed"):
        raise AppError(
            f"{unit} 正在切换运行状态。"
        )

    if startup not in ("enabled", "disabled"):
        raise AppError(
            f"{unit} 的开机启动状态为 "
            f"{startup or '未知'}，不自动接管。"
        )

    return {
        "exists": True,
        "active": activity == "active",
        "enabled": startup == "enabled",
    }


def restore_unit(unit, previous):
    if not previous["exists"]:
        if unit_exists(unit):
            if unit_active(unit):
                systemctl("stop", unit)

            if unit_enabled(unit):
                systemctl("disable", unit)

        return

    data = unit_info(unit)

    if data["LoadState"] != "loaded":
        raise AppError(
            f"无法恢复服务：{unit}"
        )

    if data.get("UnitFileState") not in (
        "enabled",
        "disabled",
    ):
        raise AppError(
            f"{unit} 的启用状态已发生变化，停止自动恢复。"
        )

    if unit_enabled(unit) != previous["enabled"]:
        systemctl(
            "enable" if previous["enabled"] else "disable",
            unit,
        )

    activity = unit_info(unit).get("ActiveState")

    if previous["active"]:
        if activity != "active":
            systemctl("start", unit)
    else:
        if activity in (
            "active",
            "activating",
            "deactivating",
            "reloading",
        ):
            systemctl("stop", unit)

    current = snapshot_unit(unit)

    if current != previous:
        raise AppError(
            f"服务状态未能完整恢复：{unit}"
        )


# ================================================================
# 系统时区
# ================================================================

def get_timezone():
    if has_systemd() and shutil.which("timedatectl"):
        try:
            result = run(
                "timedatectl",
                "show",
                "--property=Timezone",
                "--value",
                check=False,
                timeout=8,
            )

            value = result.stdout.strip()

            if result.returncode == 0 and value:
                return value

        except AppError:
            pass

    try:
        path = str(Path("/etc/localtime").resolve())

        if "/zoneinfo/" in path:
            return path.split("/zoneinfo/", 1)[1]

    except OSError:
        pass

    return "未知"


def validate_timezone(zone):
    if not re.fullmatch(
        r"[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+)*",
        zone,
    ):
        raise AppError(
            f"无效的时区名称：{zone}"
        )

    path = Path("/usr/share/zoneinfo") / zone

    if not path.is_file():
        raise AppError(
            f"未找到时区 {zone}，"
            "请检查 tzdata 是否已安装。"
        )

    with path.open("rb") as stream:
        if stream.read(4) != b"TZif":
            raise AppError(
                f"时区数据文件无效：{zone}"
            )


def set_timezone(zone):
    validate_timezone(zone)

    current = get_timezone()

    if current == zone:
        success(
            f"当前时区为 {zone_label(zone)}。"
        )
        return

    if not shutil.which("timedatectl"):
        raise AppError(
            "未找到 timedatectl，无法设置系统时区。"
        )

    run(
        "timedatectl",
        "set-timezone",
        zone,
        timeout=20,
    )

    time.tzset()

    current = get_timezone()

    if current != zone:
        raise AppError(
            f"时区复核失败：期望 {zone}，实际 {current}。"
        )

    success(
        f"系统时区已设置为 {zone_label(zone)}。"
    )


def show_header():
    if USE_COLOR:
        print("\033[2J\033[H", end="", flush=True)

    out()

    out(
        f"  {BOLD}{CYAN}VPS 永久自动校时工具{RESET}"
        f"  {GRAY}v{VERSION}{RESET}"
    )

    line()

    current = get_timezone()

    field("当前时间", format_time(), BOLD)
    field("系统时区", zone_label(current), CYAN)

    if current != TARGET_ZONE:
        field(
            "目标时区",
            zone_label(TARGET_ZONE),
            GREEN,
        )

    line()


# ================================================================
# 文件与目录安全检查
# ================================================================

def exists(path):
    return os.path.lexists(str(path))


def check_directory(path):
    if not path.is_absolute():
        raise AppError(
            f"拒绝使用非绝对路径：{path}"
        )

    current = Path("/")

    for part in path.parts[1:]:
        current = current / part

        if not exists(current):
            raise AppError(
                f"目录不存在：{current}"
            )

        st = current.lstat()

        if not stat.S_ISDIR(st.st_mode):
            raise AppError(
                f"目录异常或包含符号链接：{current}"
            )

        if st.st_uid != 0:
            raise AppError(
                f"目录不属于 root：{current}"
            )

        if st.st_mode & 0o022:
            raise AppError(
                f"目录允许非 root 用户写入：{current}"
            )


def check_file(path):
    check_directory(path.parent)

    st = path.lstat()

    if not stat.S_ISREG(st.st_mode):
        raise AppError(
            f"拒绝操作非常规文件或符号链接：{path}"
        )

    if st.st_uid != 0:
        raise AppError(
            f"文件不属于 root：{path}"
        )

    if st.st_nlink != 1:
        raise AppError(
            f"文件存在额外硬链接：{path}"
        )

    if st.st_mode & 0o022:
        raise AppError(
            f"文件允许非 root 用户写入：{path}"
        )

    if st.st_size > MAX_FILE_SIZE:
        raise AppError(
            f"文件大小异常：{path}"
        )

    return st


def read_file(path):
    check_file(path)
    return path.read_bytes()


def sync_directory(path):
    fd = os.open(
        str(path),
        os.O_RDONLY | os.O_DIRECTORY,
    )

    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write_file(path, data, mode=0o600):
    check_directory(path.parent)

    if isinstance(data, str):
        data = data.encode("utf-8")

    if exists(path):
        previous = check_file(path)

        if (
            stat.S_IMODE(previous.st_mode) == mode
            and read_file(path) == data
        ):
            return False

    fd, temporary = tempfile.mkstemp(
        prefix=f".{path.name}.",
        dir=str(path.parent),
    )

    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()

            os.fchmod(stream.fileno(), mode)
            os.fsync(stream.fileno())

        os.replace(temporary, path)

        sync_directory(path.parent)

    finally:
        if os.path.lexists(temporary):
            os.unlink(temporary)

    return True


def remove_file(path):
    if not exists(path):
        return

    check_file(path)

    path.unlink()

    sync_directory(path.parent)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def encode_json(data):
    return (
        json.dumps(
            data,
            ensure_ascii=False,
            sort_keys=True,
            indent=2,
        ) + "\n"
    ).encode("utf-8")


# ================================================================
# 并发执行保护
# ================================================================

@contextmanager
def operation_lock():
    check_directory(LOCK_FILE.parent)

    fd = os.open(
        str(LOCK_FILE),
        os.O_CREAT
        | os.O_RDWR
        | os.O_NOFOLLOW
        | os.O_CLOEXEC,
        0o600,
    )

    try:
        st = os.fstat(fd)

        if (
            not stat.S_ISREG(st.st_mode)
            or st.st_uid != 0
            or st.st_nlink != 1
            or st.st_mode & 0o077
        ):
            raise AppError(
                "校时锁文件权限或类型异常。"
            )

        try:
            fcntl.flock(
                fd,
                fcntl.LOCK_EX | fcntl.LOCK_NB,
            )

        except BlockingIOError:
            raise BusyError(
                "已有其他校时任务正在运行，请稍后重试。"
            )

        yield

    finally:
        os.close(fd)


# ================================================================
# 已有配置识别
# ================================================================

LEGACY_SERVICE = """[Unit]
Description=HTTPS Date Backup Time Synchronization
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fix-time-http-sync
"""

LEGACY_TIMER = """[Unit]
Description=HTTPS Date Backup Time Synchronization Timer

[Timer]
OnBootSec=2min
OnUnitActiveSec=15min
AccuracySec=30s
Unit=fix-time-http.service

[Install]
WantedBy=timers.target
"""


def normalize_text(data):
    if isinstance(data, bytes):
        data = data.decode("utf-8-sig")

    return "\n".join(
        row.strip()
        for row in data.splitlines()
        if row.strip()
    )


def is_legacy_helper(data):
    try:
        text = data.decode(
            "utf-8-sig"
        ).replace("\r\n", "\n")

    except UnicodeError:
        return False

    signatures = (
        'STATE_DIR="/var/lib/fix-time-http"',
        'LAST_SUCCESS="$STATE_DIR/last-success"',
        "chronyc tracking",
        "chronyc sources",
        "43200",
        "get_epoch()",
        "https://www.cloudflare.com/",
        "https://www.google.com/",
        "https://www.baidu.com/",
        "epoch=$(get_epoch)",
        'date -u -s "@$epoch"',
        'date +%s > "$LAST_SUCCESS"',
    )

    return (
        text.lstrip().startswith("#!/usr/bin/env bash")
        and text.rstrip().endswith("exit 0")
        and all(item in text for item in signatures)
    )


def is_timestamp(data):
    return re.fullmatch(
        rb"[0-9]{1,12}\s*",
        data,
    ) is not None


def read_manifest():
    if not exists(MANIFEST):
        return None

    try:
        data = json.loads(
            read_file(MANIFEST).decode("utf-8")
        )

    except (UnicodeError, ValueError):
        raise AppError(
            "配置管理记录损坏，已停止自动修改。"
        )

    if not isinstance(data, dict):
        raise AppError("配置管理记录格式异常。")

    if data.get("owner") != OWNER:
        raise AppError(
            "检测到无法确认归属的配置管理记录。"
        )

    files = data.get("files")

    if not isinstance(files, dict):
        raise AppError("管理记录缺少文件清单。")

    if set(files) != {str(p) for p in PROGRAM_FILES}:
        raise AppError("受管文件清单异常。")

    for value in files.values():
        if (
            not isinstance(value, str)
            or not re.fullmatch(r"[a-f0-9]{64}", value)
        ):
            raise AppError(
                "配置管理记录中的文件摘要异常。"
            )

    record = data.get("chrony")

    if record is not None:
        if not isinstance(record, dict):
            raise AppError("chrony 管理记录异常。")

        if record.get("unit") not in CHRONY_UNITS:
            raise AppError("chrony 服务名称异常。")

        for key in ("before", "applied"):
            state = record.get(key)

            if not isinstance(state, dict):
                raise AppError(
                    "chrony 状态记录不完整。"
                )

            for name in ("exists", "active", "enabled"):
                if type(state.get(name)) is not bool:
                    raise AppError(
                        "chrony 状态字段异常。"
                    )

            if not state["exists"]:
                raise AppError(
                    "chrony 状态记录异常。"
                )

    return data


def inspect_installation():
    if exists(STATE_DIR):
        check_directory(STATE_DIR)

    manifest = read_manifest()

    present = [
        path
        for path in PROGRAM_FILES
        if exists(path)
    ]

    if manifest is not None:
        for path in present:
            data = read_file(path)

            expected = manifest["files"][str(path)]

            if digest(data) != expected:
                raise AppError(
                    f"文件已被外部修改，已保留：{path}"
                )

        if exists(LAST_SUCCESS):
            raw = read_file(LAST_SUCCESS)

            if not is_timestamp(raw):
                try:
                    record = json.loads(
                        raw.decode("utf-8")
                    )

                except (UnicodeError, ValueError):
                    raise AppError(
                        "校时状态文件无法识别。"
                    )

                if (
                    not isinstance(record, dict)
                    or record.get("owner") != OWNER
                ):
                    raise AppError(
                        "校时状态文件归属异常。"
                    )

        return "managed", manifest

    if not present and not exists(LAST_SUCCESS):
        return "empty", None

    if exists(HELPER):
        if not is_legacy_helper(read_file(HELPER)):
            raise AppError(
                f"无法确认辅助程序的归属，已保留：{HELPER}"
            )

    for path, expected in (
        (SERVICE, LEGACY_SERVICE),
        (TIMER, LEGACY_TIMER),
    ):
        if exists(path):
            try:
                matched = (
                    normalize_text(read_file(path))
                    == normalize_text(expected)
                )

            except UnicodeError:
                matched = False

            if not matched:
                raise AppError(
                    f"检测到自定义同名配置，已保留：{path}"
                )

    if exists(LAST_SUCCESS):
        if not is_timestamp(read_file(LAST_SUCCESS)):
            raise AppError(
                "无法识别已有的校时状态文件。"
            )

    if exists(HELPER) and not (
        exists(SERVICE) or exists(TIMER)
    ):
        raise AppError(
            f"独立辅助程序无法确认归属：{HELPER}"
        )

    return "legacy", None


def verify_systemd_files():
    for path in (SERVICE, TIMER):
        data = unit_info(path.name)

        load = data["LoadState"]

        if load not in ("loaded", "not-found"):
            raise AppError(
                f"{path.name} 状态异常：{load}"
            )

        fragment = data.get("FragmentPath", "")

        if fragment and fragment != str(path):
            raise AppError(
                f"同名服务来自其他路径：{fragment}"
            )

        if data.get("DropInPaths"):
            raise AppError(
                f"{path.name} 存在自定义覆盖配置，"
                "已停止自动修改。"
            )

        if load == "loaded" and not exists(path):
            raise AppError(
                f"{path.name} 已加载但文件缺失，"
                "请执行 systemctl daemon-reload 后重试。"
            )


# ================================================================
# 文件及服务事务
#
# 原始配置仅暂存于运行期间的内存中。
# 不创建备份文件或备份目录。
# ================================================================

class Transaction:
    def __init__(self):
        self.files = {}
        self.changed = set()

        self.units = {}

        self.timer = None
        self.timer_touched = False

        self.timezone = None

        self.directories = []

        self.reload_needed = False
        self.committed = False

    def ensure_directory(self, path, mode):
        if exists(path):
            check_directory(path)
            return

        check_directory(path.parent)

        path.mkdir(mode=mode)

        self.directories.append(path)

        path.chmod(mode)

    def snapshot_files(self):
        for path in ALL_FILES:
            if exists(path):
                st = check_file(path)

                self.files[path] = (
                    read_file(path),
                    stat.S_IMODE(st.st_mode),
                )

            else:
                self.files[path] = None

    def snapshot_timer(self):
        self.timer = snapshot_unit(TIMER_NAME)

    def remember_unit(self, unit):
        if unit not in self.units:
            self.units[unit] = snapshot_unit(unit)

    def write(self, path, data, mode):
        if path not in self.files:
            raise AppError(
                f"文件未纳入事务管理：{path}"
            )

        previous = self.files[path]

        if previous is not None:
            old_data, old_mode = previous

            if old_data == data and old_mode == mode:
                if (
                    exists(path)
                    and read_file(path) == data
                    and stat.S_IMODE(
                        path.lstat().st_mode
                    ) == mode
                ):
                    return False

        self.changed.add(path)

        return write_file(path, data, mode)

    def remove(self, path):
        if path not in self.files:
            raise AppError(
                f"文件未纳入事务管理：{path}"
            )

        if exists(path):
            self.changed.add(path)
            remove_file(path)

    def change_timezone(self, target):
        current = get_timezone()

        if current == target:
            success(
                f"当前时区为 {zone_label(target)}。"
            )
            return

        validate_timezone(target)

        if current == "未知":
            raise AppError(
                "无法获取当前系统时区，已停止修改。"
            )

        validate_timezone(current)

        self.timezone = current

        set_timezone(target)

    def stop_background(self):
        self.timer_touched = True
        self.reload_needed = True

        timer = unit_info(TIMER_NAME)

        if timer["LoadState"] == "loaded":
            systemctl("stop", TIMER_NAME)

            if unit_enabled(TIMER_NAME):
                systemctl("disable", TIMER_NAME)

        service = unit_info(SERVICE_NAME)

        if service["LoadState"] == "loaded":
            systemctl("stop", SERVICE_NAME)

        if unit_active(TIMER_NAME):
            raise AppError(
                "后台定时器仍在运行。"
            )

        if unit_active(SERVICE_NAME):
            raise AppError(
                "后台校时任务仍在运行。"
            )

    def commit(self):
        self.committed = True

    def rollback(self):
        if self.committed:
            return

        changed = (
            self.changed
            or self.units
            or self.timer_touched
            or self.timezone
            or self.directories
        )

        if not changed:
            return

        warn("操作未完成，正在恢复原有配置…")

        failures = []

        def attempt(label, action):
            try:
                action()
            except Exception as exc:
                failures.append(f"{label}：{exc}")

        if self.timer_touched:
            def stop_current():
                if unit_exists(TIMER_NAME):
                    systemctl("stop", TIMER_NAME)

                    if unit_enabled(TIMER_NAME):
                        systemctl("disable", TIMER_NAME)

                if unit_exists(SERVICE_NAME):
                    systemctl("stop", SERVICE_NAME)

            attempt(
                "停止当前后台任务",
                stop_current,
            )

        for path in ALL_FILES:
            if path not in self.changed:
                continue

            previous = self.files[path]

            if previous is None:
                attempt(
                    str(path),
                    lambda p=path: remove_file(p),
                )

            else:
                data, mode = previous

                attempt(
                    str(path),
                    lambda p=path, d=data, m=mode:
                    write_file(p, d, m),
                )

        if self.reload_needed:
            attempt(
                "重新加载 systemd",
                lambda: systemctl("daemon-reload"),
            )

        for unit, previous in self.units.items():
            attempt(
                unit,
                lambda u=unit, s=previous:
                restore_unit(u, s),
            )

        if self.timezone:
            attempt(
                "恢复系统时区",
                lambda: set_timezone(self.timezone),
            )

        if self.timer_touched and self.timer is not None:
            attempt(
                "恢复原有定时器",
                lambda: restore_unit(
                    TIMER_NAME,
                    self.timer,
                ),
            )

        for directory in reversed(self.directories):
            try:
                if exists(directory):
                    directory.rmdir()

            except OSError:
                failures.append(
                    f"目录未能清理：{directory}"
                )

        if failures:
            error("以下项目未能自动恢复：")

            for item in failures:
                error(item)

        else:
            success("原有文件及服务配置已恢复。")


@contextmanager
def transaction():
    tx = Transaction()

    try:
        yield tx

        if not tx.committed:
            raise AppError(
                "配置事务未提交。"
            )

    except BaseException:
        tx.rollback()
        raise


# ================================================================
# NTP 服务识别
# ================================================================

def find_chrony():
    for unit in CHRONY_UNITS:
        data = unit_info(unit)

        if data["LoadState"] != "loaded":
            continue

        actual = data.get("Id", unit)

        if actual in CHRONY_UNITS:
            return actual

    return None


def find_other_ntp():
    for unit in OTHER_NTP_UNITS:
        data = unit_info(unit)

        if data.get("ActiveState") == "active":
            return unit

    return None


def ntp_service_running():
    try:
        unit = find_chrony()

        if unit and unit_active(unit):
            return True

        return find_other_ntp() is not None

    except AppError:
        return False


# ================================================================
# NTP 同步状态
#
# 返回值：
#   True  = 已确认同步
#   False = 已确认未同步
#   None  = 无法可靠确认
# ================================================================

def chrony_synced():
    if not shutil.which("chronyc"):
        return False

    try:
        result = run(
            "chronyc",
            "-n",
            "waitsync",
            "1",
            "0",
            "0",
            "1",
            check=False,
            timeout=5,
        )

        if result.returncode != 0:
            return False

        sources = run(
            "chronyc",
            "-n",
            "sources",
            check=False,
            timeout=5,
        )

        if sources.returncode != 0:
            return False

        return any(
            re.match(r"^\s*[\^=#]\*", row)
            for row in sources.stdout.splitlines()
        )

    except (AppError, OSError):
        return False


def ntp_state():
    # chronyc 不存在、服务损坏或命令超时，
    # 不影响后续系统同步状态检查。

    if chrony_synced():
        return True

    if shutil.which("timedatectl"):
        try:
            result = run(
                "timedatectl",
                "show",
                "--property=NTPSynchronized",
                "--value",
                check=False,
                timeout=6,
            )

            if result.returncode == 0:
                value = result.stdout.strip().lower()

                if value in ("yes", "true", "1"):
                    return True

                if value in ("no", "false", "0"):
                    return False

        except (AppError, OSError):
            pass

    # 无法可靠确认时，不直接覆盖系统时钟。
    return None


def wait_ntp():
    deadline = time.monotonic() + NTP_WAIT

    while True:
        state = ntp_state()

        if state is True:
            return True

        if state is None:
            return None

        remaining = deadline - time.monotonic()

        if remaining <= 0:
            return False

        time.sleep(min(3, remaining))


# ================================================================
# chrony 软件包安装
#
# 此功能为可选优化。
# 安装失败不会影响 HTTPS 后台任务。
# 不强制删除已有时间同步软件包。
# ================================================================

def try_install_chrony():
    if not AUTO_INSTALL_CHRONY:
        return False

    if shutil.which("chronyd"):
        return False

    # 存在其他时间服务时不自动替换。
    for unit in OTHER_NTP_UNITS:
        data = unit_info(unit)

        if data["LoadState"] in ("loaded", "masked"):
            info(
                "检测到系统已有时间服务，"
                "不自动替换软件包。"
            )
            return False

    # 保留管理员主动屏蔽的 chrony 设置。
    for unit in CHRONY_UNITS:
        data = unit_info(unit)

        if data["LoadState"] == "masked":
            warn("chrony 已被系统屏蔽，保留当前设置。")
            return False

    env = os.environ.copy()

    if shutil.which("apt-get"):
        env["DEBIAN_FRONTEND"] = "noninteractive"

        command = (
            "apt-get",
            "-y",
            "--no-remove",
            "--no-install-recommends",
            "-o",
            "Acquire::Retries=1",
            "-o",
            "Acquire::http::Timeout=15",
            "-o",
            "Acquire::https::Timeout=15",
            "install",
            "chrony",
        )

    elif shutil.which("dnf"):
        command = (
            "dnf",
            "-y",
            "--setopt=timeout=15",
            "--setopt=retries=1",
            "install",
            "chrony",
        )

    elif shutil.which("yum"):
        command = (
            "yum",
            "-y",
            "--setopt=timeout=15",
            "--setopt=retries=1",
            "install",
            "chrony",
        )

    else:
        warn("未检测到支持的软件包管理器。")
        return False

    info("未检测到可用的 NTP 服务，正在尝试安装 chrony…")

    # 不对软件包安装进程强制设置总超时，
    # 避免中途终止 dpkg / rpm 的安装事务。
    result = run(
        *command,
        check=False,
        timeout=None,
        env=env,
    )

    if result.returncode != 0:
        detail = (
            result.stderr.strip()
            or result.stdout.strip()
        )

        warn("chrony 安装未成功。")

        if detail:
            info(detail.splitlines()[-1][:200])

        return False

    systemctl("daemon-reload")

    unit = find_chrony()

    if not unit:
        warn("安装完成，但未找到可用的 chrony 服务。")
        return False

    success("chrony 软件包已安装。")

    return True


# ================================================================
# chrony 降级及服务管理
#
# 此部分与 HTTPS 定时器安装相互独立。
# chrony 发生异常时，不撤销已经配置好的 HTTPS 任务。
# ================================================================

def configure_chrony():
    manifest = read_manifest()

    if manifest is None:
        warn("无法读取管理记录，暂不接管 chrony。")
        return False

    previous_record = manifest.get("chrony")

    unit = None
    before = None
    touched = False
    saved = False

    try:
        unit = find_chrony()

        if previous_record:
            expected = previous_record["unit"]

            if unit != expected:
                warn("原 chrony 服务已发生变化，保留当前设置。")
                return False

            current = snapshot_unit(unit)

            if current != previous_record["applied"]:
                warn("chrony 状态已被外部修改，保留当前设置。")
                return current["active"]

            success("chrony 服务配置正常。")

            return current["active"]

        if unit:
            data = unit_info(unit)

            if (
                data.get("ActiveState") == "active"
                and data.get("UnitFileState") == "enabled"
            ):
                success(
                    "chrony 已运行并启用开机启动。"
                )
                return True

        other = find_other_ntp()

        if other:
            success(
                f"正在使用系统时间服务：{other}"
            )
            return True

        if not unit:
            try_install_chrony()

            unit = find_chrony()

        if not unit:
            warn("当前没有可用的 chrony 服务。")
            info("HTTPS 备用校时将独立运行。")
            return False

        before = snapshot_unit(unit)

        if before["active"] and before["enabled"]:
            success("chrony 服务运行正常。")
            return True

        touched = True

        if not before["enabled"]:
            systemctl(
                "enable",
                unit,
                timeout=30,
            )

        if not before["active"]:
            systemctl(
                "start",
                unit,
                timeout=40,
            )

        applied = snapshot_unit(unit)

        if not applied["active"] or not applied["enabled"]:
            raise AppError(
                "chrony 未能正常启动或启用。"
            )

        updated = dict(manifest)

        updated["chrony"] = {
            "unit": unit,
            "before": before,
            "applied": applied,
        }

        write_file(
            MANIFEST,
            encode_json(updated),
            0o600,
        )

        saved = True

        success("chrony 已启动，并启用开机自动运行。")

        return True

    except (AppError, OSError) as exc:
        warn(f"chrony 暂时不可用：{exc}")

        return False

    finally:
        if touched and not saved and unit and before:
            try:
                restore_unit(unit, before)

                info(
                    "已恢复本次操作前的 chrony 服务设置。"
                )

            except (AppError, OSError) as exc:
                warn(
                    f"chrony 原服务状态未能完整恢复：{exc}"
                )


def restore_chrony(tx, manifest):
    record = (
        manifest.get("chrony")
        if manifest
        else None
    )

    if not record:
        info("系统原有 NTP 服务保持不变。")
        return

    unit = record["unit"]

    data = unit_info(unit)

    if data["LoadState"] != "loaded":
        warn(
            f"{unit} 已不存在或不可用，保留当前设置。"
        )
        return

    current = snapshot_unit(unit)

    if current != record["applied"]:
        warn(
            "chrony 状态已被外部修改，保留当前设置。"
        )
        return

    tx.remember_unit(unit)

    restore_unit(
        unit,
        record["before"],
    )

    success("chrony 已恢复接管前的服务状态。")


# ================================================================
# HTTPS 多源时间获取
# ================================================================

def request_time(name, host):
    connection = http.client.HTTPSConnection(
        host,
        timeout=HTTP_TIMEOUT,
        context=ssl.create_default_context(),
    )

    try:
        start = time.monotonic()

        connection.request(
            "HEAD",
            "/",
            headers={
                "User-Agent": "fix-time/3.0.0",
                "Cache-Control": "no-cache, no-store",
                "Pragma": "no-cache",
                "Connection": "close",
            },
        )

        response = connection.getresponse()

        finish = time.monotonic()

        duration = finish - start

        if duration > MAX_SOURCE_RTT:
            raise ValueError("响应耗时过长")

        if not 200 <= response.status < 400:
            raise ValueError(
                f"HTTP {response.status}"
            )

        dates = response.headers.get_all("Date", [])

        if len(dates) != 1:
            raise ValueError(
                "时间响应头缺失或重复"
            )

        ages = response.headers.get_all("Age", [])

        if len(ages) > 1:
            raise ValueError("缓存响应头异常")

        if ages:
            value = ages[0].strip()

            if not value.isdigit() or int(value) > 1:
                raise ValueError("响应可能来自过期缓存")

        value = dates[0].strip()

        if not re.fullmatch(
            r"[A-Za-z]{3}, \d{2} [A-Za-z]{3} "
            r"\d{4} \d{2}:\d{2}:\d{2} GMT",
            value,
        ):
            raise ValueError("时间格式异常")

        parsed = parsedate_to_datetime(value)

        if parsed.tzinfo is None:
            raise ValueError("参考时间缺少时区")

        if not 2020 <= parsed.year <= 2100:
            raise ValueError("参考时间超出允许范围")

        if parsed.utcoffset().total_seconds() != 0:
            raise ValueError("参考时间不是 UTC")

        estimate = (
            parsed.timestamp()
            + 0.5
            + duration / 2
        )

        return {
            "name": name,
            "epoch": estimate,
            "mono": finish,
            "rtt": duration,
        }

    finally:
        connection.close()


def reference_now(sample):
    return (
        sample["epoch"]
        + time.monotonic()
        - sample["mono"]
    )


def get_reference(quiet=False):
    samples = []

    for name, host in TIME_SOURCES:
        try:
            sample = request_time(name, host)

        except (
            OSError,
            ValueError,
            OverflowError,
            http.client.HTTPException,
        ) as exc:
            if not quiet:
                out(
                    f"    {YELLOW}·{RESET} "
                    f"{name:<13} "
                    f"{GRAY}{exc}{RESET}"
                )

            continue

        if not quiet:
            out(
                f"    {GREEN}✓{RESET} "
                f"{name:<13} "
                f"{GRAY}{sample['rtt']:.2f} 秒{RESET}"
            )

        for previous in samples:
            moment = time.monotonic()

            if moment - previous["mono"] > 25:
                continue

            first = (
                previous["epoch"]
                + moment
                - previous["mono"]
            )

            second = (
                sample["epoch"]
                + moment
                - sample["mono"]
            )

            difference = abs(first - second)

            if difference <= MAX_SOURCE_DIFF:
                if not quiet:
                    out()

                    info(
                        f"时间来源：{previous['name']}、"
                        f"{sample['name']}"
                    )

                    info(
                        f"来源差异：{difference:.2f} 秒"
                    )

                return {
                    "epoch": (first + second) / 2,
                    "mono": moment,
                }

        samples.append(sample)

    raise AppError(
        "未获得两个相互吻合的 HTTPS 时间来源，"
        "已保留当前系统时间。"
    )


def show_difference(reference):
    local = time.time()
    target = reference_now(reference)

    difference = target - local
    absolute = abs(difference)

    title("时间偏差检测")

    field("系统时间", format_time(local))
    field("参考时间", format_time(target))

    if absolute < MIN_CHANGE:
        result = f"偏差约 {absolute:.2f} 秒，无需调整"
        shade = GREEN

    elif difference > 0:
        result = f"系统时间慢了约 {absolute:.2f} 秒"
        shade = YELLOW

    else:
        result = f"系统时间快了约 {absolute:.2f} 秒"
        shade = YELLOW

    field("检测结果", result, shade)

    line()

    return difference


# ================================================================
# HTTPS 成功间隔
# ================================================================

def get_boot_id():
    try:
        return Path(
            "/proc/sys/kernel/random/boot_id"
        ).read_text(
            encoding="ascii"
        ).strip()

    except OSError:
        return ""


def read_success_record():
    if not exists(LAST_SUCCESS):
        return None

    raw = read_file(LAST_SUCCESS)

    if is_timestamp(raw):
        return None

    try:
        data = json.loads(raw.decode("utf-8"))

        if not isinstance(data, dict):
            return None

        if data.get("owner") != OWNER:
            return None

        wall = data.get("wall")
        mono = data.get("monotonic")

        if type(wall) not in (float, int):
            return None

        if type(mono) not in (float, int):
            return None

        if not 0 < wall < 4200000000:
            return None

        if not 0 <= mono < 10 ** 12:
            return None

        if not math.isfinite(wall):
            return None

        if not math.isfinite(mono):
            return None

        return data

    except (
        UnicodeError,
        ValueError,
        TypeError,
        OverflowError,
    ):
        return None


def interval_remaining():
    data = read_success_record()

    if not data:
        return 0

    current_boot = get_boot_id()

    if (
        current_boot
        and current_boot == data.get("boot_id")
    ):
        elapsed = time.monotonic() - data["monotonic"]

    else:
        elapsed = time.time() - data["wall"]

    # 系统时间向后跳变时，不永久阻止重试。
    if elapsed < 0 or elapsed >= HTTP_INTERVAL:
        return 0

    return HTTP_INTERVAL - elapsed


def record_success():
    record = {
        "owner": OWNER,
        "wall": time.time(),
        "monotonic": time.monotonic(),
        "boot_id": get_boot_id(),
    }

    write_file(
        LAST_SUCCESS,
        encode_json(record),
        0o600,
    )


# ================================================================
# 系统时间校准
# ================================================================

def apply_time(reference, automatic=False, confirmed=False):
    # HTTPS 获取期间 NTP 可能恢复。
    # 写入系统时间之前再次复核。

    state = ntp_state()

    if state is True:
        success(
            "NTP 已恢复同步，跳过 HTTPS 时间写入。"
        )
        return "ntp"

    if state is None:
        raise AppError(
            "无法可靠确认 NTP 状态，已跳过本次时间写入。"
        )

    age = time.monotonic() - reference["mono"]

    if age < 0 or age > 30:
        raise AppError(
            "参考时间已过期，请重新获取。"
        )

    target = reference_now(reference)
    difference = target - time.time()

    if abs(difference) < MIN_CHANGE:
        success(
            f"当前偏差约 {abs(difference):.2f} 秒，"
            "无需调整系统时间。"
        )
        return "accurate"

    if abs(difference) > MAX_AUTO_CHANGE:
        if automatic:
            raise AppError(
                f"时间偏差超过 {MAX_AUTO_CHANGE} 秒，"
                "请通过菜单选项 3 手动确认。"
            )

        if not confirmed:
            raise AppError(
                "大幅调整系统时间需要手动确认。"
            )

    if not hasattr(time, "clock_settime"):
        raise AppError(
            "当前 Python 环境不支持 clock_settime。"
        )

    try:
        time.clock_settime(
            time.CLOCK_REALTIME,
            reference_now(reference),
        )

    except PermissionError:
        raise AppError(
            "系统拒绝修改时间，请检查 VPS 是否具有 "
            "CAP_SYS_TIME 权限。"
        )

    except OSError as exc:
        raise AppError(
            f"系统时间写入失败：{exc}"
        )

    residual = abs(
        time.time() - reference_now(reference)
    )

    if residual > 3:
        raise AppError(
            "已写入系统时间，但复核偏差仍超过 3 秒，"
            "请检查宿主机或其他时间同步服务。"
        )

    success("系统时间已校准。")

    return "adjusted"


def automatic_sync():
    state = ntp_state()

    if state is True:
        success("NTP 已同步，跳过 HTTPS 备用校时。")
        return "ntp"

    if state is None:
        raise AppError(
            "暂时无法确认系统 NTP 同步状态，"
            "将在后续周期重新检查。"
        )

    delay = interval_remaining()

    if delay > 0:
        hours = int(delay // 3600)
        minutes = int(delay % 3600 // 60)

        info(
            f"距离下次 HTTPS 检查约 "
            f"{hours} 小时 {minutes} 分钟。"
        )

        return "interval"

    info("正在获取 HTTPS 备用参考时间…")

    if not IS_WORKER:
        out()

    reference = get_reference(
        quiet=IS_WORKER
    )

    if not IS_WORKER:
        show_difference(reference)

    result = apply_time(
        reference,
        automatic=True,
    )

    if result in ("accurate", "adjusted"):
        record_success()

    return result


# ================================================================
# 后台程序与 systemd 配置
# ================================================================

def desired_files():
    source = globals().get("SOURCE")

    if not isinstance(source, str) or not source:
        raise AppError(
            "主程序源码不完整，无法生成后台程序。"
        )

    helper = (
        "#!/usr/bin/python3 -I\n"
        f"# {OWNER}\n"
        "# 自动生成，请通过 fix-time.sh 管理。\n"
        + source
        + "\n"
    )

    # 生成文件前验证 Python 源码是否能够编译。
    compile(helper, str(HELPER), "exec")

    service = f"""# {OWNER}
[Unit]
Description=VPS HTTPS Fallback Time Synchronization
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I -X utf8 {HELPER} --tick

User=root
Group=root
UMask=0077

TimeoutStartSec=150s

NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths={STATE_DIR} /run
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes

CapabilityBoundingSet=CAP_SYS_TIME

StandardOutput=journal
StandardError=journal
SyslogIdentifier=fix-time
"""

    timer = f"""# {OWNER}
[Unit]
Description=VPS Automatic Time Synchronization Check

[Timer]
OnBootSec=2min
OnUnitActiveSec=15min
AccuracySec=30s
Unit={SERVICE_NAME}

[Install]
WantedBy=timers.target
"""

    return {
        HELPER: (
            helper.encode("utf-8"),
            0o755,
        ),
        SERVICE: (
            service.encode("utf-8"),
            0o644,
        ),
        TIMER: (
            timer.encode("utf-8"),
            0o644,
        ),
    }


def cleanup_directory():
    if not exists(STATE_DIR):
        return

    try:
        STATE_DIR.rmdir()

    except OSError:
        warn(
            "状态目录中包含其他文件或无法删除，已保留目录。"
        )


# ================================================================
# 安装独立 HTTPS 后台任务
#
# 不依赖 chrony 安装、启动、同步是否成功。
# ================================================================

def install_background(kind, manifest):
    files = desired_files()

    with transaction() as tx:
        tx.ensure_directory(
            HELPER.parent,
            0o755,
        )

        tx.ensure_directory(
            STATE_DIR,
            0o700,
        )

        tx.snapshot_timer()

        if kind == "legacy":
            info("正在更新已有校时配置…")

            tx.stop_background()

            current_kind, _ = inspect_installation()

            if current_kind != "legacy":
                raise AppError(
                    "已有配置在操作期间发生变化。"
                )

        tx.snapshot_files()

        step(2, 5, "设置系统时区")

        tx.change_timezone(TARGET_ZONE)

        step(3, 5, "配置后台定时任务")

        tx.reload_needed = True

        updated = False

        for path, (data, mode) in files.items():
            if tx.write(path, data, mode):
                updated = True

        if (
            exists(LAST_SUCCESS)
            and is_timestamp(read_file(LAST_SUCCESS))
        ):
            tx.remove(LAST_SUCCESS)

        document = {
            "owner": OWNER,
            "version": VERSION,
            "timezone": TARGET_ZONE,
            "chrony": (
                manifest.get("chrony")
                if manifest
                else None
            ),
            "files": {
                str(path): digest(content)
                for path, (content, _) in files.items()
            },
        }

        tx.write(
            MANIFEST,
            encode_json(document),
            0o600,
        )

        systemctl("daemon-reload")

        verify_systemd_files()

        if not unit_exists(SERVICE_NAME):
            raise AppError(
                "后台校时服务未正确加载。"
            )

        if not unit_exists(TIMER_NAME):
            raise AppError(
                "后台定时器未正确加载。"
            )

        tx.timer_touched = True

        if not unit_enabled(TIMER_NAME):
            systemctl("enable", TIMER_NAME)

        if updated and unit_active(TIMER_NAME):
            systemctl("restart", TIMER_NAME)

        elif not unit_active(TIMER_NAME):
            systemctl("start", TIMER_NAME)

        timer = unit_info(TIMER_NAME)

        if (
            timer.get("ActiveState") != "active"
            or timer.get("UnitFileState") != "enabled"
        ):
            raise AppError(
                "后台定时器未能正常启动或启用开机启动。"
            )

        current_kind, _ = inspect_installation()

        if current_kind != "managed":
            raise AppError(
                "安装后的文件完整性检查失败。"
            )

        for path in PROGRAM_FILES:
            if not exists(path):
                raise AppError(
                    f"安装后缺少文件：{path}"
                )

        tx.commit()

    success("后台定时任务已启用。")


# ================================================================
# 选项 1：永久自动校时
# ================================================================

def install():
    with operation_lock():
        title("启用永久自动校时")

        info("NTP 优先，HTTPS 备用，开机自动运行。")

        step(1, 5, "检查系统环境")

        require_systemd()

        validate_timezone(TARGET_ZONE)

        check_directory(UNIT_DIR)
        check_directory(Path("/usr/local"))
        check_directory(Path("/var/lib"))

        kind, manifest = inspect_installation()

        verify_systemd_files()

        success("系统环境检查通过。")

        # 核心任务先独立安装，避免 chrony 故障中断安装。
        install_background(kind, manifest)

        step(4, 5, "配置 NTP 时间同步")

        ntp_running = False

        try:
            ntp_running = configure_chrony()

        except (AppError, OSError) as exc:
            warn(f"NTP 服务配置未完成：{exc}")

        if not ntp_running:
            info("已保留独立的 HTTPS 备用校时任务。")

        step(5, 5, "检查时间同步状态")

        result = None

        try:
            state = ntp_state()

            if state is False and (
                ntp_running or ntp_service_running()
            ):
                info(
                    f"正在等待 NTP 同步，"
                    f"预计最多 {NTP_WAIT} 秒…"
                )

                state = wait_ntp()

            if state is True:
                result = "ntp"
                success("NTP 已完成同步。")

            elif state is False:
                warn("NTP 暂未同步，启用 HTTPS 备用检查。")

                result = automatic_sync()

            else:
                warn("暂时无法可靠确认 NTP 同步状态。")

        except (AppError, OSError) as exc:
            warn(str(exc))

        try:
            show_status()

        except (AppError, OSError) as exc:
            warn(f"部分状态信息读取失败：{exc}")

        timer = unit_info(TIMER_NAME)

        if (
            timer.get("ActiveState") != "active"
            or timer.get("UnitFileState") != "enabled"
        ):
            raise AppError(
                "最终检查发现后台定时器未正常工作。"
            )

        success("永久自动校时已启用。")

        if result is None:
            warn("本次未确认时间同步成功，后台将继续检查。")

        elif result == "interval":
            info("当前处于 HTTPS 成功检查后的间隔期。")

        elif result in ("adjusted", "accurate"):
            info("当前使用 HTTPS 备用时间来源。")


# ================================================================
# 选项 2：取消永久自动校时
# ================================================================

def uninstall(ask=True):
    with operation_lock():
        title("取消永久自动校时")

        require_systemd()

        kind, manifest = inspect_installation()

        verify_systemd_files()

        if kind == "empty":
            success(
                "当前未安装本工具的后台任务，无需取消。"
            )
            return

        info("将停止并移除本工具管理的后台任务。")
        info("系统时区及已安装的软件包保持不变。")

        if ask:
            if not confirm("确认取消永久自动校时吗？"):
                info("操作已取消，未修改系统配置。")
                return

        with transaction() as tx:
            tx.snapshot_timer()

            step(1, 3, "停止后台定时任务")

            tx.stop_background()

            current_kind, _ = inspect_installation()

            if current_kind != kind:
                raise AppError(
                    "配置在操作期间发生变化，已停止清理。"
                )

            tx.snapshot_files()

            success("后台定时任务已停止。")

            step(2, 3, "检查 NTP 服务设置")

            restore_chrony(tx, manifest)

            step(3, 3, "清理自动校时配置")

            for path in (
                TIMER,
                SERVICE,
                HELPER,
                LAST_SUCCESS,
                MANIFEST,
            ):
                tx.remove(path)

            systemctl("daemon-reload")

            for path in ALL_FILES:
                if exists(path):
                    raise AppError(
                        f"文件未能成功清理：{path}"
                    )

            timer = unit_info(TIMER_NAME)

            if timer.get("ActiveState") == "active":
                raise AppError(
                    "后台定时器仍在运行。"
                )

            if timer.get("UnitFileState") == "enabled":
                raise AppError(
                    "后台定时器仍处于启用状态。"
                )

            tx.commit()

        cleanup_directory()

        out()
        line()

        success("本工具管理的自动校时已取消。")

        field("后台定时器", "已移除", GREEN)
        field("校时程序", "已移除", GREEN)
        field("状态记录", "已清理", GREEN)
        field("系统时区", "保持不变", GRAY)
        field("软件包", "保持不变", GRAY)

        line()

        info("系统原有的 NTP 服务可能仍将继续同步时间。")


# ================================================================
# 选项 3：即时校时
# ================================================================

def one_time_sync(interactive=True):
    with operation_lock():
        title("立即校准一次时间")

        info("设置目标时区并检查当前系统时间。")
        info("不安装软件包，不新增或删除后台任务。")

        require_systemd()

        validate_timezone(TARGET_ZONE)

        step(1, 3, "设置系统时区")

        with transaction() as tx:
            tx.change_timezone(TARGET_ZONE)

            step(2, 3, "检查时间同步状态")

            state = ntp_state()

            if state is True:
                success("系统已报告 NTP 同步。")

                step(3, 3, "复核系统时间")

                success("当前无需额外调整系统时间。")

                tx.commit()

            elif state is None:
                raise AppError(
                    "无法可靠确认 NTP 状态，"
                    "请检查 timedatectl 是否正常工作。"
                )

            else:
                info("正在获取并核对 HTTPS 参考时间…")

                out()

                reference = get_reference()

                difference = show_difference(reference)

                confirmed = False

                if abs(difference) > MAX_AUTO_CHANGE:
                    warn(
                        f"当前偏差超过 {MAX_AUTO_CHANGE} 秒。"
                    )

                    warn(
                        "大幅调整时间可能影响数据库、"
                        "证书、日志及定时任务。"
                    )

                    if not interactive:
                        raise AppError(
                            "非交互模式拒绝大幅调整系统时间。"
                        )

                    if not confirm("确认继续校准系统时间吗？"):
                        raise Cancelled(
                            "已取消本次时间校准。"
                        )

                    confirmed = True

                    if time.monotonic() - reference["mono"] > 20:
                        info("正在刷新参考时间…")

                        refreshed = get_reference()

                        if abs(
                            reference_now(refreshed)
                            - reference_now(reference)
                        ) > MAX_SOURCE_DIFF:
                            raise AppError(
                                "参考时间发生明显变化，请重新校准。"
                            )

                        reference = refreshed

                step(3, 3, "复核并校准系统时间")

                service = unit_info(SERVICE_NAME)

                if service.get("ActiveState") in (
                    "active",
                    "activating",
                    "deactivating",
                ):
                    raise AppError(
                        "后台校时任务正在执行，请稍后重试。"
                    )

                apply_time(
                    reference,
                    automatic=False,
                    confirmed=confirmed,
                )

                tx.commit()

        out()
        line()

        field("系统时间", format_time(), GREEN)

        field(
            "系统时区",
            zone_label(get_timezone()),
            CYAN,
        )

        field("新增任务", "无", GRAY)

        try:
            if unit_active(TIMER_NAME):
                field("后台定时器", "运行中", GREEN)
            else:
                field("后台定时器", "未运行", GRAY)

        except AppError:
            field("后台定时器", "无法确认", YELLOW)

        line()

        success("本次时间检查已完成。")


# ================================================================
# 自动校时状态
# ================================================================

def show_status():
    title("自动校时状态")

    field("系统时间", format_time(), BOLD)

    field(
        "系统时区",
        zone_label(get_timezone()),
        CYAN,
    )

    if not has_systemd():
        field("系统服务", "未运行 systemd", YELLOW)
        line()
        return

    try:
        kind, _ = inspect_installation()

        if kind == "managed":
            missing = [
                path
                for path in PROGRAM_FILES
                if not exists(path)
            ]

            if missing:
                warn(
                    "程序文件不完整，请重新执行选项 1。"
                )

    except (AppError, OSError) as exc:
        kind = "unknown"
        warn(str(exc))

    try:
        unit = find_chrony()

        if unit:
            data = unit_info(unit)

            running = (
                data.get("ActiveState") == "active"
            )

            startup = (
                data.get("UnitFileState") == "enabled"
            )

            field(
                "chrony 服务",
                "运行中" if running else "未运行",
                GREEN if running else YELLOW,
            )

            field(
                "chrony 自启",
                "已启用" if startup else "未启用",
                GREEN if startup else GRAY,
            )

        else:
            field(
                "chrony 服务",
                "不可用或未安装",
                GRAY,
            )

    except AppError:
        field("chrony 服务", "无法确认", YELLOW)

    try:
        other = find_other_ntp()

        if other:
            field(
                "系统时间服务",
                other,
                CYAN,
            )

    except AppError:
        pass

    state = ntp_state()

    if state is True:
        field("NTP 同步", "已同步", GREEN)

    elif state is False:
        field("NTP 同步", "暂未完成", YELLOW)

    else:
        field("NTP 同步", "无法确认", YELLOW)

    timer = unit_info(TIMER_NAME)

    running = (
        timer.get("ActiveState") == "active"
    )

    startup = (
        timer.get("UnitFileState") == "enabled"
    )

    field(
        "后台定时器",
        "运行中" if running else "未运行",
        GREEN if running else GRAY,
    )

    field(
        "开机启动",
        "已启用" if startup else "未启用",
        GREEN if startup else GRAY,
    )

    if state is True:
        mode = "NTP 优先"

    elif state is False and running and kind in (
        "managed",
        "legacy",
    ):
        mode = "HTTPS 备用校时"

    elif state is None and running:
        mode = "等待同步状态确认"

    else:
        mode = "未确认自动同步"

    field("当前模式", mode, CYAN)

    if running and kind in ("managed", "legacy"):
        field(
            "检查周期",
            "每 15 分钟",
            GRAY,
        )

        field(
            "HTTPS 间隔",
            "成功后 12 小时",
            GRAY,
        )

        if kind == "managed":
            try:
                record = read_success_record()

                if record:
                    field(
                        "上次 HTTPS 检查",
                        format_time(record["wall"]),
                        GRAY,
                    )

                    remaining = interval_remaining()

                    if remaining > 0:
                        hours = int(remaining // 3600)
                        minutes = int(
                            remaining % 3600 // 60
                        )

                        field(
                            "HTTPS 剩余间隔",
                            f"{hours} 小时 {minutes} 分钟",
                            GRAY,
                        )

            except (AppError, OSError):
                warn("无法读取 HTTPS 校时记录。")

        try:
            task = unit_info(SERVICE_NAME)

            result = task.get("Result", "")

            if result and result != "success":
                field(
                    "上次后台任务",
                    result,
                    YELLOW,
                )

        except AppError:
            pass

    line()


# ================================================================
# 后台执行入口
# ================================================================

def worker():
    try:
        with operation_lock():
            kind, manifest = inspect_installation()

            if kind != "managed" or manifest is None:
                raise AppError(
                    "后台程序缺少有效的配置管理记录。"
                )

            for path in PROGRAM_FILES:
                if not exists(path):
                    raise AppError(
                        f"后台程序缺少受管文件：{path}"
                    )

            automatic_sync()

    except BusyError:
        info(
            "已有其他校时任务正在执行，本轮检查已跳过。"
        )


# ================================================================
# 主菜单
# ================================================================

def main_menu():
    while True:
        show_header()

        out()

        out(f"  {BOLD}请选择操作{RESET}")

        out()

        out(
            f"  {GREEN}{BOLD}[1]{RESET} "
            f"{BOLD}启用永久自动校时{RESET}"
        )

        out(
            f"      {GRAY}"
            f"NTP 优先，HTTPS 备用，开机自动运行"
            f"{RESET}"
        )

        out()

        out(
            f"  {YELLOW}{BOLD}[2]{RESET} "
            f"{BOLD}取消永久自动校时{RESET}"
        )

        out(
            f"      {GRAY}"
            f"停止并删除本工具管理的后台任务"
            f"{RESET}"
        )

        out()

        out(
            f"  {CYAN}{BOLD}[3]{RESET} "
            f"{BOLD}立即校准一次时间{RESET}"
        )

        out(
            f"      {GRAY}"
            f"设置目标时区，仅校准当前系统时间"
            f"{RESET}"
        )

        out()

        out(f"  {GRAY}[0] 退出程序{RESET}")

        out()
        line()

        try:
            choice = input(
                f"\n  {CYAN}请输入选项 [0-3]{RESET}："
            ).strip()

        except EOFError:
            out()
            return 0

        if choice == "0":
            out()
            info("已退出。")
            out()
            return 0

        if choice not in ("1", "2", "3"):
            warn("请输入有效选项：0、1、2 或 3。")
            time.sleep(1)
            continue

        show_header()

        try:
            if choice == "1":
                install()

            elif choice == "2":
                uninstall()

            elif choice == "3":
                one_time_sync(interactive=True)

        except KeyboardInterrupt:
            out()
            warn("当前操作已中断。")

        except (AppError, OSError) as exc:
            out()
            error(str(exc))

        pause()


# ================================================================
# 命令行帮助
# ================================================================

def show_help():
    out(
        f"""
  VPS 永久自动校时工具 v{VERSION}

  使用方法：

    bash fix-time.sh
    bash fix-time.sh Asia/Shanghai
    bash fix-time.sh Asia/Tokyo

  功能参数：

    --install       启用永久自动校时
    --remove        取消永久自动校时
    --remove --yes  非交互取消自动校时
    --once          立即校准一次时间
    --status        查看自动校时状态
    --version       显示版本号
    --help          显示帮助信息

  默认时区：

    Asia/Shanghai（北京时间）

  使用示例：

    bash fix-time.sh --install
    bash fix-time.sh --remove
    bash fix-time.sh --once
    bash fix-time.sh --status
    bash fix-time.sh Asia/Shanghai --install
    bash fix-time.sh Asia/Tokyo --once

  禁用颜色：

    NO_COLOR=1 bash fix-time.sh
"""
    )


# ================================================================
# 程序入口
# ================================================================

def handle_termination(signum, frame):
    raise Cancelled(
        "收到终止信号，当前操作已中止。"
    )


def main():
    global TARGET_ZONE

    if os.geteuid() != 0:
        raise AppError(
            "请使用 root 权限运行此程序。"
        )

    signal.signal(
        signal.SIGTERM,
        handle_termination,
    )

    signal.signal(
        signal.SIGHUP,
        handle_termination,
    )

    args = sys.argv[1:]

    if args == ["--tick"]:
        worker()
        return 0

    if args in (["--help"], ["-h"]):
        show_help()
        return 0

    if args in (["--version"], ["-v"]):
        out(VERSION)
        return 0

    if args and not args[0].startswith("-"):
        TARGET_ZONE = args.pop(0)

        validate_timezone(TARGET_ZONE)

    if not args:
        if not sys.stdin.isatty():
            raise AppError(
                "当前不是交互式终端，请指定命令行参数。"
            )

        return main_menu()

    if args == ["--install"]:
        install()
        return 0

    if args == ["--remove"]:
        uninstall(ask=True)
        return 0

    if args == ["--remove", "--yes"]:
        uninstall(ask=False)
        return 0

    if args == ["--once"]:
        one_time_sync(
            interactive=sys.stdin.isatty()
        )
        return 0

    if args == ["--status"]:
        show_status()
        return 0

    error("无法识别的命令行参数。")

    show_help()

    return 2


if __name__ == "__main__":
    try:
        sys.exit(main())

    except KeyboardInterrupt:
        out()
        warn("操作已中断。")
        sys.exit(130)

    except Cancelled as exc:
        warn(str(exc))
        sys.exit(130)

    except BusyError as exc:
        error(str(exc))
        sys.exit(3)

    except AppError as exc:
        error(str(exc))
        sys.exit(1)

    except OSError as exc:
        error(f"系统操作失败：{exc}")
        sys.exit(1)

    except Exception as exc:
        error(
            f"程序异常：{type(exc).__name__}：{exc}"
        )
        sys.exit(1)
PYTHON

#!/bin/bash
# ================================================================
# VPS 自动校时工具
# Version: 3.0.0
#
# 功能：
#   1. 安装并启用永久自动校时
#   2. 取消本工具管理的自动校时
#   3. 立即校准一次系统时间
#
# 环境：
#   Bash / Python >= 3.8 / systemd（永久模式）
#
# 编码：UTF-8 / LF
# ================================================================

set -u
set -o pipefail

export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
export LC_ALL=C

umask 077

if (( EUID != 0 )); then
    printf '%s\n' "[错误] 请使用 root 权限运行此脚本。" >&2
    printf '%s\n' "       例如：sudo bash fix-time.sh" >&2
    exit 1
fi

if [[ ! -x /usr/bin/python3 ]]; then
    printf '%s\n' "[错误] 未找到 /usr/bin/python3。" >&2
    printf '%s\n' "       请先安装 Python 3.8 或更高版本。" >&2
    exit 1
fi

# 主程序和后台程序共用以下 Python 源码。
# read 遇到 EOF 返回非零属于正常行为。

IFS= read -r -d '' FIX_TIME_SOURCE <<'PYTHON' || :
import os
import sys

if sys.version_info < (3, 8):
    print("[错误] 需要 Python 3.8 或更高版本。", file=sys.stderr)
    sys.exit(1)

import re
import ssl
import json
import time
import stat
import fcntl
import signal
import shutil
import hashlib
import tempfile
import subprocess
import http.client

from pathlib import Path
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from contextlib import contextmanager


# ================================================================
# 基础配置
# ================================================================

VERSION = "3.0.0"

APP_NAME = "VPS 自动校时工具"

OWNER_TAG = "Managed by fix-time.sh / 3.0.0"

HELPER = Path("/usr/local/sbin/fix-time-http-sync")

UNIT_DIR = Path("/etc/systemd/system")

SERVICE_NAME = "fix-time-http.service"
TIMER_NAME = "fix-time-http.timer"

SERVICE = UNIT_DIR / SERVICE_NAME
TIMER = UNIT_DIR / TIMER_NAME

STATE_DIR = Path("/var/lib/fix-time-http")
MANIFEST = STATE_DIR / "managed.json"
LAST_SUCCESS = STATE_DIR / "last-success"

LOCK_FILE = Path("/run/fix-time-v3.lock")

PYTHON = "/usr/bin/python3"

HTTP_INTERVAL = 43200
HTTP_TIMEOUT = 6

MAX_SAMPLE_RTT = 5.0
MAX_SOURCE_DIFFERENCE = 3.0

MAX_AUTO_CHANGE = 300
MIN_CHANGE = 2.0

NTP_WAIT_SECONDS = 30

MAX_FILE_SIZE = 1024 * 1024

HTTP_SOURCES = (
    ("Cloudflare", "www.cloudflare.com"),
    ("Google", "www.google.com"),
    ("Microsoft", "www.microsoft.com"),
    ("Baidu", "www.baidu.com"),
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

MANAGED_PATHS = (
    HELPER,
    SERVICE,
    TIMER,
)

IS_WORKER = (
    len(sys.argv) > 1 and sys.argv[1] == "--tick"
)

os.environ["PATH"] = "/usr/sbin:/usr/bin:/sbin:/bin"
os.environ["LC_ALL"] = "C"

os.umask(0o077)


# ================================================================
# 异常类型
# ================================================================

class AppError(Exception):
    pass


class BusyError(AppError):
    pass


class Cancelled(AppError):
    pass


# ================================================================
# 终端颜色与输出
# ================================================================

USE_COLOR = (
    sys.stdout.isatty()
    and os.environ.get("TERM", "") not in ("", "dumb")
    and "NO_COLOR" not in os.environ
    and not IS_WORKER
)


class Color:
    RESET = "\033[0m" if USE_COLOR else ""
    BOLD = "\033[1m" if USE_COLOR else ""
    DIM = "\033[2m" if USE_COLOR else ""

    CYAN = "\033[96m" if USE_COLOR else ""
    BLUE = "\033[94m" if USE_COLOR else ""
    GREEN = "\033[92m" if USE_COLOR else ""
    YELLOW = "\033[93m" if USE_COLOR else ""
    RED = "\033[91m" if USE_COLOR else ""
    GRAY = "\033[90m" if USE_COLOR else ""


C = Color


def output(text=""):
    print(text, flush=True)


def info(text):
    output(f"  {C.CYAN}[信息]{C.RESET} {text}")


def success(text):
    output(f"  {C.GREEN}[完成]{C.RESET} {text}")


def warn(text):
    output(f"  {C.YELLOW}[提醒]{C.RESET} {text}")


def error(text):
    print(
        f"  {C.RED}[错误]{C.RESET} {text}",
        file=sys.stderr,
        flush=True,
    )


def step(number, total, text):
    output(
        f"\n  {C.BLUE}{C.BOLD}"
        f"[{number}/{total}]"
        f"{C.RESET} {C.BOLD}{text}{C.RESET}"
    )


def line():
    width = shutil.get_terminal_size((64, 24)).columns
    width = max(32, min(62, width - 4))

    output(f"  {C.GRAY}{'─' * width}{C.RESET}")


def title(text):
    output()
    line()
    output(f"  {C.BOLD}{C.CYAN}{text}{C.RESET}")
    line()


def field(label, value, color=""):
    output(f"  {label}：{color}{value}{C.RESET}")


def clear_screen():
    if USE_COLOR:
        print("\033[2J\033[H", end="", flush=True)


def read_input(prompt):
    try:
        return input(prompt).strip()
    except EOFError:
        raise Cancelled("输入已结束，未继续执行操作。")


def confirm(prompt):
    if not sys.stdin.isatty():
        raise AppError(
            "当前不是交互式终端，无法获取操作确认。"
        )

    answer = read_input(
        f"\n  {C.YELLOW}{prompt}{C.RESET} [y/N]："
    )

    return answer.lower() in ("y", "yes")


def pause():
    if sys.stdin.isatty():
        try:
            input(
                f"\n  {C.GRAY}"
                f"按 Enter 键返回主菜单…"
                f"{C.RESET}"
            )
        except EOFError:
            pass


def format_time(epoch=None):
    if epoch is None:
        epoch = time.time()

    return datetime.fromtimestamp(
        epoch
    ).astimezone().strftime("%Y-%m-%d %H:%M:%S %Z")


def format_utc(epoch):
    return datetime.fromtimestamp(
        epoch,
        tz=timezone.utc,
    ).strftime("%Y-%m-%d %H:%M:%S UTC")


def header():
    clear_screen()

    output()
    output(
        f"  {C.BOLD}{C.CYAN}{APP_NAME}"
        f"{C.RESET}  {C.GRAY}v{VERSION}{C.RESET}"
    )

    line()

    field("系统时间", format_time(), C.BOLD)

    zone = get_timezone()

    field("系统时区", zone, C.CYAN)

    line()


# ================================================================
# 外部命令
# ================================================================

def run(args, timeout=30, check=True):
    try:
        result = subprocess.run(
            args,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            stdin=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
            check=False,
            env=os.environ.copy(),
        )

    except FileNotFoundError:
        raise AppError(f"未找到所需命令：{args[0]}")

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
            f"{' '.join(args)} 执行失败：{detail}"
        )

    return result


def command_exists(name):
    return shutil.which(name) is not None


def systemctl(*args, check=True, timeout=45):
    return run(
        ["systemctl", "--no-pager", *args],
        timeout=timeout,
        check=check,
    )


def systemd_available():
    return (
        command_exists("systemctl")
        and Path("/run/systemd/system").is_dir()
    )


def require_systemd():
    if not systemd_available():
        raise AppError(
            "永久自动校时需要正在运行的 systemd。"
        )

    systemctl("show", "-p", "Version", "--value")


def get_timezone():
    if command_exists("timedatectl") and systemd_available():
        try:
            result = run(
                [
                    "timedatectl",
                    "show",
                    "-p",
                    "Timezone",
                    "--value",
                ],
                timeout=5,
                check=False,
            )

            zone = result.stdout.strip()

            if result.returncode == 0 and zone:
                return zone

        except AppError:
            pass

    localtime = Path("/etc/localtime")

    try:
        target = str(localtime.resolve())

        if "/zoneinfo/" in target:
            return target.split("/zoneinfo/", 1)[1]

    except OSError:
        pass

    return time.strftime("%Z") or "未知"


# ================================================================
# 文件、路径和权限检查
# ================================================================

def exists(path):
    return os.path.lexists(str(path))


def verify_directory(path, create=False, mode=0o755):
    if not path.is_absolute():
        raise AppError(f"拒绝使用非绝对路径：{path}")

    current = Path("/")

    for item in path.parts[1:]:
        current = current / item

        if not exists(current):
            if not create:
                raise AppError(f"目录不存在：{current}")

            current.mkdir(mode=mode)

            os.chmod(current, mode)

        st = current.lstat()

        if not stat.S_ISDIR(st.st_mode):
            raise AppError(
                f"路径不是普通目录，或包含符号链接：{current}"
            )

        if st.st_uid != 0:
            raise AppError(
                f"目录不属于 root：{current}"
            )

        if st.st_mode & 0o022:
            raise AppError(
                f"目录允许非 root 用户写入：{current}"
            )


def verify_file(path):
    st = path.lstat()

    if not stat.S_ISREG(st.st_mode):
        raise AppError(
            f"拒绝处理非常规文件或符号链接：{path}"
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
    verify_directory(path.parent)
    verify_file(path)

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


def atomic_write(path, content, mode=0o600):
    verify_directory(path.parent)

    if exists(path):
        verify_file(path)

    if isinstance(content, str):
        content = content.encode("utf-8")

    fd, temporary = tempfile.mkstemp(
        prefix=f".{path.name}.",
        dir=str(path.parent),
    )

    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(content)
            stream.flush()

            os.fchmod(stream.fileno(), mode)
            os.fsync(stream.fileno())

        os.replace(temporary, path)

        sync_directory(path.parent)

    finally:
        if os.path.lexists(temporary):
            os.unlink(temporary)


def safe_remove(path):
    verify_directory(path.parent)

    if exists(path):
        verify_file(path)
        path.unlink()

        sync_directory(path.parent)


def digest(content):
    if isinstance(content, str):
        content = content.encode("utf-8")

    return hashlib.sha256(content).hexdigest()


def json_bytes(data):
    return (
        json.dumps(
            data,
            ensure_ascii=False,
            indent=2,
            sort_keys=True,
        )
        + "\n"
    ).encode("utf-8")


# ================================================================
# 并发控制
# ================================================================

@contextmanager
def operation_lock():
    verify_directory(LOCK_FILE.parent)

    flags = (
        os.O_RDWR
        | os.O_CREAT
        | os.O_NOFOLLOW
        | os.O_CLOEXEC
    )

    fd = os.open(
        str(LOCK_FILE),
        flags,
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
                f"锁文件权限或类型异常：{LOCK_FILE}"
            )

        try:
            fcntl.flock(
                fd,
                fcntl.LOCK_EX | fcntl.LOCK_NB,
            )

        except BlockingIOError:
            raise BusyError(
                "另一个校时任务正在运行，请稍后重试。"
            )

        yield

    finally:
        os.close(fd)


# ================================================================
# systemd 服务状态
# ================================================================

def unit_property(unit, prop):
    result = systemctl(
        "show",
        unit,
        "-p",
        prop,
        "--value",
        check=False,
    )

    if result.returncode != 0:
        return ""

    return result.stdout.strip()


def unit_load_state(unit):
    return unit_property(unit, "LoadState")


def unit_active(unit):
    return unit_property(unit, "ActiveState") == "active"


def unit_enabled_state(unit):
    return unit_property(unit, "UnitFileState")


def unit_enabled(unit):
    return unit_enabled_state(unit) == "enabled"


def unit_exists(unit):
    return unit_load_state(unit) == "loaded"


def snapshot_unit(unit):
    load = unit_load_state(unit)

    if load == "not-found":
        return {
            "exists": False,
            "active": False,
            "enabled": False,
        }

    if load != "loaded":
        raise AppError(
            f"无法安全识别服务状态：{unit}（{load or '未知'}）"
        )

    active = unit_property(unit, "ActiveState")
    enabled = unit_enabled_state(unit)

    if active not in ("active", "inactive", "failed"):
        raise AppError(
            f"服务处于过渡状态：{unit}（{active}）"
        )

    if enabled not in ("enabled", "disabled"):
        raise AppError(
            f"服务启用状态不适合自动修改："
            f"{unit}（{enabled or '未知'}）"
        )

    return {
        "exists": True,
        "active": active == "active",
        "enabled": enabled == "enabled",
    }


def restore_unit(unit, state):
    if not state.get("exists"):
        if unit_exists(unit):
            if unit_active(unit):
                systemctl("stop", unit)

            if unit_enabled(unit):
                systemctl("disable", unit)

        return

    if not unit_exists(unit):
        raise AppError(f"需要恢复的服务不存在：{unit}")

    if state["enabled"] != unit_enabled(unit):
        systemctl(
            "enable" if state["enabled"] else "disable",
            unit,
        )

    if state["active"] != unit_active(unit):
        systemctl(
            "start" if state["active"] else "stop",
            unit,
        )

    if (
        unit_active(unit) != state["active"]
        or unit_enabled(unit) != state["enabled"]
    ):
        raise AppError(f"服务状态未能完整恢复：{unit}")


def get_chrony_unit():
    if not systemd_available():
        return None

    for candidate in CHRONY_UNITS:
        if not unit_exists(candidate):
            continue

        canonical = unit_property(candidate, "Id")

        if canonical in CHRONY_UNITS:
            return canonical

    return None


def other_ntp_active():
    if not systemd_available():
        return None

    for unit in OTHER_NTP_UNITS:
        if unit_active(unit):
            return unit

    return None


# ================================================================
# NTP 同步检测
# ================================================================

def chrony_synced():
    if not command_exists("chronyc"):
        return False

    try:
        result = run(
            ["chronyc", "-n", "tracking"],
            timeout=5,
            check=False,
        )

        if result.returncode != 0:
            return False

        values = {}

        for row in result.stdout.splitlines():
            key, separator, value = row.partition(":")

            if separator:
                values[key.strip()] = value.strip()

        leap = values.get("Leap status", "")
        reference = values.get("Reference ID", "")
        stratum = values.get("Stratum", "")

        if leap not in (
            "Normal",
            "Insert second",
            "Delete second",
        ):
            return False

        if not reference:
            return False

        reference_id = reference.split()[0]

        if reference_id in ("00000000", "0.0.0.0"):
            return False

        if not stratum.isdigit():
            return False

        if not 1 <= int(stratum) <= 15:
            return False

        sources = run(
            ["chronyc", "-n", "sources"],
            timeout=5,
            check=False,
        )

        if sources.returncode != 0:
            return False

        return any(
            re.match(r"^\s*[\^=#]\*", row)
            for row in sources.stdout.splitlines()
        )

    except (AppError, ValueError):
        return False


def kernel_ntp_synced():
    if not (
        command_exists("timedatectl")
        and systemd_available()
    ):
        return False

    try:
        result = run(
            [
                "timedatectl",
                "show",
                "-p",
                "NTPSynchronized",
                "--value",
            ],
            timeout=5,
            check=False,
        )

        return (
            result.returncode == 0
            and result.stdout.strip().lower()
            in ("yes", "true", "1")
        )

    except AppError:
        return False


def ntp_synced():
    return chrony_synced() or kernel_ntp_synced()


def wait_ntp():
    deadline = time.monotonic() + NTP_WAIT_SECONDS

    while True:
        if ntp_synced():
            return True

        remaining = deadline - time.monotonic()

        if remaining <= 0:
            return False

        time.sleep(min(3.0, remaining))


# ================================================================
# HTTPS 时间源
# ================================================================

def request_time(name, host):
    context = ssl.create_default_context()

    connection = http.client.HTTPSConnection(
        host,
        timeout=HTTP_TIMEOUT,
        context=context,
    )

    begin = time.monotonic()

    try:
        connection.request(
            "HEAD",
            "/",
            headers={
                "User-Agent": "fix-time/3.0.0",
                "Accept": "*/*",
                "Cache-Control": "no-cache, no-store",
                "Pragma": "no-cache",
                "Connection": "close",
            },
        )

        response = connection.getresponse()

        finish = time.monotonic()

        duration = finish - begin

        if duration > MAX_SAMPLE_RTT:
            raise ValueError("响应耗时过长")

        if not 200 <= response.status < 400:
            raise ValueError(
                f"HTTP 状态码 {response.status}"
            )

        dates = response.headers.get_all("Date", [])

        if len(dates) != 1:
            raise ValueError("Date 响应头缺失或重复")

        age = response.getheader("Age")

        if age is not None:
            age = age.strip()

            if not age.isdigit() or int(age) > 1:
                raise ValueError("响应可能来自过期缓存")

        value = dates[0].strip()

        if not re.fullmatch(
            r"[A-Za-z]{3}, \d{2} [A-Za-z]{3} "
            r"\d{4} \d{2}:\d{2}:\d{2} GMT",
            value,
        ):
            raise ValueError("Date 时间格式异常")

        parsed = parsedate_to_datetime(value)

        if parsed.tzinfo is None:
            raise ValueError("响应时间缺少时区")

        if not 2020 <= parsed.year <= 2100:
            raise ValueError("时间超出允许范围")

        epoch = parsed.timestamp()

        # Date 精度通常只有一秒。
        # 使用半秒及往返时间的一半作为粗略补偿。
        estimate = epoch + 0.5 + duration / 2

        return {
            "name": name,
            "estimate": estimate,
            "monotonic": finish,
            "rtt": duration,
        }

    finally:
        connection.close()


def sample_at(sample, moment):
    return (
        sample["estimate"]
        + moment
        - sample["monotonic"]
    )


def get_reference(quiet=False):
    samples = []

    for name, host in HTTP_SOURCES:
        try:
            sample = request_time(name, host)

            samples.append(sample)

            if not quiet:
                output(
                    f"    {C.GREEN}✓{C.RESET} "
                    f"{name:<14} "
                    f"{C.GRAY}"
                    f"{sample['rtt']:.2f} 秒"
                    f"{C.RESET}"
                )

        except (
            OSError,
            ValueError,
            OverflowError,
            http.client.HTTPException,
        ) as exc:
            if not quiet:
                output(
                    f"    {C.YELLOW}·{C.RESET} "
                    f"{name:<14} "
                    f"{C.GRAY}{exc}{C.RESET}"
                )

            continue

        if len(samples) < 2:
            continue

        moment = time.monotonic()

        candidates = []

        for index, first in enumerate(samples):
            for second in samples[index + 1:]:
                a = sample_at(first, moment)
                b = sample_at(second, moment)

                difference = abs(a - b)

                if difference <= MAX_SOURCE_DIFFERENCE:
                    candidates.append(
                        (
                            difference,
                            first,
                            second,
                            (a + b) / 2,
                        )
                    )

        if candidates:
            candidates.sort(key=lambda item: item[0])

            difference, first, second, estimate = (
                candidates[0]
            )

            if not quiet:
                output()

                info(
                    f"时间来源："
                    f"{first['name']}、{second['name']}"
                )

                info(
                    f"来源差异：{difference:.2f} 秒"
                )

            return {
                "estimate": estimate,
                "monotonic": moment,
                "sources": (
                    first["name"],
                    second["name"],
                ),
            }

    raise AppError(
        "未获得两个相互吻合的 HTTPS 时间来源；"
        "已保留当前系统时间。"
    )


def reference_now(reference):
    return (
        reference["estimate"]
        + time.monotonic()
        - reference["monotonic"]
    )


def show_difference(reference):
    local_time = time.time()
    target = reference_now(reference)

    difference = target - local_time
    absolute = abs(difference)

    title("时间偏差检测")

    field(
        "系统时间",
        format_time(local_time),
    )

    field(
        "参考时间",
        format_time(target),
    )

    field(
        "协调世界时",
        format_utc(target),
        C.GRAY,
    )

    if absolute < MIN_CHANGE:
        message = f"偏差约 {absolute:.2f} 秒，无需调整"
        color = C.GREEN

    elif difference > 0:
        message = f"系统时间慢了约 {absolute:.2f} 秒"
        color = C.YELLOW

    else:
        message = f"系统时间快了约 {absolute:.2f} 秒"
        color = C.YELLOW

    field("检测结果", message, color)

    line()

    return difference


# ================================================================
# HTTPS 成功记录与间隔控制
# ================================================================

def read_boot_id():
    try:
        return Path(
            "/proc/sys/kernel/random/boot_id"
        ).read_text(
            encoding="ascii"
        ).strip()

    except OSError:
        return ""


def read_last_success():
    if not exists(LAST_SUCCESS):
        return None

    raw = read_file(LAST_SUCCESS)

    try:
        data = json.loads(raw.decode("utf-8"))

        if not isinstance(data, dict):
            return None

        if data.get("owner") != OWNER_TAG:
            return None

        wall = data.get("wall")
        monotonic = data.get("monotonic")
        boot_id = data.get("boot_id")

        if type(wall) not in (int, float):
            return None

        if type(monotonic) not in (int, float):
            return None

        if not isinstance(boot_id, str):
            return None

        if not 0 < wall < 4102444800:
            return None

        if not 0 <= monotonic < 10**12:
            return None

        return data

    except (
        UnicodeError,
        ValueError,
        TypeError,
    ):
        return None


def interval_remaining():
    data = read_last_success()

    if not data:
        return 0

    boot_id = read_boot_id()

    if boot_id and data["boot_id"] == boot_id:
        elapsed = time.monotonic() - data["monotonic"]

    else:
        elapsed = time.time() - data["wall"]

    # 系统时间被向后调整、状态异常时，不永久阻止重试。
    if elapsed < 0:
        return 0

    if elapsed >= HTTP_INTERVAL:
        return 0

    return HTTP_INTERVAL - elapsed


def save_last_success():
    record = {
        "owner": OWNER_TAG,
        "wall": time.time(),
        "monotonic": time.monotonic(),
        "boot_id": read_boot_id(),
    }

    atomic_write(
        LAST_SUCCESS,
        json_bytes(record),
        0o600,
    )


# ================================================================
# 系统时间写入
# ================================================================

def set_clock(reference, automatic=False, confirmed=False):
    # 网络请求期间 NTP 可能已恢复。
    # 实际修改前再次检查，避免覆盖已同步的系统时间。

    if ntp_synced():
        info("检测到 NTP 已完成同步，跳过 HTTPS 校时。")
        return "ntp"

    age = time.monotonic() - reference["monotonic"]

    if age > 30:
        raise AppError(
            "参考时间已过期，请重新获取后再校准。"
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
                f"检测到约 {abs(difference):.0f} 秒的偏差，"
                f"超过后台自动调整上限 "
                f"{MAX_AUTO_CHANGE} 秒。"
                "请通过菜单选项 3 手动确认。"
            )

        if not confirmed:
            raise AppError(
                "大幅修改系统时间需要手动确认。"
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
            "系统拒绝修改时间。"
            "请检查 VPS 或容器是否具有 CAP_SYS_TIME 权限。"
        )

    except OSError as exc:
        raise AppError(f"系统时间写入失败：{exc}")

    after = time.time()

    residual = abs(
        after - reference_now(reference)
    )

    if residual > 3:
        raise AppError(
            "已执行时间写入，但复核偏差仍超过 3 秒。"
            "请检查宿主机时间同步或其他校时服务。"
        )

    success("系统时间已校准。")

    return "adjusted"


def automatic_sync(ignore_interval=False):
    if ntp_synced():
        info("NTP 已同步，无需执行 HTTPS 备用校时。")
        return "ntp"

    if not ignore_interval:
        remaining = interval_remaining()

        if remaining > 0:
            hours = int(remaining // 3600)
            minutes = int((remaining % 3600) // 60)

            info(
                f"距离下一次 HTTPS 检查约 "
                f"{hours} 小时 {minutes} 分钟。"
            )

            return "interval"

    info("NTP 尚未同步，正在核对 HTTPS 参考时间…")

    reference = get_reference(quiet=IS_WORKER)

    result = set_clock(
        reference,
        automatic=True,
    )

    if result in ("accurate", "adjusted"):
        save_last_success()

    return result


# ================================================================
# 单次手动校时
# ================================================================

def one_time_sync(interactive=True):
    with operation_lock():
        title("立即校准一次系统时间")

        info("不会修改时区、后台服务或开机启动配置。")

        if ntp_synced():
            success("系统已报告 NTP 同步，无需额外校时。")

            field(
                "当前时间",
                format_time(),
                C.GREEN,
            )

            return

        output()

        info("正在获取并交叉核对 HTTPS 参考时间…")

        output()

        reference = get_reference()

        difference = show_difference(reference)

        confirmed = False

        if abs(difference) >= MIN_CHANGE:
            if abs(difference) > MAX_AUTO_CHANGE:
                warn(
                    f"当前时间偏差超过 "
                    f"{MAX_AUTO_CHANGE} 秒。"
                )

                warn(
                    "大幅调整系统时间可能影响数据库、"
                    "证书、日志及定时任务。"
                )

                if not interactive:
                    raise AppError(
                        "非交互模式拒绝大幅调整系统时间。"
                    )

                if not confirm("确认继续校准系统时间吗？"):
                    info("操作已取消，系统时间未修改。")
                    return

                confirmed = True

                if (
                    time.monotonic()
                    - reference["monotonic"]
                    > 20
                ):
                    info("正在刷新参考时间…")

                    refreshed = get_reference()

                    old_target = reference_now(reference)
                    new_target = reference_now(refreshed)

                    if abs(new_target - old_target) > 3:
                        raise AppError(
                            "刷新后的参考时间发生明显变化，"
                            "请重新执行校准。"
                        )

                    reference = refreshed

            output()

            info("正在复核并校准系统时间…")

        result = set_clock(
            reference,
            automatic=False,
            confirmed=confirmed,
        )

        output()

        line()

        field(
            "当前时间",
            format_time(),
            C.GREEN,
        )

        field(
            "系统时区",
            get_timezone(),
        )

        field(
            "后台配置",
            "保持原有设置",
            C.GRAY,
        )

        if result == "adjusted":
            field(
                "校准方式",
                "HTTPS 多源参考时间",
                C.CYAN,
            )

        line()


# ================================================================
# 受管文件内容
# ================================================================

def background_source():
    source = globals().get("SOURCE")

    if not isinstance(source, str) or not source:
        raise AppError(
            "主程序源码不可用，请使用完整的 fix-time.sh 安装。"
        )

    return (
        "#!/usr/bin/python3 -I\n"
        f"# {OWNER_TAG}\n"
        "# 自动生成，请通过 fix-time.sh 管理。\n"
        + source
        + "\n"
    )


def service_content():
    return f"""# {OWNER_TAG}
[Unit]
Description=VPS HTTPS fallback time synchronization
Documentation=man:systemd.service(5)
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart={PYTHON} -I {HELPER} --tick

User=root
Group=root
UMask=0077

TimeoutStartSec=120s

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
AmbientCapabilities=CAP_SYS_TIME

StandardOutput=journal
StandardError=journal
SyslogIdentifier=fix-time
"""


def timer_content():
    return f"""# {OWNER_TAG}
[Unit]
Description=VPS automatic time synchronization check

[Timer]
OnBootSec=2min
OnUnitActiveSec=15min
AccuracySec=30s
Unit={SERVICE_NAME}

[Install]
WantedBy=timers.target
"""


def desired_files():
    return {
        HELPER: (
            background_source().encode("utf-8"),
            0o755,
        ),
        SERVICE: (
            service_content().encode("utf-8"),
            0o644,
        ),
        TIMER: (
            timer_content().encode("utf-8"),
            0o644,
        ),
    }


# ================================================================
# 受管状态与文件归属
# ================================================================

def read_manifest():
    if not exists(MANIFEST):
        return None

    raw = read_file(MANIFEST)

    try:
        data = json.loads(raw.decode("utf-8"))

    except (UnicodeError, ValueError):
        raise AppError(
            "安装状态文件无法解析，已停止自动修改。"
        )

    if not isinstance(data, dict):
        raise AppError("安装状态文件格式异常。")

    if data.get("owner") != OWNER_TAG:
        raise AppError(
            "状态文件不属于本修订版，已保留原文件。"
        )

    files = data.get("files")

    if not isinstance(files, dict):
        raise AppError("受管文件清单缺失。")

    expected = {str(path) for path in MANAGED_PATHS}

    if set(files) != expected:
        raise AppError("受管文件清单异常。")

    for value in files.values():
        if (
            not isinstance(value, str)
            or not re.fullmatch(r"[a-f0-9]{64}", value)
        ):
            raise AppError("受管文件摘要格式异常。")

    chrony = data.get("chrony")

    if chrony is not None:
        if not isinstance(chrony, dict):
            raise AppError("chrony 状态记录异常。")

        if chrony.get("unit") not in CHRONY_UNITS:
            raise AppError("chrony 服务名称异常。")

        for key in ("before", "applied"):
            state = chrony.get(key)

            if not isinstance(state, dict):
                raise AppError("chrony 状态记录不完整。")

            for field_name in (
                "exists",
                "enabled",
                "active",
            ):
                if type(state.get(field_name)) is not bool:
                    raise AppError("chrony 状态字段异常。")

    return data


def check_unit_conflicts(manifest):
    for unit in (SERVICE_NAME, TIMER_NAME):
        dropins = unit_property(unit, "DropInPaths")

        if dropins:
            raise AppError(
                f"{unit} 存在额外的 systemd 覆盖配置，"
                "为避免破坏自定义设置，已停止操作。"
            )

        fragment = unit_property(unit, "FragmentPath")

        expected = str(
            SERVICE if unit == SERVICE_NAME else TIMER
        )

        if fragment and fragment != expected:
            raise AppError(
                f"检测到其他来源的同名服务：{fragment}"
            )

        if manifest is None and fragment:
            raise AppError(
                f"检测到未受本修订版管理的服务：{unit}"
            )


def verify_ownership(manifest, allow_missing=False):
    for path in MANAGED_PATHS:
        if not exists(path):
            if manifest and not allow_missing:
                raise AppError(f"受管文件缺失：{path}")

            continue

        content = read_file(path)

        if manifest is None:
            raise AppError(
                f"发现旧版或自定义文件：{path}。"
                "为避免误覆盖，请先备份并确认归属。"
            )

        expected = manifest["files"][str(path)]

        if digest(content) != expected:
            raise AppError(
                f"文件已被修改，拒绝直接覆盖或删除：{path}"
            )

    if manifest is None and exists(LAST_SUCCESS):
        raise AppError(
            f"检测到旧版状态文件：{LAST_SUCCESS}。"
            "请先备份并移走旧版状态文件。"
        )


def verify_state_directory():
    if exists(STATE_DIR):
        verify_directory(STATE_DIR)

        mode = stat.S_IMODE(
            STATE_DIR.lstat().st_mode
        )

        if mode & 0o022:
            raise AppError("状态目录权限过于宽松。")


def verify_worker_installation():
    verify_state_directory()

    manifest = read_manifest()

    if manifest is None:
        raise AppError(
            "缺少本工具的受管状态记录。"
        )

    verify_ownership(manifest)


# ================================================================
# 文件事务与异常回滚
# ================================================================

class Transaction:
    def __init__(self):
        self.files = {}
        self.units = {}
        self.dirs = []
        self.timer_before = None
        self.timer_touched = False
        self.changed_units = False
        self.finished = False

    def remember_file(self, path):
        if path in self.files:
            return

        if exists(path):
            st = verify_file(path)

            self.files[path] = (
                read_file(path),
                stat.S_IMODE(st.st_mode),
            )

        else:
            self.files[path] = None

    def remember_unit(self, unit):
        if unit not in self.units:
            self.units[unit] = snapshot_unit(unit)

    def create_directory(self, path, mode):
        if exists(path):
            verify_directory(path)
            return

        verify_directory(path.parent)

        path.mkdir(mode=mode)

        self.dirs.append(path)

        os.chmod(path, mode)

    def commit(self):
        self.finished = True

    def rollback(self):
        if self.finished:
            return

        warn("操作未完成，正在恢复原有配置…")

        failures = []

        def attempt(label, action):
            try:
                action()
            except Exception as exc:
                failures.append(f"{label}：{exc}")

        if self.timer_touched:
            if unit_exists(TIMER_NAME):
                attempt(
                    "停止定时器",
                    lambda: systemctl(
                        "stop",
                        TIMER_NAME,
                    ),
                )

                if unit_enabled(TIMER_NAME):
                    attempt(
                        "恢复定时器启用状态",
                        lambda: systemctl(
                            "disable",
                            TIMER_NAME,
                        ),
                    )

        for path, previous in reversed(
            list(self.files.items())
        ):
            if previous is None:
                attempt(
                    f"删除新文件 {path}",
                    lambda p=path: safe_remove(p),
                )

            else:
                content, mode = previous

                attempt(
                    f"恢复文件 {path}",
                    lambda p=path, d=content, m=mode:
                    atomic_write(p, d, m),
                )

        if self.changed_units:
            attempt(
                "重新加载 systemd",
                lambda: systemctl("daemon-reload"),
            )

        for unit, previous in reversed(
            list(self.units.items())
        ):
            attempt(
                f"恢复服务 {unit}",
                lambda u=unit, s=previous:
                restore_unit(u, s),
            )

        if self.timer_touched and self.timer_before:
            attempt(
                "恢复原定时器状态",
                lambda: restore_unit(
                    TIMER_NAME,
                    self.timer_before,
                ),
            )

        for path in reversed(self.dirs):
            try:
                if exists(path):
                    path.rmdir()

            except OSError:
                # 非空目录不做递归删除。
                pass

        if failures:
            error("部分配置未能自动恢复：")

            for item in failures:
                error(item)

            warn("请检查以上项目，必要时手动恢复。")

        else:
            success("受管文件及服务状态已恢复。")


@contextmanager
def transaction():
    tx = Transaction()

    try:
        yield tx

    except BaseException:
        tx.rollback()
        raise

    finally:
        if not tx.finished:
            pass


# ================================================================
# chrony 配置
# ================================================================

def configure_chrony(tx, manifest):
    previous_record = (
        manifest.get("chrony")
        if manifest
        else None
    )

    unit = get_chrony_unit()

    if previous_record:
        recorded_unit = previous_record["unit"]

        if unit != recorded_unit:
            raise AppError(
                "原受管 chrony 服务发生变化，"
                "请先检查系统服务配置。"
            )

        current = snapshot_unit(unit)

        if current != previous_record["applied"]:
            warn(
                "chrony 状态已被其他程序或管理员修改，"
                "本次保留当前设置。"
            )

            return previous_record

        info(f"继续使用已配置的 {unit}。")

        return previous_record

    if unit and unit_active(unit) and unit_enabled(unit):
        success(f"{unit} 已运行并启用开机启动。")
        return None

    other = other_ntp_active()

    if other:
        info(f"检测到现有时间同步服务：{other}")
        info("保留现有服务，不启动额外的 chrony。")

        return None

    if not unit:
        warn("未检测到已安装的 chrony 服务。")
        info("将保留现有 NTP 设置，并启用 HTTPS 备用校时。")

        return None

    before = snapshot_unit(unit)

    tx.remember_unit(unit)

    info(f"正在启用 {unit}…")

    if not before["enabled"]:
        systemctl("enable", unit)

    if not before["active"]:
        systemctl("start", unit)

    applied = snapshot_unit(unit)

    if not applied["active"] or not applied["enabled"]:
        raise AppError(
            f"{unit} 未能正常启动或启用。"
        )

    success("chrony 已启动，并设置为开机自动运行。")

    return {
        "unit": unit,
        "before": before,
        "applied": applied,
    }


def restore_managed_chrony(tx, manifest):
    record = manifest.get("chrony")

    if not record:
        info("未接管原有 NTP 服务，无需修改其状态。")
        return

    unit = record["unit"]

    if not unit_exists(unit):
        warn(
            f"{unit} 已不存在，无法恢复其安装前状态。"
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

    success("chrony 已恢复至本工具安装前的状态。")


# ================================================================
# 永久自动校时安装
# ================================================================

def install_permanent():
    with operation_lock():
        title("安装并启用永久自动校时")

        info("优先使用系统 NTP，HTTPS 仅作为备用来源。")
        info("不会修改系统时区或自动卸载其他时间服务。")

        step(1, 5, "检查系统环境与现有配置")

        require_systemd()

        verify_directory(UNIT_DIR)
        verify_directory(Path("/usr/local"))

        verify_state_directory()

        manifest = read_manifest()

        verify_ownership(
            manifest,
            allow_missing=True,
        )

        check_unit_conflicts(manifest)

        if manifest:
            info("检测到本工具已安装，将检查并更新受管配置。")
        else:
            info("未检测到本修订版的安装记录。")

        files = desired_files()

        success("系统环境和文件归属检查完成。")

        with transaction() as tx:
            tx.create_directory(
                HELPER.parent,
                0o755,
            )

            tx.create_directory(
                STATE_DIR,
                0o700,
            )

            tx.remember_file(MANIFEST)

            for path in MANAGED_PATHS:
                tx.remember_file(path)

            if manifest and unit_exists(TIMER_NAME):
                tx.timer_before = snapshot_unit(
                    TIMER_NAME
                )

            else:
                tx.timer_before = {
                    "exists": False,
                    "active": False,
                    "enabled": False,
                }

            step(2, 5, "检查并配置 NTP 服务")

            chrony_record = configure_chrony(
                tx,
                manifest,
            )

            step(3, 5, "生成后台校时程序与定时任务")

            updated = False

            for path, item in files.items():
                content, mode = item

                if exists(path):
                    current = read_file(path)

                    current_mode = stat.S_IMODE(
                        path.lstat().st_mode
                    )

                    if (
                        current == content
                        and current_mode == mode
                    ):
                        continue

                atomic_write(
                    path,
                    content,
                    mode,
                )

                updated = True

            document = {
                "owner": OWNER_TAG,
                "version": VERSION,
                "chrony": chrony_record,
                "files": {
                    str(path): digest(content)
                    for path, (content, _) in files.items()
                },
            }

            encoded = json_bytes(document)

            if (
                not exists(MANIFEST)
                or read_file(MANIFEST) != encoded
            ):
                atomic_write(
                    MANIFEST,
                    encoded,
                    0o600,
                )

            verify_ownership(document)

            success(
                "受管文件已更新。"
                if updated
                else "受管文件完整，无需重复写入。"
            )

            step(4, 5, "启用后台定时检查")

            tx.changed_units = True
            tx.timer_touched = True

            systemctl("daemon-reload")

            if not unit_exists(SERVICE_NAME):
                raise AppError("后台校时服务未正确加载。")

            if not unit_exists(TIMER_NAME):
                raise AppError("后台定时器未正确加载。")

            if not unit_enabled(TIMER_NAME):
                systemctl("enable", TIMER_NAME)

            if updated and unit_active(TIMER_NAME):
                systemctl("restart", TIMER_NAME)

            elif not unit_active(TIMER_NAME):
                systemctl("start", TIMER_NAME)

            if (
                not unit_enabled(TIMER_NAME)
                or not unit_active(TIMER_NAME)
            ):
                raise AppError(
                    "定时器未能正常运行或启用开机启动。"
                )

            tx.commit()

        success("后台定时器已启用。")

        step(5, 5, "检查当前时间同步状态")

        synced = ntp_synced()

        if not synced:
            chrony = get_chrony_unit()

            if (
                (chrony and unit_active(chrony))
                or other_ntp_active()
            ):
                info(
                    f"等待 NTP 首次同步，"
                    f"最多约 {NTP_WAIT_SECONDS} 秒…"
                )

                synced = wait_ntp()

        if synced:
            success("系统已报告 NTP 同步。")

        else:
            warn("NTP 暂未完成同步，将检查 HTTPS 备用时间。")

            try:
                automatic_sync()

            except (AppError, OSError) as exc:
                warn(str(exc))

                warn(
                    "定时任务已安装，但本次未确认时间同步成功。"
                )

                info("后台将在后续检查周期继续尝试。")

        show_status()

        success("永久自动校时配置已完成。")

        output()

        info("后台检查间隔：15 分钟。")
        info("HTTPS 校时成功后，12 小时内不重复请求。")
        info("检测到 NTP 已同步时，不使用 HTTPS 修改时间。")


# ================================================================
# 取消永久自动校时
# ================================================================

def cancel_permanent(interactive=True):
    with operation_lock():
        title("取消永久自动校时")

        require_systemd()

        verify_state_directory()

        manifest = read_manifest()

        if manifest is None:
            leftovers = [
                str(path)
                for path in MANAGED_PATHS
                if exists(path)
            ]

            if leftovers:
                warn("发现旧版或无法识别归属的同名文件：")

                for path in leftovers:
                    output(f"    {path}")

                raise AppError(
                    "为避免误删，未修改上述文件及服务。"
                )

            info("未检测到本工具管理的自动校时配置。")
            return

        verify_ownership(
            manifest,
            allow_missing=True,
        )

        check_unit_conflicts(manifest)

        if exists(LAST_SUCCESS):
            verify_file(LAST_SUCCESS)

            if read_last_success() is None:
                raise AppError(
                    "上次校时记录无法识别，"
                    "请检查后再取消安装。"
                )

        info("将停止并删除本工具创建的后台定时任务。")
        info("本工具接管的 chrony 将尝试恢复安装前状态。")
        info("其他服务、软件包和系统时区保持不变。")

        if interactive:
            if not confirm("确认取消永久自动校时吗？"):
                info("操作已取消，未修改系统配置。")
                return

        with transaction() as tx:
            for path in (
                HELPER,
                SERVICE,
                TIMER,
                MANIFEST,
                LAST_SUCCESS,
            ):
                tx.remember_file(path)

            if unit_exists(TIMER_NAME):
                tx.timer_before = snapshot_unit(
                    TIMER_NAME
                )

            else:
                tx.timer_before = {
                    "exists": False,
                    "active": False,
                    "enabled": False,
                }

            step(1, 3, "停止后台定时任务")

            tx.timer_touched = True
            tx.changed_units = True

            if unit_exists(TIMER_NAME):
                if unit_active(TIMER_NAME):
                    systemctl("stop", TIMER_NAME)

                if unit_enabled(TIMER_NAME):
                    systemctl("disable", TIMER_NAME)

            if unit_exists(SERVICE_NAME):
                state = unit_property(
                    SERVICE_NAME,
                    "ActiveState",
                )

                if state in (
                    "active",
                    "activating",
                    "deactivating",
                ):
                    systemctl("stop", SERVICE_NAME)

            success("后台定时任务已停止。")

            step(2, 3, "恢复原有 NTP 服务设置")

            restore_managed_chrony(
                tx,
                manifest,
            )

            step(3, 3, "清理本工具管理的文件")

            for path in (
                TIMER,
                SERVICE,
                HELPER,
                LAST_SUCCESS,
                MANIFEST,
            ):
                if exists(path):
                    safe_remove(path)

            systemctl("daemon-reload")

            if unit_active(TIMER_NAME):
                raise AppError(
                    "定时器仍处于运行状态。"
                )

            for path in MANAGED_PATHS:
                if exists(path):
                    raise AppError(
                        f"受管文件未能删除：{path}"
                    )

            tx.commit()

        if exists(STATE_DIR):
            try:
                STATE_DIR.rmdir()

            except OSError:
                warn(
                    f"状态目录非空或无法删除，已保留：{STATE_DIR}"
                )

        output()
        line()

        success("本工具管理的自动校时已取消。")

        field(
            "后台定时器",
            "已移除",
            C.GREEN,
        )

        field(
            "HTTPS 程序",
            "已移除",
            C.GREEN,
        )

        field(
            "系统时区",
            "保持不变",
            C.GRAY,
        )

        field(
            "已安装软件包",
            "保持不变",
            C.GRAY,
        )

        line()

        info("原本存在的 NTP 服务可能仍会继续自动校时。")


# ================================================================
# 状态展示
# ================================================================

def show_status():
    title("自动校时状态")

    if not systemd_available():
        field(
            "系统服务",
            "未运行 systemd",
            C.YELLOW,
        )

        field(
            "系统时间",
            format_time(),
        )

        line()

        return

    chrony = get_chrony_unit()

    if chrony:
        active = unit_active(chrony)
        enabled = unit_enabled(chrony)

        field(
            "chrony 服务",
            "运行中" if active else "未运行",
            C.GREEN if active else C.YELLOW,
        )

        field(
            "chrony 自启",
            "已启用" if enabled else "未启用",
            C.GREEN if enabled else C.GRAY,
        )

    else:
        field(
            "chrony 服务",
            "未检测到",
            C.GRAY,
        )

    other = other_ntp_active()

    if other:
        field(
            "其他 NTP 服务",
            other,
            C.CYAN,
        )

    synced = ntp_synced()

    field(
        "NTP 同步",
        "已同步" if synced else "暂未确认",
        C.GREEN if synced else C.YELLOW,
    )

    timer_active = unit_active(TIMER_NAME)
    timer_enabled = unit_enabled(TIMER_NAME)

    managed = False

    try:
        manifest = read_manifest()

        if manifest is not None:
            verify_ownership(manifest)
            managed = True

    except (OSError, AppError) as exc:
        warn(f"配置完整性检查异常：{exc}")

    if timer_active and timer_enabled and managed:
        timer_status = "运行中 / 开机启动"
        timer_color = C.GREEN

    elif timer_active:
        timer_status = "运行中，配置需检查"
        timer_color = C.YELLOW

    elif managed:
        timer_status = "已安装，未运行"
        timer_color = C.YELLOW

    else:
        timer_status = "未安装或不受本工具管理"
        timer_color = C.GRAY

    field(
        "备用定时器",
        timer_status,
        timer_color,
    )

    if synced:
        mode = "NTP 优先"

    elif timer_active and managed:
        mode = "HTTPS 备用检查"

    else:
        mode = "未确认自动校时"

    field(
        "当前模式",
        mode,
        C.CYAN,
    )

    if managed:
        field(
            "检查周期",
            "每 15 分钟",
        )

        field(
            "HTTPS 间隔",
            "成功后 12 小时",
        )

        try:
            last = read_last_success()

            if last:
                field(
                    "上次 HTTPS 检查成功",
                    format_time(last["wall"]),
                    C.GRAY,
                )

            else:
                field(
                    "上次 HTTPS 检查成功",
                    "暂无记录",
                    C.GRAY,
                )

        except (OSError, AppError):
            field(
                "HTTPS 状态记录",
                "读取异常",
                C.YELLOW,
            )

        last_result = unit_property(
            SERVICE_NAME,
            "Result",
        )

        if last_result and last_result != "success":
            field(
                "上次后台任务",
                last_result,
                C.YELLOW,
            )

    field(
        "系统时间",
        format_time(),
        C.BOLD,
    )

    line()


# ================================================================
# 后台定时任务入口
# ================================================================

def worker():
    try:
        with operation_lock():
            verify_worker_installation()

            automatic_sync()

    except BusyError:
        info("已有其他校时任务正在运行，本轮检查已跳过。")


# ================================================================
# 主菜单
# ================================================================

def menu():
    while True:
        header()

        output()

        output(
            f"  {C.BOLD}请选择操作{C.RESET}"
        )

        output()

        output(
            f"  {C.GREEN}{C.BOLD}[1]{C.RESET} "
            f"{C.BOLD}启用永久自动校时{C.RESET}"
        )

        output(
            f"      {C.GRAY}"
            f"NTP 优先，HTTPS 备用，开机自动运行"
            f"{C.RESET}"
        )

        output()

        output(
            f"  {C.YELLOW}{C.BOLD}[2]{C.RESET} "
            f"{C.BOLD}取消永久自动校时{C.RESET}"
        )

        output(
            f"      {C.GRAY}"
            f"移除受管定时任务，恢复原有服务设置"
            f"{C.RESET}"
        )

        output()

        output(
            f"  {C.CYAN}{C.BOLD}[3]{C.RESET} "
            f"{C.BOLD}立即校准一次时间{C.RESET}"
        )

        output(
            f"      {C.GRAY}"
            f"仅调整系统时间，不修改后台配置"
            f"{C.RESET}"
        )

        output()

        output(
            f"  {C.GRAY}[0] 退出程序{C.RESET}"
        )

        output()

        line()

        try:
            choice = read_input(
                f"\n  {C.CYAN}请输入选项 [0-3]"
                f"{C.RESET}："
            )

        except Cancelled:
            output()
            return 0

        if choice == "0":
            output()
            info("已退出，系统配置保持当前状态。")
            output()
            return 0

        if choice not in ("1", "2", "3"):
            warn("请输入有效选项：0、1、2 或 3。")
            time.sleep(1)
            continue

        header()

        try:
            if choice == "1":
                install_permanent()

            elif choice == "2":
                cancel_permanent(interactive=True)

            elif choice == "3":
                one_time_sync(interactive=True)

        except Cancelled as exc:
            info(str(exc))
            return 0

        except KeyboardInterrupt:
            output()
            warn("当前操作已中断。")

        except (AppError, OSError) as exc:
            output()
            error(str(exc))

        pause()


# ================================================================
# 命令行帮助
# ================================================================

def help_text():
    output(
        f"""
  {APP_NAME} v{VERSION}

  用法：
    bash fix-time.sh                 打开交互式菜单
    bash fix-time.sh --install       启用永久自动校时
    bash fix-time.sh --remove        交互确认后取消
    bash fix-time.sh --remove --yes  非交互取消
    bash fix-time.sh --once          立即校准一次
    bash fix-time.sh --status        查看自动校时状态
    bash fix-time.sh --version       显示版本号
    bash fix-time.sh --help          显示帮助

  颜色：
    NO_COLOR=1 bash fix-time.sh      禁用终端颜色

  说明：
    永久模式需要 systemd。
    HTTPS 仅作为 NTP 不可用时的备用时间来源。
    后台不会自动执行超过 300 秒的大幅时间调整。
"""
    )


# ================================================================
# 程序入口
# ================================================================

def handle_termination(signum, frame):
    raise Cancelled("收到终止信号，当前操作已中止。")


def main():
    if os.geteuid() != 0:
        raise AppError("请使用 root 权限运行此程序。")

    signal.signal(
        signal.SIGTERM,
        handle_termination,
    )

    signal.signal(
        signal.SIGHUP,
        handle_termination,
    )

    args = sys.argv[1:]

    if args in (["--help"], ["-h"]):
        help_text()
        return 0

    if args in (["--version"], ["-v"]):
        output(VERSION)
        return 0

    if args == ["--tick"]:
        worker()
        return 0

    if args == ["--status"]:
        show_status()
        return 0

    if args == ["--install"]:
        install_permanent()
        return 0

    if args == ["--remove"]:
        cancel_permanent(interactive=True)
        return 0

    if args == ["--remove", "--yes"]:
        cancel_permanent(interactive=False)
        return 0

    if args == ["--once"]:
        one_time_sync(
            interactive=sys.stdin.isatty()
        )
        return 0

    if args:
        error("无法识别的命令行参数。")
        help_text()
        return 2

    if not sys.stdin.isatty():
        error(
            "当前不是交互式终端，请指定命令行参数。"
        )

        help_text()
        return 2

    return menu()


if __name__ == "__main__":
    try:
        sys.exit(main())

    except KeyboardInterrupt:
        output()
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
            f"程序发生未预期的异常："
            f"{type(exc).__name__}：{exc}"
        )

        sys.exit(1)
PYTHON

if [[ -z "${FIX_TIME_SOURCE}" ]]; then
    printf '%s\n' "[错误] 内嵌程序源码为空或不完整。" >&2
    exit 1
fi

exec /usr/bin/python3 -I -X utf8 -c \
    'import sys; SOURCE=sys.argv.pop(1); exec(compile(SOURCE, "fix-time.sh", "exec"))' \
    "$FIX_TIME_SOURCE" "$@"

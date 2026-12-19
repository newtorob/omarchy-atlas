#!/usr/bin/env python3
"""Linux telemetry & verified process signaling helper for Atlas.

Reads /proc, /sys/class/power_supply, /sys/class/hwmon, hyprctl clients -j,
and ss -tlnpH. Never elevates privileges, never writes to shared temp
directories, binds verification and signaling to one Linux kernel pidfd
handle, and persists only Atlas-owned frozen process specs inside the
owner-only (~/.local/state/omarchy-atlas, 0700) state directory so unload
cleanup only resumes processes Atlas froze and stays coordinated with any
in-flight freeze job.
"""

import collections
import fcntl
import glob
import json
import os
import re
import select
import signal
import stat
import subprocess
import sys
import time

PROTECTED_COMMS = frozenset({
    "systemd", "init", "hyprland", "Hyprland", "quickshell", "omarchy-shell",
    "uwsm", "dbus-daemon", "dbus-broker", "dbus-broker-lau", "pipewire",
    "pipewire-pulse", "wireplumber", "tailscaled", "sshd", "sddm", "sddm-helper",
    "polkitd", "xdg-desktop-por", "xdg-document-po", "xdg-permission-",
    "fcitx5", "at-spi-bus-laun", "kwalletd6", "gnome-keyring-d", "ssh-agent",
    "gpg-agent", "gvfsd", "udisksd", "bluetoothd", "NetworkManager", "iwd",
    "wpa_supplicant", "journald", "systemd-journal", "systemd-logind",
    "systemd-udevd", "systemd-resolve", "login", "agetty",
})

PROTECTED_PREFIXES = (
    "systemd-", "xdg-desktop-", "xdg-document-", "xdg-permission-",
    "dbus-", "pipewire", "wireplumber", "polkit",
)


def is_protected_comm(comm):
    low = comm.lower()
    if comm in PROTECTED_COMMS or low in ("hyprland", "quickshell", "omarchy-shell"):
        return True
    return low.startswith(PROTECTED_PREFIXES)


PORT_PID_RE = re.compile(r'pid=(\d+)')
DRM_MEM_RE = re.compile(r'^drm-(?:resident|memory)-[^:]+:\s*([0-9.]+)\s*(KiB|MiB|GiB|B)?', re.I)
DRM_ENG_RE = re.compile(r'^drm-engine-[^:]+:\s*(\d+)\s*ns', re.I)
DRM_CID_RE = re.compile(r'^drm-client-id:\s*(\S+)', re.I)
SPEC_RE = re.compile(r'^(\d+):(\d+)$')
SESSION_RE = re.compile(r'^[A-Za-z0-9._-]{1,64}$')
STRUCT_RE = re.compile(r'["\{\}\[\]:,]')
STR_END_RE = re.compile(r'["\\]')

MAX_OWNED_STATE_BYTES = 131072
CLOSED_SESSIONS_HEADROOM_BYTES = 4096
MAX_OWNED_WRITE_BYTES = MAX_OWNED_STATE_BYTES - CLOSED_SESSIONS_HEADROOM_BYTES
MAX_CLOSED_SESSIONS = 32

ABORT_REQUESTED = False


class RecoveryLimitError(RuntimeError):
    pass


def _handle_abort_signal(_signum, _frame):
    global ABORT_REQUESTED
    ABORT_REQUESTED = True


def state_dir_path():
    home = os.environ.get("HOME") or os.path.expanduser("~")
    return os.path.join(home, ".local", "state", "omarchy-atlas")


def owned_state_path():
    return os.path.join(state_dir_path(), "owned-frozen.json")


def owned_lock_path():
    return os.path.join(state_dir_path(), "owned-frozen.lock")


def ensure_private_state_dir():
    """Ensure ~/.local/state/omarchy-atlas exists as a real 0700 dir owned by us."""
    sdir = state_dir_path()
    my_uid = os.getuid()
    os.makedirs(sdir, mode=0o700, exist_ok=True)
    st = os.lstat(sdir)
    if not stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode):
        raise RuntimeError("Atlas state directory is not a regular directory")
    if st.st_uid != my_uid:
        raise RuntimeError("Atlas state directory is not owned by current user")
    if (stat.S_IMODE(st.st_mode) & 0o077) != 0:
        os.chmod(sdir, 0o700)
    return sdir


def open_owned_lock():
    """Acquire an exclusive flock inside the verified private state directory."""
    ensure_private_state_dir()
    lpath = owned_lock_path()
    flags = os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC
    fd = os.open(lpath, flags, 0o600)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
            raise RuntimeError("Atlas lock file is not a regular user-owned file")
        if (stat.S_IMODE(st.st_mode) & 0o077) != 0:
            os.fchmod(fd, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        return fd
    except Exception:
        try:
            os.close(fd)
        except OSError:
            pass
        raise


def close_owned_lock(fd):
    if fd < 0:
        return
    try:
        fcntl.flock(fd, fcntl.LOCK_UN)
    except OSError:
        pass
    try:
        os.close(fd)
    except OSError:
        pass


def parse_valid_spec(spec):
    if not isinstance(spec, str):
        return None
    m = SPEC_RE.match(spec.strip())
    if not m:
        return None
    pid = int(m.group(1))
    start = int(m.group(2))
    if pid <= 1:
        return None
    return pid, start


def iter_owned_state_stream(file_obj):
    """Stream top-level 'owned' specs and 'closedSessions' in 64 KiB chunks."""
    brace_depth = 0
    bracket_depth = 0
    pending_key = None
    active_list = None
    last_top_str = None

    in_string = False
    escape = False
    buf = []
    buf_len = 0
    overflow = False

    while True:
        chunk = file_obj.read(65536)
        if not chunk:
            break
        pos = 0
        n = len(chunk)
        while pos < n:
            if in_string:
                if escape:
                    if not overflow:
                        if buf_len < 128:
                            buf.append(chunk[pos])
                            buf_len += 1
                        else:
                            overflow = True
                    escape = False
                    pos += 1
                    continue
                m = STR_END_RE.search(chunk, pos)
                if m is None:
                    if not overflow:
                        seg = chunk[pos:]
                        if buf_len + len(seg) <= 128:
                            buf.append(seg)
                            buf_len += len(seg)
                        else:
                            overflow = True
                    break
                end_i = m.start()
                if end_i > pos and not overflow:
                    seg = chunk[pos:end_i]
                    if buf_len + len(seg) <= 128:
                        buf.append(seg)
                        buf_len += len(seg)
                    else:
                        overflow = True
                ch = m.group(0)
                pos = end_i + 1
                if ch == "\\":
                    escape = True
                else:
                    in_string = False
                    token = "" if overflow else "".join(buf)
                    buf.clear()
                    buf_len = 0
                    overflow = False
                    if brace_depth == 1 and bracket_depth == 0:
                        last_top_str = token
                    elif brace_depth == 1 and bracket_depth == 1 and active_list is not None:
                        if active_list == "owned" and parse_valid_spec(token) is not None:
                            yield ("owned", token.strip())
                        elif active_list == "closedSessions" and SESSION_RE.match(token):
                            yield ("closed", token)
            else:
                m = STRUCT_RE.search(chunk, pos)
                if m is None:
                    break
                ch = m.group(0)
                pos = m.end()
                if ch == '"':
                    in_string = True
                    escape = False
                    buf.clear()
                    buf_len = 0
                    overflow = False
                elif ch == '{':
                    brace_depth += 1
                    if brace_depth == 1:
                        pending_key = None
                        last_top_str = None
                elif ch == '}':
                    if brace_depth > 0:
                        brace_depth -= 1
                    if brace_depth < 1:
                        pending_key = None
                        active_list = None
                        last_top_str = None
                elif ch == ':':
                    if brace_depth == 1 and bracket_depth == 0:
                        pending_key = last_top_str
                        last_top_str = None
                elif ch == ',':
                    if brace_depth == 1 and bracket_depth == 0:
                        pending_key = None
                        last_top_str = None
                elif ch == '[':
                    bracket_depth += 1
                    if brace_depth == 1 and bracket_depth == 1:
                        active_list = pending_key if pending_key in ("owned", "closedSessions") else None
                elif ch == ']':
                    if bracket_depth > 0:
                        bracket_depth -= 1
                    if brace_depth == 1 and bracket_depth == 0:
                        active_list = None
                        pending_key = None


def open_owned_state_fd(strict=False):
    """Open owned-frozen.json without following symlinks and verify user ownership."""
    path = owned_state_path()
    my_uid = os.getuid()
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC
    try:
        fd = os.open(path, flags)
    except FileNotFoundError:
        return -1, 0
    except OSError:
        if strict:
            raise
        return -1, 0

    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != my_uid:
            os.close(fd)
            if strict:
                raise RuntimeError("owned-frozen.json is not a regular user-owned file")
            return -1, 0
        return fd, st.st_size
    except Exception:
        try:
            os.close(fd)
        except OSError:
            pass
        raise


def read_owned_state_safe(strict=False, allow_oversized=False, live_filter=None):
    """Read owned-frozen.json safely without following symlinks.

    Normal files (<= 128 KiB) are parsed with json.loads. Legacy oversized files
    (> 128 KiB) are streamed in 64 KiB chunks when allow_oversized=True so thaw
    and recovery paths can always resume previously frozen processes and compact
    the file back under 128 KiB.
    """
    fd, size = open_owned_state_fd(strict=strict)
    if fd < 0:
        return set(), []

    try:
        if size > MAX_OWNED_STATE_BYTES:
            if not allow_oversized:
                if strict:
                    raise RuntimeError("owned-frozen.json exceeds size bound")
                return set(), []
            owned = set()
            closed_dq = collections.deque(maxlen=MAX_CLOSED_SESSIONS)
            with os.fdopen(fd, "r", encoding="utf-8", errors="replace") as f:
                fd = -1
                for kind, val in iter_owned_state_stream(f):
                    if kind == "owned":
                        if live_filter is None or live_filter(val):
                            owned.add(val)
                    else:
                        closed_dq.append(val)
            return owned, list(closed_dq)

        with os.fdopen(fd, "r", encoding="utf-8", errors="replace") as f:
            fd = -1
            raw = f.read(MAX_OWNED_STATE_BYTES + 1)
            if len(raw.encode("utf-8")) > MAX_OWNED_STATE_BYTES:
                if not allow_oversized:
                    if strict:
                        raise RuntimeError("owned-frozen.json exceeds size bound")
                    return set(), []
                f.seek(0)
                owned = set()
                closed_dq = collections.deque(maxlen=MAX_CLOSED_SESSIONS)
                for kind, val in iter_owned_state_stream(f):
                    if kind == "owned":
                        if live_filter is None or live_filter(val):
                            owned.add(val)
                    else:
                        closed_dq.append(val)
                return owned, list(closed_dq)

        data = json.loads(raw)
        if not isinstance(data, dict):
            return set(), []
        owned = set()
        raw_owned = data.get("owned")
        if isinstance(raw_owned, list):
            for item in raw_owned:
                if isinstance(item, str) and parse_valid_spec(item) is not None:
                    spec = item.strip()
                    if live_filter is None or live_filter(spec):
                        owned.add(spec)
        closed = []
        raw_closed = data.get("closedSessions")
        if isinstance(raw_closed, list):
            for s in raw_closed[-MAX_CLOSED_SESSIONS:]:
                if isinstance(s, str) and SESSION_RE.match(s):
                    closed.append(s)
        return owned, closed
    except (ValueError, json.JSONDecodeError):
        return set(), []
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


def serialize_owned_state(owned_set, closed_sessions):
    return json.dumps(
        {
            "owned": sorted(owned_set),
            "closedSessions": list(closed_sessions[-MAX_CLOSED_SESSIONS:]),
        },
        separators=(",", ":"),
    ).encode("utf-8")


def write_owned_state_atomic(owned_set, closed_sessions, max_bytes=MAX_OWNED_STATE_BYTES):
    """Atomically write owned-frozen.json (0600) inside the verified 0700 state dir."""
    limit = min(int(max_bytes), MAX_OWNED_STATE_BYTES)
    payload = serialize_owned_state(owned_set, closed_sessions)
    if len(payload) > limit:
        raise RecoveryLimitError("Atlas recovery state exceeds maximum size")

    sdir = ensure_private_state_dir()
    target = owned_state_path()
    my_uid = os.getuid()

    # Refuse to replace a non-regular entry (symlink/directory/FIFO) at target.
    try:
        tst = os.lstat(target)
        if not stat.S_ISREG(tst.st_mode) or stat.S_ISLNK(tst.st_mode) or tst.st_uid != my_uid:
            raise RuntimeError("Refusing to overwrite non-regular owned-frozen.json")
    except FileNotFoundError:
        pass

    tmp_path = None
    tmp_fd = -1
    pid = os.getpid()
    for attempt in range(8):
        cand = os.path.join(sdir, f".owned-frozen.{pid}.{time.time_ns()}.{attempt}.tmp")
        try:
            tmp_fd = os.open(
                cand,
                os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW | os.O_CLOEXEC,
                0o600,
            )
            tmp_path = cand
            break
        except FileExistsError:
            continue
    if tmp_fd < 0 or tmp_path is None:
        raise RuntimeError("Could not allocate atomic state file")

    try:
        view = memoryview(payload)
        written = 0
        while written < len(view):
            n = os.write(tmp_fd, view[written:])
            if n <= 0:
                raise OSError("short write")
            written += n
        os.close(tmp_fd)
        tmp_fd = -1
        os.replace(tmp_path, target)
        tmp_path = None
    finally:
        if tmp_fd >= 0:
            try:
                os.close(tmp_fd)
            except OSError:
                pass
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def read_text(path, limit=65536):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read(limit)
    except OSError:
        return ""


def read_meminfo():
    txt = read_text("/proc/meminfo", 8192)
    vals = {}
    for line in txt.splitlines():
        parts = line.split()
        if len(parts) >= 2:
            key = parts[0].rstrip(":")
            try:
                vals[key] = int(parts[1])
            except ValueError:
                pass
    total_kb = vals.get("MemTotal", 0)
    avail_kb = vals.get("MemAvailable", vals.get("MemFree", 0))
    used_kb = max(0, total_kb - avail_kb)
    return {
        "totalMb": round(total_kb / 1024.0, 1),
        "usedMb": round(used_kb / 1024.0, 1),
        "availMb": round(avail_kb / 1024.0, 1),
    }


def read_cpu_total_ticks():
    txt = read_text("/proc/stat", 512)
    first = txt.splitlines()[0] if txt else ""
    parts = first.split()
    if len(parts) >= 5 and parts[0] == "cpu":
        try:
            nums = [int(x) for x in parts[1:]]
            idle = nums[3] + (nums[4] if len(nums) > 4 else 0)
            return sum(nums), idle
        except ValueError:
            pass
    return 0, 0


def read_battery():
    for bat in sorted(glob.glob("/sys/class/power_supply/BAT*")):
        status = read_text(os.path.join(bat, "status"), 64).strip()
        cap_s = read_text(os.path.join(bat, "capacity"), 32).strip()
        p_now = read_text(os.path.join(bat, "power_now"), 64).strip()
        watts = None
        if p_now.isdigit():
            w = int(p_now) / 1_000_000.0
            if w > 0.05:
                watts = round(w, 1)
        else:
            c_now = read_text(os.path.join(bat, "current_now"), 64).strip()
            v_now = read_text(os.path.join(bat, "voltage_now"), 64).strip()
            if c_now.isdigit() and v_now.isdigit():
                w = (int(c_now) * int(v_now)) / 1_000_000_000_000.0
                if w > 0.05:
                    watts = round(w, 1)
        return {
            "present": True,
            "status": status,
            "capacity": int(cap_s) if cap_s.isdigit() else -1,
            "watts": watts,
        }
    return {"present": False, "status": "AC", "capacity": -1, "watts": None}


def read_cpu_temp():
    preferred = ("coretemp", "k10temp", "zenpower", "cpu_thermal", "acpitz")
    found = {}
    for hw in sorted(glob.glob("/sys/class/hwmon/hwmon*")):
        name = read_text(os.path.join(hw, "name"), 64).strip()
        if name not in preferred:
            continue
        vals = []
        for tf in sorted(glob.glob(os.path.join(hw, "temp*_input"))):
            raw = read_text(tf, 32).strip()
            try:
                c = int(raw) / 1000.0
                if 5.0 <= c <= 125.0:
                    vals.append(c)
            except ValueError:
                pass
        if vals:
            found[name] = round(max(vals), 1)
    for pref in preferred:
        if pref in found:
            return found[pref]
    return None


def read_hypr_clients():
    try:
        out = subprocess.check_output(
            ["hyprctl", "clients", "-j"],
            stderr=subprocess.DEVNULL,
            timeout=1.2,
            text=True,
        )
        data = json.loads(out)
        if isinstance(data, list):
            return data
    except Exception:
        pass
    return []


def read_listening_ports():
    ports_by_pid = {}
    try:
        out = subprocess.check_output(
            ["ss", "-tlnpH"],
            stderr=subprocess.DEVNULL,
            timeout=1.2,
            text=True,
        )
        for line in out.splitlines():
            parts = line.split()
            if len(parts) < 5:
                continue
            local = parts[3]
            port = local.rsplit(":", 1)[-1]
            if not port.isdigit():
                continue
            pnum = int(port)
            for m in PORT_PID_RE.finditer(line):
                pid = int(m.group(1))
                s = ports_by_pid.setdefault(pid, set())
                s.add(pnum)
    except Exception:
        pass
    return ports_by_pid


def parse_proc_stat(pid):
    raw = read_text(f"/proc/{pid}/stat", 2048)
    if not raw:
        return None
    rparen = raw.rfind(")")
    lparen = raw.find("(")
    if lparen == -1 or rparen == -1 or rparen <= lparen:
        return None
    comm = raw[lparen + 1:rparen]
    rest = raw[rparen + 2:].split()
    if len(rest) < 22:
        return None
    try:
        state = rest[0]
        ppid = int(rest[1])
        utime = int(rest[11])
        stime = int(rest[12])
        starttime = int(rest[19])
        rss_pages = int(rest[21])
        return {
            "pid": pid,
            "comm": comm,
            "state": state,
            "ppid": ppid,
            "ticks": utime + stime,
            "starttime": starttime,
            "rss_kb": rss_pages * (os.sysconf("SC_PAGE_SIZE") // 1024),
        }
    except (ValueError, IndexError):
        return None


def read_proc_uid(pid):
    txt = read_text(f"/proc/{pid}/status", 2048)
    for line in txt.splitlines():
        if line.startswith("Uid:"):
            parts = line.split()
            if len(parts) >= 2:
                try:
                    return int(parts[1])
                except ValueError:
                    return -1
    return -1


def read_proc_pss_kb(pid, fallback_rss_kb):
    txt = read_text(f"/proc/{pid}/smaps_rollup", 1024)
    if txt:
        for line in txt.splitlines():
            if line.startswith("Pss:"):
                parts = line.split()
                if len(parts) >= 2:
                    try:
                        return int(parts[1])
                    except ValueError:
                        pass
    return fallback_rss_kb


def read_proc_io_bytes(pid):
    txt = read_text(f"/proc/{pid}/io", 1024)
    if not txt:
        return 0
    total = 0
    for line in txt.splitlines():
        if line.startswith(("read_bytes:", "write_bytes:")):
            parts = line.split()
            if len(parts) >= 2:
                try:
                    total += int(parts[1])
                except ValueError:
                    pass
    return total


def read_proc_gpu(pid):
    fdinfo_dir = f"/proc/{pid}/fdinfo"
    try:
        entries = os.listdir(fdinfo_dir)
    except OSError:
        return 0.0, 0

    seen_clients = set()
    mem_kb = 0.0
    eng_ns = 0
    # Bound scan so processes with thousands of sockets remain fast.
    for name in entries[:160]:
        txt = read_text(os.path.join(fdinfo_dir, name), 2048)
        if "drm-" not in txt:
            continue
        cid = None
        fd_mem = 0.0
        fd_eng = 0
        for line in txt.splitlines():
            m_cid = DRM_CID_RE.match(line)
            if m_cid:
                cid = m_cid.group(1)
                continue
            m_mem = DRM_MEM_RE.match(line)
            if m_mem:
                val = float(m_mem.group(1))
                unit = (m_mem.group(2) or "B").lower()
                if unit == "gib":
                    fd_mem += val * 1024.0 * 1024.0
                elif unit == "mib":
                    fd_mem += val * 1024.0
                elif unit == "kib":
                    fd_mem += val
                else:
                    fd_mem += val / 1024.0
                continue
            m_eng = DRM_ENG_RE.match(line)
            if m_eng:
                fd_eng += int(m_eng.group(1))
        if cid is not None:
            if cid in seen_clients:
                continue
            seen_clients.add(cid)
        mem_kb += fd_mem
        eng_ns += fd_eng
    return mem_kb, eng_ns


def read_proc_cmdline_name(pid, comm):
    raw = read_text(f"/proc/{pid}/cmdline", 512)
    if not raw:
        return comm
    parts = [p for p in raw.split("\x00") if p]
    if not parts:
        return comm
    base = os.path.basename(parts[0])
    # For python/node/bash/electron helpers, surface the actual script/app name.
    if base in ("python", "python3", "node", "bun", "ruby", "bash", "sh") and len(parts) >= 2:
        for arg in parts[1:4]:
            if not arg.startswith("-"):
                script = os.path.basename(arg)
                if script and len(script) <= 28:
                    return f"{base}:{script}"
                break
    return comm


def sample_command():
    my_uid = os.getuid()
    my_pid = os.getpid()
    now_ms = int(time.time() * 1000)

    meminfo = read_meminfo()
    cpu_total, cpu_idle = read_cpu_total_ticks()
    battery = read_battery()
    cpu_temp = read_cpu_temp()
    clients = read_hypr_clients()
    ports_by_pid = read_listening_ports()

    # Map Hyprland windows by root PID
    win_by_pid = {}
    for c in clients:
        if not c or not c.get("mapped"):
            continue
        wpid = int(c.get("pid") or 0)
        if wpid <= 0:
            continue
        ws = c.get("workspace") or {}
        info = {
            "address": str(c.get("address") or ""),
            "appClass": str(c.get("class") or c.get("initialClass") or "window")[:64],
            "title": str(c.get("title") or "")[:96],
            "wsId": int(ws.get("id") or 0),
            "wsName": str(ws.get("name") or "")[:16],
            "focusHistoryID": int(c.get("focusHistoryID") if c.get("focusHistoryID") is not None else 999),
        }
        prev = win_by_pid.get(wpid)
        if prev is None or info["focusHistoryID"] < prev["focusHistoryID"]:
            win_by_pid[wpid] = info

    # Collect all visible processes
    procs = {}
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        pid = int(entry)
        if pid == my_pid:
            continue
        st = parse_proc_stat(pid)
        if not st:
            continue
        st["uid"] = read_proc_uid(pid)
        procs[pid] = st

    def is_live_own_in_procs(spec):
        parsed = parse_valid_spec(spec)
        if not parsed:
            return False
        opid, ostart = parsed
        ost = procs.get(opid)
        return bool(ost and ost["starttime"] == ostart and ost["uid"] == my_uid)

    owned_frozen_set, _ = read_owned_state_safe(
        strict=False,
        allow_oversized=True,
        live_filter=is_live_own_in_procs,
    )

    # Walk ppid chain to associate child processes with their Hyprland window
    def find_window_ancestor(pid):
        cur = pid
        seen = set()
        while cur > 1 and cur not in seen:
            seen.add(cur)
            if cur in win_by_pid:
                return win_by_pid[cur]
            p = procs.get(cur)
            if not p:
                break
            cur = p["ppid"]
        return None

    # Group processes into logical app blocks
    groups = {}
    for pid, st in procs.items():
        # Skip kernel threads (rss == 0 and ppid in (0, 2))
        if st["rss_kb"] == 0 and st["ppid"] in (0, 2):
            continue

        win = find_window_ancestor(pid)
        comm = st["comm"]
        is_user = (st["uid"] == my_uid)
        is_protected = (not is_user) or is_protected_comm(comm)

        if win:
            # Group by Hyprland appClass + workspace (so terminals on WS2 vs WS3 stay distinct!)
            gkey = f"win:{win['appClass'].lower()}:ws{win['wsId']}"
            display_name = win["appClass"]
            # If this is a terminal running a notable foreground child, reflect it in subtitle
            subtitle = win["title"] or display_name
            ws_label = f"WS {win['wsName']}" if win["wsName"] else (f"WS {win['wsId']}" if win["wsId"] > 0 else "")
            ws_id = win["wsId"]
            win_addr = win["address"]
        else:
            # Normalize helper names like "WebExtensions", "Isolated Web Co", "chromium --type=..."
            norm = comm
            if norm.startswith("kworker"):
                continue
            gkey = f"proc:{norm.lower()}"
            display_name = norm
            subtitle = read_proc_cmdline_name(pid, comm)
            ws_label = "BG"
            ws_id = 0
            win_addr = ""

        # Read accurate per-process memory/GPU/IO only for own processes (fast & permission-safe)
        if is_user:
            pss_kb = read_proc_pss_kb(pid, st["rss_kb"])
            io_bytes = read_proc_io_bytes(pid)
            gpu_kb, gpu_ns = read_proc_gpu(pid)
        else:
            pss_kb = st["rss_kb"]
            io_bytes = 0
            gpu_kb, gpu_ns = 0.0, 0

        grp = groups.get(gkey)
        if grp is None:
            grp = {
                "key": gkey,
                "name": display_name[:40],
                "title": subtitle[:96],
                "wsLabel": ws_label,
                "wsId": ws_id,
                "windowAddress": win_addr,
                "protected": is_protected,
                "ramKb": 0,
                "ticks": 0,
                "gpuKb": 0.0,
                "gpuNs": 0,
                "ioBytes": 0,
                "pidCount": 0,
                "stoppedCount": 0,
                "ports": set(),
                "targets": [],            # list of "pid:starttime" safe to signal
                "frozenTargets": [],      # subset currently in kernel state 'T'
                "ownedFrozenTargets": [], # subset frozen by Atlas
                "topProcs": [],           # (ramKb, pid, comm, state)
            }
            groups[gkey] = grp

        grp["ramKb"] += pss_kb
        grp["ticks"] += st["ticks"]
        grp["gpuKb"] += gpu_kb
        grp["gpuNs"] += gpu_ns
        grp["ioBytes"] += io_bytes
        grp["pidCount"] += 1
        if st["state"] == "T":
            grp["stoppedCount"] += 1
        if is_protected:
            grp["protected"] = True
        else:
            spec = f"{pid}:{st['starttime']}"
            grp["targets"].append(spec)
            if st["state"] == "T":
                grp["frozenTargets"].append(spec)
                if spec in owned_frozen_set:
                    grp["ownedFrozenTargets"].append(spec)
        if pid in ports_by_pid:
            grp["ports"].update(ports_by_pid[pid])
        grp["topProcs"].append((pss_kb, pid, comm[:24], st["state"]))

    # Serialize top groups (keep every windowed app, every frozen/partial-frozen group, plus top background hogs)
    items = []
    for grp in groups.values():
        if grp["wsId"] == 0 and grp["stoppedCount"] == 0 and grp["ramKb"] < 4096 and grp["gpuKb"] < 1024 and len(grp["ports"]) == 0:
            continue
        grp["topProcs"].sort(reverse=True)
        top4 = [
            {"pid": p, "comm": c, "ramMb": round(rk / 1024.0, 1), "stopped": st == "T"}
            for rk, p, c, st in grp["topProcs"][:4]
        ]
        # Treat any group with stopped user processes as frozen in the tile view,
        # while tracking Atlas-owned freezes separately for Thaw All / unload cleanup.
        frozen = (len(grp["frozenTargets"]) > 0)
        owned_frozen = (len(grp["ownedFrozenTargets"]) > 0)
        items.append({
            "key": grp["key"],
            "name": grp["name"],
            "title": grp["title"],
            "wsLabel": grp["wsLabel"],
            "wsId": grp["wsId"],
            "windowAddress": grp["windowAddress"],
            "protected": grp["protected"],
            "frozen": frozen,
            "ownedFrozen": owned_frozen,
            "stoppedCount": grp["stoppedCount"],
            "ramMb": round(grp["ramKb"] / 1024.0, 1),
            "ticks": grp["ticks"],
            "gpuMb": round(grp["gpuKb"] / 1024.0, 1),
            "gpuNs": grp["gpuNs"],
            "ioBytes": grp["ioBytes"],
            "pidCount": grp["pidCount"],
            "ports": sorted(grp["ports"])[:8],
            "targets": grp["targets"],
            "frozenTargets": grp["frozenTargets"],
            "ownedFrozenTargets": grp["ownedFrozenTargets"],
            "topProcs": top4,
        })

    # Keep up to 24 most significant blocks so the treemap stays crisp and legible
    items.sort(key=lambda x: (1 if x["ownedFrozen"] else 0, 1 if x["frozen"] else 0, x["ramMb"] + x["gpuMb"]), reverse=True)
    items = items[:24]

    # Live Atlas-owned specs (survives even if a frozen group is outside top 24)
    live_owned = []
    for spec in sorted(owned_frozen_set):
        parsed = parse_valid_spec(spec)
        if not parsed:
            continue
        opid, ostart = parsed
        ost = procs.get(opid)
        if ost and ost["starttime"] == ostart and ost["uid"] == my_uid:
            live_owned.append(spec)

    payload = {
        "tsMs": now_ms,
        "cpuCount": os.cpu_count() or 1,
        "cpuTotalTicks": cpu_total,
        "cpuIdleTicks": cpu_idle,
        "clkTck": os.sysconf("SC_CLK_TCK"),
        "mem": meminfo,
        "battery": battery,
        "cpuTempC": cpu_temp,
        "ownedFrozen": live_owned,
        "groups": items,
    }
    sys.stdout.write(json.dumps(payload, separators=(",", ":")))


def read_pidfd_pid(pidfd):
    """Return the live numeric PID bound to pidfd, or -1 if exited/invalid."""
    txt = read_text(f"/proc/self/fdinfo/{pidfd}", 1024)
    for line in txt.splitlines():
        if line.startswith("Pid:"):
            parts = line.split()
            if len(parts) >= 2:
                try:
                    return int(parts[1])
                except ValueError:
                    return -1
    return -1


def signal_via_pidfd(spec, action, sig, my_uid, my_pid, my_ppid, owned_set=None, before_stop_cb=None):
    """Bind verification and signaling to one kernel pidfd handle (zero PID-reuse TOCTOU)."""
    parsed = parse_valid_spec(spec)
    if parsed is None:
        return "failed"
    pid, expected_start = parsed
    if pid in (my_pid, my_ppid):
        return "failed"

    pidfd = -1
    try:
        try:
            pidfd = os.pidfd_open(pid, 0)
        except (ProcessLookupError, FileNotFoundError):
            # ESRCH: PID does not exist. ENOENT (Linux 6.9+): PID was reused by
            # a non-leader thread (TID), so the original process is gone.
            return "gone"
        except OSError:
            return "failed"

        # Confirm pidfd still refers to live pid before inspecting /proc/<pid>
        if read_pidfd_pid(pidfd) != pid:
            return "gone"

        uid = read_proc_uid(pid)
        st = parse_proc_stat(pid)

        # Re-check pidfd AFTER reading /proc/<pid> to prove the inspected
        # metadata belonged to the exact process instance pinned by pidfd.
        if read_pidfd_pid(pidfd) != pid:
            return "gone"

        if not st:
            return "gone"
        if st["starttime"] != expected_start:
            # Original process instance already exited and PID was reused.
            return "gone"
        if uid != my_uid or is_protected_comm(st["comm"]):
            return "failed"

        if action == "stop":
            # Never claim ownership of a process already stopped externally
            # (e.g. Ctrl+Z job control 'T' or debugger trace 't').
            if st["state"] in ("T", "t"):
                if owned_set is not None and spec in owned_set:
                    return "confirmed"
                return "skipped"
            if ABORT_REQUESTED:
                return "aborted"
            # Persist ownership BEFORE signaling SIGSTOP so even an abrupt
            # SIGKILL mid-loop leaves every signaled process recoverable.
            # Enforce the recovery size limit before committing or signaling.
            if before_stop_cb is not None:
                try:
                    before_stop_cb(spec)
                except RecoveryLimitError:
                    return "limit"

        try:
            signal.pidfd_send_signal(pidfd, sig)
            # If terminating a stopped process, wake the exact same handle so
            # it can actually receive SIGTERM and exit cleanly.
            if action == "term" and st["state"] == "T":
                try:
                    signal.pidfd_send_signal(pidfd, signal.SIGCONT)
                except ProcessLookupError:
                    pass
            return "confirmed"
        except ProcessLookupError:
            return "gone"
        except OSError:
            return "failed"
    finally:
        if pidfd >= 0:
            try:
                os.close(pidfd)
            except OSError:
                pass


def wait_for_active_stop(wait_pid, expected_session, my_uid):
    """Verify an in-flight Atlas stop helper via pidfd, ask it to abort, and wait for exit."""
    if wait_pid <= 1 or wait_pid == os.getpid() or not expected_session:
        return
    pidfd = -1
    try:
        try:
            pidfd = os.pidfd_open(wait_pid, 0)
        except OSError:
            return

        if read_pidfd_pid(pidfd) != wait_pid:
            return
        if read_proc_uid(wait_pid) != my_uid:
            return
        raw_cmd = read_text(f"/proc/{wait_pid}/cmdline", 4096)
        if read_pidfd_pid(pidfd) != wait_pid:
            return

        argv = [part for part in raw_cmd.split("\x00") if part]
        self_real = os.path.realpath(__file__)
        has_probe = False
        for arg in argv[:4]:
            if os.path.basename(arg) == "probe.py":
                try:
                    if os.path.realpath(arg) == self_real:
                        has_probe = True
                        break
                except OSError:
                    pass
        has_stop = ("signal" in argv and "stop" in argv)
        has_session = False
        for idx, arg in enumerate(argv):
            if arg == "--session" and idx + 1 < len(argv) and argv[idx + 1] == expected_session:
                has_session = True
                break
        if not (has_probe and has_stop and has_session):
            return

        try:
            signal.pidfd_send_signal(pidfd, signal.SIGTERM)
        except ProcessLookupError:
            return
        except OSError:
            pass

        poller = select.poll()
        poller.register(pidfd, select.POLLIN)
        deadline = time.monotonic() + 3.0
        while True:
            rem_ms = int((deadline - time.monotonic()) * 1000)
            if rem_ms <= 0:
                break
            events = poller.poll(rem_ms)
            if events:
                break
    finally:
        if pidfd >= 0:
            try:
                os.close(pidfd)
            except OSError:
                pass


def owned_command():
    """Return live Atlas-owned frozen specs and prune any already-exited PIDs."""
    my_uid = os.getuid()
    lock_fd = -1
    try:
        lock_fd = open_owned_lock()
        dropped_any = False

        def is_live_own(spec):
            nonlocal dropped_any
            parsed = parse_valid_spec(spec)
            if not parsed:
                dropped_any = True
                return False
            pid, expected_start = parsed
            st = parse_proc_stat(pid)
            if st and st["starttime"] == expected_start and read_proc_uid(pid) == my_uid:
                return True
            dropped_any = True
            return False

        fd_check, file_size = open_owned_state_fd(strict=True)
        if fd_check >= 0:
            os.close(fd_check)
        was_oversized = (file_size > MAX_OWNED_STATE_BYTES)

        live, closed = read_owned_state_safe(
            strict=True,
            allow_oversized=True,
            live_filter=is_live_own,
        )
        if dropped_any or was_oversized:
            try:
                write_owned_state_atomic(live, closed)
            except RecoveryLimitError:
                # If the live set itself exceeds 128 KiB from a legacy file,
                # preserve the file intact so thaw-owned can still stream and
                # resume every recorded process.
                pass
        sys.stdout.write(json.dumps({"ok": True, "owned": sorted(live)}, separators=(",", ":")))
    except Exception:
        sys.stdout.write(json.dumps({"ok": False, "owned": []}, separators=(",", ":")))
    finally:
        close_owned_lock(lock_fd)


def signal_command(action, specs, session_id=None):
    sig_map = {
        "stop": signal.SIGSTOP,
        "cont": signal.SIGCONT,
        "term": signal.SIGTERM,
    }
    sig = sig_map.get(action)
    if sig is None:
        sys.stdout.write(json.dumps({"ok": False, "error": "invalid action", "confirmed": [], "gone": [], "failed": [], "skipped": [], "owned": []}))
        return

    if session_id is not None and not SESSION_RE.match(session_id):
        session_id = None

    if action == "stop":
        signal.signal(signal.SIGTERM, _handle_abort_signal)

    my_uid = os.getuid()
    my_pid = os.getpid()
    my_ppid = os.getppid()

    confirmed = []
    gone = []
    failed = []
    skipped = []
    seen = set()

    lock_fd = -1
    owned = set()
    try:
        lock_fd = open_owned_lock()
        owned, closed = read_owned_state_safe(strict=True, allow_oversized=True)

        if action == "stop" and (ABORT_REQUESTED or (session_id and session_id in closed)):
            sys.stdout.write(json.dumps({
                "ok": False,
                "aborted": True,
                "action": action,
                "confirmed": [],
                "gone": [],
                "failed": [],
                "skipped": [],
                "owned": sorted(owned),
            }, separators=(",", ":")))
            return

        dirty = False
        limit_reached = False

        def persist_before_stop(target_spec):
            nonlocal dirty
            if target_spec not in owned:
                candidate = owned | {target_spec}
                write_owned_state_atomic(candidate, closed, max_bytes=MAX_OWNED_WRITE_BYTES)
                owned.add(target_spec)
                dirty = False

        try:
            for raw_spec in specs:
                if action == "stop" and ABORT_REQUESTED:
                    break
                spec = raw_spec.strip()
                if not spec or spec in seen:
                    continue
                seen.add(spec)

                was_owned = (spec in owned)
                outcome = signal_via_pidfd(
                    spec,
                    action,
                    sig,
                    my_uid,
                    my_pid,
                    my_ppid,
                    owned_set=owned,
                    before_stop_cb=persist_before_stop if action == "stop" else None,
                )
                if outcome == "aborted":
                    break
                elif outcome == "limit":
                    limit_reached = True
                    failed.append(spec)
                elif outcome == "confirmed":
                    confirmed.append(spec)
                    if action in ("cont", "term") and spec in owned:
                        owned.discard(spec)
                        dirty = True
                elif outcome == "gone":
                    gone.append(spec)
                    if action == "stop" and not was_owned and spec in owned:
                        owned.discard(spec)
                        dirty = True
                    elif action in ("cont", "term") and spec in owned:
                        owned.discard(spec)
                        dirty = True
                elif outcome == "skipped":
                    skipped.append(spec)
                else:
                    failed.append(spec)
                    if action == "stop" and not was_owned and spec in owned:
                        owned.discard(spec)
                        dirty = True
                    # On failed cont/term, never drop an existing owned entry and
                    # never add an externally-stopped process into owned.
        finally:
            if dirty:
                try:
                    write_owned_state_atomic(owned, closed)
                except RecoveryLimitError:
                    # Legacy oversized file still above 128 KiB after partial
                    # cont/term: preserve existing file so remaining targets
                    # stay recoverable via thaw-owned.
                    pass

        sys.stdout.write(json.dumps({
            "ok": True,
            "aborted": bool(action == "stop" and ABORT_REQUESTED),
            "limitReached": limit_reached,
            "action": action,
            "confirmed": confirmed,
            "gone": gone,
            "failed": failed,
            "skipped": skipped,
            "owned": sorted(owned),
        }, separators=(",", ":")))
    except Exception:
        sys.stdout.write(json.dumps({
            "ok": False,
            "action": action,
            "confirmed": confirmed,
            "gone": gone,
            "failed": failed,
            "skipped": skipped,
            "owned": sorted(owned),
        }, separators=(",", ":")))
    finally:
        close_owned_lock(lock_fd)


def thaw_owned_command(session_id=None, wait_pid=0):
    """Resume ONLY Atlas-owned freezes, coordinated with any in-flight stop job."""
    my_uid = os.getuid()
    my_pid = os.getpid()
    my_ppid = os.getppid()

    if session_id is not None and not SESSION_RE.match(session_id):
        session_id = None

    if wait_pid > 1 and session_id:
        wait_for_active_stop(wait_pid, session_id, my_uid)

    confirmed = []
    gone = []
    failed = []

    lock_fd = -1
    owned = set()
    try:
        lock_fd = open_owned_lock()
        fd, file_size = open_owned_state_fd(strict=True)

        if fd >= 0 and file_size > MAX_OWNED_STATE_BYTES:
            # Legacy oversized recovery path: stream owned specs in 64 KiB
            # chunks so every previously frozen process is resumed without
            # failing the 128 KiB cap, then compact the file back <= 128 KiB.
            closed_dq = collections.deque(maxlen=MAX_CLOSED_SESSIONS)
            seen_failed = set()
            gone_count = 0
            try:
                with os.fdopen(fd, "r", encoding="utf-8", errors="replace") as f:
                    fd = -1
                    for kind, val in iter_owned_state_stream(f):
                        if kind == "closed":
                            closed_dq.append(val)
                            continue
                        outcome = signal_via_pidfd(val, "cont", signal.SIGCONT, my_uid, my_pid, my_ppid)
                        if outcome == "confirmed":
                            confirmed.append(val)
                            owned.discard(val)
                        elif outcome == "gone":
                            gone_count += 1
                            if len(gone) < 4096:
                                gone.append(val)
                            owned.discard(val)
                        else:
                            if val not in seen_failed:
                                seen_failed.add(val)
                                failed.append(val)
                            owned.add(val)
            finally:
                if fd >= 0:
                    try:
                        os.close(fd)
                    except OSError:
                        pass

            closed = list(closed_dq)
            if session_id and session_id not in closed:
                closed.append(session_id)
                closed = closed[-MAX_CLOSED_SESSIONS:]
            try:
                write_owned_state_atomic(owned, closed)
            except RecoveryLimitError:
                if session_id:
                    try:
                        write_owned_state_atomic(owned, [session_id])
                    except RecoveryLimitError:
                        pass

            sys.stdout.write(json.dumps({
                "ok": True,
                "action": "thaw-owned",
                "confirmed": confirmed,
                "gone": gone,
                "goneCount": gone_count,
                "failed": failed,
                "owned": sorted(owned),
            }, separators=(",", ":")))
            return

        if fd >= 0:
            os.close(fd)

        owned, closed = read_owned_state_safe(strict=True, allow_oversized=True)

        # Fence off the unloading session immediately so any slow-starting stop
        # job from that session aborts before signaling a single process.
        fence_pending = False
        if session_id and session_id not in closed:
            closed.append(session_id)
            closed = closed[-MAX_CLOSED_SESSIONS:]
            try:
                write_owned_state_atomic(owned, closed)
            except RecoveryLimitError:
                # Defensive fallback if an externally populated state file is
                # already at the 128 KiB ceiling: trim older closed sessions so
                # thawing is never blocked.
                closed = [session_id]
                try:
                    write_owned_state_atomic(owned, closed)
                except RecoveryLimitError:
                    fence_pending = True

        dirty = fence_pending
        try:
            for spec in sorted(owned):
                outcome = signal_via_pidfd(spec, "cont", signal.SIGCONT, my_uid, my_pid, my_ppid)
                if outcome == "confirmed":
                    confirmed.append(spec)
                    owned.discard(spec)
                    dirty = True
                elif outcome == "gone":
                    gone.append(spec)
                    owned.discard(spec)
                    dirty = True
                else:
                    # Keep failed targets persisted so the next Atlas instance
                    # surfaces them for recovery.
                    failed.append(spec)
        finally:
            if dirty:
                try:
                    write_owned_state_atomic(owned, closed)
                except RecoveryLimitError:
                    if session_id:
                        try:
                            write_owned_state_atomic(owned, [session_id])
                        except RecoveryLimitError:
                            pass

        sys.stdout.write(json.dumps({
            "ok": True,
            "action": "thaw-owned",
            "confirmed": confirmed,
            "gone": gone,
            "failed": failed,
            "owned": sorted(owned),
        }, separators=(",", ":")))
    except Exception:
        sys.stdout.write(json.dumps({
            "ok": False,
            "action": "thaw-owned",
            "confirmed": confirmed,
            "gone": gone,
            "failed": failed,
            "owned": sorted(owned),
        }, separators=(",", ":")))
    finally:
        close_owned_lock(lock_fd)


def main():
    if len(sys.argv) < 2:
        sys.exit(2)
    cmd = sys.argv[1]
    if cmd == "sample":
        sample_command()
    elif cmd == "owned":
        owned_command()
    elif cmd == "signal" and len(sys.argv) >= 4:
        action = sys.argv[2]
        args = sys.argv[3:]
        session_id = None
        if len(args) >= 2 and args[0] == "--session":
            session_id = args[1]
            args = args[2:]
        if not args:
            sys.exit(2)
        if args[0] == "-":
            raw_in = sys.stdin.read(524288)
            specs = [tok for tok in raw_in.split() if tok]
        else:
            specs = args
        signal_command(action, specs, session_id=session_id)
    elif cmd == "thaw-owned":
        args = sys.argv[2:]
        session_id = None
        wait_pid = 0
        i = 0
        while i < len(args):
            if args[i] == "--session" and i + 1 < len(args):
                session_id = args[i + 1]
                i += 2
            elif args[i] == "--wait-pid" and i + 1 < len(args):
                if args[i + 1].isdigit():
                    wait_pid = int(args[i + 1])
                i += 2
            else:
                i += 1
        thaw_owned_command(session_id=session_id, wait_pid=wait_pid)
    else:
        sys.exit(2)


if __name__ == "__main__":
    main()

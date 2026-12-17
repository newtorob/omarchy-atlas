#!/usr/bin/env python3
"""Stateless Linux telemetry & verified process signaling helper for Atlas.

Reads /proc, /sys/class/power_supply, /sys/class/hwmon, hyprctl clients -j,
and ss -tlnp. Never writes temporary files, never elevates privileges, and
verifies both UID ownership and /proc/<pid>/stat starttime before sending
SIGSTOP / SIGCONT / SIGTERM.
"""

import glob
import json
import os
import re
import signal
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
                "targets": [],        # list of "pid:starttime" safe to signal
                "frozenTargets": [],  # subset currently in kernel state 'T'
                "topProcs": [],       # (ramKb, pid, comm, state)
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
        # Treat any group with stopped user processes as frozen so recovery stays visible even if partial.
        frozen = (len(grp["frozenTargets"]) > 0)
        items.append({
            "key": grp["key"],
            "name": grp["name"],
            "title": grp["title"],
            "wsLabel": grp["wsLabel"],
            "wsId": grp["wsId"],
            "windowAddress": grp["windowAddress"],
            "protected": grp["protected"],
            "frozen": frozen,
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
            "topProcs": top4,
        })

    # Keep up to 24 most significant blocks so the treemap stays crisp and legible
    items.sort(key=lambda x: (1 if x["frozen"] else 0, x["ramMb"] + x["gpuMb"]), reverse=True)
    items = items[:24]

    payload = {
        "tsMs": now_ms,
        "cpuCount": os.cpu_count() or 1,
        "cpuTotalTicks": cpu_total,
        "cpuIdleTicks": cpu_idle,
        "clkTck": os.sysconf("SC_CLK_TCK"),
        "mem": meminfo,
        "battery": battery,
        "cpuTempC": cpu_temp,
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


def signal_via_pidfd(spec, action, sig, my_uid, my_pid, my_ppid):
    """Bind verification and signaling to one kernel pidfd handle (zero PID-reuse TOCTOU)."""
    parts = spec.split(":", 1)
    if len(parts) != 2 or not parts[0].isdigit() or not parts[1].isdigit():
        return "failed"
    pid = int(parts[0])
    expected_start = int(parts[1])
    if pid <= 1 or pid in (my_pid, my_ppid):
        return "failed"

    pidfd = -1
    try:
        try:
            pidfd = os.pidfd_open(pid, 0)
        except ProcessLookupError:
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


def signal_command(action, specs):
    sig_map = {
        "stop": signal.SIGSTOP,
        "cont": signal.SIGCONT,
        "term": signal.SIGTERM,
    }
    sig = sig_map.get(action)
    if sig is None:
        sys.stdout.write(json.dumps({"ok": False, "error": "invalid action", "confirmed": [], "gone": [], "failed": []}))
        return

    my_uid = os.getuid()
    my_pid = os.getpid()
    my_ppid = os.getppid()

    confirmed = []
    gone = []
    failed = []
    seen = set()

    for raw_spec in specs:
        spec = raw_spec.strip()
        if not spec or spec in seen:
            continue
        seen.add(spec)
        outcome = signal_via_pidfd(spec, action, sig, my_uid, my_pid, my_ppid)
        if outcome == "confirmed":
            confirmed.append(spec)
        elif outcome == "gone":
            gone.append(spec)
        else:
            failed.append(spec)

    sys.stdout.write(json.dumps({
        "ok": True,
        "action": action,
        "confirmed": confirmed,
        "gone": gone,
        "failed": failed,
    }, separators=(",", ":")))


def main():
    if len(sys.argv) < 2:
        sys.exit(2)
    cmd = sys.argv[1]
    if cmd == "sample":
        sample_command()
    elif cmd == "signal" and len(sys.argv) >= 4:
        action = sys.argv[2]
        if sys.argv[3] == "-":
            raw_in = sys.stdin.read(524288)
            specs = [tok for tok in raw_in.split() if tok]
        else:
            specs = sys.argv[3:]
        signal_command(action, specs)
    else:
        sys.exit(2)


if __name__ == "__main__":
    main()

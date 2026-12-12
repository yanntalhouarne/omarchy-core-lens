#!/usr/bin/env python3
"""
CoreLens Linux hardware & process telemetry worker.

Reads /proc and /sys directly using Python 3 stdlib only.
Zero network calls, zero elevated privileges, zero filesystem writes.
Supports single-shot (--once), low-overhead stdin-controlled streaming (--stream),
and strictly guarded user-owned process termination (SIGTERM / SIGKILL).
"""

from __future__ import annotations

import glob
import json
import os
import platform
import re
import select
import shutil
import signal
import subprocess
import sys
import time
from typing import Any, Callable

MAX_CORES = 128
MAX_SENSORS = 10
MAX_PROCESSES = 10
MAX_KILL_TARGETS = 64
IFACE_RE = re.compile(r"^[A-Za-z0-9_.:-]{1,32}$")
BLOCK_DEV_RE = re.compile(r"^(nvme\d+n\d+|sd[a-z]+|vd[a-z]+|mmcblk\d+|xvd[a-z]+)$")
SESSION_SCOPE_RE = re.compile(r"/session-\d+\.scope(?:/|$)")

# Browser / multi-process helper name normalization for cleaner app grouping
APP_GROUP_PREFIXES = (
    ("chromium", "Chromium"),
    ("chrome", "Chrome"),
    ("brave", "Brave"),
    ("firefox", "Firefox"),
    ("zen-bin", "Zen Browser"),
    ("electron", "Electron"),
    ("code", "VS Code"),
    ("cursor", "Cursor"),
    ("alacritty", "Alacritty"),
    ("ghostty", "Ghostty"),
    ("kitty", "Kitty"),
    ("foot", "Foot"),
    ("quickshell", "Omarchy Shell"),
    ("hyprland", "Hyprland"),
    ("obsidian", "Obsidian"),
    ("spotify", "Spotify"),
    ("discord", "Discord"),
    ("slack", "Slack"),
    ("steam", "Steam"),
    ("moonlight", "Moonlight"),
    ("signal", "Signal"),
    ("telegram", "Telegram"),
    ("zoom", "Zoom"),
    ("vlc", "VLC"),
    ("mpv", "mpv"),
    ("blender", "Blender"),
    ("gimp", "GIMP"),
    ("node", "Node.js"),
    ("python3", "Python"),
    ("python", "Python"),
    ("cargo", "Cargo"),
    ("rustc", "rustc"),
    ("clangd", "clangd"),
    ("ollama", "Ollama"),
)

# Critical OS, login session, compositor, shell, audio, input, and keyring daemons.
# Never eligible for termination from CoreLens even when owned by the current user.
PROTECTED_EXACT = frozenset({
    # Init, session, login, PAM, IPC
    "systemd", "(sd-pam)", "sd-pam", "init", "login", "agetty", "getty",
    "dbus-daemon", "dbus-broker", "dbus-broker-launch", "dbus-broker-lau",
    "uwsm", "waitpid", "sddm", "greetd", "gdm", "lightdm", "ly",
    # Keyring, crypto, polkit, portals, accessibility, virtual fs
    "gnome-keyring-daemon", "gnome-keyring-d", "gpg-agent", "ssh-agent",
    "gcr-ssh-agent", "p11-kit-server", "dconf-service", "gvfsd",
    "hyprpolkitagent", "polkitd", "polkit-gnome-authentication-agent-1",
    "polkit-kde-authentication-agent-1", "at-spi-bus-launcher",
    "at-spi2-registryd", "xdg-document-portal", "xdg-permission-store",
    "kwalletd", "kwalletd5", "kwalletd6",
    # Compositors, display servers, shells, lock/idle/wallpaper/bar
    "hyprland", "start-hyprland", "sway", "niri", "river", "wayfire",
    "kwin_wayland", "kwin_x11", "gnome-shell", "mutter", "xorg", "xwayland",
    "quickshell", "omarchy-shell", "waybar", "mako", "swaync", "dunst",
    "hypridle", "hyprlock", "swaylock", "swayidle", "hyprpaper", "swaybg",
    "swww-daemon", "awww-daemon", "hyprsunset", "wlsunset", "walker",
    "elephant", "wlogout",
    # Audio, Bluetooth, network, input, clipboard, hardware daemons
    "pipewire", "pipewire-pulse", "pipewire-media-session", "wireplumber",
    "pulseaudio", "bt-agent", "obexd", "mpris-proxy", "fcitx5", "ibus-daemon",
    "ydotoold", "wl-paste", "cliphist", "wl-clip-persist",
    "networkmanager", "iwd", "wpa_supplicant", "bluetoothd", "upowerd",
    "thermald", "power-profiles-daemon", "udevd", "systemd-udevd",
    "systemd-journald", "systemd-logind", "systemd-resolved", "journalctl",
    "zerotier-one", "tailscaled",
})

# Lowercase prefixes catching truncated 15-char /proc/<pid>/comm names and system families.
PROTECTED_PREFIXES = (
    "systemd-",
    "dbus-",
    "pipewire",
    "wireplumber",
    "xdg-desktop-por",
    "xdg-document-po",
    "xdg-permission-",
    "gnome-keyring",
    "polkit-",
    "at-spi",
    "gvfs",
    "omarchy-",
    "wayland-session",
    "kworker/",
    "ksoftirqd/",
    "migration/",
    "rcu_",
    "kthreadd",
)

# Targeted systemd user cgroup units for essential session & Omarchy infrastructure.
PROTECTED_CGROUP_UNITS = (
    "/init.scope",
    "/background.slice/",
    "/dbus-broker.service",
    "/dbus.service",
    "/pipewire.service",
    "/pipewire-pulse.service",
    "/wireplumber.service",
    "/gnome-keyring-daemon.service",
    "/xdg-desktop-portal",
    "/omarchy-",
    "/bt-agent.service",
    "/polkit",
)

SHELL_ROOT_NAMES = frozenset({"quickshell", "omarchy-shell"})


def read_text(path: str, max_bytes: int = 16384) -> str:
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read(max_bytes)
    except OSError:
        return ""


def read_int(path: str) -> int | None:
    raw = read_text(path, 128).strip()
    if not raw:
        return None
    try:
        return int(raw)
    except ValueError:
        return None


def clean_label(raw: str, max_len: int = 48) -> str:
    s = re.sub(r"[\x00-\x1f\x7f]+", " ", str(raw or "")).strip()
    s = re.sub(r"\s+", " ", s)
    return s[:max_len]


def detect_cpu_model(proc_root: str = "/proc") -> str:
    raw = read_text(os.path.join(proc_root, "cpuinfo"), 65536)
    for line in raw.splitlines():
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        kl = k.strip().lower()
        if kl in ("model name", "hardware", "processor model"):
            val = clean_label(v, 56)
            if val and not val.isdigit():
                val = re.sub(r"\(R\)|\(TM\)|CPU\s*@.*$", "", val).strip()
                return re.sub(r"\s+", " ", val)[:48]
    # ARM / Snapdragon / Apple Silicon fallback via lscpu (read-only, cached once)
    lscpu_bin = shutil.which("lscpu")
    if lscpu_bin and proc_root == "/proc":
        try:
            out = subprocess.run(
                [lscpu_bin],
                capture_output=True,
                text=True,
                timeout=1.5,
                check=False,
            )
            if out.returncode == 0:
                for line in out.stdout.splitlines():
                    if line.lower().startswith("model name:"):
                        val = clean_label(line.split(":", 1)[1], 48)
                        if val and val != "-":
                            return val
        except (OSError, subprocess.SubprocessError):
            pass
    return clean_label(platform.machine() or "Linux CPU", 48)


def parse_proc_stat(raw: str) -> tuple[tuple[int, int] | None, list[tuple[int, int]]]:
    total: tuple[int, int] | None = None
    cores: list[tuple[int, int]] = []
    for line in raw.splitlines():
        if not line.startswith("cpu"):
            if total is not None:
                break
            continue
        parts = line.split()
        if len(parts) < 5:
            continue
        try:
            vals = [int(x) for x in parts[1:11]]
        except ValueError:
            continue
        idle = vals[3] + (vals[4] if len(vals) > 4 else 0)
        tot = sum(vals)
        if parts[0] == "cpu":
            total = (idle, tot)
        elif parts[0][3:].isdigit() and len(cores) < MAX_CORES:
            cores.append((idle, tot))
    return total, cores


def cpu_delta_percent(prev: tuple[int, int] | None, curr: tuple[int, int] | None) -> float:
    if not prev or not curr:
        return 0.0
    d_tot = curr[1] - prev[1]
    d_idle = curr[0] - prev[0]
    if d_tot <= 0:
        return 0.0
    busy = max(0.0, min(100.0, (d_tot - d_idle) * 100.0 / d_tot))
    return round(busy, 1)


def read_cpu_freq_mhz(sys_root: str = "/sys") -> int:
    freqs: list[int] = []
    pattern = os.path.join(sys_root, "devices", "system", "cpu", "cpu[0-9]*", "cpufreq", "scaling_cur_freq")
    for p in glob.glob(pattern)[:MAX_CORES]:
        khz = read_int(p)
        if khz and khz > 0:
            freqs.append(khz)
    if not freqs:
        return -1
    return int(round((sum(freqs) / len(freqs)) / 1000.0))


def parse_meminfo(raw: str) -> dict[str, Any]:
    kv: dict[str, int] = {}
    for line in raw.splitlines():
        if ":" not in line:
            continue
        k, rest = line.split(":", 1)
        toks = rest.strip().split()
        if not toks:
            continue
        try:
            # /proc/meminfo values are in KiB
            kv[k.strip()] = int(toks[0]) * 1024
        except ValueError:
            continue

    total = kv.get("MemTotal", 0)
    avail = kv.get("MemAvailable", 0)
    if avail <= 0 and total > 0:
        avail = kv.get("MemFree", 0) + kv.get("Buffers", 0) + kv.get("Cached", 0)
    used = max(0, total - avail) if total > 0 else 0
    cached = kv.get("Cached", 0) + kv.get("Buffers", 0) + kv.get("SReclaimable", 0)
    pct = round(min(100.0, used * 100.0 / total), 1) if total > 0 else 0.0

    swap_total = kv.get("SwapTotal", 0)
    swap_free = kv.get("SwapFree", 0)
    swap_used = max(0, swap_total - swap_free) if swap_total > 0 else 0
    swap_pct = round(min(100.0, swap_used * 100.0 / swap_total), 1) if swap_total > 0 else 0.0

    return {
        "percent": pct,
        "usedBytes": used,
        "totalBytes": total,
        "availableBytes": avail,
        "cachedBytes": min(cached, total) if total > 0 else 0,
        "swapPercent": swap_pct,
        "swapUsedBytes": swap_used,
        "swapTotalBytes": swap_total,
    }


def read_load_and_uptime(proc_root: str = "/proc") -> tuple[float, float, float, int]:
    l1 = l5 = l15 = 0.0
    lraw = read_text(os.path.join(proc_root, "loadavg"), 128).split()
    if len(lraw) >= 3:
        try:
            l1, l5, l15 = round(float(lraw[0]), 2), round(float(lraw[1]), 2), round(float(lraw[2]), 2)
        except ValueError:
            pass
    up = 0
    uraw = read_text(os.path.join(proc_root, "uptime"), 128).split()
    if uraw:
        try:
            up = max(0, int(float(uraw[0])))
        except ValueError:
            pass
    return l1, l5, l15, up


def detect_default_iface(proc_root: str = "/proc", preferred: str = "") -> str:
    if preferred and IFACE_RE.match(preferred):
        return preferred
    raw = read_text(os.path.join(proc_root, "net", "route"), 16384)
    best_iface = ""
    best_metric = 1 << 30
    for line in raw.splitlines()[1:]:
        parts = line.split()
        if len(parts) < 8:
            continue
        iface, dest, _, flags_hex, _, _, metric_s = parts[:7]
        if dest != "00000000" or iface == "lo":
            continue
        try:
            flags = int(flags_hex, 16)
            metric = int(metric_s)
        except ValueError:
            continue
        if (flags & 1) and metric < best_metric:
            best_metric = metric
            best_iface = iface
    return best_iface


def read_net_totals(proc_root: str = "/proc", iface: str = "") -> tuple[str, int, int]:
    raw = read_text(os.path.join(proc_root, "net", "dev"), 32768)
    entries: dict[str, tuple[int, int]] = {}
    for line in raw.splitlines()[2:]:
        if ":" not in line:
            continue
        name, rest = line.split(":", 1)
        name = name.strip()
        if not name or name == "lo":
            continue
        cols = rest.split()
        if len(cols) < 9:
            continue
        try:
            entries[name] = (int(cols[0]), int(cols[8]))
        except ValueError:
            continue
    if iface and iface in entries:
        return iface, entries[iface][0], entries[iface][1]
    if not entries:
        return "", 0, 0
    # Fallback to busiest non-loopback interface
    chosen = max(entries.items(), key=lambda kv: kv[1][0] + kv[1][1])
    return chosen[0], chosen[1][0], chosen[1][1]


def read_disk_totals(proc_root: str = "/proc") -> tuple[str, int, int]:
    raw = read_text(os.path.join(proc_root, "diskstats"), 65536)
    total_read = 0
    total_write = 0
    primary_dev = ""
    primary_io = -1
    for line in raw.splitlines():
        cols = line.split()
        if len(cols) < 10:
            continue
        dev = cols[2]
        if not BLOCK_DEV_RE.match(dev):
            continue
        try:
            read_sectors = int(cols[5])
            write_sectors = int(cols[9])
        except ValueError:
            continue
        total_read += read_sectors * 512
        total_write += write_sectors * 512
        io_sum = read_sectors + write_sectors
        if io_sum > primary_io:
            primary_io = io_sum
            primary_dev = dev
    return primary_dev, total_read, total_write


def _classify_sensor(chip: str, label: str) -> tuple[str, str, int]:
    """Return (kind, display_label, priority) where lower priority = better primary CPU temp."""
    cl = chip.lower()
    ll = label.lower()
    if any(k in cl for k in ("k10temp", "coretemp", "zenpower", "cpu_thermal", "x86_pkg_temp", "acpitz")):
        if "tctl" in ll or "package" in ll or "tdie" in ll or not ll:
            return "cpu", "CPU Package", 1
        return "cpu", f"CPU {clean_label(label, 24)}", 3
    if re.match(r"^cpu(ss)?\d", cl) or "cpu" in cl:
        return "cpu", "CPU Cluster", 2
    if any(k in cl for k in ("amdgpu", "nouveau", "i915", "xe", "gpuss", "gpu")):
        return "gpu", "GPU", 10
    if "nvme" in cl or "drivetemp" in cl:
        return "disk", "NVMe SSD", 20
    if "batt" in cl or "battery" in ll:
        return "battery", "Battery", 30
    if "mem" in cl:
        return "memory", "Memory", 25
    if any(k in cl for k in ("wifi", "iwlwifi", "ath11k", "ath12k", "mt79")):
        return "wifi", "Wi-Fi", 35
    return "other", clean_label(label or chip, 28), 50


def read_thermals(sys_root: str = "/sys") -> dict[str, Any]:
    candidates: list[tuple[int, str, str, float]] = []
    # Deduplicate by category keeping the hottest reading per sensor group
    group_peak: dict[tuple[str, str], tuple[int, float]] = {}

    for hwdir in sorted(glob.glob(os.path.join(sys_root, "class", "hwmon", "hwmon*"))):
        chip = read_text(os.path.join(hwdir, "name"), 64).strip()
        if not chip:
            continue
        for tfile in sorted(glob.glob(os.path.join(hwdir, "temp*_input"))):
            milli = read_int(tfile)
            if milli is None:
                continue
            temp_c = round(milli / 1000.0, 1)
            if temp_c <= 0.0 or temp_c > 130.0:
                continue
            lbl_path = tfile.replace("_input", "_label")
            lbl = read_text(lbl_path, 64).strip()
            kind, nice_label, prio = _classify_sensor(chip, lbl)
            key = (kind, nice_label)
            prev = group_peak.get(key)
            if prev is None or temp_c > prev[1]:
                group_peak[key] = (prio, temp_c)

    if not group_peak:
        for zdir in sorted(glob.glob(os.path.join(sys_root, "class", "thermal", "thermal_zone*"))):
            ztype = read_text(os.path.join(zdir, "type"), 64).strip()
            milli = read_int(os.path.join(zdir, "temp"))
            if not ztype or milli is None:
                continue
            temp_c = round(milli / 1000.0, 1)
            if temp_c <= 0.0 or temp_c > 130.0:
                continue
            kind, nice_label, prio = _classify_sensor(ztype, "")
            key = (kind, nice_label)
            prev = group_peak.get(key)
            if prev is None or temp_c > prev[1]:
                group_peak[key] = (prio, temp_c)

    for (kind, nice_label), (prio, temp_c) in group_peak.items():
        candidates.append((prio, kind, nice_label, temp_c))

    if not candidates:
        return {
            "available": False,
            "primaryC": -1.0,
            "primaryLabel": "",
            "peakC": -1.0,
            "peakLabel": "",
            "sensors": [],
        }

    # Primary temp: best CPU priority sensor (or hottest overall if no CPU sensor)
    cpu_cands = [c for c in candidates if c[1] == "cpu"]
    if cpu_cands:
        cpu_cands.sort(key=lambda c: (c[0], -c[3]))
        primary = cpu_cands[0]
    else:
        primary = max(candidates, key=lambda c: c[3])

    peak = max(candidates, key=lambda c: c[3])
    ordered = sorted(candidates, key=lambda c: (c[0], -c[3]))[:MAX_SENSORS]
    sensors = [
        {"label": c[2], "valueC": c[3], "kind": c[1]}
        for c in ordered
    ]

    return {
        "available": True,
        "primaryC": primary[3],
        "primaryLabel": primary[2],
        "peakC": peak[3],
        "peakLabel": peak[2],
        "sensors": sensors,
    }


def read_gpu(sys_root: str = "/sys", allow_nvidia_smi: bool = True, gpu_temp_fallback: float = -1.0) -> dict[str, Any]:
    # 1. AMD / DRM sysfs (amdgpu exposes gpu_busy_percent & VRAM directly)
    for card in sorted(glob.glob(os.path.join(sys_root, "class", "drm", "card[0-9]*"))):
        if "-" in os.path.basename(card):
            continue
        dev = os.path.join(card, "device")
        busy = read_int(os.path.join(dev, "gpu_busy_percent"))
        vram_used = read_int(os.path.join(dev, "mem_info_vram_used"))
        vram_total = read_int(os.path.join(dev, "mem_info_vram_total"))
        if busy is not None or (vram_total is not None and vram_total > 0):
            temp_c = gpu_temp_fallback
            power_w = -1.0
            for hw in glob.glob(os.path.join(dev, "hwmon", "hwmon*")):
                t = read_int(os.path.join(hw, "temp1_input"))
                if t and 0 < t < 130000:
                    temp_c = round(t / 1000.0, 1)
                pw = read_int(os.path.join(hw, "power1_average")) or read_int(os.path.join(hw, "power1_input"))
                if pw and pw > 0:
                    power_w = round(pw / 1_000_000.0, 1)
            driver = os.path.basename(os.path.realpath(os.path.join(dev, "driver"))) if os.path.exists(os.path.join(dev, "driver")) else "drm"
            return {
                "available": True,
                "hasUsage": busy is not None,
                "percent": max(0.0, min(100.0, float(busy))) if busy is not None else -1.0,
                "vramUsedBytes": vram_used if vram_used is not None else -1,
                "vramTotalBytes": vram_total if vram_total is not None else -1,
                "tempC": temp_c,
                "clockMhz": -1,
                "powerW": power_w,
                "name": "AMD GPU" if driver == "amdgpu" else clean_label(driver.upper() + " GPU", 32),
                "driver": clean_label(driver, 24),
            }

    # 2. Optional NVIDIA (read-only nvidia-smi query when installed)
    smi = shutil.which("nvidia-smi") if (allow_nvidia_smi and sys_root == "/sys") else None
    if smi:
        try:
            proc = subprocess.run(
                [
                    smi,
                    "--query-gpu=utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,name",
                    "--format=csv,noheader,nounits",
                ],
                capture_output=True,
                text=True,
                timeout=1.5,
                check=False,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                line = proc.stdout.strip().splitlines()[0]
                parts = [p.strip() for p in line.split(",")]
                if len(parts) >= 6:
                    def _f(s: str) -> float:
                        try:
                            return float(s)
                        except ValueError:
                            return -1.0
                    util = _f(parts[0])
                    mem_u = _f(parts[1])
                    mem_t = _f(parts[2])
                    temp = _f(parts[3])
                    pwr = _f(parts[4])
                    return {
                        "available": True,
                        "hasUsage": util >= 0,
                        "percent": round(max(0.0, min(100.0, util)), 1) if util >= 0 else -1.0,
                        "vramUsedBytes": int(mem_u * 1024 * 1024) if mem_u >= 0 else -1,
                        "vramTotalBytes": int(mem_t * 1024 * 1024) if mem_t >= 0 else -1,
                        "tempC": round(temp, 1) if temp >= 0 else gpu_temp_fallback,
                        "clockMhz": -1,
                        "powerW": round(pwr, 1) if pwr >= 0 else -1.0,
                        "name": clean_label(parts[5], 36) or "NVIDIA GPU",
                        "driver": "nvidia",
                    }
        except (OSError, subprocess.SubprocessError):
            pass

    # 3. Qualcomm Adreno / ARM devfreq GPU (clock + thermal telemetry)
    for df in sorted(glob.glob(os.path.join(sys_root, "class", "devfreq", "*gpu*"))):
        cur_hz = read_int(os.path.join(df, "cur_freq"))
        max_hz = read_int(os.path.join(df, "max_freq"))
        if cur_hz is not None and cur_hz > 0:
            clock_mhz = int(round(cur_hz / 1_000_000.0))
            return {
                "available": True,
                "hasUsage": False,
                "percent": -1.0,
                "vramUsedBytes": -1,
                "vramTotalBytes": -1,
                "tempC": gpu_temp_fallback,
                "clockMhz": clock_mhz,
                "maxClockMhz": int(round(max_hz / 1_000_000.0)) if (max_hz and max_hz > 0) else -1,
                "powerW": -1.0,
                "name": "Adreno GPU",
                "driver": "devfreq",
            }

    # 4. Intel integrated GPU (gt_cur_freq_mhz)
    for card in sorted(glob.glob(os.path.join(sys_root, "class", "drm", "card[0-9]*"))):
        if "-" in os.path.basename(card):
            continue
        cur_mhz = read_int(os.path.join(card, "gt_cur_freq_mhz"))
        if cur_mhz is not None and cur_mhz >= 0:
            return {
                "available": True,
                "hasUsage": False,
                "percent": -1.0,
                "vramUsedBytes": -1,
                "vramTotalBytes": -1,
                "tempC": gpu_temp_fallback,
                "clockMhz": cur_mhz,
                "powerW": -1.0,
                "name": "Intel GPU",
                "driver": "i915",
            }

    return {
        "available": False,
        "hasUsage": False,
        "percent": -1.0,
        "vramUsedBytes": -1,
        "vramTotalBytes": -1,
        "tempC": -1.0,
        "clockMhz": -1,
        "powerW": -1.0,
        "name": "",
        "driver": "",
    }


def read_power(sys_root: str = "/sys") -> dict[str, Any]:
    for ps in sorted(glob.glob(os.path.join(sys_root, "class", "power_supply", "*"))):
        ptype = read_text(os.path.join(ps, "type"), 32).strip().lower()
        if ptype != "battery":
            continue
        cap = read_int(os.path.join(ps, "capacity"))
        status = clean_label(read_text(os.path.join(ps, "status"), 32).strip(), 24)
        watts = -1.0
        p_uw = read_int(os.path.join(ps, "power_now"))
        if p_uw is not None:
            watts = round(abs(p_uw) / 1_000_000.0, 1)
        else:
            c_ua = read_int(os.path.join(ps, "current_now"))
            v_uv = read_int(os.path.join(ps, "voltage_now"))
            if c_ua is not None and v_uv is not None:
                watts = round((abs(c_ua) * abs(v_uv)) / 1_000_000_000_000.0, 1)
        return {
            "available": True,
            "watts": watts,
            "batteryPercent": max(0, min(100, cap)) if cap is not None else -1,
            "status": status or "Unknown",
        }
    return {"available": False, "watts": -1.0, "batteryPercent": -1, "status": ""}


def normalize_app_group(comm: str) -> str:
    low = comm.lower().strip()
    for prefix, label in APP_GROUP_PREFIXES:
        if low == prefix or low.startswith(prefix + "-") or low.startswith(prefix + ".") or low.startswith(prefix + "_"):
            return label
    return clean_label(comm, 32) or "process"


SECRET_ARG_RE = re.compile(r"(?i)(pass(word)?|token|secret|api[-_]?key|auth)=.+")
NOISY_FLAG_PREFIXES = (
    "--enable-features=",
    "--disable-features=",
    "--field-trial-handle=",
    "--metrics-shmem-handle=",
    "--shared-files=",
    "--trace-process-track-uuid=",
    "--variations-seed-version",
    "--pseudonymization-salt-handle=",
    "--gpu-preferences=",
    "--crashpad-handler-pid=",
    "--enable-crash-reporter",
    "--change-stack-guard-on-fork=",
    "--launch-time-ticks=",
    "--ozone-platform",
)


def read_proc_cmdline_summary(proc_dir: str, max_len: int = 110) -> str:
    try:
        with open(os.path.join(proc_dir, "cmdline"), "rb") as f:
            raw = f.read(2048)
    except OSError:
        return ""
    if not raw:
        return ""
    raw_parts = [p.decode("utf-8", errors="replace").strip() for p in raw.split(b"\x00") if p]
    if not raw_parts:
        return ""
    exe = os.path.basename(raw_parts[0]) or raw_parts[0]
    kept: list[str] = [clean_label(exe, 40)]
    for arg in raw_parts[1:12]:
        if any(arg.startswith(pfx) for pfx in NOISY_FLAG_PREFIXES):
            continue
        if SECRET_ARG_RE.search(arg):
            k = arg.split("=", 1)[0]
            kept.append(clean_label(f"{k}=***", 32))
            continue
        cleaned = clean_label(arg, 48)
        if cleaned:
            kept.append(cleaned)
        if sum(len(x) + 1 for x in kept) >= max_len:
            break
    summary = " ".join(kept).strip()
    if len(summary) > max_len:
        summary = summary[: max_len - 1] + "…"
    return summary


def read_proc_uid(proc_dir: str) -> int | None:
    status_raw = read_text(os.path.join(proc_dir, "status"), 4096)
    for line in status_raw.splitlines():
        if line.startswith("Uid:"):
            parts = line.split()
            if len(parts) >= 2:
                try:
                    return int(parts[1])
                except ValueError:
                    return None
    try:
        return os.stat(proc_dir).st_uid
    except OSError:
        return None


def read_proc_exe_name(proc_dir: str) -> str:
    try:
        target = os.readlink(os.path.join(proc_dir, "exe"))
    except OSError:
        return ""
    if target.endswith(" (deleted)"):
        target = target[:-10]
    return os.path.basename(target).strip()


def read_proc_cmd0_name(proc_dir: str) -> tuple[str, bool]:
    try:
        with open(os.path.join(proc_dir, "cmdline"), "rb") as f:
            raw = f.read(512)
    except OSError:
        return "", False
    if not raw:
        return "", False
    first = raw.split(b"\x00", 1)[0].decode("utf-8", errors="replace").strip()
    if not first:
        return "", True
    return os.path.basename(first).strip(), True


def read_proc_meta(proc_root: str, pid: int) -> dict[str, Any] | None:
    proc_dir = os.path.join(proc_root, str(pid))
    stat_raw = read_text(os.path.join(proc_dir, "stat"), 1024)
    if not stat_raw:
        return None
    lp = stat_raw.find("(")
    rp = stat_raw.rfind(")")
    if lp < 0 or rp <= lp:
        return None
    comm = clean_label(stat_raw[lp + 1 : rp], 36)
    rest = stat_raw[rp + 2 :].split()
    if len(rest) < 22:
        return None
    try:
        ppid = int(rest[1])
        utime = int(rest[11])
        stime = int(rest[12])
        start_time = int(rest[19])
        rss_pages = int(rest[21])
    except ValueError:
        return None

    uid = read_proc_uid(proc_dir)
    exe_name = read_proc_exe_name(proc_dir)
    cmd0_name, has_cmdline = read_proc_cmd0_name(proc_dir)
    cmdline = read_proc_cmdline_summary(proc_dir)
    cgroup = read_text(os.path.join(proc_dir, "cgroup"), 1024).strip()

    return {
        "pid": pid,
        "ppid": ppid,
        "comm": comm,
        "utime": utime,
        "stime": stime,
        "start_time": start_time,
        "rss_pages": rss_pages,
        "uid": uid,
        "exe_name": exe_name,
        "cmd0_name": cmd0_name,
        "cmdline": cmdline,
        "has_cmdline": has_cmdline,
        "cgroup": cgroup,
    }


def _name_is_protected(name: str) -> bool:
    low = name.lower().strip()
    if not low:
        return False
    if low in PROTECTED_EXACT:
        return True
    for pfx in PROTECTED_PREFIXES:
        if low.startswith(pfx):
            return True
    return False


def compute_protected_tree(
    ppid_map: dict[int, int],
    name_map: dict[int, tuple[str, str]],
    self_pid: int,
) -> set[int]:
    protected: set[int] = set()

    # 1. Protect self and entire ancestor chain up to PID 1
    cur = self_pid
    seen: set[int] = set()
    while cur > 1 and cur not in seen:
        seen.add(cur)
        protected.add(cur)
        cur = ppid_map.get(cur, 0)

    # 2. Protect Omarchy Shell / Quickshell and all of their plugin helper descendants
    children: dict[int, list[int]] = {}
    for pid, ppid in ppid_map.items():
        children.setdefault(ppid, []).append(pid)

    queue: list[int] = []
    for pid, (comm, exe_name) in name_map.items():
        if comm.lower() in SHELL_ROOT_NAMES or exe_name.lower() in SHELL_ROOT_NAMES:
            if pid not in protected:
                protected.add(pid)
            queue.append(pid)

    while queue:
        parent = queue.pop()
        for child in children.get(parent, ()):
            if child not in protected:
                protected.add(child)
                queue.append(child)

    return protected


def classify_process_protection(
    pid: int,
    meta: dict[str, Any],
    my_uid: int,
    protected_tree: set[int],
) -> tuple[bool, str]:
    if pid <= 1:
        return True, "system"
    if meta.get("uid") != my_uid:
        return True, "other_user"
    if pid == 2 or (meta.get("ppid") == 2 and not meta.get("has_cmdline", True)):
        return True, "kernel"
    if pid in protected_tree:
        return True, "shell"

    for cand in (meta.get("comm", ""), meta.get("exe_name", ""), meta.get("cmd0_name", "")):
        if _name_is_protected(cand):
            return True, "critical"

    cg = str(meta.get("cgroup", "")).lower()
    if cg:
        if SESSION_SCOPE_RE.search(cg):
            return True, "session"
        for unit in PROTECTED_CGROUP_UNITS:
            if unit in cg:
                return True, "session"

    return False, ""


def scan_live_tree(proc_root: str) -> tuple[dict[int, int], dict[int, tuple[str, str]]]:
    ppid_map: dict[int, int] = {}
    name_map: dict[int, tuple[str, str]] = {}
    try:
        entries = list(os.scandir(proc_root))
    except OSError:
        return ppid_map, name_map
    for ent in entries:
        if not ent.name.isdigit():
            continue
        pid = int(ent.name)
        stat_raw = read_text(os.path.join(ent.path, "stat"), 512)
        if not stat_raw:
            continue
        lp = stat_raw.find("(")
        rp = stat_raw.rfind(")")
        if lp < 0 or rp <= lp:
            continue
        comm = clean_label(stat_raw[lp + 1 : rp], 36)
        rest = stat_raw[rp + 2 :].split()
        if len(rest) < 2:
            continue
        try:
            ppid_map[pid] = int(rest[1])
        except ValueError:
            continue
        exe_name = read_proc_exe_name(ent.path)
        name_map[pid] = (comm, exe_name)
    return ppid_map, name_map


def terminate_targets(
    raw_targets: list[Any],
    name: str = "",
    force: bool = False,
    proc_root: str = "/proc",
    my_uid: int | None = None,
    self_pid: int | None = None,
    signal_fn: Callable[[int, int], Any] = os.kill,
) -> dict[str, Any]:
    uid = os.getuid() if my_uid is None else my_uid
    spid = os.getpid() if self_pid is None else self_pid
    ppid_map, name_map = scan_live_tree(proc_root)
    protected_tree = compute_protected_tree(ppid_map, name_map, spid)

    sig = signal.SIGKILL if force else signal.SIGTERM
    signaled = 0
    already_exited = 0
    blocked = 0
    mismatch = 0
    seen_pids: set[int] = set()

    parsed: list[tuple[int, int]] = []
    if isinstance(raw_targets, list):
        for entry in raw_targets[:MAX_KILL_TARGETS]:
            if not isinstance(entry, dict):
                continue
            try:
                pid = int(entry.get("pid", 0))
                start_time = int(entry.get("startTime", -1))
            except (TypeError, ValueError):
                continue
            if pid <= 1 or start_time < 0 or pid in seen_pids:
                if pid <= 1:
                    blocked += 1
                continue
            seen_pids.add(pid)
            parsed.append((pid, start_time))

    # Signal parent/lowest PIDs first so multi-process apps shut down cleanly
    parsed.sort(key=lambda pair: pair[0])

    for pid, expected_start in parsed:
        meta = read_proc_meta(proc_root, pid)
        if meta is None:
            already_exited += 1
            continue
        if meta["start_time"] != expected_start:
            mismatch += 1
            continue
        is_protected, _reason = classify_process_protection(pid, meta, uid, protected_tree)
        if is_protected:
            blocked += 1
            continue
        try:
            signal_fn(pid, sig)
            signaled += 1
        except ProcessLookupError:
            already_exited += 1
        except PermissionError:
            blocked += 1
        except OSError:
            blocked += 1

    return {
        "ok": signaled > 0 or (already_exited > 0 and blocked == 0 and mismatch == 0),
        "type": "terminateResult",
        "name": clean_label(name or "process", 48),
        "force": bool(force),
        "signaled": signaled,
        "alreadyExited": already_exited,
        "blocked": blocked,
        "mismatch": mismatch,
    }


def collect_processes(
    proc_root: str,
    prev_ticks: dict[int, int],
    delta_total_ticks: int,
    core_count: int,
    page_size: int,
) -> tuple[dict[str, Any], dict[int, int]]:
    curr_ticks: dict[int, int] = {}
    raw_metas: list[dict[str, Any]] = []
    ppid_map: dict[int, int] = {}
    name_map: dict[int, tuple[str, str]] = {}
    self_pid = os.getpid()
    my_uid = os.getuid()

    try:
        entries = list(os.scandir(proc_root))
    except OSError:
        return {"byCpu": [], "byMem": [], "groupedByCpu": [], "groupedByMem": [], "totalCount": 0}, curr_ticks

    total_count = 0
    for ent in entries:
        if not ent.name.isdigit():
            continue
        pid = int(ent.name)
        total_count += 1
        meta = read_proc_meta(proc_root, pid)
        if meta is None:
            continue
        ppid_map[pid] = meta["ppid"]
        name_map[pid] = (meta["comm"], meta["exe_name"])
        if pid == self_pid:
            continue
        raw_metas.append(meta)

    protected_tree = compute_protected_tree(ppid_map, name_map, self_pid)
    meta_by_pid: dict[int, dict[str, Any]] = {m["pid"]: m for m in raw_metas}
    prot_map: dict[int, tuple[bool, str]] = {
        m["pid"]: classify_process_protection(m["pid"], m, my_uid, protected_tree)
        for m in raw_metas
    }

    def find_instance_root(pid: int) -> int:
        m = meta_by_pid.get(pid)
        if m is None:
            return pid
        gname = normalize_app_group(m["comm"] or f"pid-{pid}")
        cur = pid
        seen = {cur}
        for _ in range(16):
            cur_meta = meta_by_pid.get(cur)
            if cur_meta is None:
                break
            ppid = cur_meta["ppid"]
            if ppid in seen or ppid not in meta_by_pid:
                break
            parent_meta = meta_by_pid[ppid]
            parent_prot, _ = prot_map.get(ppid, (True, "critical"))
            if parent_prot or parent_meta["uid"] != m["uid"]:
                break
            if normalize_app_group(parent_meta["comm"] or "") != gname:
                break
            seen.add(ppid)
            cur = ppid
        return cur

    items: list[dict[str, Any]] = []
    for meta in raw_metas:
        pid = meta["pid"]
        ticks = meta["utime"] + meta["stime"]
        curr_ticks[pid] = ticks
        cpu_pct = 0.0
        if pid in prev_ticks and delta_total_ticks > 0:
            dt = ticks - prev_ticks[pid]
            if dt > 0:
                # Normalize to 0-100% total system capacity (matching Overview CPU %)
                cpu_pct = round(min(100.0, dt * 100.0 / delta_total_ticks), 1)
        mem_bytes = max(0, meta["rss_pages"] * page_size)
        if cpu_pct <= 0.0 and mem_bytes < 1024 * 1024:
            continue

        is_protected, reason = prot_map[pid]
        comm = meta["comm"] or f"pid-{pid}"
        start_time = meta["start_time"]
        root_pid = pid if is_protected else find_instance_root(pid)
        items.append({
            "pid": pid,
            "rootPid": root_pid,
            "startTime": start_time,
            "name": comm,
            "cmdline": meta.get("cmdline", ""),
            "group": normalize_app_group(comm),
            "cpuPercent": cpu_pct,
            "memBytes": mem_bytes,
            "count": 1,
            "killable": not is_protected,
            "protectedReason": reason,
            "targets": [] if is_protected else [{"pid": pid, "startTime": start_time}],
        })

    by_cpu = sorted(items, key=lambda x: (-x["cpuPercent"], -x["memBytes"]))[:MAX_PROCESSES]
    by_mem = sorted(items, key=lambda x: (-x["memBytes"], -x["cpuPercent"]))[:MAX_PROCESSES]

    # Group strictly by verified process-tree instance (group, rootPid) so unrelated
    # same-name projects or separate browser profiles are never merged or killed together.
    grouped: dict[tuple[str, int], dict[str, Any]] = {}
    for it in items:
        gname = it["group"]
        root_pid = it["rootPid"]
        gkey = (gname, root_pid)
        g = grouped.get(gkey)
        root_meta = meta_by_pid.get(root_pid)
        root_cmd = (root_meta.get("cmdline", "") if root_meta else "") or it["cmdline"]
        root_st = root_meta["start_time"] if root_meta else it["startTime"]
        if g is None:
            grouped[gkey] = {
                "pid": root_pid,
                "startTime": root_st,
                "name": gname,
                "cmdline": root_cmd,
                "cpuPercent": it["cpuPercent"],
                "memBytes": it["memBytes"],
                "count": 1,
                "killable": it["killable"],
                "protectedReason": it["protectedReason"],
                "targets": list(it["targets"]),
            }
        else:
            g["cpuPercent"] = round(min(100.0, g["cpuPercent"] + it["cpuPercent"]), 1)
            g["memBytes"] += it["memBytes"]
            g["count"] += 1
            if it["killable"] and len(g["targets"]) < MAX_KILL_TARGETS:
                g["targets"].extend(it["targets"])
                g["killable"] = True
                g["protectedReason"] = ""

    # If the root itself was below the RSS/CPU threshold, include it in targets when killable
    # so ending the app tree terminates the exact root instance cleanly.
    for (_gname, root_pid), g in grouped.items():
        if g["killable"] and root_pid in meta_by_pid:
            root_prot, _ = prot_map.get(root_pid, (True, "critical"))
            if not root_prot and not any(t["pid"] == root_pid for t in g["targets"]):
                if len(g["targets"]) < MAX_KILL_TARGETS:
                    g["targets"].append({"pid": root_pid, "startTime": meta_by_pid[root_pid]["start_time"]})
        g["targets"].sort(key=lambda t: t["pid"])
        if not g["targets"]:
            g["killable"] = False
            if not g["protectedReason"]:
                g["protectedReason"] = "critical"

    grouped_list = list(grouped.values())
    grouped_cpu = sorted(grouped_list, key=lambda x: (-x["cpuPercent"], -x["memBytes"]))[:MAX_PROCESSES]
    grouped_mem = sorted(grouped_list, key=lambda x: (-x["memBytes"], -x["cpuPercent"]))[:MAX_PROCESSES]

    return {
        "byCpu": by_cpu,
        "byMem": by_mem,
        "groupedByCpu": grouped_cpu,
        "groupedByMem": grouped_mem,
        "totalCount": total_count,
    }, curr_ticks


class TelemetryCollector:
    def __init__(self, proc_root: str = "/proc", sys_root: str = "/sys") -> None:
        self.proc_root = proc_root
        self.sys_root = sys_root
        self.cpu_model = detect_cpu_model(proc_root)
        try:
            self.page_size = os.sysconf("SC_PAGE_SIZE")
        except (AttributeError, ValueError, OSError):
            self.page_size = 4096

        self.prev_cpu_total: tuple[int, int] | None = None
        self.prev_cpu_cores: list[tuple[int, int]] = []
        self.prev_net: tuple[str, int, int, float] | None = None
        self.prev_disk: tuple[str, int, int, float] | None = None
        self.prev_proc_ticks: dict[int, int] = {}
        self.prev_proc_cpu_total: int = 0
        self.last_gpu: dict[str, Any] | None = None
        self.last_gpu_ts: float = 0.0

    def sample(self, mode: str = "closed", active_metrics: set[str] | None = None, net_iface: str = "") -> dict[str, Any]:
        now = time.monotonic()
        is_open = mode == "open"
        want = active_metrics if active_metrics is not None else {"cpu", "ram"}

        # CPU
        stat_raw = read_text(os.path.join(self.proc_root, "stat"), 65536)
        curr_total, curr_cores = parse_proc_stat(stat_raw)
        cpu_pct = cpu_delta_percent(self.prev_cpu_total, curr_total)
        core_pcts: list[float] = []
        if is_open:
            for idx, c in enumerate(curr_cores):
                p = self.prev_cpu_cores[idx] if idx < len(self.prev_cpu_cores) else None
                core_pcts.append(cpu_delta_percent(p, c))
        self.prev_cpu_total = curr_total
        self.prev_cpu_cores = curr_cores

        l1, l5, l15, uptime_sec = read_load_and_uptime(self.proc_root) if is_open else (0.0, 0.0, 0.0, 0)
        freq_mhz = read_cpu_freq_mhz(self.sys_root) if is_open else -1

        # RAM
        mem = parse_meminfo(read_text(os.path.join(self.proc_root, "meminfo"), 16384))

        # Thermals (when open OR temp/gpu enabled in bar)
        if is_open or ("temp" in want) or ("gpu" in want):
            thermals = read_thermals(self.sys_root)
        else:
            thermals = {"available": False, "primaryC": -1.0, "primaryLabel": "", "peakC": -1.0, "peakLabel": "", "sensors": []}

        gpu_temp_fb = -1.0
        for s in thermals.get("sensors", []):
            if s.get("kind") == "gpu":
                gpu_temp_fb = s.get("valueC", -1.0)
                break

        # GPU (rate-limit nvidia-smi / sysfs query slightly when closed)
        if is_open or ("gpu" in want):
            if self.last_gpu is None or (now - self.last_gpu_ts) >= (1.5 if is_open else 4.0):
                self.last_gpu = read_gpu(self.sys_root, allow_nvidia_smi=True, gpu_temp_fallback=gpu_temp_fb)
                self.last_gpu_ts = now
            gpu = dict(self.last_gpu)
            if gpu.get("available") and gpu.get("tempC", -1.0) < 0 and gpu_temp_fb > 0:
                gpu["tempC"] = gpu_temp_fb
        else:
            gpu = {"available": False, "hasUsage": False, "percent": -1.0, "vramUsedBytes": -1, "vramTotalBytes": -1, "tempC": -1.0, "clockMhz": -1, "powerW": -1.0, "name": "", "driver": ""}

        # Network throughput
        net_data = {"available": False, "iface": "", "rxBytesPerSec": 0.0, "txBytesPerSec": 0.0}
        if is_open or ("net" in want):
            def_iface = detect_default_iface(self.proc_root, net_iface)
            iface, rx, tx = read_net_totals(self.proc_root, def_iface)
            if iface:
                rx_rate = tx_rate = 0.0
                if self.prev_net and self.prev_net[0] == iface:
                    dt = now - self.prev_net[3]
                    if dt > 0.05:
                        rx_rate = max(0.0, (rx - self.prev_net[1]) / dt)
                        tx_rate = max(0.0, (tx - self.prev_net[2]) / dt)
                self.prev_net = (iface, rx, tx, now)
                net_data = {
                    "available": True,
                    "iface": clean_label(iface, 24),
                    "rxBytesPerSec": round(rx_rate, 1),
                    "txBytesPerSec": round(tx_rate, 1),
                }

        # Disk I/O throughput
        disk_data = {"available": False, "device": "", "readBytesPerSec": 0.0, "writeBytesPerSec": 0.0}
        if is_open or ("disk" in want):
            dev, rbytes, wbytes = read_disk_totals(self.proc_root)
            if dev:
                r_rate = w_rate = 0.0
                if self.prev_disk:
                    dt = now - self.prev_disk[3]
                    if dt > 0.05:
                        r_rate = max(0.0, (rbytes - self.prev_disk[1]) / dt)
                        w_rate = max(0.0, (wbytes - self.prev_disk[2]) / dt)
                self.prev_disk = (dev, rbytes, wbytes, now)
                disk_data = {
                    "available": True,
                    "device": clean_label(dev, 24),
                    "readBytesPerSec": round(r_rate, 1),
                    "writeBytesPerSec": round(w_rate, 1),
                }

        # Power / Battery
        if is_open or ("power" in want):
            power = read_power(self.sys_root)
        else:
            power = {"available": False, "watts": -1.0, "batteryPercent": -1, "status": ""}

        # Processes (ONLY when popup is open!)
        if is_open:
            curr_tot_ticks = curr_total[1] if curr_total else 0
            delta_tot = (curr_tot_ticks - self.prev_proc_cpu_total) if self.prev_proc_cpu_total > 0 else 0
            procs, next_ticks = collect_processes(
                self.proc_root,
                self.prev_proc_ticks,
                delta_tot,
                max(1, len(curr_cores)),
                self.page_size,
            )
            self.prev_proc_ticks = next_ticks
            self.prev_proc_cpu_total = curr_tot_ticks
        else:
            procs = {"byCpu": [], "byMem": [], "groupedByCpu": [], "groupedByMem": [], "totalCount": 0}
            self.prev_proc_ticks = {}
            self.prev_proc_cpu_total = 0

        return {
            "ok": True,
            "ts": round(time.time(), 2),
            "mode": "open" if is_open else "closed",
            "cpu": {
                "percent": cpu_pct,
                "cores": core_pcts,
                "coreCount": len(curr_cores) or (os.cpu_count() or 1),
                "freqMhz": freq_mhz,
                "model": self.cpu_model,
                "load1": l1,
                "load5": l5,
                "load15": l15,
                "uptimeSec": uptime_sec,
            },
            "ram": mem,
            "gpu": gpu,
            "temp": thermals,
            "net": net_data,
            "disk": disk_data,
            "power": power,
            "processes": procs,
        }


def emit(payload: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False, separators=(",", ":")))
    sys.stdout.write("\n")
    sys.stdout.flush()


def run_stream() -> int:
    collector = TelemetryCollector()
    mode = "closed"
    interval = 3.0
    metrics = {"cpu", "ram"}
    net_iface = ""

    # Warm baseline deltas quickly so first emitted sample has real CPU %
    collector.sample("closed", metrics, net_iface)
    time.sleep(0.12)
    emit(collector.sample(mode, metrics, net_iface))

    next_tick = time.monotonic() + interval
    while True:
        wait = max(0.05, next_tick - time.monotonic())
        try:
            readable, _, _ = select.select([sys.stdin], [], [], wait)
        except (OSError, ValueError):
            break

        force_now = False
        if readable:
            line = sys.stdin.readline()
            if line == "":
                # Parent closed stdin -> exit cleanly
                break
            line = line.strip()
            if line:
                try:
                    msg = json.loads(line)
                except ValueError:
                    msg = None
                if isinstance(msg, dict):
                    cmd = msg.get("cmd", "")
                    if cmd == "quit":
                        break
                    if cmd == "config":
                        new_mode = "open" if msg.get("mode") == "open" else "closed"
                        if new_mode != mode:
                            mode = new_mode
                            force_now = True
                        try:
                            iv = float(msg.get("interval", interval))
                            interval = max(1.0, min(60.0, iv))
                        except (TypeError, ValueError):
                            pass
                        raw_m = msg.get("metrics")
                        if isinstance(raw_m, list):
                            new_metrics = {str(x) for x in raw_m if isinstance(x, str)}
                            if new_metrics != metrics:
                                metrics = new_metrics
                                force_now = True
                        if isinstance(msg.get("netIface"), str):
                            ni = msg["netIface"].strip()
                            net_iface = ni if IFACE_RE.match(ni) else ""
                    elif cmd == "refresh":
                        force_now = True
                    elif cmd == "terminate":
                        res = terminate_targets(
                            msg.get("targets", []),
                            name=str(msg.get("name", "")),
                            force=bool(msg.get("force", False)),
                        )
                        emit(res)
                        if res.get("signaled", 0) > 0:
                            time.sleep(0.18)
                        force_now = True

        if force_now or time.monotonic() >= next_tick:
            emit(collector.sample(mode, metrics, net_iface))
            next_tick = time.monotonic() + interval

    return 0


def main(argv: list[str]) -> int:
    if "--stream" in argv:
        return run_stream()
    mode = "open" if "--open" in argv else "closed"
    collector = TelemetryCollector()
    all_metrics = {"cpu", "ram", "gpu", "temp", "net", "disk", "power"}
    collector.sample(mode, all_metrics, "")
    time.sleep(0.15)
    emit(collector.sample(mode, all_metrics, ""))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))

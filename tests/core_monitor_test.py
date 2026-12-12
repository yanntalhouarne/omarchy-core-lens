#!/usr/bin/env python3
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HELPER_PATH = Path(__file__).resolve().parent.parent / "helpers" / "core_monitor.py"
spec = importlib.util.spec_from_file_location("core_monitor", HELPER_PATH)
assert spec and spec.loader
CM = importlib.util.module_from_spec(spec)
spec.loader.exec_module(CM)


class CoreMonitorTest(unittest.TestCase):
    def test_parse_proc_stat_and_delta_percent(self) -> None:
        s1 = (
            "cpu  100 0 100 800 0 0 0 0 0 0\n"
            "cpu0 50 0 50 400 0 0 0 0 0 0\n"
            "cpu1 50 0 50 400 0 0 0 0 0 0\n"
        )
        s2 = (
            "cpu  150 0 150 900 0 0 0 0 0 0\n"
            "cpu0 90 0 60 450 0 0 0 0 0 0\n"
            "cpu1 60 0 90 450 0 0 0 0 0 0\n"
        )
        t1, c1 = CM.parse_proc_stat(s1)
        t2, c2 = CM.parse_proc_stat(s2)
        self.assertEqual(len(c1), 2)
        self.assertAlmostEqual(CM.cpu_delta_percent(t1, t2), 50.0, places=1)
        self.assertAlmostEqual(CM.cpu_delta_percent(c1[0], c2[0]), 50.0, places=1)

    def test_parse_meminfo_computes_ram_and_swap(self) -> None:
        raw = (
            "MemTotal:       16000000 kB\n"
            "MemFree:         2000000 kB\n"
            "MemAvailable:    8000000 kB\n"
            "Buffers:          500000 kB\n"
            "Cached:          2500000 kB\n"
            "SReclaimable:     500000 kB\n"
            "SwapTotal:       4000000 kB\n"
            "SwapFree:        3000000 kB\n"
        )
        mem = CM.parse_meminfo(raw)
        self.assertAlmostEqual(mem["percent"], 50.0, places=1)
        self.assertEqual(mem["totalBytes"], 16000000 * 1024)
        self.assertEqual(mem["usedBytes"], 8000000 * 1024)
        self.assertAlmostEqual(mem["swapPercent"], 25.0, places=1)

    def test_synthetic_proc_and_sys_telemetry_and_process_grouping(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            proc = root / "proc"
            sysfs = root / "sys"
            (proc / "net").mkdir(parents=True)
            (proc / "101").mkdir()
            (proc / "102").mkdir()
            (proc / "201").mkdir()

            (proc / "cpuinfo").write_text("model name\t: Test Ryzen 9 7950X\n")
            (proc / "stat").write_text("cpu 100 0 100 800 0 0 0 0 0 0\ncpu0 100 0 100 800 0 0 0 0 0 0\n")
            (proc / "meminfo").write_text("MemTotal: 10000000 kB\nMemAvailable: 4000000 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n")
            (proc / "loadavg").write_text("1.25 0.90 0.55 2/300 500\n")
            (proc / "uptime").write_text("7265.42 12000.00\n")
            (proc / "net" / "route").write_text("Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\nwlan0\t00000000\t0101A8C0\t0003\t0\t0\t600\t00000000\n")
            (proc / "net" / "dev").write_text("Inter-|\n face |\n  lo: 10 0 0 0 0 0 0 0 10 0 0 0 0 0 0 0\n  wlan0: 50000 0 0 0 0 0 0 0 10000 0 0 0 0 0 0 0\n")
            (proc / "diskstats").write_text(" 259 0 nvme0n1 10 0 200 0 10 0 400 0 0 0 0\n")

            # Two Chromium processes (parent + child GPU helper) + one Firefox process
            def make_stat(pid: int, name: str, utime: int, stime: int, rss: int, ppid: int = 1) -> str:
                fields = ["0"] * 22
                fields[0] = str(ppid)
                fields[10] = str(utime)
                fields[11] = str(stime)
                fields[20] = str(rss)
                return f"{pid} ({name}) S " + " ".join(fields) + "\n"

            (proc / "101" / "stat").write_text(make_stat(101, "chromium", 10, 5, 50000, ppid=1))
            (proc / "101" / "cmdline").write_bytes(b"/usr/bin/chromium\x00")
            (proc / "102" / "stat").write_text(make_stat(102, "chromium-gpu", 20, 5, 30000, ppid=101))
            (proc / "102" / "cmdline").write_bytes(b"/usr/bin/chromium\x00--type=gpu-process\x00")
            (proc / "201" / "stat").write_text(make_stat(201, "firefox", 5, 5, 40000, ppid=1))
            (proc / "201" / "cmdline").write_bytes(b"/usr/bin/firefox\x00")

            # Synthetic hwmon + battery + amdgpu
            hw0 = sysfs / "class" / "hwmon" / "hwmon0"
            hw0.mkdir(parents=True)
            (hw0 / "name").write_text("k10temp\n")
            (hw0 / "temp1_label").write_text("Tctl\n")
            (hw0 / "temp1_input").write_text("61500\n")

            bat = sysfs / "class" / "power_supply" / "BAT0"
            bat.mkdir(parents=True)
            (bat / "type").write_text("Battery\n")
            (bat / "capacity").write_text("78\n")
            (bat / "status").write_text("Discharging\n")
            (bat / "power_now").write_text("-9500000\n")

            gpu_dev = sysfs / "class" / "drm" / "card0" / "device"
            gpu_dev.mkdir(parents=True)
            (gpu_dev / "gpu_busy_percent").write_text("37\n")
            (gpu_dev / "mem_info_vram_used").write_text(str(2 * 1024**3) + "\n")
            (gpu_dev / "mem_info_vram_total").write_text(str(8 * 1024**3) + "\n")

            col = CM.TelemetryCollector(str(proc), str(sysfs))
            col.sample("open", {"cpu", "ram", "gpu", "temp", "net", "disk", "power"})

            # Advance ticks for second sample
            (proc / "stat").write_text("cpu 160 0 140 900 0 0 0 0 0 0\ncpu0 160 0 140 900 0 0 0 0 0 0\n")
            (proc / "101" / "stat").write_text(make_stat(101, "chromium", 40, 15, 50000, ppid=1))
            (proc / "102" / "stat").write_text(make_stat(102, "chromium-gpu", 50, 15, 30000, ppid=101))
            (proc / "201" / "stat").write_text(make_stat(201, "firefox", 15, 10, 40000, ppid=1))
            snap = col.sample("open", {"cpu", "ram", "gpu", "temp", "net", "disk", "power"})

            self.assertTrue(snap["ok"])
            self.assertAlmostEqual(snap["cpu"]["percent"], 50.0, places=1)
            self.assertEqual(snap["cpu"]["model"], "Test Ryzen 9 7950X")
            self.assertAlmostEqual(snap["ram"]["percent"], 60.0, places=1)
            self.assertTrue(snap["gpu"]["available"])
            self.assertEqual(snap["gpu"]["percent"], 37.0)
            self.assertTrue(snap["temp"]["available"])
            self.assertAlmostEqual(snap["temp"]["primaryC"], 61.5, places=1)
            self.assertTrue(snap["power"]["available"])
            self.assertAlmostEqual(snap["power"]["watts"], 9.5, places=1)
            self.assertEqual(snap["power"]["batteryPercent"], 78)

            grouped = {g["name"]: g for g in snap["processes"]["groupedByMem"]}
            self.assertIn("Chromium", grouped)
            self.assertEqual(grouped["Chromium"]["count"], 2)
            self.assertGreater(grouped["Chromium"]["cpuPercent"], 0.0)

    def test_live_once_and_stream_eof_exit(self) -> None:
        proc = subprocess.run(
            [sys.executable, str(HELPER_PATH), "--once", "--open"],
            capture_output=True,
            text=True,
            timeout=10,
            check=True,
        )
        data = json.loads(proc.stdout.strip())
        self.assertTrue(data["ok"])
        self.assertGreater(data["ram"]["totalBytes"], 0)
        self.assertGreaterEqual(data["cpu"]["coreCount"], 1)

        # Streaming mode must emit initial snapshot and exit cleanly when stdin closes
        stream = subprocess.run(
            [sys.executable, str(HELPER_PATH), "--stream"],
            input='{"cmd":"quit"}\n',
            capture_output=True,
            text=True,
            timeout=10,
            check=True,
        )
        first = json.loads(stream.stdout.strip().splitlines()[0])
        self.assertTrue(first["ok"])

    def test_process_protection_guards_and_pid_reuse(self) -> None:
        my_uid = os.getuid()
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)

            def add_proc(
                pid: int,
                ppid: int,
                comm: str,
                uid: int,
                start_time: int,
                cmdline: bytes = b"app\x00",
                cgroup: str = "0::/user.slice/user-1000.slice/user@1000.service/app.slice/app-test.scope\n",
            ) -> None:
                d = proc / str(pid)
                d.mkdir(parents=True, exist_ok=True)
                # stat format after ') ': state(0) ppid(1) ... utime(11) stime(12) ... starttime(19) ... rss(21)
                rest = ["0"] * 22
                rest[0] = "S"
                rest[1] = str(ppid)
                rest[11] = "10"
                rest[12] = "5"
                rest[19] = str(start_time)
                rest[21] = "20000"
                (d / "stat").write_text(f"{pid} ({comm}) " + " ".join(rest) + "\n")
                (d / "status").write_text(f"Name:\t{comm}\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n")
                (d / "cmdline").write_bytes(cmdline)
                (d / "cgroup").write_text(cgroup)

            # Critical / protected processes
            add_proc(1, 0, "systemd", 0, 1, b"/sbin/init\x00", "0::/init.scope\n")
            add_proc(2, 0, "kthreadd", 0, 2, b"", "0::/\n")
            add_proc(50, 2, "kworker/0:1", 0, 50, b"", "0::/\n")
            add_proc(500, 1, "NetworkManager", 0, 500, b"/usr/bin/NetworkManager\x00")
            add_proc(1100, 1, "Hyprland", my_uid, 1100, b"/usr/bin/Hyprland\x00")
            add_proc(1200, 1100, "quickshell", my_uid, 1200, b"/usr/bin/quickshell\x00")
            add_proc(1250, 1200, "python3", my_uid, 1250, b"python3\x00helper.py\x00")
            add_proc(1300, 1, "pipewire", my_uid, 1300, b"/usr/bin/pipewire\x00")
            add_proc(1310, 1, "gnome-keyring-d", my_uid, 1310, b"/usr/bin/gnome-keyring-daemon\x00")
            add_proc(1320, 1, "xdg-desktop-por", my_uid, 1320, b"/usr/lib/xdg-desktop-portal-gtk\x00")
            add_proc(1330, 1, "omarchy-crash-w", my_uid, 1330, b"/usr/bin/omarchy-crash-watch\x00")
            add_proc(1340, 1, "custom-helper", my_uid, 1340, b"/usr/bin/custom-helper\x00", "0::/user.slice/user-1000.slice/user@1000.service/app.slice/omarchy-speaker-tuning.service\n")

            # Normal killable user apps (Slack, Chrome, user Python script, omaoutlook in wm cgroup)
            add_proc(3001, 1, "slack", my_uid, 30010, b"/usr/lib/slack/slack\x00")
            add_proc(3002, 3001, "slack", my_uid, 30020, b"/usr/lib/slack/slack\x00--type=renderer\x00")
            add_proc(4001, 1, "chrome", my_uid, 40010, b"/opt/google/chrome/chrome\x00")
            add_proc(5001, 1, "omaoutlook", my_uid, 50010, b"/usr/bin/omaoutlook\x00", "0::/user.slice/user-1000.slice/user@1000.service/session.slice/wayland-wm@hyprland.desktop.service\n")
            add_proc(6001, 1, "python3", my_uid, 60010, b"python3\x00my_script.py\x00")

            procs, _ = CM.collect_processes(str(proc), {}, 100, 4, 4096)
            by_pid = {p["pid"]: p for p in procs["byMem"]}
            grouped = {g["name"]: g for g in procs["groupedByMem"]}

            # Verify protected vs killable tagging via classify_process_protection directly
            ppid_map, name_map = CM.scan_live_tree(str(proc))
            ptree = CM.compute_protected_tree(ppid_map, name_map, self_pid=1250)
            for protected_pid in (1, 2, 50, 500, 1100, 1200, 1250, 1300, 1310, 1320, 1330, 1340):
                meta = CM.read_proc_meta(str(proc), protected_pid)
                assert meta is not None
                is_prot, _ = CM.classify_process_protection(protected_pid, meta, my_uid, ptree)
                self.assertTrue(is_prot, f"PID {protected_pid} ({meta['comm']}) must be protected")

            for app_pid in (3001, 3002, 4001, 5001, 6001):
                meta = CM.read_proc_meta(str(proc), app_pid)
                assert meta is not None
                is_prot, reason = CM.classify_process_protection(app_pid, meta, my_uid, ptree)
                self.assertFalse(is_prot, f"PID {app_pid} ({meta['comm']}) should be killable (got {reason})")

            # Grouped Slack must hold both PIDs sorted parent-first
            self.assertIn("Slack", grouped)
            self.assertTrue(grouped["Slack"]["killable"])
            self.assertEqual([t["pid"] for t in grouped["Slack"]["targets"]], [3001, 3002])

            # terminate_targets must block protected PIDs and never call signal_fn
            signaled_calls: list[tuple[int, int]] = []
            res_blocked = CM.terminate_targets(
                [
                    {"pid": 1, "startTime": 1},
                    {"pid": 500, "startTime": 500},
                    {"pid": 1100, "startTime": 1100},
                    {"pid": 1200, "startTime": 1200},
                    {"pid": 1250, "startTime": 1250},
                    {"pid": 1300, "startTime": 1300},
                    {"pid": 1310, "startTime": 1310},
                ],
                name="System",
                force=False,
                proc_root=str(proc),
                my_uid=my_uid,
                self_pid=1250,
                signal_fn=lambda p, s: signaled_calls.append((p, s)),
            )
            self.assertEqual(res_blocked["signaled"], 0)
            self.assertEqual(res_blocked["blocked"], 7)
            self.assertEqual(signaled_calls, [])

            # PID reuse guard: mismatched startTime must not signal
            res_mismatch = CM.terminate_targets(
                [{"pid": 3001, "startTime": 99999}],
                name="Slack",
                proc_root=str(proc),
                my_uid=my_uid,
                self_pid=1250,
                signal_fn=lambda p, s: signaled_calls.append((p, s)),
            )
            self.assertEqual(res_mismatch["signaled"], 0)
            self.assertEqual(res_mismatch["mismatch"], 1)
            self.assertEqual(signaled_calls, [])

            # Valid Slack group termination sends SIGTERM to both PIDs in ascending order
            res_ok = CM.terminate_targets(
                [{"pid": 3002, "startTime": 30020}, {"pid": 3001, "startTime": 30010}],
                name="Slack",
                force=False,
                proc_root=str(proc),
                my_uid=my_uid,
                self_pid=1250,
                signal_fn=lambda p, s: signaled_calls.append((p, s)),
            )
            self.assertTrue(res_ok["ok"])
            self.assertEqual(res_ok["signaled"], 2)
            self.assertEqual(signaled_calls, [(3001, 15), (3002, 15)])

            # Force flag sends SIGKILL
            signaled_calls.clear()
            res_force = CM.terminate_targets(
                [{"pid": 4001, "startTime": 40010}],
                name="Chrome",
                force=True,
                proc_root=str(proc),
                my_uid=my_uid,
                self_pid=1250,
                signal_fn=lambda p, s: signaled_calls.append((p, s)),
            )
            self.assertTrue(res_force["ok"])
            self.assertEqual(signaled_calls, [(4001, 9)])

    def test_instance_tree_grouping_never_merges_unrelated_same_label_instances(self) -> None:
        my_uid = os.getuid()
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td)

            def add_proc(pid: int, ppid: int, comm: str, args: list[str], rss_pages: int = 2000) -> None:
                d = proc / str(pid)
                d.mkdir(parents=True, exist_ok=True)
                rest = ["0"] * 22
                rest[0] = "S"
                rest[1] = str(ppid)
                rest[11] = "10"
                rest[12] = "5"
                rest[19] = str(pid * 10)
                rest[21] = str(rss_pages)
                (d / "stat").write_text(f"{pid} ({comm}) " + " ".join(rest) + "\n")
                (d / "status").write_text(f"Name:\t{comm}\nUid:\t{my_uid}\t{my_uid}\t{my_uid}\t{my_uid}\n")
                (d / "cmdline").write_bytes(b"\x00".join(a.encode() for a in args) + b"\x00")
                (d / "cgroup").write_text("0::/user.slice/user-1000.slice/app.slice/app-test.scope\n")

            # Two independent Chrome profiles under systemd user (ppid=1)
            add_proc(2001, 1, "chrome", ["/opt/google/chrome/chrome", "--user-data-dir=/tmp/work", "--token=secret123"])
            add_proc(2002, 2001, "chrome", ["/opt/google/chrome/chrome", "--type=renderer"])
            add_proc(3001, 1, "chrome", ["/opt/google/chrome/chrome", "--user-data-dir=/tmp/personal"])

            # Two independent Python projects under different shells
            add_proc(4001, 1, "python3", ["/usr/bin/python3", "project_a/server.py"])
            add_proc(4002, 1, "python3", ["/usr/bin/python3", "project_b/worker.py"])

            data, _ = CM.collect_processes(str(proc), {}, 100, 4, 4096)
            grouped = data["groupedByMem"]
            by_pid = {g["pid"]: g for g in grouped}

            # Profile 1 (2001 + child 2002) and Profile 2 (3001) must stay separate
            self.assertIn(2001, by_pid)
            self.assertIn(3001, by_pid)
            self.assertEqual([t["pid"] for t in by_pid[2001]["targets"]], [2001, 2002])
            self.assertEqual([t["pid"] for t in by_pid[3001]["targets"]], [3001])
            self.assertIn("--user-data-dir=/tmp/work", by_pid[2001]["cmdline"])
            self.assertNotIn("secret123", by_pid[2001]["cmdline"])

            # Independent Python scripts must NEVER share targets
            self.assertIn(4001, by_pid)
            self.assertIn(4002, by_pid)
            self.assertEqual([t["pid"] for t in by_pid[4001]["targets"]], [4001])
            self.assertEqual([t["pid"] for t in by_pid[4002]["targets"]], [4002])
            self.assertIn("project_a/server.py", by_pid[4001]["cmdline"])
            self.assertIn("project_b/worker.py", by_pid[4002]["cmdline"])

            # Tight prefix match must not lump unrelated names like "codec-server" into VS Code
            self.assertEqual(CM.normalize_app_group("codec-server"), "codec-server")
            self.assertEqual(CM.normalize_app_group("code-insiders"), "VS Code")

    def test_live_stream_terminates_dummy_user_process_and_blocks_pid1(self) -> None:
        dummy = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
        try:
            meta = CM.read_proc_meta("/proc", dummy.pid)
            assert meta is not None
            cmds = "\n".join([
                json.dumps({"cmd": "terminate", "name": "init", "targets": [{"pid": 1, "startTime": 1}], "force": False}),
                json.dumps({"cmd": "terminate", "name": "dummy", "targets": [{"pid": dummy.pid, "startTime": meta["start_time"]}], "force": False}),
                json.dumps({"cmd": "quit"}),
            ]) + "\n"
            stream = subprocess.run(
                [sys.executable, str(HELPER_PATH), "--stream"],
                input=cmds,
                capture_output=True,
                text=True,
                timeout=10,
                check=True,
            )
            term_events = [
                json.loads(line)
                for line in stream.stdout.strip().splitlines()
                if json.loads(line).get("type") == "terminateResult"
            ]
            self.assertEqual(len(term_events), 2)
            self.assertEqual(term_events[0]["signaled"], 0)
            self.assertEqual(term_events[0]["blocked"], 1)
            self.assertEqual(term_events[1]["signaled"], 1)
            self.assertTrue(term_events[1]["ok"])
            rc = dummy.wait(timeout=5)
            self.assertNotEqual(rc, 0)
        finally:
            if dummy.poll() is None:
                dummy.kill()
                dummy.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()

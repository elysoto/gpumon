#!/usr/bin/env python3
"""GPU monitor for Windows + WSL: usage graphs per card, and the WSL programs and Windows apps on it.

Runs inside WSL (standard library only) and serves a page at http://127.0.0.1:PORT.
Start it with the "GPU Monitor" shortcut (Windows) or directly:  python3 gpumon.py [--port N]
The Windows apps come from wincollect.ps1, which this server starts on Windows (see WinCollector).

Why it works this way (do not "simplify" these away):
- Card totals come from one long-running `nvidia-smi --query-gpu ... -l 1` child. The driver
  reports totals correctly for every card, unlike Windows' counters, which file all WSL work
  under one `vmwp` process as "3D" and miss most of the activity on the card without a display.
- WSL's driver exposes no process list (NVML returns none), so programs are found by scanning
  /proc for processes holding /dev/dxg (the WSL GPU device), and the card is the one named by
  their CUDA_VISIBLE_DEVICES. Memory per process is not available on WSL at all.
- Closing cleanly: when the window closes, the page sends /api/bye and the server exits
  BYE_GRACE seconds later unless a page is open (another window, or a reload, which sends
  bye and then polls again).
  The page's polls are also a heartbeat: with no poll for IDLE_EXIT seconds (browser crashed
  or killed) the server exits anyway. The page's Stop button, Ctrl+C and SIGTERM stop it at
  once. Every exit path goes through shutdown(), which also ends the nvidia-smi child, so nothing is left running.
"""

import argparse
import json
import os
import signal
import subprocess
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
WINDOW_FILE = Path.home() / ".config" / "gpumon" / "window.json"  # last window bounds
HISTORY_SECONDS = 600          # graph window kept in memory (10 min at 1 sample/s)
BYE_GRACE = 5                  # seconds after the page says it closed (a reload polls again within this)
IDLE_EXIT = 180                # fallback without a goodbye (crash, killed browser); Edge slows a
                               # minimized window's timers to ~1/min, so this must stay well above 60
FIRST_CONNECT_GRACE = 60       # seconds to wait for the page to open the first time
WIN_POWERSHELL = "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"
QUERY_FIELDS = [
    "index", "uuid", "pci.bus_id", "name", "utilization.gpu", "memory.used", "memory.total",
    "temperature.gpu", "power.draw", "power.limit", "fan.speed",
]
STATIC = {"/gpumon.ico": "image/x-icon", "/icon-256.png": "image/png"}  # the window's icon
CLK_TCK = os.sysconf("SC_CLK_TCK")
PAGE_SIZE = os.sysconf("SC_PAGE_SIZE")


def _num(value):
    try:
        return float(value)
    except ValueError:
        return None  # "[N/A]" and friends


class GpuSampler:
    """Reads the nvidia-smi loop's CSV lines; keeps the latest row and a history per card."""

    def __init__(self):
        self.lock = threading.Lock()
        self.cards = {}       # index -> latest dict
        self.history = {}     # index -> deque of [t, util, mem_used]
        self.proc = None

    def start(self):
        self.proc = subprocess.Popen(
            ["nvidia-smi", f"--query-gpu={','.join(QUERY_FIELDS)}",
             "--format=csv,noheader,nounits", "-l", "1"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1,
        )
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.proc.stdout:
            parts = [p.strip() for p in line.split(",")]
            if len(parts) != len(QUERY_FIELDS):
                continue
            row = dict(zip(QUERY_FIELDS, parts))
            idx = int(row["index"])
            card = {
                "index": idx, "uuid": row["uuid"], "name": row["name"],
                # "00000000:01:00.0" -> "01:00.0", the form wincollect.ps1 reports
                "bus": row["pci.bus_id"].split(":", 1)[-1].lower(),
                "util": _num(row["utilization.gpu"]),
                "mem_used": _num(row["memory.used"]), "mem_total": _num(row["memory.total"]),
                "temp": _num(row["temperature.gpu"]), "power": _num(row["power.draw"]),
                "power_limit": _num(row["power.limit"]), "fan": _num(row["fan.speed"]),
            }
            now = time.time()
            with self.lock:
                self.cards[idx] = card
                hist = self.history.setdefault(idx, deque(maxlen=HISTORY_SECONDS))
                hist.append([round(now, 1), card["util"], card["mem_used"]])

    def snapshot(self, since):
        with self.lock:
            cards = [dict(c) for _, c in sorted(self.cards.items())]
            for c in cards:
                c["history"] = [h for h in self.history[c["index"]] if h[0] > since]
        return cards

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()


class WinCollector:
    """Runs wincollect.ps1 on Windows (through WSL interop) for the Windows apps on each card.

    The script prints one JSON line every 2 s: its adapters (LUID -> PCI address) and the
    processes with VRAM or engine use on them. Cards are matched by PCI address. If the
    script stops, the page says the Windows list is unavailable; the rest keeps working.
    """

    def __init__(self, port):
        self.port = port
        self.lock = threading.Lock()
        self.latest = None    # (time, parsed line)
        self.proc = None

    def start(self):
        script = subprocess.run(["wslpath", "-w", str(HERE / "wincollect.ps1")],
                                capture_output=True, text=True).stdout.strip()
        self.proc = subprocess.Popen(
            [WIN_POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", script,
             "-Port", str(self.port)],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, encoding="utf-8", errors="replace", bufsize=1,
        )
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.proc.stdout:
            try:
                data = json.loads(line)
            except ValueError:
                continue
            with self.lock:
                self.latest = (time.time(), data)

    def snapshot(self, cards):
        """Windows processes per card index, or None when there is no recent sample."""
        with self.lock:
            latest = self.latest
        if latest is None or time.time() - latest[0] > 10:
            return None
        by_bus = {c["bus"]: c["index"] for c in cards}
        luid_card = {luid: by_bus.get(bus) for luid, bus in latest[1]["adapters"].items()}
        out = []
        for p in latest[1]["procs"]:
            idx = luid_card.get(p["luid"])
            if idx is not None:
                out.append({**p, "gpu": idx})
        return out

    def stop(self):
        # Ending the interop process does not always end powershell.exe on the Windows
        # side; the script also exits by itself once /api/ping stops answering (~6 s).
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()


class ProcScanner:
    """Finds processes holding /dev/dxg and works out CPU % between scans."""

    def __init__(self):
        self.prev_cpu = {}    # pid -> (ticks, wall time)
        self.boot_time = self._boot_time()
        self.me = os.getpid()

    @staticmethod
    def _boot_time():
        with open("/proc/stat") as f:
            for line in f:
                if line.startswith("btime "):
                    return int(line.split()[1])
        return 0

    @staticmethod
    def _uses_gpu(pid):
        try:
            for fd in os.scandir(f"/proc/{pid}/fd"):
                try:
                    if os.readlink(fd.path) == "/dev/dxg":
                        return True
                except OSError:
                    pass
        except OSError:
            pass  # gone, or another user's process
        return False

    def scan(self, cards):
        by_uuid = {c["uuid"]: c["index"] for c in cards}
        indices = {c["index"] for c in cards}
        now = time.time()
        found, seen = [], set()
        for entry in os.scandir("/proc"):
            if not entry.name.isdigit():
                continue
            pid = int(entry.name)
            if pid == self.me or not self._uses_gpu(pid):
                continue
            info = self._describe(pid, now)
            if info is None:
                continue
            seen.add(pid)
            info["gpus"] = self._assigned(info.pop("cvd"), by_uuid, indices)
            found.append(info)
        self.prev_cpu = {p: v for p, v in self.prev_cpu.items() if p in seen}
        return found

    def _describe(self, pid, now):
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as f:
                cmd = f.read().replace(b"\0", b" ").decode(errors="replace").strip()
            with open(f"/proc/{pid}/stat") as f:
                stat = f.read()
            with open(f"/proc/{pid}/statm") as f:
                rss_pages = int(f.read().split()[1])
            with open(f"/proc/{pid}/environ", "rb") as f:
                env = f.read().split(b"\0")
        except OSError:
            return None
        # The name in /proc/<pid>/stat is in parentheses and may contain spaces.
        name = stat[stat.index("(") + 1: stat.rindex(")")]
        fields = stat[stat.rindex(")") + 2:].split()
        if name == "nvidia-smi":
            return None  # only reads the cards (ours, or another monitor's); never a workload
        ticks = int(fields[11]) + int(fields[12])          # utime + stime
        started = self.boot_time + int(fields[19]) / CLK_TCK
        cpu = None
        if pid in self.prev_cpu:
            t0, w0 = self.prev_cpu[pid]
            if now > w0:
                cpu = round(100 * (ticks - t0) / CLK_TCK / (now - w0), 1)
        self.prev_cpu[pid] = (ticks, now)
        cvd = None
        for item in env:
            if item.startswith(b"CUDA_VISIBLE_DEVICES="):
                cvd = item.split(b"=", 1)[1].decode(errors="replace")
        return {
            "pid": pid, "name": name, "cmd": cmd or name, "cpu": cpu,
            "rss_mb": round(rss_pages * PAGE_SIZE / 2**20), "started": started, "cvd": cvd,
        }

    @staticmethod
    def _assigned(cvd, by_uuid, indices):
        """Cards a process may use: a list of indices, or None when it was not told one.

        Numbers in CUDA_VISIBLE_DEVICES are taken as nvidia-smi indices. CUDA numbers
        fastest-first by default, so with different card models the two can differ unless
        CUDA_DEVICE_ORDER=PCI_BUS_ID is set; UUIDs are always right.
        """
        if cvd is None:
            return None
        out = []
        for part in filter(None, (p.strip() for p in cvd.split(","))):
            if part in by_uuid:
                out.append(by_uuid[part])
            elif part.isdigit() and int(part) in indices:
                out.append(int(part))
            else:
                # A UUID prefix (CUDA accepts these) or something we cannot match.
                match = [i for u, i in by_uuid.items() if u.startswith(part)]
                if len(match) == 1:
                    out.append(match[0])
        return out  # [] = told to use no card (e.g. CUDA_VISIBLE_DEVICES=""), still holds the device


class Monitor:
    def __init__(self, port):
        self.port = port
        self.gpus = GpuSampler()
        self.procs = ProcScanner()
        self.win = WinCollector(port)
        self.proc_list = []
        self.proc_lock = threading.Lock()
        self.last_poll = None
        self.bye_at = None
        self.pages = set()    # ids of open pages: a minimized one polls too rarely to be seen otherwise
        self.started = time.time()
        self.stopping = threading.Event()
        self.server = None

    def run(self):
        self.gpus.start()
        handler = type("Handler", (Handler,), {"monitor": self})
        self.server = ThreadingHTTPServer(("127.0.0.1", self.port), handler)
        self.server.daemon_threads = True
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, lambda *_: self.shutdown("signal"))
        threading.Thread(target=self._scan_loop, daemon=True).start()
        threading.Thread(target=self._idle_watch, daemon=True).start()
        self.win.start()  # after the socket is bound: the script's ping must find the server
        print(f"gpumon: http://127.0.0.1:{self.port}  (Ctrl+C to stop)", flush=True)
        try:
            self.server.serve_forever(poll_interval=0.5)
        finally:
            self.gpus.stop()
            self.win.stop()
            self.server.server_close()
            print("gpumon: stopped", flush=True)

    def _scan_loop(self):
        while not self.stopping.wait(1.0):
            cards = self.gpus.snapshot(time.time())
            found = self.procs.scan(cards)
            with self.proc_lock:
                self.proc_list = found

    def _idle_watch(self):
        while not self.stopping.wait(1.0):
            now = time.time()
            if self.last_poll is None:
                if now - self.started > FIRST_CONNECT_GRACE:
                    self.shutdown("no page opened")
            elif self.bye_at and not self.pages and now - self.bye_at > BYE_GRACE:
                self.shutdown("window closed")
            elif now - self.last_poll > IDLE_EXIT:
                self.shutdown("no page polls")
            if self.gpus.proc.poll() is not None:
                self.shutdown("nvidia-smi exited")

    def shutdown(self, reason):
        if self.stopping.is_set():
            return
        self.stopping.set()
        print(f"gpumon: stopping ({reason})", flush=True)
        # serve_forever must be stopped from another thread than the one running it.
        threading.Thread(target=self.server.shutdown, daemon=True).start()

    def state(self, since):
        self.last_poll = time.time()
        with self.proc_lock:
            procs = list(self.proc_list)
        cards = self.gpus.snapshot(since)
        return {"now": time.time(), "cards": cards, "procs": procs, "win": self.win.snapshot(cards)}


class Handler(BaseHTTPRequestHandler):
    monitor = None  # set by Monitor.run

    def log_message(self, *args):
        pass  # one request per second; nothing worth printing

    def _send(self, code, body, ctype):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _allowed(self):
        """Only our own page may talk to us: the state holds full command lines.

        The Host check stops DNS rebinding (a website whose name resolves to 127.0.0.1); the
        Origin check stops other sites from posting (e.g. /api/stop).
        """
        hosts = {f"127.0.0.1:{self.monitor.port}", f"localhost:{self.monitor.port}"}
        origin = self.headers.get("Origin")
        if self.headers.get("Host") in hosts and (origin is None or origin.removeprefix("http://") in hosts):
            return True
        self._send(403, "forbidden", "text/plain")
        return False

    def do_GET(self):
        if not self._allowed():
            return
        path, _, query = self.path.partition("?")
        if path == "/":
            self._send(200, (HERE / "index.html").read_bytes(), "text/html; charset=utf-8")
        elif path in STATIC:
            self._send(200, (HERE / path[1:]).read_bytes(), STATIC[path])
        elif path == "/api/state":
            args = dict(kv.partition("=")[::2] for kv in query.split("&"))
            since = _num(args.get("since", "")) or 0.0
            if args.get("id"):
                self.monitor.pages.add(args["id"])
            self._send(200, json.dumps(self.monitor.state(since)), "application/json")
        elif path == "/api/ping":
            self._send(200, "gpumon", "text/plain")  # the launcher's "already running?" check
        elif path == "/api/window":
            # The launcher places the window at these bounds.
            try:
                body = WINDOW_FILE.read_text()
            except OSError:
                body = "{}"
            self._send(200, body, "application/json")
        else:
            self._send(404, "not found", "text/plain")

    def do_POST(self):
        if not self._allowed():
            return
        if self.path == "/api/window":
            # The page reports its bounds whenever they change; kept across runs.
            try:
                raw = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
                bounds = {k: int(raw[k]) for k in ("x", "y", "w", "h")}
                if bounds["w"] < 400 or bounds["h"] < 300:
                    raise ValueError("too small to be a real window")
            except (ValueError, KeyError, TypeError):
                self._send(400, "bad bounds", "text/plain")
                return
            WINDOW_FILE.parent.mkdir(parents=True, exist_ok=True)
            WINDOW_FILE.write_text(json.dumps(bounds))
            self._send(200, "saved", "text/plain")
        elif self.path == "/api/stop":
            self._send(200, "stopping", "text/plain")
            self.monitor.shutdown("stop button")
        elif self.path.startswith("/api/bye?id="):
            self._send(200, "bye", "text/plain")
            self.monitor.pages.discard(self.path.partition("=")[2])
            self.monitor.bye_at = time.time()
        else:
            self._send(404, "not found", "text/plain")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--port", type=int, default=28950)
    Monitor(parser.parse_args().port).run()


if __name__ == "__main__":
    main()

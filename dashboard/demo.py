#!/usr/bin/env python3
"""Loopback dashboard for the bundled MPC playback environment."""

import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import gzip
import json
import mimetypes
import os
from pathlib import Path
import re
import secrets
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
from urllib.parse import urlsplit

APP = Path(__file__).resolve().parent
RESOURCES = APP.parent
MEDIA = RESOURCES / "fixtures"
RUST_FIXTURES = RESOURCES / "rust-fixtures"
RUNTIME = RESOURCES / "runtime"
PYTHON = sys.executable
FIRMWARE = RUNTIME / "mpc1kv2.bin"
LIVE_REFERENCE = MEDIA / "Onepad-emulator-mixdown.wav"
LIVE_REPEAT = MEDIA / "Onepad-repeat.wav"
FIXTURES = {
    "original": ("probe", "a01-reference", 6667),
    "attack": ("attack", "attack-reference", 7333),
    "sweep": ("amplitude-sweep", "amplitude-sweep-reference", 68000),
    "fade": ("end-fade", "end-fade-reference", 18667),
    "together": ("end-fade-together", "end-fade-together-reference", 18667),
    "short": ("short-end-fade", "short-end-fade-reference", 18667),
}
STATIC = {
    "": APP / "index.html",
    "style.css": APP / "style.css",
    "app.js": APP / "app.js",
    "media/mpc1000.png": MEDIA / "MPC1000-simulator.png",
    "media/live.png": MEDIA / "mpc-live-iii-emulated.png",
    "media/mixdown.wav": LIVE_REFERENCE,
    "media/audition.wav": MEDIA / "mpc-qemu-audition.wav",
    "media/jack-input.wav": MEDIA / "mpc-reference-input.wav",
    "project.zip": MEDIA / "Onepad-Live-III-project.zip",
    "rust-source.zip": MEDIA / "MPC1000-A01-Rust-v0.2-source.zip",
    "simulator-source.zip": MEDIA / "MPC1000-simulator-source.zip",
}
for key, (source, reference, _) in FIXTURES.items():
    STATIC[f"media/{key}-input.wav"] = RUST_FIXTURES / f"{source}.wav"
    STATIC[f"media/{key}-reference.wav"] = RUST_FIXTURES / f"{reference}.wav"


def usb_mixdown(image):
    """Read the fixed 8.3 file DEMO.WAV from the copied MPCREF FAT16 drive."""
    with image.open("rb") as disk:
        boot = disk.read(512)
        sector, per_cluster, reserved, fats, entries = struct.unpack_from("<HBHBH", boot, 11)
        fat_len = struct.unpack_from("<H", boot, 22)[0] * sector
        if boot[54:62] != b"FAT16   " or not all((sector, per_cluster, fats, fat_len)):
            raise ValueError("The demo USB image has an unexpected FAT16 layout.")
        disk.seek(reserved * sector)
        fat = disk.read(fat_len)
        root = reserved * sector + fats * fat_len
        data = root + (entries * 32 + sector - 1) // sector * sector
        disk.seek(root)
        for _ in range(entries):
            entry = disk.read(32)
            if len(entry) != 32 or entry[0] == 0:
                break
            if entry[:11] != b"DEMO    WAV" or entry[11] & 0x18:
                continue
            cluster, size = struct.unpack_from("<HI", entry, 26)
            if not 44 <= size <= 4_000_000:
                raise ValueError("DEMO.WAV has an unexpected size.")
            chunk_size = sector * per_cluster
            result = bytearray()
            seen = set()
            while len(result) < size:
                if cluster < 2 or 2 * cluster + 2 > len(fat) or cluster in seen:
                    raise ValueError("DEMO.WAV has an invalid FAT chain.")
                seen.add(cluster)
                disk.seek(data + (cluster - 2) * chunk_size)
                chunk = disk.read(chunk_size)
                if len(chunk) != chunk_size:
                    raise ValueError("DEMO.WAV is truncated.")
                result += chunk
                cluster = struct.unpack_from("<H", fat, cluster * 2)[0]
            return bytes(result[:size])
    raise ValueError("Export DEMO.WAV to the root of MPCREF before closing the Live III window.")


class Demo:
    def __init__(self, run):
        self.run = run
        self.jobs = {}
        self.native = {}
        self.lock = threading.Lock()
        self.actions = {
            "rust": self.rust_checks,
            "firmware": self.firmware_checks,
            "live-repeat": lambda: self.compare(LIVE_REPEAT),
            "open-mpc1000": self.open_mpc1000,
            "open-live": self.open_live,
            "guest-export": self.guest_export,
        }

    def command(self, args, env=None, timeout=180):
        result = subprocess.run(
            args, env=env, cwd=self.run, stdin=subprocess.DEVNULL,
            capture_output=True, text=True, timeout=timeout,
        )
        if result.returncode:
            raise RuntimeError((result.stderr + "\n" + result.stdout).strip()[-3200:])
        return result.stdout.strip()

    def rust_checks(self):
        test_report = self.command([RUNTIME / "mpc1000-a01-tests"])
        passed = re.search(r"test result: ok\. (\d+) passed;", test_report)
        test_summary = f"{passed[1]} tests passed." if passed else "Rust tests passed."
        outcomes = []
        for key, (name, reference, frames) in FIXTURES.items():
            source = RUST_FIXTURES / f"{name}.wav"
            target = self.run / f"{key}.wav"
            self.command([RUNTIME / "mpc1000-a01", "render", source, target,
                          "--trigger", "290", "--frames", str(frames)])
            outcomes.append(self.command([RUNTIME / "mpc1000-a01", "verify", target,
                                          RUST_FIXTURES / f"{reference}.wav"]))
        return f"{test_summary} All {len(outcomes)} rendered WAVs match their emulator references sample for sample."

    def strike(self, source):
        target = self.run / f"strike-{secrets.token_hex(6)}.wav"
        self.command([RUNTIME / "mpc1000-a01", "render", source, target])
        return f"rendered/{target.name}"

    def firmware_checks(self):
        run = Path(tempfile.mkdtemp(prefix="replay-", dir=self.run))
        card = run / "probe.img"
        with gzip.open(RUNTIME / "probe.img.gz", "rb") as archive, card.open("wb") as disk:
            shutil.copyfileobj(archive, disk)
        standard = run / "standard"
        load = "press 0 2;wait 7000000;padhit 2;release 0 2;wait 30000000"
        program = "press 0 2;wait 7000000;padhit 7;release 0 2;wait 20000000"
        assign = f"{load};tap 2 3;dump keep;tap 2 4;tap 0 5;{program};padhit 1;tap 0 1;wheel 1 1;dump program;tap 0 5"
        emulator = [RUNTIME / "mpc2500emu_hl", "--direct", "--model", "mpc1000", "--firmware", FIRMWARE]
        self.command(emulator + [
            "--card", card, "--exp", standard, "1000000000",
            f"probe=dump main;{load};dump load;audio 1;press 2 4;wait 22000000;release 2 4;audiosave preview;audio 0",
            f"assigned={assign};audio 1;padhit 1;audiosave pad1;audio 1;padhit 4;audiosave pad4;audio 0",
        ])
        self.command([PYTHON, RUNTIME / "verify_capture.py", standard])

        source = run / "TAIL2.WAV"
        shutil.copyfile(RUST_FIXTURES / "end-fade.wav", source)
        card = run / "tail.img"
        self.command([PYTHON, RUNTIME / "mkfat16.py", card, "64", source])
        fade = run / "fade"
        self.command(emulator + [
            "--card", card, "--exp", fade, "1000000000",
            f"a01={assign};audio 1;padhit 1;wait 18000000;audiosave pad1;audio 0",
        ])
        tail = fade / "a01_pad1.wav"
        reference = RUST_FIXTURES / "end-fade-reference.wav"
        if tail.read_bytes() != reference.read_bytes():
            raise RuntimeError("The fresh MPC1000 fade capture differs from the saved reference.")
        shutil.copyfile(tail, self.run / "fresh-fade.wav")
        return "Stock OS 2.13 rebooted. CompactFlash preview, pad A01, unassigned-pad silence and the end-fade capture matched."

    def compare(self, candidate):
        result = subprocess.run(
            [PYTHON, RUNTIME / "compare_wav.py", LIVE_REFERENCE, candidate],
            capture_output=True, text=True, timeout=30,
        )
        if result.returncode not in (0, 1):
            raise RuntimeError((result.stderr or result.stdout).strip())
        report = json.loads(result.stdout)
        if report["identical"]:
            return f'{report["reference_frames"]:,} stereo frames match the Live III Audio Mixdown.'
        first = report["first_differing_word"]
        summary = f'{report["differing_words_in_overlap"]:,} sample words differ. '
        if first:
            side = ("left", "right")[first["channel"]]
            summary += f'First difference at frame {first["frame"]:,}, {side} channel. '
        return summary + f'{report["reference_frames"]:,} reference frames and {report["candidate_frames"]:,} candidate frames.'

    def open_native(self, name, command, env=None):
        if name in self.native and self.native[name].poll() is None:
            return "The emulator is already running."
        log = self.run / f"{name}.log"
        with log.open("wb") as output:
            self.native[name] = subprocess.Popen(
                command, cwd=self.run, env=env, stdin=subprocess.DEVNULL,
                stdout=output, stderr=subprocess.STDOUT, start_new_session=True,
            )
        try:
            result = self.native[name].wait(timeout=1.5)
        except subprocess.TimeoutExpired:
            return "The emulator started. Follow the steps below in its window."
        raise RuntimeError(f"Emulator exited with status {result}. {log.read_text(errors='replace')[-1400:]}")

    def open_mpc1000(self):
        card = self.run / "mpc1000-card.img"
        if not card.is_file():
            with gzip.open(RUNTIME / "probe.img.gz", "rb") as archive, card.open("wb") as disk:
                shutil.copyfileobj(archive, disk)
        surface = RUNTIME / "surface"
        return self.open_native("mpc1000", [
            RUNTIME / "mpc2500emu", "--direct", "--model", "mpc1000",
            "--firmware", FIRMWARE, "--card", card,
            "--skin", surface, "--keymap", surface / "panel-map.txt",
        ])

    def open_live(self):
        if "live" in self.native and self.native["live"].poll() is None:
            return "The Live III emulator is already running."
        usb = self.run / "live-usb.img"
        live = RUNTIME / "live"
        if not usb.is_file():
            shutil.copyfile(live / "transfer.img", usb)
        return self.open_native("live", [live / "launch.sh", usb, self.run / "live-serial.log"])

    def guest_export(self):
        if "live" in self.native and self.native["live"].poll() is None:
            raise RuntimeError("Close the Live III emulator window after exporting DEMO.WAV.")
        usb = self.run / "live-usb.img"
        if not usb.is_file():
            raise RuntimeError("Open the Live III emulator and export DEMO.WAV first.")
        target = self.run / "guest-export.wav"
        target.write_bytes(usb_mixdown(usb))
        return self.compare(target)

    def start(self, action):
        with self.lock:
            if self.jobs.get(action, {}).get("state") == "running":
                return
            self.jobs[action] = {"state": "running", "message": "Running…"}

        def worker():
            try:
                message = self.actions[action]()
                state = "done"
            except (ValueError, OSError, RuntimeError, subprocess.TimeoutExpired) as exc:
                message, state = str(exc), "error"
            with self.lock:
                self.jobs[action] = {"state": state, "message": message}

        threading.Thread(target=worker, daemon=True).start()


class Handler(BaseHTTPRequestHandler):
    def route(self):
        path = urlsplit(self.path).path
        return path[len(self.server.prefix):] if path.startswith(self.server.prefix) else None

    def response(self, data, content_type="application/json", status=200):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.end_headers()
        self.wfile.write(data)

    def json(self, body, status=200):
        self.response(json.dumps(body).encode(), status=status)

    def do_GET(self):
        route = self.route()
        demo = self.server.demo
        if route == "api/status":
            with demo.lock:
                self.json({"jobs": demo.jobs, "run": str(demo.run)})
            return
        path = STATIC.get(route)
        if route and re.fullmatch(r"rendered/[-a-z0-9]+\.wav", route):
            path = demo.run / Path(route).name
        if not path or not path.is_file():
            self.send_error(404)
            return
        content_type = mimetypes.guess_type(path.name)[0] or "application/octet-stream"
        if path.suffix == ".wav":
            content_type = "audio/wav"
        data = path.read_bytes()
        request = self.headers.get("Range", "")
        match = re.fullmatch(r"bytes=(\d+)-(\d*)", request) if path.suffix == ".wav" else None
        if match:
            start = int(match[1])
            end = min(int(match[2]) if match[2] else len(data) - 1, len(data) - 1)
            if start <= end:
                self.send_response(206)
                self.send_header("Content-Type", content_type)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
                self.send_header("Content-Length", str(end - start + 1))
                self.end_headers()
                self.wfile.write(data[start:end + 1])
                return
            self.send_error(416)
            return
        self.response(data, content_type)

    def do_POST(self):
        route = self.route()
        if self.headers.get("Origin") not in (None, self.server.origin):
            self.send_error(403)
            return
        demo = self.server.demo
        action = route.removeprefix("api/run/") if route else ""
        if route and route.startswith("api/run/") and action in demo.actions:
            demo.start(action)
            self.json({"started": action}, 202)
        elif route and route.startswith("api/strike/") and route.split("/")[-1] in FIXTURES:
            try:
                source = FIXTURES[route.split("/")[-1]][0]
                self.json({"path": demo.strike(RUST_FIXTURES / f"{source}.wav")})
            except (OSError, RuntimeError, subprocess.TimeoutExpired) as exc:
                self.json({"error": str(exc)}, 400)
        elif route in ("api/compare", "api/play-file"):
            try:
                comparing = route == "api/compare"
                limit = 4_000_000 if comparing else 24_000_000
                size = int(self.headers.get("Content-Length", "0"))
                if not 44 <= size <= limit:
                    raise ValueError(f"Choose a WAV file no larger than {limit // 1_000_000} MB.")
                path = demo.run / f"candidate-{secrets.token_hex(6)}.wav"
                path.write_bytes(self.rfile.read(size))
                self.json({"message": demo.compare(path)} if comparing else {"path": demo.strike(path)})
            except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as exc:
                self.json({"error": str(exc)}, 400)
        else:
            self.send_error(404)

    def log_message(self, *_args):
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", type=Path, required=True)
    args = parser.parse_args()
    args.state.mkdir(parents=True, exist_ok=True)
    run = Path(tempfile.mkdtemp(prefix="session-", dir=args.state))
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.demo = Demo(run)
        server.prefix = "/" + secrets.token_urlsafe(18) + "/"
        server.origin = f"http://127.0.0.1:{server.server_port}"
        url = server.origin + server.prefix
        print(url, flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()

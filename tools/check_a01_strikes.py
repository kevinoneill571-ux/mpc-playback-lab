#!/usr/bin/env python3
"""Recapture and compare the MPC1000 stock 2.13 scripted panel-strength sweep."""

import argparse
import csv
import hashlib
from pathlib import Path
import subprocess
from zipfile import ZipFile

from mkfat16 import build

FIRMWARE_HASH = "2ae1360da69db248003e313e6e487a329c735179fe918103a355157b24121f96"
PROBE = Path(__file__).resolve().parents[1] / "rust/fixtures/end-fade.wav"
LOAD = "press 0 2;wait 7000000;padhit 2;release 0 2;wait 30000000"
PROGRAM = "press 0 2;wait 7000000;padhit 7;release 0 2;wait 20000000"
ASSIGN = (
    f"{LOAD};tap 2 3;tap 2 4;tap 0 5;{PROGRAM};"
    "padhit 1;tap 0 1;wheel 1 1;dump program;tap 0 5"
)
FRAME_COUNT = 18667
TRIGGER_FRAME = 290


def digest(data):
    return hashlib.sha256(data).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("firmware_zip", type=Path)
    parser.add_argument("emulator", type=Path, help="path to the headless MPC emulator")
    parser.add_argument("renderer", type=Path, help="path to the Rust mpc1000-a01 executable")
    parser.add_argument("results", type=Path, help="a new directory for the captures and report")
    args = parser.parse_args()

    with ZipFile(args.firmware_zip) as archive:
        with archive.open("mpc1kv2.bin") as firmware_file:
            data = firmware_file.read(640573)
    if len(data) != 640572 or digest(data) != FIRMWARE_HASH:
        parser.error("the firmware member does not match the verified MPC1000 stock 2.13 image")

    results = args.results.resolve()
    results.mkdir()
    firmware = results / "mpc1kv2.bin"
    firmware.write_bytes(data)
    sample = results / "TAIL2.WAV"
    sample.write_bytes(PROBE.read_bytes())
    card = results / "probe.img"
    build(card, 64, [sample], label="MPC1000")
    captures = results / "captures"
    experiments = [
        f"v{value}=audio 1;padhit 1 {value};wait 18000000;audiosave pad1;audio 0"
        for value in range(1, 128)
    ]
    with (results / "emulator.log").open("w") as log:
        subprocess.run(
            [args.emulator.resolve(), "--direct", "--model", "mpc1000", "--firmware", firmware,
             "--card", card, "--exp", captures, "1000000000", f"PRELUDE={ASSIGN}", *experiments],
            stdout=log, stderr=log, check=True,
        )

    renderer = args.renderer.resolve()
    path = results / "rust.wav"
    mismatches = []
    with (results / "results.csv").open("w", newline="") as report:
        rows = csv.writer(report)
        rows.writerow(("scripted_panel_strength", "stereo_frames", "reference_wav_sha256", "identical"))
        for strength in range(1, 128):
            reference = captures / f"v{strength}_pad1.wav"
            subprocess.run(
                [renderer, "render", sample, path, "--trigger", str(TRIGGER_FRAME),
                 "--frames", str(FRAME_COUNT), "--strike", str(strength)],
                stdout=subprocess.DEVNULL, check=True,
            )
            original = reference.read_bytes()
            identical = path.read_bytes() == original
            rows.writerow((strength, FRAME_COUNT, digest(original), identical))
            if not identical:
                mismatches.append(strength)
                subprocess.run([renderer, "verify", path, reference], check=False)
    if mismatches:
        raise SystemExit(f"Mismatching panel strengths: {mismatches}")
    print(f"127/127 exact WAV matches, {FRAME_COUNT:,} stereo frames per capture.")


if __name__ == "__main__":
    main()

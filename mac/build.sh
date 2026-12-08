#!/bin/bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
if (( $# != 2 )); then
    echo "Usage: $0 /path/to/prepared-workspace /path/to/MPC\ Playback\ Lab.app" >&2
    exit 2
fi
workspace="$(cd "$1" && pwd)"
destination="$2"
if [[ -e "$destination" ]]; then
    echo "Destination already exists. Choose a new app path." >&2
    exit 1
fi

work="$workspace/work"
stage="$(mktemp -d "$work/mpc-app-build.XXXXXXXX")"
app="$stage/MPC Playback Lab.app"
contents="$app/Contents"
resources="$contents/Resources"
runtime="$resources/runtime"
live="$runtime/live"
mkdir -p "$contents/MacOS" "$contents/Frameworks" "$runtime/python/bin" "$runtime/python/lib" "$live"

cp "$repo/mac/Info.plist" "$contents/"
cp -R "$repo/dashboard" "$resources/"
cp -R "$repo/fixtures" "$resources/"
cp -R "$repo/rust/fixtures" "$resources/rust-fixtures"
cp "$workspace/outputs/MPC1000-A01-Rust-v0.2-source.zip" "$workspace/outputs/MPC1000-simulator-source.zip" "$resources/fixtures/"

export CLANG_MODULE_CACHE_PATH="$work/mpc-app-build-swift-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
swiftc -target arm64-apple-macosx26.0 -module-cache-path "$CLANG_MODULE_CACHE_PATH" "$repo/mac/main.swift" -o "$contents/MacOS/MPCPlaybackLab"

python_prefix="$(python3 -c 'import sys; print(sys.base_prefix)')"
python_version="$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
cp "$python_prefix/Python3" "$runtime/python/"
cp "$python_prefix/bin/python$python_version" "$runtime/python/bin/python3"
python3 - "$python_prefix" "$runtime/python" "$python_version" <<'PYTHON'
from pathlib import Path
import shutil
import sys
source, target = map(Path, sys.argv[1:3])
stdlib = Path("lib") / ("python" + sys.argv[3])
shutil.copytree(source / stdlib, target / stdlib, symlinks=True, copy_function=shutil.copy,
                ignore=shutil.ignore_patterns("site-packages", "__pycache__", "test", "tests"))
shutil.copytree(source / "Resources", target / "Resources", symlinks=True, copy_function=shutil.copy)
PYTHON
"$runtime/python/bin/python3" -IB -c 'import socket, gzip, struct, ssl'

export CARGO_TARGET_DIR="$stage/rust-target"
cargo build --release --locked --offline --manifest-path "$repo/rust/Cargo.toml"
cp "$CARGO_TARGET_DIR/release/mpc1000-a01" "$runtime/"
cargo test --release --locked --offline --no-run --message-format=json \
    --manifest-path "$repo/rust/Cargo.toml" >"$stage/test-binaries.json"
reference_test="$(python3 - "$stage/test-binaries.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as events:
    for event in events:
        value = json.loads(event)
        if value.get("target", {}).get("kind") == ["test"] and value.get("executable"):
            print(value["executable"])
            break
    else:
        raise SystemExit("Could not locate the compiled reference test runner")
PY
)"
cp "$reference_test" "$runtime/mpc1000-a01-tests"

ditto "$work/sdl2/SDL2.framework" "$contents/Frameworks/SDL2.framework"
cp -R "$repo/emulator/emu" "$stage/emu"
make -C "$stage/emu" -j2 hl mpc2500emu \
    SDL_CF="-I\"$contents/Frameworks/SDL2.framework/Headers\"" \
    SDL_LD="-F\"$contents/Frameworks\" -framework SDL2 -Wl,-rpath,@executable_path/../../Frameworks" \
    CFLAGS="-O3"
cp "$stage/emu/mpc2500emu" "$stage/emu/mpc2500emu_hl" "$runtime/"
cp "$repo/emulator/verify_capture.py" "$repo/tools/mkfat16.py" "$repo/tools/compare_wav.py" "$runtime/"
cp "$repo/emulator/probe.img.gz" "$work/mpc1000-firmware/mpc1kv2.bin" "$runtime/"
cp -R "$repo/emulator/surface" "$runtime/"
cp "$repo/emulator/LICENSE" "$repo/emulator/THIRD-PARTY-NOTICES.md" "$runtime/"

qemu="$work/qemu-full/qemu-portable"
qemu_img="$qemu/bin/qemu-img"
guest="$work/qengine-build"
instance="$guest/instances/mpc-live-iii-3.10.1"
ditto "$qemu" "$live/qemu"
cp "$guest/vmlinuz-generic-arm64" "$live/vmlinuz"
cp "$guest/initrd-generic-arm64" "$live/initrd"
"$qemu_img" convert -f raw -O qcow2 -c "$instance/rootfs.img" "$live/rootfs.qcow2"
"$qemu_img" convert -f raw -O qcow2 -c "$instance/data_disk.img" "$live/data.qcow2"
cp "$work/transfer.img" "$live/"
cp "$repo/mac/run-live.sh" "$live/launch.sh"
python3 - "$instance/rootfs.img" >"$live/root.uuid" <<'PY'
import sys
import uuid
with open(sys.argv[1], "rb") as image:
    image.seek(1024 + 56)
    if image.read(2) != b"\x53\xef":
        raise SystemExit("Invalid Live III firmware filesystem superblock")
    image.seek(1024 + 104)
    print(uuid.UUID(bytes=image.read(16)))
PY

# Preserve the copied QEMU hypervisor entitlement while signing the local app.
codesign --force --deep --sign - --preserve-metadata=entitlements "$app"
codesign --verify --deep --strict "$app"
mv "$app" "$destination"
printf '%s\n' "$destination"

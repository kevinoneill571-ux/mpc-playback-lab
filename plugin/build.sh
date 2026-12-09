#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
if [ "$#" -ne 3 ]; then
    echo "Usage: $0 /path/to/AudioUnitSDK /path/to/build-directory /path/to/MPC1000\\ A01.component" >&2
    exit 2
fi
sdk="$(cd "$1" && pwd)"
mkdir -p "$2"
build="$(cd "$2" && pwd)"
component="$3"
if [ -e "$component" ]; then
    echo "Choose a fresh bundle destination." >&2
    exit 1
fi
mkdir -p "$component/Contents/MacOS" "$component/Contents/Resources"
export CARGO_TARGET_DIR="$build/rust-target"
cargo rustc --locked --offline --release --lib --features audio-unit \
    --manifest-path "$root/rust/Cargo.toml" -- --crate-type staticlib
lib="$(find "$CARGO_TARGET_DIR/release" -name 'libmpc1000_a01*.a' -print | head -1)"
sdk_objects=()
for source in "$sdk"/src/AudioUnitSDK/*.cpp; do
    object="$build/$(basename "$source" .cpp).o"
    sdk_objects+=("$object")
    clang++ -std=c++23 -arch arm64 -mmacosx-version-min=15.0 -O2 -fvisibility=hidden \
        -I"$sdk/include" -c "$source" -o "$object"
done
clang++ -std=c++23 -arch arm64 -mmacosx-version-min=15.0 -fobjc-arc -O2 -fvisibility=hidden \
    -I"$sdk/include" -c "$root/plugin/MPCSampler.mm" -o "$build/MPCSampler.o"
clang++ -bundle -arch arm64 -mmacosx-version-min=15.0 -o "$component/Contents/MacOS/MPC1000A01" \
    "$build/MPCSampler.o" "${sdk_objects[@]}" "$lib" -framework AppKit -framework AudioToolbox \
    -framework AudioUnit -framework CoreAudio -framework CoreMIDI -framework UniformTypeIdentifiers
cp "$root/plugin/Info.plist" "$component/Contents/"
cp "$root/rust/fixtures/probe.wav" "$component/Contents/Resources/A01 Probe.wav"
cp "$sdk/LICENSE.txt" "$component/Contents/Resources/AudioUnitSDK-LICENSE.txt"
codesign --force --sign - "$component"
codesign --verify --strict "$component"

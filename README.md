# MPC Playback Lab

A standalone Apple Silicon macOS app that packages the MPC playback dashboard in a native window. The bundle runs on macOS 26 and carries its renderer, emulator executables, local runtime, reference audio and saved Live III one-pad project. The dashboard serves itself over an ephemeral loopback connection.

- **MPC1000 A01 in Rust.** Strike the pad, run the reference renders and tests, or audition a stereo 44.1 kHz PCM16 WAV of your own. A01 is the verified one-shot path with the measured attack and end fade.
- **MPC1000 firmware.** Open stock OS 2.13 in the SH7727 simulator or capture the CompactFlash preview, pad playback and end-fade case again.
- **Live III.** Start the prepared 3.10.1 guest, repeat the saved Onepad Audio Mixdown, or compare a complete WAV from a physical unit. The guest uses disposable system disk overlays and a writable copy of its transfer disk.

The app writes recordings, comparisons and logs under `~/Library/Application Support/MPC Playback Lab`. Closing the app stops its playback service. Emulator windows have their own process lifetime.

## Build the Ableton Live instrument

The Apple Silicon Audio Unit supports one-shot playback, up to 16 slices per audio file, and 16 pads on MIDI notes 36–51. The editor shows the waveform, supports manual markers and equal slicing, and lets you assign each pad individually or in order. Live stores the loaded sample and pad map in the set.

On macOS 15 or later, use Apple Command Line Tools, Rust, and the [Apple AudioUnit SDK](https://github.com/apple/AudioUnitSDK). Build from the repository root.

```sh
git clone https://github.com/apple/AudioUnitSDK.git /tmp/mpc-audio-unit-sdk
git -C /tmp/mpc-audio-unit-sdk checkout bd98b31feff57a15989fcfab4cd86dc63382b1ac
./plugin/build.sh /tmp/mpc-audio-unit-sdk /tmp/mpc-a01-build "/tmp/MPC1000 A01.component"
mkdir -p "$HOME/Library/Audio/Plug-Ins/Components"
ditto "/tmp/MPC1000 A01.component" "$HOME/Library/Audio/Plug-Ins/Components/MPC1000 A01.component"
auval -v aumu A001 MpLb
```

Enable Audio Units v2 in Live and place **MPC1000 A01** on a MIDI track. Click the device's wrench to open the editor. Drop a mono or stereo audio file up to 60 seconds on the waveform, or use **Load Audio…**. Common formats include WAV, AIFF, FLAC, MP3 and M4A. **Float Waveform** opens the same waveform in a window that stays visible when switching to a sample browser such as Splice Desktop. Drops work when the source provides a local audio file or a macOS file promise. Loading a new sample starts a fresh slice map. Click the waveform to split at a marker or Option-click a marker to remove it. For equal divisions, choose a slice count, click **Equal Slices** and then **Assign in Order**.

Run the Rust reference tests with `cargo test --manifest-path rust/Cargo.toml --all-features --locked`. The validated 44.1 kHz comparisons cover the A01 playback path. The chop workflow uses that renderer on each selected region.

## Build the local application

Run this from the source repository with the existing Codex workspace prepared as in the earlier demo. Building uses Apple Command Line Tools and a stable Rust toolchain. The produced app has those runtime dependencies bundled and opens from Finder on the tested Mac.

```sh
./mac/build.sh "/path/to/workspace" "/path/to/MPC Playback Lab.app"
```

The builder takes the local OS images, portable QEMU, SDL2, and existing source archives from the workspace. The app is ad hoc signed for local use. Firmware, virtual disks, generated binaries and the app bundle are outside Git. The Rust implementation and its test fixtures, the modified MIT C emulator and its notices, the dashboard, and the macOS packaging source are in this repository.

The MPC1000 C baseline is pinned to `9e6d60f0549c47f8c2d0b19b1aa64f7bce9010e4`. The Live III guest comes from the prepared QEngine environment. The bundled comparisons use digital emulator references. Parity with a physical device and the wider set of firmware behaviors require separate measurements.

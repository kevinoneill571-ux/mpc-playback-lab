# MPC1000 A01 in Rust

This crate implements the measured stock OS 2.13 A01 path for one stereo one-shot at 44.1 kHz, with tuning at zero, default pad and mixer settings, and the headless emulator's scripted pad strike at velocity 100. The voice uses integer math for the two attack ramps, steady gain, the end fade and main stereo output quantization. It renders from the input WAV without running the emulator or reading a capture during playback. The library exposes a pad trigger and a per-frame renderer. The CLI supplies capture timing and WAV I/O.

## Reproduce the original capture

Run from the extracted directory using a stable Rust toolchain. The crate has no external dependencies.

```sh
cargo test --locked --offline
cargo run --locked --offline -- render fixtures/probe.wav rust-a01.wav --trigger 290 --frames 6667
cargo run --locked --offline -- verify rust-a01.wav fixtures/a01-reference.wav
cmp rust-a01.wav fixtures/a01-reference.wav
```

The original WAV matches all 6,667 stereo frames, including silence and both channels. The output format is signed 24-bit stereo PCM at 44,100 Hz. `--trigger 290` reproduces the reference capture's offset in output frames. Set `--trigger` and `--frames` explicitly when comparing another capture. With neither option, the CLI renders from frame zero for the input duration. Input is signed 16-bit stereo PCM at 44,100 Hz.

The Rust output and the original emulator capture have SHA-256 `9e45534a8109954f56617eb248eba5b8b13de116c31871d18c63e41967fa7f81`.

## Reproduce the end fade

The sustained reference has source audio in both channels through its last frame. Generate the matching output with the same capture offset and length.

```sh
cargo run --locked --offline -- render fixtures/end-fade.wav rust-end-fade.wav --trigger 290 --frames 18667
cargo run --locked --offline -- verify rust-end-fade.wav fixtures/end-fade-reference.wav
cmp rust-end-fade.wav fixtures/end-fade-reference.wav
```

The firmware applies a descending voice envelope and a separate mixer ramp in 32-frame blocks. The voice envelope reduces its fixed-point target at each block and interpolates within it. The mixer updates its quantized gain every two frames. Depending on the scheduling of the voice release, the two ramps can start on different blocks. The short fixture overlaps the attack and release and retains nonzero output through its final source frame.

## Verification fixtures

The capture references came from the stock 2.13 OS running in the SH7727 emulator. WAV samples were captured at the emulated main stereo transmit FIFO before the codec. All source signals are synthetic. A01 was assigned in the Program screen and played from Main.

| Input | Emulator capture | Exact comparison |
| --- | --- | --- |
| `probe.wav` | `a01-reference.wav` | 6,667 stereo frames and identical WAV bytes |
| `attack.wav` | `attack-reference.wav` | 7,333 stereo frames with transients during startup |
| `amplitude-sweep.wav` | `amplitude-sweep-reference.wav` | 68,000 stereo frames, including all 65,536 signed PCM16 values in each channel and a silent tail |
| `end-fade.wav` | `end-fade-reference.wav` | 18,667 stereo frames, with 8,224 active input frames and the voice release starting one block before the mixer ramp |
| `end-fade-together.wav` | `end-fade-together-reference.wav` | 18,667 stereo frames, with 8,441 active input frames and both ramps starting in the same block |
| `short-end-fade.wav` | `short-end-fade-reference.wav` | 18,667 stereo frames. The final source frame produces PCM24 values 10,125 left and −10,125 right, followed by exact silence |

The attack coefficients were checked against SH3-DSP register traces of the running stock OS. The PCM comparator checks both channels and fails on the first differing sample. A test confirms that flipping one bit fails the comparison.

The release arithmetic follows DSP register traces. The timing model approximates the control poll period and phase observed for the scripted pad strike. The tests establish exact output for the included captures. Arbitrary control-poll phases, other velocity and mixer settings, looping, overlapping strikes, and physical-unit parity remain unverified. No vendor or partner source code is used.

## Scripted panel strength

Use `--strike 32` to render a soft hit using the reference emulator's panel units. The previous default stays at 100. The clean-room behavioral model uses the measured pad-ADC-to-voice-level calibration with fixed-point attack interpolation and release arithmetic. This is the default program's response to the emulator's synthetic pad input. MIDI velocities and physical pad force have their own input mappings.

The supplied stock 2.13 archive was used to capture every scripted hit from 1 through 127 with the same 8,224-frame stereo one-shot. The test checks all 18,667 frames of each capture, including silence, startup and release. Strengths 1–4 produced silence and the measured gain saturated from 88 through 127.

Build the headless emulator using `make -C emulator/emu hl` from the repository root. Build the Rust renderer with `cargo build --release --locked --offline --manifest-path rust/Cargo.toml`. Then run from the repository root:

```sh
python3 tools/check_a01_strikes.py /path/to/stock-update.zip \
  emulator/emu/mpc2500emu_hl rust/target/release/mpc1000-a01 /path/to/new-run
```

Keep the reference plan indexed by firmware digest, board model, playback route, source sample, input controls and capture settings. Expand the matrix to MIDI input, trim and loop modes, pitch, panning, program layers, mixing and effects as separate routes. The current verified scope is stock 2.13, A01, default Program01 controls and stereo digital output in the reference emulator.

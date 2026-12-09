# MPC1000 firmware reference

## Identity

The supplied update contains `mpc1kv2.bin`, 640,572 bytes. Its SHA-256 is `2ae1360da69db248003e313e6e487a329c735179fe918103a355157b24121f96`. It matches the stock 2.13 update previously booted by this project. The flat flash image has the MPC1000 boot signature at 0x20 and the OS header at 0x10000. The release notes and update instructions in the archive describe the vendor update. The reference workflow boots a virtual unit.

The MPC1000 service manual identifies the CPU as a Renesas HD6417727F160. It uses the 32-bit SuperH SH3-DSP instruction set. This repository has an MPC1000 board profile in a derivative of the MIT C MPC2500 emulator. It executes the supplied image through boot and the reference audio paths, with approximate peripheral timing.

## Board and feature map

| Service manual pages | Hardware or feature | Reference implementation and evidence |
| --- | --- | --- |
| 3, 10, 17, 20 | SH7727 CPU, SDRAM and Fujitsu NOR flash | `emulator/emu/sh3.c`, `dsp.c`, `board.c`, `flash.c` and `fwload.c`. Boots stock 2.13 with the default 16 MB. |
| 17, 20 | CompactFlash and 240 × 64 LCD | `ata.c` and `lcd.c`. The guest opens Load, reads a FAT16 card, previews a WAV and assigns it in Program. The LCD uses an approximate character generator. |
| 19 | Pad multiplexers, buttons and wheel | `panel.c` and `soc.c`. All 16 pad numbers were exercised in Program mode. The new sweep covers A01 under the emulator's synthetic ADC input. |
| 18, 22 | AD1839 codec, CS8427 digital interface and analog output circuitry | `soc.c` and `audio.c` capture the firmware's main stereo stream before the codec. The Rust core recreates tested samples at that boundary. The codec, physical S/PDIF behavior and analog circuit still require separate validation. |

The C front panel is a development surface. Its case, controls and display have yet to be checked for visual parity against the physical unit.

## Reusable verification

Capture with a pinned firmware digest, board revision, input event, sample digest and program state. Record the boundary being compared and the full frame count. Keep trace analysis and measured behavior documented separately from implementation and score each route on original firmware, Rust, and physical hardware.

For this release, the golden sweep uses stock Program01, stereo A01, unity pitch, default velocity sensitivity and the synthetic TAIL2.WAV sample. The 24-bit stereo PCM stream runs at 44.1 kHz. The same scripted trigger starts each 18,667-frame capture at a 290-frame reference offset. The WAV files and their manifest verify this route without requiring physical hardware.

Future coverage needs independently measured trim, loop, MIDI, pitch, pan, layer, voice allocation, mixer and effect routes. Parameter boundary tests and firmware branch coverage are separate evidence. A hardware capture is required to validate emulator timing and sample parity on the real unit. The macOS Audio Unit uses the Rust A01 renderer for playback and adds sample chopping in the host. Cross-building the renderer for the original processor remains unverified.

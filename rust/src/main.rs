use mpc1000_a01::{capture_with_strike, wav, PadStrike};
use std::env;
use std::error::Error;
use std::fs::{self, File};
use std::io::BufWriter;
use std::process::ExitCode;

const USAGE: &str = "Usage:
  mpc1000-a01 render INPUT.wav OUTPUT.wav [--trigger N] [--frames N] [--strike N]
  mpc1000-a01 verify RENDERED.wav REFERENCE.wav

INPUT is stereo 44.1 kHz PCM16. Output is stereo 44.1 kHz PCM24.
The default trigger is frame 0 and the default duration covers the full sample.
Strike strength is in reference emulator panel units, 0–127 (default 100).";

fn run() -> Result<(), Box<dyn Error>> {
    let args: Vec<_> = env::args().skip(1).collect();
    match args.as_slice() {
        [] => Err(USAGE.into()),
        [arg] if arg == "--help" || arg == "-h" => {
            println!("{USAGE}");
            Ok(())
        }
        [command, rendered, reference] if command == "verify" => {
            let frames = wav::compare_capture(&fs::read(rendered)?, &fs::read(reference)?)?;
            println!("{frames} stereo frames match exactly ({} PCM samples).", frames * 2);
            Ok(())
        }
        [command, input, output, options @ ..] if command == "render" => {
            let mut trigger: usize = 0;
            let mut frames = None;
            let mut strike = PadStrike::REFERENCE;
            for pair in options.chunks(2) {
                match pair {
                    [flag, value] if flag == "--trigger" => trigger = value.parse()?,
                    [flag, value] if flag == "--frames" => frames = Some(value.parse()?),
                    [flag, value] if flag == "--strike" => {
                        strike = PadStrike::new(value.parse()?).ok_or("strike must be in 0–127")?;
                    }
                    _ => return Err(format!("Invalid render options.\n{USAGE}").into()),
                }
            }
            let sample = wav::read_input(&fs::read(input)?)?;
            let frames = match frames {
                Some(frames) => frames,
                None => trigger
                    .checked_add(sample.len())
                    .ok_or("frame count overflow")?,
            };
            if frames > (u32::MAX as usize - 36) / 6 {
                return Err("capture exceeds the RIFF size limit".into());
            }
            let writer = BufWriter::new(File::create(output)?);
            wav::write_capture(writer, capture_with_strike(&sample, trigger, frames, strike))?;
            println!("Rendered {frames} stereo frames to {output}.");
            Ok(())
        }
        _ => Err(USAGE.into()),
    }
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

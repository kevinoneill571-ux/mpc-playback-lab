use crate::{InputFrame, OutputFrame};
use std::io::{self, Write};

const RATE: u32 = 44_100;
const CHANNELS: u16 = 2;
const MISSING_CHUNK: &str = "missing WAV format or data chunk";

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn le16(data: &[u8]) -> u16 {
    u16::from_le_bytes(data[..2].try_into().unwrap())
}

fn le32(data: &[u8]) -> u32 {
    u32::from_le_bytes(data[..4].try_into().unwrap())
}

fn pcm_payload(wav: &[u8], sample_bytes: u16) -> io::Result<&[u8]> {
    if wav.len() < 12 || &wav[..4] != b"RIFF" || &wav[8..12] != b"WAVE" {
        return Err(invalid("expected a RIFF/WAVE file"));
    }
    let riff_len = le32(&wav[4..]) as usize;
    let mut chunks = wav
        .get(8..)
        .and_then(|content| content.get(4..riff_len))
        .ok_or_else(|| invalid("truncated RIFF/WAVE file"))?;
    let mut format = None;
    let mut data = None;
    while !chunks.is_empty() {
        let header = chunks
            .get(..8)
            .ok_or_else(|| invalid("truncated WAV chunk header"))?;
        let len = le32(&header[4..]) as usize;
        let body = &chunks[8..];
        let payload = body
            .get(..len)
            .ok_or_else(|| invalid("truncated WAV chunk"))?;
        match &header[..4] {
            b"fmt " => format = Some(payload),
            b"data" => data = Some(payload),
            _ => (),
        }
        chunks = &body[len..];
        if len % 2 == 1 {
            chunks = chunks
                .get(1..)
                .ok_or_else(|| invalid("missing WAV chunk padding"))?;
        }
    }
    let format = format.ok_or_else(|| invalid(MISSING_CHUNK))?;
    let data = data.ok_or_else(|| invalid(MISSING_CHUNK))?;
    let frame_bytes = CHANNELS * sample_bytes;
    if format.len() < 16
        || le16(format) != 1
        || le16(&format[2..]) != CHANNELS
        || le32(&format[4..]) != RATE
        || le32(&format[8..]) != RATE * u32::from(frame_bytes)
        || le16(&format[12..]) != frame_bytes
        || le16(&format[14..]) != sample_bytes * 8
    {
        return Err(invalid(match sample_bytes {
            2 => "expected stereo 44.1 kHz PCM16 input",
            _ => "expected stereo 44.1 kHz PCM24 capture",
        }));
    }
    if data.len() % usize::from(frame_bytes) != 0 {
        return Err(invalid("WAV data contains an incomplete stereo frame"));
    }
    Ok(data)
}

pub fn read_input(wav: &[u8]) -> io::Result<Vec<InputFrame>> {
    Ok(pcm_payload(wav, 2)?
        .chunks_exact(4)
        .map(|f| {
            [
                i16::from_le_bytes([f[0], f[1]]),
                i16::from_le_bytes([f[2], f[3]]),
            ]
        })
        .collect())
}

fn pcm24(pcm: &[u8]) -> i32 {
    i32::from_le_bytes([0, pcm[0], pcm[1], pcm[2]]) >> 8
}

pub fn compare_capture(actual: &[u8], reference: &[u8]) -> io::Result<usize> {
    let actual = pcm_payload(actual, 3)?;
    let reference = pcm_payload(reference, 3)?;
    if actual.len() != reference.len() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "frame count differs: rendered {}, reference {}",
                actual.len() / 6,
                reference.len() / 6
            ),
        ));
    }
    for (sample, (actual, reference)) in actual
        .chunks_exact(3)
        .zip(reference.chunks_exact(3))
        .enumerate()
    {
        if actual != reference {
            let channel = if sample % 2 == 0 { "left" } else { "right" };
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "frame {} ({channel}) differs: rendered {}, reference {}",
                    sample / 2,
                    pcm24(actual),
                    pcm24(reference)
                ),
            ));
        }
    }
    Ok(actual.len() / 6)
}

pub fn write_capture(
    mut output: impl Write,
    frames: impl ExactSizeIterator<Item = OutputFrame>,
) -> io::Result<()> {
    let data_len = u32::try_from(frames.len())
        .ok()
        .and_then(|count| count.checked_mul(6))
        .filter(|len| *len <= u32::MAX - 36)
        .ok_or_else(|| invalid("capture exceeds the RIFF size limit"))?;

    output.write_all(b"RIFF")?;
    output.write_all(&(36 + data_len).to_le_bytes())?;
    output.write_all(b"WAVEfmt ")?;
    output.write_all(&16_u32.to_le_bytes())?;
    output.write_all(&1_u16.to_le_bytes())?;
    output.write_all(&CHANNELS.to_le_bytes())?;
    output.write_all(&RATE.to_le_bytes())?;
    output.write_all(&(RATE * 6).to_le_bytes())?;
    output.write_all(&6_u16.to_le_bytes())?;
    output.write_all(&24_u16.to_le_bytes())?;
    output.write_all(b"data")?;
    output.write_all(&data_len.to_le_bytes())?;

    for [left, right] in frames {
        let left = left.to_le_bytes();
        let right = right.to_le_bytes();
        output.write_all(&[left[0], left[1], left[2], right[0], right[1], right[2]])?;
    }
    output.flush()
}

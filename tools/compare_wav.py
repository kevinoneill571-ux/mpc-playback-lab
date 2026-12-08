#!/usr/bin/env python3
"""Compare the raw sample words of two little-endian WAV files."""

import argparse
from contextlib import ExitStack
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import struct
import sys


@dataclass(frozen=True)
class WaveFormat:
    encoding: str
    channels: int
    rate: int
    container_bits: int
    valid_bits: int
    channel_mask: int

    @property
    def frame_bytes(self):
        return self.channels * (self.container_bits // 8)


def read_format(data):
    if len(data) < 16:
        raise ValueError("truncated WAV format")
    kind, channels, rate, byte_rate, stride, bits = struct.unpack_from("<HHIIHH", data)
    valid_bits, mask = bits, 0
    if kind == 0xFFFE:
        if len(data) < 40 or struct.unpack_from("<H", data, 16)[0] < 22:
            raise ValueError("truncated extensible WAV format")
        valid_bits, mask, kind = struct.unpack_from("<HII", data, 18)
        if data[28:40] != bytes.fromhex("00001000800000aa00389b71"):
            raise ValueError("unsupported extensible WAV subtype")
    if kind == 1 and bits in (8, 16, 24, 32):
        encoding = "pcm"
    elif kind == 3 and bits in (32, 64) and valid_bits == bits:
        encoding = "ieee-float"
    else:
        raise ValueError("unsupported WAV encoding or sample width")
    fmt = WaveFormat(encoding, channels, rate, bits, valid_bits, mask)
    if channels == 0 or rate == 0 or not 0 < valid_bits <= bits:
        raise ValueError("invalid WAV format")
    if stride != fmt.frame_bytes or byte_rate != rate * stride:
        raise ValueError("inconsistent WAV block alignment or byte rate")
    return fmt


def locate_audio(stream):
    header = stream.read(12)
    if len(header) != 12 or header[:4] != b"RIFF" or header[8:] != b"WAVE":
        raise ValueError("expected little-endian RIFF/WAVE")
    end = 8 + struct.unpack_from("<I", header, 4)[0]
    file_end = stream.seek(0, 2)
    if not 12 <= end <= file_end:
        raise ValueError("invalid RIFF size")
    stream.seek(12)
    fmt = audio = None
    akai_metadata_size = 0
    while stream.tell() < end:
        if end - stream.tell() < 8:
            raise ValueError("truncated WAV chunk header")
        kind, size = struct.unpack("<4sI", stream.read(8))
        start = stream.tell()
        next_chunk = start + size + size % 2
        if next_chunk > end:
            # MPC 3.10.1 writes its atem chunk but omits it from RIFF's size.
            # Accept only an intact final data chunk with that exact difference.
            if (kind != b"data" or not akai_metadata_size
                    or next_chunk != file_end or end + akai_metadata_size != file_end):
                raise ValueError("WAV chunk exceeds RIFF bounds")
            end = file_end
        if kind == b"fmt ":
            if fmt is not None:
                raise ValueError("multiple WAV format chunks")
            fmt = read_format(stream.read(min(size, 40)))
        elif kind == b"data":
            if audio is not None:
                raise ValueError("multiple WAV data chunks")
            audio = (start, size)
        elif kind == b"atem":
            akai_metadata_size += next_chunk - start + 8
        stream.seek(next_chunk)
    if fmt is None or audio is None or audio[1] % fmt.frame_bytes:
        raise ValueError("missing WAV format or data, or incomplete frame")
    stream.seek(audio[0])
    return fmt, audio[1] // fmt.frame_bytes


def compare(reference, candidate):
    with ExitStack() as stack:
        streams = [stack.enter_context(path.open("rb")) for path in (reference, candidate)]
        (fmt, ref_frames), (other_fmt, candidate_frames) = map(locate_audio, streams)
        if fmt != other_fmt:
            raise ValueError("incompatible WAV formats: %s vs %s" % (fmt, other_fmt))
        width = fmt.container_bits // 8
        overlap = min(ref_frames, candidate_frames)
        digests = [hashlib.sha256(), hashlib.sha256()]
        first = None
        differing_words = 0
        for frame in range(0, overlap, 4096):
            byte_count = min(4096, overlap - frame) * fmt.frame_bytes
            left, right = (stream.read(byte_count) for stream in streams)
            if len(left) != byte_count or len(right) != byte_count:
                raise ValueError("WAV data was truncated during comparison")
            digests[0].update(left)
            digests[1].update(right)
            if left == right:
                continue
            for offset in range(0, byte_count, width):
                ref_word, candidate_word = left[offset:offset + width], right[offset:offset + width]
                if ref_word != candidate_word:
                    differing_words += 1
                    if first is None:
                        frame_offset, channel = divmod(offset // width, fmt.channels)
                        first = dict(frame=frame + frame_offset, channel=channel,
                                     reference=ref_word.hex(), candidate=candidate_word.hex())
        for stream, digest, frames in zip(streams, digests, (ref_frames, candidate_frames)):
            for frame in range(overlap, frames, 4096):
                byte_count = min(4096, frames - frame) * fmt.frame_bytes
                chunk = stream.read(byte_count)
                if len(chunk) != byte_count:
                    raise ValueError("WAV data was truncated during comparison")
                digest.update(chunk)
        return dict(
            identical=ref_frames == candidate_frames and differing_words == 0,
            format=vars(fmt), reference_frames=ref_frames, candidate_frames=candidate_frames,
            differing_words_in_overlap=differing_words,
            first_differing_word=first,
            first_unpaired_frame=overlap if ref_frames != candidate_frames else None,
            reference_audio_sha256=digests[0].hexdigest(),
            candidate_audio_sha256=digests[1].hexdigest(),
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()
    try:
        result = compare(args.reference, args.candidate)
    except (OSError, ValueError) as error:
        print(error, file=sys.stderr)
        return 2
    print(json.dumps(result, indent=2))
    return 0 if result["identical"] else 1


if __name__ == "__main__":
    sys.exit(main())

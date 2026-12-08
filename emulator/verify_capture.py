"""Check complete PCM captures against the stock 2.13 test fixture."""
import hashlib
import sys
import wave
from pathlib import Path

CAPTURES = {
    "probe_preview.wav": ("40d9d81e901c69ccb138a502677e29dbd3431109afb45165a29b52f8051ba744", (1497, 1997), (4680, 2680)),
    "assigned_pad1.wav": ("9e45534a8109954f56617eb248eba5b8b13de116c31871d18c63e41967fa7f81", (610, 1110), (4680, 2680)),
}


def verify(path, expected_hash, expected_starts, expected_lengths):
    with wave.open(str(path)) as audio:
        if (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) != (44100, 2, 3):
            raise SystemExit(f"{path.name} has an unexpected WAV format")
        pcm = audio.readframes(audio.getnframes())
    active_frames = [
        [frame for frame, start in enumerate(range(channel * 3, len(pcm), 6))
         if pcm[start:start + 3] != bytes(3)]
        for channel in range(2)
    ]
    if (tuple(len(frames) for frames in active_frames) != expected_lengths
            or tuple(frames[0] for frames in active_frames) != expected_starts):
        raise SystemExit(f"{path.name} mismatched the expected L/R onset or sample counts")
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if digest != expected_hash:
        raise SystemExit(f"{path.name} has an unexpected SHA-256: {digest}")
    print(f"{path.name} matches, including the 500-sample L/R onset interval")


if __name__ == "__main__":
    results = Path(sys.argv[1])
    for name, expectation in CAPTURES.items():
        verify(results / name, *expectation)
    with wave.open(str(results / "assigned_pad4.wav")) as unassigned:
        if any(unassigned.readframes(unassigned.getnframes())):
            raise SystemExit("Unassigned pad A04 produced audio")
    print("Unassigned pad A04 is silent")

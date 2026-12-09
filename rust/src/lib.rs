//! Single-voice MPC1000 A01 playback for the measured stock OS 2.13 settings.

mod fade;
#[cfg(feature = "audio-unit")]
mod audio_unit;
mod strike;
pub mod wav;

use fade::EndFade;
pub use strike::PadStrike;

pub type InputFrame = [i16; 2];
pub type OutputFrame = [i32; 2];

/// One-shot playback at 44.1 kHz. Output lanes are signed 24-bit PCM.
pub struct A01<'a> {
    sample: &'a [InputFrame],
    playback: Playback,
}

impl<'a> A01<'a> {
    pub fn new(sample: &'a [InputFrame]) -> Self {
        Self { sample, playback: Playback::new() }
    }

    /// Start the sample at its first frame, or restart a playing voice.
    pub fn trigger(&mut self) {
        self.trigger_with_strike(PadStrike::REFERENCE);
    }

    /// Start with the voice level produced by the reference panel profile.
    pub fn trigger_with_strike(&mut self, strike: PadStrike) {
        self.playback.trigger(self.sample.len(), strike);
    }

    /// Advance the voice by one frame. An inactive voice produces silence.
    pub fn next_frame(&mut self) -> OutputFrame {
        self.playback.next_frame(self.sample)
    }
}

struct Playback {
    playhead: usize,
    fade: EndFade,
    voice_level: i32,
}

impl Playback {
    fn new() -> Self {
        Self { playhead: usize::MAX, fade: EndFade::new(0), voice_level: 0 }
    }

    fn trigger(&mut self, frames: usize, strike: PadStrike) {
        self.voice_level = strike.voice_level();
        self.playhead = if self.voice_level == 0 { usize::MAX } else { 0 };
        self.fade = EndFade::new(frames);
    }

    fn next_frame(&mut self, sample: &[InputFrame]) -> OutputFrame {
        let Some(&frame) = sample.get(self.playhead) else {
            return [0, 0];
        };
        let gain = self.fade.voice_gain(self.playhead, self.voice_level, attack_gain);
        let mixer_gain = self.fade.mixer_gain(self.playhead);
        self.playhead += 1;
        frame.map(|sample| {
            // Signed shifts preserve SH3-DSP rounding toward -infinity.
            let voice = (i32::from(sample) * gain) >> 15;
            (voice * mixer_gain) >> 4
        })
    }
}

// The DSP multiplies the high word of each envelope endpoint by the
// strike level, then interpolates the products inside a 32-frame block.
fn attack_gain(frame: usize, level: i32) -> i32 {
    const ENVELOPE: [i32; 6] = [0, 0x61a8, 0x7fff, 0x7fff, 0x7fff, 0x7ffe];
    if frame < 2 {
        return 0;
    }
    let elapsed = frame - 1;
    let block = elapsed / 32;
    let start = ENVELOPE[block.min(5)] * level * 2;
    let end = ENVELOPE[(block + 1).min(5)] * level * 2;
    (start + ((end - start) >> 5) * (elapsed % 32) as i32) >> 16
}

/// Render through the same one-shot API used for interactive playback.
/// Trigger time is in output frames and is independent of the source WAV.
pub fn capture(
    sample: &[InputFrame],
    trigger_frame: usize,
    frames: usize,
) -> impl ExactSizeIterator<Item = OutputFrame> + '_ {
    capture_with_strike(sample, trigger_frame, frames, PadStrike::REFERENCE)
}

/// Render one scripted strike with an explicit panel strength.
pub fn capture_with_strike(
    sample: &[InputFrame],
    trigger_frame: usize,
    frames: usize,
    strike: PadStrike,
) -> impl ExactSizeIterator<Item = OutputFrame> + '_ {
    let mut pad = A01::new(sample);
    (0..frames).map(move |frame| {
        if frame == trigger_frame {
            pad.trigger_with_strike(strike);
        }
        pad.next_frame()
    })
}

//! Single-voice MPC1000 A01 playback for the measured stock OS 2.13 settings.

mod fade;
pub mod wav;

use fade::EndFade;

pub type InputFrame = [i16; 2];
pub type OutputFrame = [i32; 2];

/// One-shot playback at 44.1 kHz. Output lanes are signed 24-bit PCM.
pub struct A01<'a> {
    sample: &'a [InputFrame],
    playhead: usize,
    fade: EndFade,
}

impl<'a> A01<'a> {
    pub fn new(sample: &'a [InputFrame]) -> Self {
        Self {
            sample,
            playhead: sample.len(),
            fade: EndFade::new(sample.len()),
        }
    }

    /// Start the sample at its first frame, or restart a playing voice.
    pub fn trigger(&mut self) {
        self.playhead = 0;
        self.fade = EndFade::new(self.sample.len());
    }

    /// Advance the voice by one frame. An inactive voice produces silence.
    pub fn next_frame(&mut self) -> OutputFrame {
        let Some(&frame) = self.sample.get(self.playhead) else {
            return [0, 0];
        };
        let gain = self.fade.voice_gain(self.playhead, attack_gain);
        let mixer_gain = self.fade.mixer_gain(self.playhead);
        self.playhead += 1;
        frame.map(|sample| {
            // Signed shifts preserve SH3-DSP rounding toward -infinity.
            let voice = (i32::from(sample) * gain) >> 15;
            (voice * mixer_gain) >> 4
        })
    }
}

// The attack uses two 32-frame gain ramps. The trace shows a brief
// one-unit overshoot in the Q15 coefficient before it settles.
fn attack_gain(frame: usize) -> i32 {
    match frame {
        0..=1 => 0,
        2..=32 => ((frame as i32 - 1) * 0x030a_2ca5) >> 16,
        33..=64 => (0x6145_94b0 + (frame as i32 - 33) * 0x00f1_c362) >> 16,
        65..=129 => 32_638,
        _ => 32_637,
    }
}

/// Render through the same one-shot API used for interactive playback.
/// Trigger time is in output frames and is independent of the source WAV.
pub fn capture(
    sample: &[InputFrame],
    trigger_frame: usize,
    frames: usize,
) -> impl ExactSizeIterator<Item = OutputFrame> + '_ {
    let mut pad = A01::new(sample);
    (0..frames).map(move |frame| {
        if frame == trigger_frame {
            pad.trigger();
        }
        pad.next_frame()
    })
}

// The voice and mixer advance their gains on separate 32-frame block clocks.
const BLOCK: usize = 32;
const MIXER_LEVEL: i32 = 1448;
const MIXER_STEP: i32 = 2378;
const MIXER_BLOCKS: usize = 14;

pub(super) struct EndFade {
    voice_start: usize,
    mixer_start: usize,
    envelope: i32,
    next_envelope: i32,
}

impl EndFade {
    pub(super) fn new(sample_frames: usize) -> Self {
        let voice_start = voice_release_block(sample_frames);
        let envelope = match voice_start {
            64 => 0x7fff_ffff,
            96 => 0x7fff_8001,
            128 => 0x7fff_0003,
            _ => 0x7ffe_8005,
        };
        Self {
            voice_start,
            mixer_start: sample_frames.saturating_sub(442) / BLOCK * BLOCK,
            envelope,
            next_envelope: release_step(envelope),
        }
    }

    pub(super) fn voice_gain(
        &mut self,
        frame: usize,
        level: i32,
        attack_gain: impl FnOnce(usize, i32) -> i32,
    ) -> i32 {
        if frame <= self.voice_start {
            return attack_gain(frame, level);
        }
        // One frame of delay in the voice DSP pipeline. Shift both endpoints
        // before interpolating, as the firmware's fractional multiply does.
        let offset = frame - self.voice_start - 1;
        let within_block = offset % BLOCK;
        if offset != 0 && within_block == 0 {
            self.envelope = self.next_envelope;
            self.next_envelope = release_step(self.envelope);
        }
        let start = (self.envelope >> 16) * level * 2;
        let end = (self.next_envelope >> 16) * level * 2;
        (start + ((end - start) >> 5) * within_block as i32) >> 16
    }

    pub(super) fn mixer_gain(&self, frame: usize) -> i32 {
        if frame <= self.mixer_start {
            return 1447;
        }
        let offset = frame - self.mixer_start - 1;
        let block = offset / BLOCK;
        if block >= MIXER_BLOCKS {
            return 0;
        }
        let block_start = self.mixer_start + block * BLOCK;
        let full_gain = if block_start < 2 * BLOCK { 32_767 } else { 32_766 };
        let previous = (full_gain - MIXER_STEP * block as i32).max(0);
        let target = (previous - MIXER_STEP).max(0);

        // Quantize the signed increment before applying it to each frame pair.
        let old_gain = (previous * MIXER_LEVEL * 2) >> 16;
        let increment = ((target - previous) * MIXER_LEVEL * 2) >> 20;
        old_gain + increment * (1 + (offset % BLOCK / 2) as i32)
    }
}

fn release_step(envelope: i32) -> i32 {
    // Multiplication uses the signed high word of the difference from zero.
    envelope + ((-envelope) >> 16) * 32_766
}

fn voice_release_block(sample_frames: usize) -> usize {
    let lead = 486 + 44 * (sample_frames / 22_050);
    let threshold = sample_frames.saturating_sub(lead) as i128;
    let block = BLOCK as i128;
    let position = (threshold + block - 1) / block * block;

    // Approximate the control poll measured in the scripted emulator runs.
    // Units below are hundred-thousandths of a sample frame. Choose the first
    // poll whose last completed DSP block has reached the release position.
    const FRAME: i128 = 100_000;
    const POLL_INTERVAL: i128 = 4_408_584;
    const POLL_PHASE: i128 = 12_395_000;
    let elapsed = position * FRAME - POLL_PHASE;
    let polls = -(-elapsed).div_euclid(POLL_INTERVAL);
    let poll = POLL_PHASE + polls * POLL_INTERVAL;
    let observed_block = poll.div_euclid(block * FRAME) * block;
    // The first two blocks belong to the attack, even for short source WAVs.
    let voice_start = observed_block.clamp(2 * block, usize::MAX as i128);
    voice_start as usize
}

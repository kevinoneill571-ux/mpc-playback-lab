/// A scripted MPC1000 panel strike in the reference emulator's 0–127 units.
#[derive(Clone, Copy, Debug)]
pub struct PadStrike(u8);

impl PadStrike {
    pub const REFERENCE: Self = Self(100);

    pub fn new(strength: u8) -> Option<Self> {
        (strength < 128).then_some(Self(strength))
    }

    pub(super) fn voice_level(self) -> i32 {
        i32::from(VOICE_LEVEL_BYTES[usize::from(self.0)]) * 257
    }
}

// Measured via the reference emulator's panel ADC with the stock OS 2.13
// default Program01 velocity controls. Zero is the inactive panel state.
const VOICE_LEVEL_BYTES: [u8; 128] = [
    0, 0, 0, 0, 0, 4, 6, 7, 8, 9, 10, 12, 13, 14, 15, 17,
    18, 19, 20, 22, 23, 24, 26, 27, 28, 29, 31, 31, 33, 34, 35, 37,
    38, 40, 41, 42, 42, 44, 45, 47, 48, 49, 51, 52, 53, 54, 56, 56,
    58, 59, 61, 62, 63, 64, 65, 67, 68, 70, 70, 72, 73, 74, 75, 77,
    78, 79, 80, 82, 84, 87, 88, 89, 91, 93, 96, 98, 100, 103, 105, 108,
    109, 110, 113, 115, 118, 120, 123, 126, 127, 127, 127, 127, 127, 127, 127, 127,
    127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127,
    127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127,
];

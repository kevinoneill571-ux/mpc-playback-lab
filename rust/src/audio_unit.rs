//! Private C ABI for the AU wrapper. The host owns sample memory and
//! serializes all access to the voice.

use crate::{InputFrame, PadStrike, Playback};

#[no_mangle]
pub extern "C" fn mpc_a01_new() -> *mut Playback {
    Box::into_raw(Box::new(Playback::new()))
}

#[no_mangle]
pub unsafe extern "C" fn mpc_a01_delete(voice: *mut Playback) {
    drop(Box::from_raw(voice));
}

#[no_mangle]
pub unsafe extern "C" fn mpc_a01_trigger(voice: *mut Playback, frames: usize, strength: u8) {
    if let Some(strike) = PadStrike::new(strength) {
        (*voice).trigger(frames, strike);
    }
}

#[no_mangle]
pub unsafe extern "C" fn mpc_a01_next(
    voice: *mut Playback,
    input: *const InputFrame,
    frames: usize,
    output: *mut i32,
) {
    let sample = std::slice::from_raw_parts(input, frames);
    let frame = (*voice).next_frame(sample);
    std::ptr::copy_nonoverlapping(frame.as_ptr(), output, 2);
}

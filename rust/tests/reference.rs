use mpc1000_a01::{capture, capture_with_strike, wav, PadStrike};

fn assert_reference(input: &[u8], reference: &[u8], frames: usize) {
    let input = wav::read_input(input).unwrap();
    let mut rendered = Vec::new();
    wav::write_capture(&mut rendered, capture(&input, 290, frames)).unwrap();

    assert_eq!(wav::compare_capture(&rendered, reference).unwrap(), frames);
}

#[test]
fn original_a01_capture_matches_at_every_frame() {
    assert_reference(
        include_bytes!("../fixtures/probe.wav"),
        include_bytes!("../fixtures/a01-reference.wav"),
        6_667,
    );
}

#[test]
fn full_amplitude_sweep_matches_at_every_frame() {
    assert_reference(
        include_bytes!("../fixtures/amplitude-sweep.wav"),
        include_bytes!("../fixtures/amplitude-sweep-reference.wav"),
        68_000,
    );
}

#[test]
fn attack_capture_matches_at_every_frame() {
    assert_reference(
        include_bytes!("../fixtures/attack.wav"),
        include_bytes!("../fixtures/attack-reference.wav"),
        7_333,
    );
}

#[test]
fn comparison_detects_a_one_bit_change_in_the_right_channel() {
    let reference = include_bytes!("../fixtures/a01-reference.wav");
    let mut altered = reference.to_vec();
    altered[44 + 6 * 1_110 + 3] ^= 1;

    let error = wav::compare_capture(&altered, reference).unwrap_err();
    assert!(error.to_string().contains("frame 1110 (right) differs"));
}

#[test]
fn end_fade_with_voice_releasing_before_mixer_matches_at_every_frame() {
    assert_reference(
        include_bytes!("../fixtures/end-fade.wav"),
        include_bytes!("../fixtures/end-fade-reference.wav"),
        18_667,
    );
}

#[test]
fn end_fade_with_voice_and_mixer_releasing_together_matches_at_every_frame() {
    assert_reference(
        include_bytes!("../fixtures/end-fade-together.wav"),
        include_bytes!("../fixtures/end-fade-together-reference.wav"),
        18_667,
    );
}

#[test]
fn short_end_fade_matches_through_the_last_nonzero_output_frame() {
    let input = include_bytes!("../fixtures/short-end-fade.wav");
    let reference = include_bytes!("../fixtures/short-end-fade-reference.wav");
    let sample = wav::read_input(input).unwrap();

    assert_eq!(sample.len(), 256);
    assert_eq!(capture(&sample, 290, 546).last(), Some([10_125, -10_125]));
    assert_reference(input, reference, 18_667);
}

#[test]
fn soft_strike_matches_through_the_attack_and_fade() {
    let input = wav::read_input(include_bytes!("../fixtures/end-fade.wav")).unwrap();
    let reference = include_bytes!("../fixtures/strike-32-reference.wav");
    let strike = PadStrike::new(32).unwrap();
    let mut rendered = Vec::new();

    wav::write_capture(&mut rendered, capture_with_strike(&input, 290, 18_667, strike)).unwrap();
    assert_eq!(wav::compare_capture(&rendered, reference).unwrap(), 18_667);
}

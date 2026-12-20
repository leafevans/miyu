// SPDX-License-Identifier: MPL-2.0
//! Frame pacing helpers shared by the CPUI player worker.
//!
//! These mirror the pure helpers in `desktop/src/app.rs` so the CPUI frontend paces
//! emulation and audio exactly like the GPUI player: the handheld frame clock is
//! 59.7275 Hz, a 60 Hz tick rounds elapsed wall time to whole emulated frames, and the
//! audio resampler follows the measured emulated frame rate.

/// Handheld frame clock: 59.7275 Hz.
pub const FRAME_DURATION: f32 = 1.0 / 59.7275;
/// Worker wake cadence: 60 ticks per second. Emulated frames are rounded per tick.
pub const TICK_INTERVAL: f32 = 1.0 / 60.0;
const NORMAL_MAX_STEPS: u32 = 4;
const FAST_FORWARD_MAX_STEPS: u32 = 24;
/// Fast-forward multiplier bounds (mirrors `settings::MIN/MAX_FAST_FORWARD_SPEED`).
pub const MIN_FAST_FORWARD_SPEED: u32 = 2;
pub const MAX_FAST_FORWARD_SPEED: u32 = 10;

/// Emulation multiplier for the current fast-forward state.
pub fn effective_speed(fast_forward: bool, configured: u32) -> u32 {
    if fast_forward {
        configured.clamp(MIN_FAST_FORWARD_SPEED, MAX_FAST_FORWARD_SPEED)
    } else {
        1
    }
}

/// Frame work budget for one worker tick.
pub fn max_frames_per_tick(fast_forward: bool) -> u32 {
    if fast_forward {
        FAST_FORWARD_MAX_STEPS
    } else {
        NORMAL_MAX_STEPS
    }
}

/// Audio source frames consumed per output frame.
///
/// Once a stats window has measured the real emulated frame rate, follow it: the audio
/// thread then consumes exactly as many source frames as the core produces, regardless of
/// sub-percent drift between the worker tick, the core clock and the nominal multiplier.
pub fn playback_ratio(measured_fps: f32, nominal_ratio: f32) -> f32 {
    if measured_fps.is_finite() && measured_fps > 1.0 {
        measured_fps * FRAME_DURATION
    } else {
        nominal_ratio
    }
}

/// Snap accumulated wall time to whole emulated frames at the pacing interval.
///
/// Rounding to the nearest whole frame keeps one frame per tick, absorbs sub-millisecond
/// jitter without shifting the long-term cadence, and still catches up two frames after a
/// missed tick. The residual is clamped to half an interval so a long stall cannot bank a
/// burst of catch-up frames.
pub fn steps_for_tick(accumulator: &mut f32, interval: f32, max_steps: u32) -> u32 {
    if !interval.is_finite() || interval <= 0.0 {
        return 0;
    }
    let wanted = (*accumulator / interval + 0.5).floor();
    let steps = wanted.clamp(0.0, max_steps as f32) as u32;
    *accumulator -= steps as f32 * interval;
    let half = interval * 0.5;
    *accumulator = accumulator.clamp(-half, half);
    steps
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn effective_speed_only_scales_when_fast_forwarding() {
        assert_eq!(effective_speed(false, 3), 1);
        assert_eq!(effective_speed(true, 1), 2);
        assert_eq!(effective_speed(true, 3), 3);
        assert_eq!(effective_speed(true, 99), 10);
    }

    #[test]
    fn a_60_hz_tick_rounds_to_one_frame_and_keeps_the_handheld_cadence() {
        let mut accumulator = 0.0f32;
        let mut total = 0u32;
        let ticks = 60 * 30;
        for _ in 0..ticks {
            accumulator += TICK_INTERVAL;
            total += steps_for_tick(&mut accumulator, FRAME_DURATION, 4);
        }
        let fps = total as f32 / (ticks as f32 * TICK_INTERVAL);
        assert!((fps - 59.7275).abs() < 0.05, "fps {fps}");
    }

    #[test]
    fn jitter_is_absorbed_and_a_missed_tick_catches_up() {
        let mut accumulator = 0.0f32;
        // A tick 0.6 ms early still runs the frame (rounding), leaving a small negative residual.
        accumulator += TICK_INTERVAL - 0.0006;
        assert_eq!(steps_for_tick(&mut accumulator, FRAME_DURATION, 4), 1);
        assert!(accumulator < 0.0 && accumulator >= -FRAME_DURATION * 0.5);
        // A tick missed: 2 intervals elapsed -> two frames.
        accumulator = 2.0 * FRAME_DURATION + 0.0004;
        assert_eq!(steps_for_tick(&mut accumulator, FRAME_DURATION, 4), 2);
    }

    #[test]
    fn long_stalls_are_clamped_to_the_maximum() {
        let mut accumulator = 10.0;
        assert_eq!(steps_for_tick(&mut accumulator, FRAME_DURATION, 4), 4);
        assert!(accumulator.abs() <= FRAME_DURATION * 0.5 + 1e-6);
        let mut accumulator = 0.0;
        assert_eq!(steps_for_tick(&mut accumulator, 0.0, 4), 0);
        assert_eq!(steps_for_tick(&mut accumulator, f32::NAN, 4), 0);
    }

    #[test]
    fn playback_ratio_follows_measured_fps_and_falls_back_to_nominal() {
        assert!((playback_ratio(59.7275, 1.0) - 1.0).abs() < 1e-4);
        assert!((playback_ratio(179.1825, 3.0) - 3.0).abs() < 1e-3);
        assert_eq!(playback_ratio(0.0, 3.0), 3.0);
        assert_eq!(playback_ratio(f32::NAN, 2.0), 2.0);
        assert_eq!(playback_ratio(0.5, 1.0), 1.0);
    }
}

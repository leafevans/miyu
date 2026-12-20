// SPDX-License-Identifier: MPL-2.0
//! Offscreen CPUI 0.4 paint benchmark for the full-window RGBA blit.
//!
//! Drives the real CPUI pipeline (`Context::frame` on an `Offscreen` target at scale 1.0)
//! with a full-window `custom_area` whose revision bumps every frame and whose `App::paint`
//! calls `Frame::pixels_scaled(rect, src_w, src_h, rgba, bounds)` - the same calls the live
//! player makes. Each configuration is rendered at 1280x720 and 1920x1080 for the two
//! handheld resolutions (GB/GBC 160x144, GBA 240x160), with CPUI's automatic helper
//! threads and single-threaded (`Offscreen::with_threads(1)`) so the table shows both the
//! wall-clock paint cost and the single-core CPU cost of the blit.
//!
//! Every run also verifies the RGBA blit: the final snapshot is sampled at corners, the
//! center and a 10x10 grid against the nearest-neighbour mapping CPUI uses, and compared
//! byte-for-byte. A mismatch is an error, not just a warning. The checksum is a FNV-1a hash
//! of the snapshot pixels so two runs/builds can be compared for identical output.

use std::time::Instant;

use cpui::{App as CpuiApp, Context, FontSet, Frame, Offscreen, Rect, Sizing, Theme, Ui};
use serde::Serialize;

/// `custom_area` tag used by the benchmark app.
pub const BENCH_TAG: u32 = 0xB3_00;

/// Handheld resolution → window resolution pair under test.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BenchCase {
    pub src_w: u32,
    pub src_h: u32,
    pub win_w: u32,
    pub win_h: u32,
}

/// The four requested combinations.
pub const CASES: [BenchCase; 4] = [
    BenchCase {
        src_w: 160,
        src_h: 144,
        win_w: 1280,
        win_h: 720,
    },
    BenchCase {
        src_w: 240,
        src_h: 160,
        win_w: 1280,
        win_h: 720,
    },
    BenchCase {
        src_w: 160,
        src_h: 144,
        win_w: 1920,
        win_h: 1080,
    },
    BenchCase {
        src_w: 240,
        src_h: 160,
        win_w: 1920,
        win_h: 1080,
    },
];

/// Benchmark sizing. Defaults are deliberately small: 180 measured frames per case.
#[derive(Clone, Debug)]
pub struct BenchOptions {
    pub frames: usize,
    pub warmup: usize,
}

impl Default for BenchOptions {
    fn default() -> Self {
        BenchOptions {
            frames: 180,
            warmup: 20,
        }
    }
}

/// Results for one (source, window, thread mode) configuration. Milliseconds are wall time.
#[derive(Clone, Debug, Serialize)]
pub struct BenchResult {
    pub src_w: u32,
    pub src_h: u32,
    pub win_w: u32,
    pub win_h: u32,
    /// 0 = CPUI's automatic helper-thread choice, 1 = single-threaded.
    pub threads: usize,
    pub mode: String,
    pub frames: usize,
    pub warmup: usize,
    /// Whole `Context::frame` call from the benchmark harness, per frame.
    pub wall_ms_mean: f64,
    pub wall_ms_p50: f64,
    pub wall_ms_p95: f64,
    pub wall_ms_max: f64,
    /// CPUI `FrameTiming::paint`: renderer draw/paint phase (includes the blit + compositing).
    pub paint_phase_ms_mean: f64,
    pub paint_phase_ms_p50: f64,
    pub paint_phase_ms_p95: f64,
    pub paint_phase_ms_max: f64,
    /// CPUI `FrameTiming::layout`: input routing + `App::ui` + layout.
    pub layout_ms_mean: f64,
    /// CPUI `FrameTiming::total` for the frame.
    pub total_ms_mean: f64,
    /// Time inside `App::paint` around `Frame::pixels_scaled` only (the RGBA blit call).
    pub blit_call_ms_mean: f64,
    pub blit_call_ms_p95: f64,
    pub blit_call_ms_max: f64,
    /// `FrameOutput::damaged` (logical px^2) vs the whole window; equal means full repaint.
    pub damaged_mean: f64,
    pub damaged_full: f64,
    /// Output pixels per second at the mean wall time (millions).
    pub mpx_per_s: f64,
    pub mapping_samples: u32,
    pub mapping_mismatches: u32,
    /// FNV-1a over the final snapshot's ARGB pixels.
    pub checksum: u64,
}

/// A deterministic, colourful, fully opaque RGBA test frame.
pub fn test_pattern(width: u32, height: u32) -> Vec<u8> {
    let mut out = Vec::with_capacity(width as usize * height as usize * 4);
    let mut state = 0x9E37_79B9_7F4A_7C15u64;
    for y in 0..height {
        for x in 0..width {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            let noise = state as u8;
            let r = ((x * 255 / width.max(1)) as u8) ^ (noise & 0x3F);
            let g = ((y * 255 / height.max(1)) as u8) ^ ((noise >> 1) & 0x3F);
            let b = noise.wrapping_mul(37).wrapping_add((x + y) as u8);
            out.extend_from_slice(&[r, g, b, 0xFF]);
        }
    }
    out
}

struct BenchApp {
    rgba: Vec<u8>,
    src_w: u32,
    src_h: u32,
    seq: u64,
    blit_ns: Vec<u128>,
    last_blit_ns: u128,
}

impl BenchApp {
    fn new(case: BenchCase) -> BenchApp {
        BenchApp {
            rgba: test_pattern(case.src_w, case.src_h),
            src_w: case.src_w,
            src_h: case.src_h,
            seq: 0,
            blit_ns: Vec::new(),
            last_blit_ns: 0,
        }
    }
}

impl CpuiApp for BenchApp {
    fn ui(&mut self, ui: &mut Ui<'_>) {
        self.seq += 1;
        // Make the frame genuinely change: flip one source pixel per frame. The cost is tiny
        // and identical for every configuration, so it does not bias the paint comparison.
        let pixels = self.src_w as usize * self.src_h as usize;
        let at = ((self.seq as usize * 7919) % pixels.max(1)) * 4;
        if at + 3 < self.rgba.len() {
            self.rgba[at] = self.rgba[at].wrapping_add(29);
            self.rgba[at + 1] = self.rgba[at + 1].wrapping_add(17);
        }
        ui.custom_area(BENCH_TAG, Sizing::FILL, Sizing::FILL)
            .revision(self.seq)
            .opaque();
    }

    fn paint(&mut self, tag: u32, frame: &mut Frame<'_>, rect: Rect) {
        if tag != BENCH_TAG {
            return;
        }
        let started = Instant::now();
        let bounds = frame.bounds();
        frame.pixels_scaled(rect, self.src_w, self.src_h, &self.rgba, bounds);
        let ns = started.elapsed().as_nanos();
        self.last_blit_ns = ns;
        self.blit_ns.push(ns);
    }
}

/// Where destination pixel `(dx, dy)` samples the source, following CPUI's
/// `Canvas::rgba_scaled`: `step = ceil(src_w * 2^32 / win_w)`, `sx = (dx * step) >> 32`;
/// rows use integer division `dy * src_h / win_h`.
pub fn expected_source_pixel(
    dx: u32,
    dy: u32,
    win_w: u32,
    win_h: u32,
    src_w: u32,
    src_h: u32,
) -> (u32, u32) {
    let step = ((u64::from(src_w)) << 32).div_ceil(u64::from(win_w));
    let sx = (((u64::from(dx) * step) >> 32) as u32).min(src_w - 1);
    let sy = ((u64::from(dy) * u64::from(src_h) / u64::from(win_h)) as u32).min(src_h - 1);
    (sx, sy)
}

fn mean(values: &[f64]) -> f64 {
    if values.is_empty() {
        0.0
    } else {
        values.iter().sum::<f64>() / values.len() as f64
    }
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let index = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[index.min(sorted.len() - 1)]
}

fn sorted(mut values: Vec<f64>) -> Vec<f64> {
    values.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    values
}

fn fnv1a(pixels: &[u32]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &pixel in pixels {
        for byte in pixel.to_le_bytes() {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
    hash
}

/// Runs one configuration and verifies the blit against the final snapshot.
pub fn run_case(
    fonts: &FontSet,
    case: BenchCase,
    threads: usize,
    opts: &BenchOptions,
) -> Result<BenchResult, String> {
    let mut target = Offscreen::with_fonts(case.win_w as f32, case.win_h as f32, 1.0, fonts)
        .map_err(|err| format!("cannot create offscreen target: {err}"))?;
    if threads != 0 {
        target = target.with_threads(threads);
    }
    let mut ctx = Context::new(Theme::dark());
    ctx.profile_frames(true);
    let mut app = BenchApp::new(case);
    let expected_damage = f64::from(case.win_w) * f64::from(case.win_h);

    for _ in 0..opts.warmup {
        let out = ctx.frame(&mut target, &mut app);
        if !out.drawn {
            return Err("warmup frame was not drawn".to_string());
        }
    }
    app.blit_ns.clear();

    let mut wall = Vec::with_capacity(opts.frames);
    let mut paint_phase = Vec::with_capacity(opts.frames);
    let mut layout = Vec::with_capacity(opts.frames);
    let mut total_phase = Vec::with_capacity(opts.frames);
    let mut damaged = Vec::with_capacity(opts.frames);
    for _ in 0..opts.frames {
        let started = Instant::now();
        let out = ctx.frame(&mut target, &mut app);
        let wall_ns = started.elapsed().as_nanos();
        if !out.drawn {
            return Err("a measured frame was not drawn".to_string());
        }
        let timing = ctx
            .frame_times()
            .last()
            .copied()
            .ok_or_else(|| "CPUI did not record frame timings".to_string())?;
        wall.push(wall_ns as f64 / 1e6);
        paint_phase.push(timing.paint.as_secs_f64() * 1e3);
        layout.push(timing.layout.as_secs_f64() * 1e3);
        total_phase.push(timing.total.as_secs_f64() * 1e3);
        damaged.push(f64::from(out.damaged));
    }

    // ---- verify the blit from the snapshot ------------------------------------------------
    let snapshot = target.snapshot();
    if (snapshot.width, snapshot.height) != (case.win_w, case.win_h) {
        return Err(format!(
            "snapshot is {}x{}, expected {}x{}",
            snapshot.width, snapshot.height, case.win_w, case.win_h
        ));
    }
    let mut samples: Vec<(u32, u32)> = Vec::new();
    for gy in 0..10u32 {
        for gx in 0..10u32 {
            samples.push((gx * (case.win_w - 1) / 9, gy * (case.win_h - 1) / 9));
        }
    }
    samples.push((0, 0));
    samples.push((case.win_w - 1, 0));
    samples.push((0, case.win_h - 1));
    samples.push((case.win_w - 1, case.win_h - 1));
    let mut mismatches = 0u32;
    let mut first_bad: Option<String> = None;
    for &(dx, dy) in &samples {
        let (sx, sy) =
            expected_source_pixel(dx, dy, case.win_w, case.win_h, case.src_w, case.src_h);
        let si = (sy as usize * case.src_w as usize + sx as usize) * 4;
        let expected = (0xff00_0000u32)
            | (u32::from(app.rgba[si]) << 16)
            | (u32::from(app.rgba[si + 1]) << 8)
            | u32::from(app.rgba[si + 2]);
        let got = snapshot.pixels[dy as usize * case.win_w as usize + dx as usize];
        if got != expected {
            mismatches += 1;
            if first_bad.is_none() {
                first_bad = Some(format!(
                    "dst ({dx},{dy}) -> src ({sx},{sy}): got {got:#010x}, expected {expected:#010x}"
                ));
            }
        }
    }
    if mismatches > 0 {
        return Err(format!(
            "RGBA blit mapping mismatch in {}/{} samples: {}",
            mismatches,
            samples.len(),
            first_bad.unwrap_or_default()
        ));
    }

    let wall_sorted = sorted(wall.clone());
    let paint_sorted = sorted(paint_phase.clone());
    let blit_ms: Vec<f64> = app.blit_ns.iter().map(|ns| *ns as f64 / 1e6).collect();
    let blit_sorted = sorted(blit_ms.clone());
    let damaged_mean = mean(&damaged);
    Ok(BenchResult {
        src_w: case.src_w,
        src_h: case.src_h,
        win_w: case.win_w,
        win_h: case.win_h,
        threads,
        mode: if threads == 0 {
            "auto".to_string()
        } else {
            format!("{threads}t")
        },
        frames: opts.frames,
        warmup: opts.warmup,
        wall_ms_mean: mean(&wall),
        wall_ms_p50: percentile(&wall_sorted, 0.50),
        wall_ms_p95: percentile(&wall_sorted, 0.95),
        wall_ms_max: wall_sorted.last().copied().unwrap_or(0.0),
        paint_phase_ms_mean: mean(&paint_phase),
        paint_phase_ms_p50: percentile(&paint_sorted, 0.50),
        paint_phase_ms_p95: percentile(&paint_sorted, 0.95),
        paint_phase_ms_max: paint_sorted.last().copied().unwrap_or(0.0),
        layout_ms_mean: mean(&layout),
        total_ms_mean: mean(&total_phase),
        blit_call_ms_mean: mean(&blit_ms),
        blit_call_ms_p95: percentile(&blit_sorted, 0.95),
        blit_call_ms_max: blit_sorted.last().copied().unwrap_or(0.0),
        damaged_mean,
        damaged_full: expected_damage,
        mpx_per_s: f64::from(case.win_w) * f64::from(case.win_h) / (mean(&wall) / 1e3) / 1e6,
        mapping_samples: samples.len() as u32,
        mapping_mismatches: mismatches,
        checksum: fnv1a(&snapshot.pixels),
    })
}

/// Runs every case with CPUI's automatic helper-thread choice and single-threaded.
pub fn run_all(fonts: &FontSet, opts: &BenchOptions) -> Result<Vec<BenchResult>, String> {
    let mut results = Vec::with_capacity(CASES.len() * 2);
    for case in CASES {
        for threads in [0usize, 1] {
            results.push(run_case(fonts, case, threads, opts)?);
        }
    }
    Ok(results)
}

/// Human-readable table for stdout.
pub fn format_table(results: &[BenchResult], embedded_fonts: bool) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "CPUI 0.4 offscreen full-window RGBA blit benchmark | logical CPUs: {} | fonts: {} | scale 1.0\n",
        std::thread::available_parallelism().map_or(0, |n| n.get()),
        if embedded_fonts { "embedded" } else { "system" },
    ));
    if let Some(first) = results.first() {
        out.push_str(&format!(
            "frames={} warmup={} (per configuration; auto = CPUI helper threads, 1t = Offscreen::with_threads(1))\n",
            first.frames, first.warmup
        ));
    }
    out.push_str("src      window       mode  wall_ms(mean/p95/max)  paint_ms(mean/p95/max)  blit_call_ms(mean/p95/max)  layout_ms  Mpx/s   damaged   map     checksum\n");
    for r in results {
        let full_damage = r.damaged_mean >= r.damaged_full * 0.999;
        out.push_str(&format!(
            "{:<3}x{:<4} {:<4}x{:<5} {:<4}  {:>6.2}/{:>5.2}/{:>5.2}     {:>6.2}/{:>5.2}/{:>5.2}     {:>7.3}/{:>6.3}/{:>6.3}       {:>6.2}   {:>5.0}   {:>7.0} {}  {:>3}/{:<3}  {:016x}\n",
            r.src_w, r.src_h, r.win_w, r.win_h, r.mode,
            r.wall_ms_mean, r.wall_ms_p95, r.wall_ms_max,
            r.paint_phase_ms_mean, r.paint_phase_ms_p95, r.paint_phase_ms_max,
            r.blit_call_ms_mean, r.blit_call_ms_p95, r.blit_call_ms_max,
            r.layout_ms_mean, r.mpx_per_s, r.damaged_mean,
            if full_damage { "full" } else { "partial" },
            r.mapping_samples.saturating_sub(r.mapping_mismatches), r.mapping_mismatches,
            r.checksum,
        ));
    }
    out.push_str("\nwall_ms = whole Context::frame call; paint_ms = CPUI FrameTiming::paint (renderer draw phase);\n");
    out.push_str("blit_call_ms = time inside App::paint around Frame::pixels_scaled only; layout_ms = CPUI FrameTiming::layout.\n");
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expected_mapping_matches_cpuis_nearest_neighbour_rules() {
        // Integer scale: 160 -> 1280 is exactly 8x.
        assert_eq!(expected_source_pixel(0, 0, 1280, 720, 160, 144), (0, 0));
        assert_eq!(expected_source_pixel(7, 4, 1280, 720, 160, 144), (0, 0));
        assert_eq!(expected_source_pixel(8, 5, 1280, 720, 160, 144), (1, 1));
        assert_eq!(
            expected_source_pixel(1279, 719, 1280, 720, 160, 144),
            (159, 143)
        );
        // Non-integer vertical scale: 144 -> 1080 is 7.5x.
        assert_eq!(expected_source_pixel(0, 7, 1920, 1080, 160, 144), (0, 0));
        assert_eq!(expected_source_pixel(0, 8, 1920, 1080, 160, 144), (0, 1));
        assert_eq!(
            expected_source_pixel(1919, 1079, 1920, 1080, 160, 144),
            (159, 143)
        );
        // GBA 240x160 at 1280x720.
        assert_eq!(
            expected_source_pixel(1279, 719, 1280, 720, 240, 160),
            (239, 159)
        );
    }

    #[test]
    fn test_pattern_is_opaque_and_changes_with_position() {
        let pattern = test_pattern(160, 144);
        assert_eq!(pattern.len(), 160 * 144 * 4);
        assert!(pattern.chunks_exact(4).all(|px| px[3] == 0xFF));
        let first = &pattern[0..4];
        assert!(pattern.chunks_exact(4).any(|px| px != first));
    }

    #[test]
    fn percentiles_and_mean_are_sane() {
        let values = vec![1.0, 2.0, 3.0, 4.0, 5.0];
        assert_eq!(mean(&values), 3.0);
        let s = sorted(values);
        assert_eq!(percentile(&s, 0.5), 3.0);
        assert_eq!(percentile(&s, 1.0), 5.0);
        assert_eq!(percentile(&s, 0.0), 1.0);
        assert_eq!(percentile(&[], 0.5), 0.0);
    }

    #[test]
    fn fnv_checksum_changes_with_pixels() {
        assert_ne!(fnv1a(&[1, 2, 3]), fnv1a(&[1, 2, 4]));
        assert_eq!(fnv1a(&[1, 2, 3]), fnv1a(&[1, 2, 3]));
    }
}

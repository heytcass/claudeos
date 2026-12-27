//! sonic-synth — renders the ClaudeOS sonic palette to WAVs.
//!
//! All musical decisions live in lib/sonic.nix: it derives pitches from the
//! base16 palette and timings from the motion tokens, and hands this program
//! the result as JSON, a score. This side is the instrument that plays it, so
//! the synth never needs to know what a palette is.
//!
//!   sonic-synth <spec.json> <out-dir>   →   <out-dir>/<name>.wav per sound
//!
//! Voice ("felt piano"): two strings a hair apart in tune, five overtones each
//! with their own decay, a 9 ms attack and a short, dull thump of hammer noise,
//! all in a faint small room. Everything is sine waves and seeded noise, so a
//! render is deterministic.
//!
//! One rule keeps every sound recognizably the same instrument: the overtone
//! balance never changes. A note may be played louder or softer (`level`), left
//! to ring longer or shorter (`ring`, which scales the decay of every overtone
//! equally) and stopped by the damper (`dur`), and nothing else.

use fundsp::prelude64::Wave;
use serde::Deserialize;
use std::collections::BTreeMap;
use std::f64::consts::{FRAC_1_SQRT_2, FRAC_PI_2, PI, TAU};
use std::path::Path;

// ---- the instrument --------------------------------------------------------

/// (harmonic number, level, decay time constant in seconds).
const OVERTONES: [(f64, f64, f64); 5] = [
    (1.0, 1.0, 0.21),
    (2.0, 0.36, 0.14),
    (3.0, 0.15, 0.09),
    (4.0, 0.06, 0.06),
    (5.0, 0.025, 0.04),
];
/// (detune in cents, level). Two strings per note; their slow beating is what
/// makes the tone sound uneven and real.
const STRINGS: [(f64, f64); 2] = [(-1.5, 0.55), (1.8, 0.45)];
/// String stiffness: overtone n sits sqrt(1 + STIFFNESS·n²) sharp of pure.
const STIFFNESS: f64 = 4e-4;
const ATTACK: f64 = 0.009;
/// Hammer noise: level, band (Hz), rise and decay (s), length (s).
const THUMP: (f64, f64, f64, f64, f64, f64) = (0.22, 300.0, 900.0, 0.004, 0.012, 0.05);
/// Room: wet level, band (Hz), rise and decay (s), length (s).
const ROOM: (f64, f64, f64, f64, f64, f64) = (0.09, 400.0, 3500.0, 0.012, 0.06, 0.35);
const ROOM_SEED: u64 = 17;
/// The damper falling back on the strings, and the fade closing each file.
const DAMPER: f64 = 0.06;
const FADE: f64 = 0.08;
/// Rumble filter on the finished sound.
const RUMBLE_HZ: f64 = 120.0;
/// White noise spreads over the whole band, so a higher sample rate thins it
/// out. The noise levels above are as heard at this rate.
const NOISE_RATE: f64 = 44100.0;
/// No sound may peak above this (dBFS): the build fails instead of clipping.
const PEAK_CEILING: f64 = -1.0;

// ---- the score -------------------------------------------------------------

#[derive(Deserialize)]
struct Spec {
    sample_rate: f64,
    root_hz: f64,
    /// Seconds of room kept after the last note is damped.
    tail: f64,
    sounds: BTreeMap<String, Sound>,
}

#[derive(Deserialize)]
struct Sound {
    /// How loud the sound is to the ear (see `ear_loudness`), in dB.
    loudness: f64,
    notes: Vec<Note>,
}

#[derive(Deserialize)]
struct Note {
    /// Semitones above `root_hz`.
    semis: f64,
    start: f64,
    /// Seconds until the damper has stopped the note.
    dur: f64,
    /// How hard it is struck, relative to the sound's other notes.
    level: f64,
    ring: f64,
}

// ---- signal helpers --------------------------------------------------------

/// Seeded Gaussian noise (SplitMix64 → Box–Muller).
fn noise(len: usize, seed: u64) -> Vec<f64> {
    let mut state = seed;
    let mut uniform = move || {
        state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = state;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        ((z ^ (z >> 31)) >> 11) as f64 / (1u64 << 53) as f64
    };
    (0..len)
        .map(|_| (-2.0 * (1.0 - uniform()).ln()).sqrt() * (TAU * uniform()).cos())
        .collect()
}

/// A second-order filter section: numerator b, denominator 1 + a1·z⁻¹ + a2·z⁻².
#[derive(Clone, Copy)]
struct Biquad {
    b: [f64; 3],
    a: [f64; 2],
}

impl Biquad {
    fn run(self, x: &mut [f64]) {
        let (mut s1, mut s2) = (0.0, 0.0);
        for v in x {
            let y = self.b[0] * *v + s1;
            s1 = self.b[1] * *v - self.a[0] * y + s2;
            s2 = self.b[2] * *v - self.a[1] * y;
            *v = y;
        }
    }

    /// Butterworth high-pass.
    fn highpass(hz: f64, sr: f64) -> Self {
        let w = TAU * hz / sr;
        let alpha = w.sin() * FRAC_1_SQRT_2;
        let a0 = 1.0 + alpha;
        let b = (1.0 + w.cos()) / 2.0 / a0;
        Biquad {
            b: [b, -2.0 * b, b],
            a: [-2.0 * w.cos() / a0, (1.0 - alpha) / a0],
        }
    }

    /// Butterworth band-pass between `lo` and `hi`, as one resonant section
    /// for a gentle slope or two for a steeper one.
    fn bandpass(lo: f64, hi: f64, steep: bool, sr: f64) -> Vec<Self> {
        let warp = |hz: f64| (PI * hz / sr).tan();
        let (w1, w2) = (warp(lo), warp(hi));
        let (bw, w0) = (w2 - w1, (w1 * w2).sqrt());
        // Each section is bw·g·s / (s² + p·s + q²) in the analog domain.
        let sections: Vec<(f64, f64, f64)> = if steep {
            // Split the fourth-order denominator into two resonances placed
            // symmetrically (on a log axis) around the center, w0·k and w0/k.
            let r = bw / w0;
            let c = 2.0 + r * r / 2.0;
            let m = (c + (c * c - 2.0 * r * r).sqrt()) / 2.0; // (k + 1/k)² / 2
            let k = ((2.0 * m).sqrt() + (2.0 * m - 4.0).max(0.0).sqrt()) / 2.0;
            let d = std::f64::consts::SQRT_2 * r / (k + 1.0 / k);
            [k, 1.0 / k]
                .iter()
                .map(|k| (bw, d * k * w0, k * w0))
                .collect()
        } else {
            vec![(bw, bw, w0)]
        };
        sections
            .into_iter()
            .map(|(g, p, q)| {
                let a0 = 1.0 + p + q * q;
                Biquad {
                    b: [g / a0, 0.0, -g / a0],
                    a: [2.0 * (q * q - 1.0) / a0, (1.0 - p + q * q) / a0],
                }
            })
            .collect()
    }
}

fn band_noise(len: usize, lo: f64, hi: f64, steep: bool, seed: u64, sr: f64) -> Vec<f64> {
    let mut n = noise(len, seed);
    for section in Biquad::bandpass(lo, hi, steep, sr) {
        section.run(&mut n);
    }
    n
}

/// 1 → 0 along a quarter cosine squared, as `t` crosses the last `len` seconds
/// before `end`.
fn fade_out(t: f64, end: f64, len: f64) -> f64 {
    (((t - (end - len)) / len).clamp(0.0, 1.0) * FRAC_PI_2)
        .cos()
        .powi(2)
}

fn db(v: f64) -> f64 {
    20.0 * v.max(1e-12).log10()
}

// ---- playing ---------------------------------------------------------------

/// One struck note, `len` samples long and left undamped.
fn felt(hz: f64, ring: f64, len: usize, seed: u64, sr: f64) -> Vec<f64> {
    let mut out = vec![0.0; len];
    for (cents, string) in STRINGS {
        for (n, level, decay) in OVERTONES {
            let f = hz * n * (1.0 + STIFFNESS * n * n).sqrt() * (cents / 1200.0).exp2();
            for (i, o) in out.iter_mut().enumerate() {
                let t = i as f64 / sr;
                *o += string * level * (TAU * f * t).sin() * (-t / (decay * ring)).exp();
            }
        }
    }
    let (level, lo, hi, rise, decay, sec) = THUMP;
    let gain = level * (sr / NOISE_RATE).sqrt();
    let thump = band_noise((sec * sr) as usize, lo, hi, true, seed, sr);
    for (i, o) in out.iter_mut().enumerate() {
        let t = i as f64 / sr;
        *o *= ((t / ATTACK).min(1.0) * FRAC_PI_2).sin().powi(2);
        if let Some(n) = thump.get(i) {
            *o += gain * n * (-t / decay).exp() * (t / rise).min(1.0);
        }
    }
    out
}

/// A faint, very short room, so a note does not feel cut out of silence.
fn room(x: &[f64], sr: f64) -> Vec<f64> {
    let (wet, lo, hi, rise, decay, sec) = ROOM;
    let mut ir = noise((sec * sr) as usize, ROOM_SEED);
    for (i, v) in ir.iter_mut().enumerate() {
        let t = i as f64 / sr;
        *v *= (-t / decay).exp() * (t / rise).min(1.0);
    }
    for section in Biquad::bandpass(lo, hi, false, sr) {
        section.run(&mut ir);
    }
    let energy = ir.iter().map(|v| v * v).sum::<f64>().sqrt();
    let gain = wet / energy * (NOISE_RATE / sr).sqrt();
    let mut out = x.to_vec();
    for (i, v) in x.iter().enumerate() {
        for (o, r) in out[i..].iter_mut().zip(&ir) {
            *o += gain * v * r;
        }
    }
    out
}

/// How loud a sound is to the ear on a small speaker: the loudest 200 ms after
/// a 300 Hz high-pass and the BS.1770 K-weighting. A peak level can't say this:
/// at equal peaks a high note is far louder than a low one, and a roll of notes
/// far louder than a single one.
fn ear_loudness(x: &[f64], sr: f64) -> f64 {
    assert_eq!(sr, 48000.0, "the K-weighting coefficients are for 48 kHz");
    let window = (0.2 * sr) as usize;
    let mut y = x.to_vec();
    y.resize(x.len() + window, 0.0);
    Biquad::highpass(300.0, sr).run(&mut y);
    Biquad {
        b: [1.53512485958697, -2.69169618940638, 1.19839281085285],
        a: [-1.69065929318241, 0.73248077421585],
    }
    .run(&mut y);
    Biquad {
        b: [1.0, -2.0, 1.0],
        a: [-1.99004745483398, 0.99007225036621],
    }
    .run(&mut y);
    let (mut sum, mut top) = (0.0, 0.0f64);
    for i in 0..y.len() {
        sum += y[i] * y[i];
        if i >= window {
            sum -= y[i - window] * y[i - window];
        }
        top = top.max(sum);
    }
    -0.691 + 10.0 * (top / window as f64).max(1e-24).log10()
}

fn render_sound(spec: &Spec, sound: &Sound) -> Vec<f32> {
    let sr = spec.sample_rate;
    let end = sound
        .notes
        .iter()
        .map(|n| n.start + n.dur)
        .fold(0.0, f64::max)
        + spec.tail;
    let mut mix = vec![0.0; (end * sr).ceil() as usize];
    for (i, n) in sound.notes.iter().enumerate() {
        let hz = spec.root_hz * (n.semis / 12.0).exp2();
        let offset = (n.start * sr).round() as usize;
        // A seed per note, so no two hammers land exactly alike.
        let note = felt(hz, n.ring, (n.dur * sr) as usize, 41 + i as u64, sr);
        for (j, s) in note.into_iter().enumerate() {
            mix[offset + j] += n.level * s * fade_out(j as f64 / sr, n.dur, DAMPER);
        }
    }
    let mut mix = room(&mix, sr);
    Biquad::highpass(RUMBLE_HZ, sr).run(&mut mix);
    let end = mix.len() as f64 / sr;
    for (i, s) in mix.iter_mut().enumerate() {
        *s *= fade_out(i as f64 / sr, end, FADE);
    }
    // Loudness is the score's, not an accident of register or overlap.
    let gain = 10f64.powf((sound.loudness - ear_loudness(&mix, sr)) / 20.0);
    mix.iter().map(|s| (s * gain) as f32).collect()
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let [_, spec_path, out_dir] = args.as_slice() else {
        eprintln!("usage: sonic-synth <spec.json> <out-dir>");
        std::process::exit(2);
    };
    let spec: Spec = serde_json::from_str(&std::fs::read_to_string(spec_path).expect("read spec"))
        .expect("parse spec");
    let out = Path::new(out_dir);
    std::fs::create_dir_all(out).expect("create out dir");
    for (name, sound) in &spec.sounds {
        let samples = render_sound(&spec, sound);
        let peak = db(samples.iter().fold(0.0f32, |p, s| p.max(s.abs())) as f64);
        assert!(
            peak <= PEAK_CEILING,
            "`{name}` peaks at {peak:.1} dBFS; lower its loudness"
        );
        Wave::from_samples(spec.sample_rate, &samples)
            .save_wav16(out.join(format!("{name}.wav")))
            .expect("write wav");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SR: f64 = 48000.0;

    /// Level of one frequency in `x`, under a Hann window.
    fn level(x: &[f64], hz: f64) -> f64 {
        let n = x.len() as f64;
        let (mut re, mut im) = (0.0, 0.0);
        for (i, v) in x.iter().enumerate() {
            let w = v * (PI * i as f64 / n).sin().powi(2);
            let p = TAU * hz * i as f64 / SR;
            re += w * p.cos();
            im += w * p.sin();
        }
        db(4.0 * re.hypot(im) / n)
    }

    /// Longer ring must not change the tone color at the strike: that is what
    /// makes a held note and a tick the same instrument.
    #[test]
    fn ring_keeps_the_overtone_balance() {
        let balance = |ring| {
            let x = felt(440.0, ring, 9600, 41, SR);
            let x = &x[480..1920];
            level(x, 880.0) - level(x, 440.0)
        };
        assert!((balance(1.0) - balance(1.9)).abs() < 1.0);
        assert!((balance(1.0) - balance(0.6)).abs() < 1.5);
    }

    #[test]
    fn band_edges_are_3_db_down() {
        for steep in [false, true] {
            let mut x = vec![0.0; 48000];
            x[0] = 1.0;
            for s in Biquad::bandpass(300.0, 900.0, steep, SR) {
                s.run(&mut x);
            }
            let gain = |hz: f64| {
                let (mut re, mut im) = (0.0, 0.0);
                for (i, v) in x.iter().enumerate() {
                    re += v * (TAU * hz * i as f64 / SR).cos();
                    im += v * (TAU * hz * i as f64 / SR).sin();
                }
                db(re.hypot(im))
            };
            assert!((gain(300.0) + 3.01).abs() < 0.05, "{}", gain(300.0));
            assert!((gain(900.0) + 3.01).abs() < 0.05, "{}", gain(900.0));
            assert!(gain(520.0).abs() < 0.05, "{}", gain(520.0));
        }
    }

    #[test]
    fn a_sound_lands_on_its_loudness_and_ends_silent() {
        let note = |semis, start| Note {
            semis,
            start,
            dur: 0.4,
            level: 1.0,
            ring: 1.0,
        };
        let sound = Sound {
            loudness: -20.0,
            notes: vec![note(12.0, 0.0), note(19.0, 0.1)],
        };
        let spec = Spec {
            sample_rate: SR,
            root_hz: 196.0,
            tail: 0.05,
            sounds: BTreeMap::new(),
        };
        let x: Vec<f64> = render_sound(&spec, &sound)
            .iter()
            .map(|s| *s as f64)
            .collect();
        assert!((ear_loudness(&x, SR) + 20.0).abs() < 0.01);
        assert!(x[x.len() - 1].abs() < 1e-4);
    }
}

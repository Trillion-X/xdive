//! Arithmetic that gives the same answer on every computer. The system's own sine differs between a Mac and
//! WebAssembly in the last digit, and one digit is enough for two piles to end up different.

pub const PI: f32 = std::f32::consts::PI;
pub const TAU: f32 = 2.0 * PI;

pub fn sin(x: f32) -> f32 {
    let mut x = x - (x / TAU).round() * TAU;
    if x > PI / 2.0 {
        x = PI - x;
    } else if x < -PI / 2.0 {
        x = -PI - x;
    }
    let s = x * x;
    x * (1.0 - s / 6.0 * (1.0 - s / 20.0 * (1.0 - s / 42.0 * (1.0 - s / 72.0))))
}

pub fn cos(x: f32) -> f32 {
    sin(x + PI / 2.0)
}

/// The angle of a direction, clockwise on a screen, in radians.
pub fn atan2(y: f32, x: f32) -> f32 {
    let (ax, ay) = (x.abs(), y.abs());
    if ax.max(ay) == 0.0 {
        return 0.0;
    }
    let z = ax.min(ay) / ax.max(ay);
    let s = z * z;
    let mut a = z * (0.999_977_3 + s * (-0.332_623_5 + s * (0.193_543_5 + s * (-0.116_432_9 + s * (0.052_653_3 - s * 0.011_721_2)))));
    if ay > ax {
        a = PI / 2.0 - a;
    }
    if x < 0.0 {
        a = PI - a;
    }
    if y < 0.0 { -a } else { a }
}

pub fn long(v: [f32; 2]) -> f32 {
    (v[0] * v[0] + v[1] * v[1]).sqrt()
}

pub fn minus(a: [f32; 2], b: [f32; 2]) -> [f32; 2] {
    [a[0] - b[0], a[1] - b[1]]
}

/// The same direction, this long. No direction stays none.
pub fn as_long(v: [f32; 2], length: f32) -> [f32; 2] {
    let now = long(v);
    if now < 1e-6 { [0.0, 0.0] } else { [v[0] / now * length, v[1] / now * length] }
}

/// Like `clamp`, but a range that is inside out gives its middle and does not stop the program.
pub fn keep(x: f32, least: f32, most: f32) -> f32 {
    if least > most { (least + most) / 2.0 } else { x.max(least).min(most) }
}

fn mix(mut x: u64) -> u64 {
    x = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
    x = (x ^ (x >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    x ^ (x >> 31)
}

/// The dice of one piece: `what` says which throw, so that one more use never moves the others.
#[derive(Clone, Copy, Debug)]
pub struct Dice(u64);

impl Dice {
    pub fn new(seed: u64, piece: u32) -> Dice {
        Dice(mix(seed ^ mix(u64::from(piece))))
    }

    /// 0 up to 1.
    pub fn throw(self, what: u32) -> f32 {
        (mix(self.0 ^ u64::from(what)) >> 40) as f32 / 16_777_216.0
    }

    pub fn between(self, what: u32, least: f32, most: f32) -> f32 {
        least + (most - least) * self.throw(what)
    }

    /// -1 or 1.
    pub fn side(self, what: u32) -> f32 {
        if self.throw(what) < 0.5 { -1.0 } else { 1.0 }
    }

    fn step_noise(self, channel: u32, t: f32) -> f32 {
        let whole = t.floor();
        let part = t - whole;
        let at = |i: f32| self.throw(channel.wrapping_mul(65_599).wrapping_add((i as i32 as u32).wrapping_mul(31))) * 2.0 - 1.0;
        let (a, b) = (at(whole), at(whole + 1.0));
        a + (b - a) * part * part * (3.0 - 2.0 * part)
    }

    /// Slow unrest from -1 to 1 that never repeats itself the way a wave does.
    pub fn noise(self, channel: u32, t: f32) -> f32 {
        (self.step_noise(channel, t) + 0.5 * self.step_noise(channel + 101, t * 2.17 + 5.3)) / 1.5
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn close_to_the_real_thing() {
        for i in -2000..2000 {
            let x = i as f32 * 0.0137;
            assert!((sin(x) - x.sin()).abs() < 2e-4, "sin {x}");
            assert!((cos(x) - x.cos()).abs() < 2e-4, "cos {x}");
            let (a, b) = ((x * 1.7).sin() * 9.0, (x * 0.6).cos() * 4.0);
            assert!((atan2(a, b) - a.atan2(b)).abs() < 2e-4, "atan2 {a} {b}");
        }
    }
}

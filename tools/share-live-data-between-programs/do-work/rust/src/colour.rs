//! From the colours a screen capture gives (Rec. 709, video range) to the ones picture files want.

/// How much of brightness, blue and red goes into each answer, in 65,536ths, and what is added at the end.
struct Mix([[i32; 4]; 3]);

/// Red, green and blue.
const RGB: Mix = Mix([[76309, 0, 117489, 0], [76309, -13975, -34925, 0], [76309, 138438, 0, 0]]);
/// Brightness, blue and red as every JPEG file has them (Rec. 601, full range).
const JPEG: Mix = Mix([[76309, 7578, 14628, 0], [0, 73849, -8255, 128], [0, -5405, 73367, 128]]);

impl Mix {
    #[inline]
    fn of(&self, light: u8, blue: u8, red: u8) -> [u8; 3] {
        let (light, blue, red) = (i32::from(light) - 16, i32::from(blue) - 128, i32::from(red) - 128);
        self.0.map(|[l, b, r, add]| (((l * light + b * blue + r * red + (1 << 15)) >> 16) + add).clamp(0, 255) as u8)
    }

    /// One row of pixels, three bytes each. `colour` has a pair for every two pixels.
    #[inline]
    fn row(&self, light: &[u8], colour: &[u8], mut put: impl FnMut([u8; 3])) {
        for (two, pair) in light.chunks(2).zip(colour.chunks_exact(2)) {
            for l in two {
                put(self.of(*l, pair[0], pair[1]));
            }
        }
    }
}

/// A picture in memory of its own, with nothing between its rows.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Flat {
    pub width: u32,
    pub height: u32,
    /// One byte for each pixel.
    pub light: Vec<u8>,
    /// Two bytes, blue and red, for every two by two pixels.
    pub colour: Vec<u8>,
}

impl Flat {
    /// An empty picture.
    pub fn new(width: u32, height: u32) -> Flat {
        Flat { width, height, light: vec![0; width as usize * height as usize], colour: vec![0; width.div_ceil(2) as usize * 2 * height.div_ceil(2) as usize] }
    }

    fn planes(&self, y: u32) -> (&[u8], &[u8]) {
        let (row, colour_row) = (self.width as usize, self.width.div_ceil(2) as usize * 2);
        let (at, colour_at) = (y as usize * row, y as usize / 2 * colour_row);
        (&self.light[at..at + row], &self.colour[colour_at..colour_at + colour_row])
    }

    /// Red, green and blue, three bytes a pixel.
    pub fn rgb(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(self.light.len() * 3);
        for y in 0..self.height {
            let (light, colour) = self.planes(y);
            RGB.row(light, colour, |p| out.extend_from_slice(&p));
        }
        out
    }

    /// One row as a JPEG file has it: brightness, blue and red, each added to a list of its own.
    pub fn jpeg_row(&self, y: u32, light: &mut Vec<u8>, blue: &mut Vec<u8>, red: &mut Vec<u8>) {
        let (l, c) = self.planes(y);
        JPEG.row(l, c, |[a, b, c]| {
            light.push(a);
            blue.push(b);
            red.push(c);
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What Rec. 709 says a colour is in video range. This is the direction the screen capture goes.
    fn video(rgb: [f64; 3]) -> [u8; 3] {
        let [r, g, b] = rgb.map(|c| c / 255.0);
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        [16.0 + 219.0 * y, 128.0 + 224.0 * (b - y) / 1.8556, 128.0 + 224.0 * (r - y) / 1.5748].map(|v| v.round() as u8)
    }

    #[test]
    fn colours_come_back_as_they_were() {
        for r in (0..=255).step_by(15) {
            for g in (0..=255).step_by(15) {
                for b in (0..=255).step_by(15) {
                    let want = [r, g, b].map(f64::from);
                    let [l, cb, cr] = video(want);
                    for (got, want) in RGB.of(l, cb, cr).iter().zip(want) {
                        assert!((f64::from(*got) - want).abs() <= 3.0, "{r} {g} {b}");
                    }
                    let jpeg = [0.299 * want[0] + 0.587 * want[1] + 0.114 * want[2], 128.0 - 0.168736 * want[0] - 0.331264 * want[1] + 0.5 * want[2], 128.0 + 0.5 * want[0] - 0.418688 * want[1] - 0.081312 * want[2]];
                    for (got, want) in JPEG.of(l, cb, cr).iter().zip(jpeg) {
                        assert!((f64::from(*got) - want).abs() <= 2.0, "{r} {g} {b}: {got} for {want}");
                    }
                }
            }
        }
        assert_eq!((RGB.of(235, 128, 128), RGB.of(16, 128, 128)), ([255; 3], [0; 3]), "white and black are exact");
    }

    #[test]
    fn every_two_by_two_pixels_share_a_colour() {
        let mut f = Flat::new(3, 3);
        assert_eq!((f.light.len(), f.colour.len()), (9, 8));
        f.light.fill(126);
        f.colour.copy_from_slice(&[128, 128, 90, 240, 240, 110, 128, 128]);
        let rgb = f.rgb();
        let at = |x: usize, y: usize| &rgb[(y * 3 + x) * 3..][..3];
        assert!(at(0, 0) == at(1, 1) && at(2, 0) == at(2, 1) && at(0, 2) == at(1, 2) && at(0, 0) == at(2, 2));
        assert!(at(0, 0) != at(2, 0) && at(2, 0)[0] == 255 && at(0, 2)[2] == 255);
    }
}

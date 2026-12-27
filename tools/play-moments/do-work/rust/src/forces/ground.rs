//! The windows things stand on, and the size of the screen.

use super::num::keep;
use super::{finite, Ground, How, Mode, Window, World};

impl World {
    /// The windows things can stand on. One that only moved a little takes what stands on it along.
    pub fn ground(&mut self, boxes: &[[f32; 4]]) {
        let boxes: Vec<[f32; 4]> = boxes.iter().filter(|b| b.iter().all(|v| v.is_finite()) && b[2] >= 8.0 && b[3] >= 1.0).copied().collect();
        if boxes.len() == self.windows.len() && boxes.iter().all(|b| self.windows.iter().any(|w| w.rect == *b)) {
            return;
        }
        // The closest old and new boxes are the same window.
        let mut pairs: Vec<(f32, usize, usize)> = Vec::new();
        for (i, old) in self.windows.iter().enumerate() {
            for (j, new) in boxes.iter().enumerate() {
                let moved = (old.rect[0] - new[0]).abs().max((old.rect[1] - new[1]).abs());
                let sized = (old.rect[2] - new[2]).abs().max((old.rect[3] - new[3]).abs());
                if moved <= 90.0 && sized <= 90.0 {
                    pairs.push((moved + sized, i, j));
                }
            }
        }
        pairs.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)).then(a.2.cmp(&b.2)));
        let mut was: Vec<Option<usize>> = vec![None; boxes.len()];
        let mut used = vec![false; self.windows.len()];
        for (_, i, j) in pairs {
            if !used[i] && was[j].is_none() {
                used[i] = true;
                was[j] = Some(i);
            }
        }
        let mut next = Vec::with_capacity(boxes.len());
        let mut moved: Vec<(u32, [f32; 2])> = Vec::new();
        for (j, rect) in boxes.iter().enumerate() {
            let id = match was[j] {
                Some(i) => {
                    let old = self.windows[i];
                    let by = [rect[0] - old.rect[0], rect[1] - old.rect[1]];
                    if by != [0.0, 0.0] {
                        moved.push((old.id, by));
                    }
                    old.id
                }
                None => {
                    self.windows_made += 1;
                    self.windows_made
                }
            };
            next.push(Window { id, rect: *rect });
        }
        let lost: Vec<u32> = self.windows.iter().zip(&used).filter(|(_, used)| !**used).map(|(w, _)| w.id).collect();
        // Who stands on what has to be asked before the windows are moved.
        for (id, by) in moved {
            for rider in self.phys.riders(id) {
                if let Some(p) = self.pieces.get_mut(&rider) {
                    // Loose things are not taken along: the window slides out from under them.
                    if p.row.loose > 0.0 {
                        self.phys.wake(p);
                    } else {
                        self.phys.carry(p, by);
                    }
                }
            }
            for p in self.pieces.values_mut().filter(|p| p.handle.is_none() && p.on == Some(id)) {
                p.at = [p.at[0] + by[0], p.at[1] + by[1]];
                p.awake = p.body.speed > 0.0;
            }
        }
        for id in lost {
            for rider in self.phys.riders(id) {
                if let Some(p) = self.pieces.get(&rider) {
                    self.phys.wake(p);
                }
            }
            for p in self.pieces.values_mut().filter(|p| p.on == Some(id)) {
                p.on = None;
                p.mode = Mode::Falling;
                p.awake = p.body.speed > 0.0;
            }
        }
        self.windows = next;
        self.phys.windows(&self.windows);
        for p in self.pieces.values_mut() {
            if p.body.ground == Ground::Windows && !p.gone && matches!(p.row.how, How::Walk | How::Steer | How::Bounce) {
                p.awake = p.body.speed > 0.0;
            }
        }
        self.dirty = true;
    }

    pub fn size(&mut self, wide: f32, tall: f32) {
        let (wide, tall) = (finite(wide, self.wide).max(1.0), finite(tall, self.tall).max(1.0));
        if (wide, tall) == (self.wide, self.tall) {
            return;
        }
        (self.wide, self.tall) = (wide, tall);
        self.phys.size(wide, tall);
        for p in self.pieces.values_mut().filter(|p| !p.gone) {
            let [w, h] = p.body.size;
            p.at = [keep(p.at[0], w / 2.0, wide - w / 2.0), p.at[1].min(tall - h / 2.0)];
            if p.handle.is_some() {
                self.phys.carry(p, [0.0, 0.0]);
            }
            p.awake = p.body.speed > 0.0 && p.row.how != How::Fixed;
        }
        self.dirty = true;
    }
}

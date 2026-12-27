//! A video is heard: the app plays its sound, like every sound, from the file that lies beside the video. The two are one
//! thing to a row, with one `cut`, one `speed` and one `loud`, and what ends the picture ends the sound.

use serde_json::json;

use super::things::New;
use super::{us, Stage};
use crate::needs;

impl Stage {
    /// Asks for the sound of a video that was just shown. None: it has none, or nobody would hear it.
    pub(super) fn voice(&mut self, new: &New, picture: u32) -> Option<u32> {
        if new.kind != "video" || self.data.row_of("video", &new.what)?["takes"][0]["file"].as_str().is_none() {
            return None;
        }
        let with = new.filled.get("with");
        let speed = with.and_then(|with| with["speed"].as_f64()).unwrap_or(1.0);
        let loud = self.loud(new.run, &new.filled);
        if speed <= 0.0 || loud <= 0.0 {
            return None;
        }
        let cut = with.filter(|with| crate::part::cut(Some(with)).is_some()).map(|with| with["cut"].clone());
        let own = crate::part::length(with, needs::own_length(&self.data, "video", &new.what)).map(us);
        // The picture goes round a part that is shorter than the time it is there for, and its sound with it.
        let long = new.lasts.is_none_or(|lasts| own.is_some_and(|own| lasts > (own as f64 / speed.max(0.01)) as u64 + us(40.0)));
        let piece = self.next_piece();
        let mut sound = json!({"c": "sound", "piece": piece, "of": picture, "run": self.told(new.run), "thing": new.name, "kind": "video", "name": new.what,
            "loud": loud, "loop": long, "speed": speed});
        if let Some(cut) = cut {
            sound["cut"] = cut;
        }
        self.out.push(sound);
        Some(piece)
    }

    /// The sound of a video stops with it, or when it can no longer be in step with it.
    pub(super) fn hush_voice(&mut self, voice: Option<u32>) {
        if let Some(piece) = voice {
            self.out.push(json!({"c": "hush", "piece": piece}));
        }
    }
}

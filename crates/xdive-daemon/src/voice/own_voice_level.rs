//! Echo cancelling always leaves a little of xdive's own voice. Where nobody's voice is saved, this tells that little from
//! a person who talks over it: it learns how loud its own voice comes back, and a person is clearly louder.

use crate::voice::own_voice_echo::EchoThresholds;

#[derive(Debug, Default)]
pub struct OwnVoiceLevel {
    /// How loud its own voice comes back in this reply (linear), and how many samples of it were heard.
    rms: f64,
    heard: u64,
    /// For how many samples nothing has come back.
    silent: u64,
    /// How loud its own voice comes back at most, as far as earlier replies told. 0 with headphones, None when they didn't tell.
    at_most: Option<f64>,
    /// How loud the person's last sentence was.
    person_rms: Option<f64>,
}

fn linear(db: f64) -> f64 {
    10f64.powf(db / 20.0)
}

fn learn_samples(th: &EchoThresholds) -> u64 {
    th.own_voice_learn_ms * 16
}

impl OwnVoiceLevel {
    pub fn person_said(&mut self, rms: f64) {
        self.person_rms = Some(rms);
    }

    /// A clip as loud as `rms` had xdive's own words in it, so its voice comes back that loud.
    pub fn had_own_words(&mut self, rms: f64) {
        self.at_most = Some(rms);
    }

    /// Whether a piece of `n` samples is clearly louder than xdive's own voice. If not, it learns from it, as long as it is
    /// `over_noise`.
    pub fn is_exceeded(&mut self, rms: f64, n: usize, over_noise: bool, th: &EchoThresholds) -> bool {
        self.silent = if over_noise { 0 } else { self.silent + n as u64 };
        if self.silent >= 3 * learn_samples(th) {
            // It speaks, and nothing comes back: headphones. What was heard before was the person, or another speaker.
            (self.at_most, self.rms, self.heard) = (Some(0.0), 0.0, 0);
        }
        let known = self.heard >= learn_samples(th);
        let (louder, least) = (linear(th.own_voice_louder_by_db), linear(th.own_voice_unknown_db));
        let needed = if known {
            self.rms * louder
        } else {
            // Until it knows, it takes somebody as loud as in their last sentence, and louder than what came back before.
            self.person_rms.unwrap_or(least).max(self.at_most.map_or(least, |rms| rms * louder))
        };
        if rms >= needed {
            return true;
        }
        if over_noise {
            let keep: f64 = if known { 1.0 - th.own_voice_follow } else { 0.75 };
            let keep = if self.heard == 0 { 0.0 } else { keep.powf(n as f64 / 512.0) };
            self.rms = keep * self.rms + (1.0 - keep) * rms;
            self.heard += n as u64;
        }
        false
    }

    /// xdive is silent. Its next reply can come back louder or softer, so it learns that again. Only a softer reply takes back
    /// what is known, because a louder one may have had the person in it.
    pub fn reply_over(&mut self, th: &EchoThresholds) {
        if self.heard >= learn_samples(th) {
            let is_loud = |rms: &f64| rms * linear(th.own_voice_louder_by_db) > linear(th.own_voice_unknown_db);
            self.at_most = self.at_most.map(|known| known.min(self.rms)).filter(is_loud);
        }
        (self.rms, self.heard, self.silent) = (0.0, 0, 0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::voice::own_voice_echo::TtsEchoTracker;

    const PIECE: usize = 640; // 40 ms, as the app sends it

    fn thresholds() -> EchoThresholds {
        TtsEchoTracker::from_roots(&[]).policy().thresholds.clone()
    }

    /// How loud each piece of a voice is that is `db` loud on average: syllables 8 dB up and down, and a pause every 1.6 s.
    fn voice(db: f64, seconds: f64) -> Vec<f64> {
        (0..(seconds * 25.0) as usize)
            .map(|at| if at % 40 > 33 { 0.0002 } else { linear(db + 8.0 * (at as f64 * 0.9).sin()) })
            .collect()
    }

    /// Which pieces count as a person.
    fn counts(level: &mut OwnVoiceLevel, pieces: &[f64]) -> Vec<bool> {
        let th = thresholds();
        pieces.iter().map(|rms| level.is_exceeded(*rms, PIECE, *rms > linear(-52.5), &th)).collect()
    }

    fn counted(level: &mut OwnVoiceLevel, pieces: &[f64]) -> usize {
        counts(level, pieces).into_iter().filter(|counts| *counts).count()
    }

    fn who_talks_as_loud_as(db: f64) -> OwnVoiceLevel {
        OwnVoiceLevel { person_rms: Some(linear(db)), ..Default::default() }
    }

    #[test]
    fn its_own_voice_never_counts_even_when_it_starts_late() {
        for db in [-55.0, -42.0, -39.0] {
            for late in [50, 75] {
                let mut level = who_talks_as_loud_as(-22.0);
                assert_eq!(counted(&mut level, &vec![0.0002; late]), 0);
                assert_eq!(counted(&mut level, &voice(db, 12.0)), 0, "{db} dB");
            }
        }
    }

    #[test]
    fn a_person_counts_from_their_first_loud_syllable_at_any_time() {
        for after in [0.0, 0.4, 3.0] {
            let mut level = who_talks_as_loud_as(-22.0);
            counted(&mut level, &voice(-42.0, after));
            assert!(counted(&mut level, &voice(-19.0, 1.0)) >= 12, "after {after} s");
        }
    }

    #[test]
    fn with_headphones_even_a_soft_voice_counts_from_the_second_reply_on() {
        let mut level = who_talks_as_loud_as(-41.0);
        assert_eq!(counted(&mut level, &voice(-40.0, 1.0)), 0, "it can't know yet that this isn't its own voice");
        level.reply_over(&thresholds());
        counted(&mut level, &vec![0.0002; 75]);
        level.reply_over(&thresholds());
        assert!(counted(&mut level, &voice(-40.0, 1.0)) >= 10);
    }

    #[test]
    fn loud_speakers_and_a_soft_person_fool_it_once_and_not_twice() {
        let mut level = who_talks_as_loud_as(-36.0);
        let own = voice(-24.0, 6.0);
        assert!(counted(&mut level, &own) > 5);
        level.reply_over(&thresholds());
        level.had_own_words(linear(-25.0));
        assert_eq!(counted(&mut level, &own), 0, "its own words came back this loud, and it knows that now");
    }

    #[test]
    fn what_loud_speakers_taught_is_gone_with_headphones_and_with_softer_speakers() {
        let talk = voice(-26.0, 3.0);
        let with_headphones = |mut level: OwnVoiceLevel| {
            assert_eq!(counted(&mut level, &vec![0.0002; 75]), 0);
            counts(&mut level, &talk)
        };
        let never_loud = with_headphones(who_talks_as_loud_as(-26.0));
        assert!(never_loud.iter().filter(|counts| **counts).count() >= 20);
        let mut loud = who_talks_as_loud_as(-26.0);
        loud.had_own_words(linear(-25.0));
        assert_eq!(with_headphones(loud), never_loud, "it still waits for somebody louder than those speakers");

        let mut turned_down = who_talks_as_loud_as(-26.0);
        turned_down.had_own_words(linear(-25.0));
        counted(&mut turned_down, &voice(-48.0, 3.0));
        turned_down.reply_over(&thresholds());
        assert_eq!(counts(&mut turned_down, &talk), counts(&mut who_talks_as_loud_as(-26.0), &talk));
    }
}

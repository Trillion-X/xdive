//! The numbers the shelf goes by, each one a row of `limits.json`. The number here counts only when the row is missing.

use crate::data::Data;

pub(super) struct Limits {
    pub rest_ms: i64,
    pub most_times: i64,
    pub most_per: String,
    pub loud: f64,
    pub quiet: String,
    pub gather_most_ms: i64,
    pub line_waits: usize,
    pub line_grace_ms: i64,
    pub line_unsure_ms: i64,
    pub line_most_ms: i64,
    pub after_busy_ms: i64,
    pub typing_ms: i64,
    pub heard_ids: usize,
    pub outside_letters: usize,
    pub sentence_letters: usize,
    pub text_letters: usize,
    pub gathered_names: usize,
    pub loop_rounds: usize,
    pub loop_slack_ms: i64,
    pub loop_chain: usize,
    pub starts: usize,
    pub starts_ms: i64,
    pub sender_burst: usize,
    pub sender_burst_ms: i64,
    pub sender_minute: usize,
    pub sender_wait_ms: i64,
    pub takeover_ms: i64,
    pub takeover_rest_ms: i64,
    pub friend_loud: f64,
    pub new_sender_plays: u64,
    pub new_sender_loud: f64,
    pub unasked_sounds: usize,
    pub unasked_sounds_per_ms: i64,
    pub unasked_sound_apart_ms: i64,
    pub friend_waits: usize,
    pub friends_kept: usize,
    /// Words of `state.busy` that hold back only what covers the whole screen.
    pub busy_typing: Vec<String>,
    /// Words of `state.busy` under which nothing may play, whatever a row says.
    pub busy_waits: Vec<String>,
    pub blocked_words: Vec<String>,
}

impl Limits {
    pub fn read(data: &Data) -> Limits {
        let value = |name: &str| &data.limit(name)["value"];
        let start = |name: &str| data.start(name);
        // Never so big that adding to it turns it round.
        let number = |name: &str, left_out: f64| value(name).as_f64().unwrap_or(left_out).clamp(-1e15, 1e15);
        let time = |name: &str, left_out: i64| number(name, left_out as f64) as i64;
        let count = |name: &str, left_out: usize| number(name, left_out as f64).max(0.0) as usize;
        let most = |name: &str, left_out: f64| value(name)[1].as_f64().unwrap_or(left_out);
        let list = |name: &str, left_out: &[&str]| -> Vec<String> {
            match value(name).as_array() {
                Some(words) => words.iter().filter_map(|word| word.as_str().map(str::to_string)).collect(),
                None => left_out.iter().map(|word| word.to_string()).collect(),
            }
        };
        Limits {
            rest_ms: start("how.rest").as_i64().unwrap_or(4_000),
            most_times: start("how.most")["times"].as_i64().unwrap_or(60),
            most_per: start("how.most")["per"].as_str().unwrap_or("hour").into(),
            loud: start("how.loud").as_f64().unwrap_or(0.6),
            quiet: start("how.quiet").as_str().unwrap_or("later").into(),
            gather_most_ms: most("how.gather", 60_000.0) as i64,
            line_waits: count("line-waits", 12),
            line_grace_ms: time("hard-stop-ms", 30_000),
            line_unsure_ms: time("line-unsure-ms", 60_000),
            line_most_ms: time("line-most-ms", 600_000),
            after_busy_ms: time("after-busy-ms", 30_000),
            typing_ms: time("typing-ms", 3_000),
            heard_ids: count("heard-ids", 5_000),
            outside_letters: count("outside-letters", 160),
            sentence_letters: most("words", 140.0) as usize,
            text_letters: most("text", 280.0) as usize,
            gathered_names: count("gathered-names", 1_000),
            loop_rounds: count("loop-rounds", 3),
            loop_slack_ms: time("loop-slack-ms", 10_000),
            loop_chain: count("loop-chain", 24),
            starts: count("starts", 20),
            starts_ms: time("starts-ms", 10_000),
            sender_burst: count("sender-burst", 3),
            sender_burst_ms: time("sender-burst-ms", 10_000),
            sender_minute: count("sender-minute", 10),
            sender_wait_ms: time("sender-wait-ms", 60_000),
            takeover_ms: time("takeover-ms", 5_000),
            takeover_rest_ms: time("takeover-rest-ms", 600_000),
            friend_loud: number("friend-loud", 0.6),
            new_sender_plays: count("new-sender-plays", 3) as u64,
            new_sender_loud: 10f64.powf(-number("new-sender-db", 12.0) / 20.0),
            unasked_sounds: count("unasked-sounds", 6),
            unasked_sounds_per_ms: time("unasked-sounds-per-ms", 600_000),
            unasked_sound_apart_ms: time("unasked-sound-apart-ms", 2_000),
            friend_waits: count("friend-waits", 20),
            friends_kept: count("friends-kept", 200),
            busy_typing: list("busy-typing", &["typing"]),
            busy_waits: list("busy-waits", &["password", "asleep"]),
            blocked_words: list("blocked-words", &[]),
        }
    }
}

//! A part of a video or a sound: `with.cut`, `[from, to]` in milliseconds. `to` null means to the end of the file.

use serde_json::Value;

/// The shortest part there is, the shortest a thing may be there.
const LEAST: f64 = 50.0;
/// The kinds that have a time of their own to take a part of.
pub const KINDS: [&str; 3] = ["video", "sound", "song"];

/// From where, and to where if it says. None: all of it.
pub fn cut(with: Option<&Value>) -> Option<(f64, Option<f64>)> {
    let cut = with?.get("cut")?.as_array()?;
    let from = cut.first()?.as_f64()?.max(0.0);
    Some((from, cut.get(1).and_then(Value::as_f64).filter(|to| *to > from)))
}

/// How long the part of a file that is `own` long is. None: nobody knows.
pub fn length(with: Option<&Value>, own: Option<f64>) -> Option<f64> {
    let Some((from, to)) = cut(with) else { return own };
    let end = match (to, own) {
        (Some(to), Some(own)) => Some(to.min(own)),
        (to, own) => to.or(own),
    };
    end.map(|end| (end - from).max(LEAST))
}

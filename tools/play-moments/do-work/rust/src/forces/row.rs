//! One row of `forces.json`. `how` picks the kind of motion, every number tunes it, what is left out is off.

use serde_json::Value;

/// The kinds of motion there is code for. A new force is a new row that names one of these.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum How {
    #[default]
    Fixed,
    Body,
    Walk,
    Swing,
    Chase,
    Steer,
    Train,
    Orbit,
    Drift,
    Crowd,
    Bounce,
    Blow,
    Path,
}

/// How several things put at one point make room for each other.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Start {
    #[default]
    Scatter,
    Rain,
    Heap,
    Burst,
    Rows,
}

macro_rules! numbers {
    ($($name:ident: $left_out:expr,)*) => {
        #[derive(Clone, Copy, Debug, Default)]
        pub struct Row {
            pub how: How,
            pub start: Start,
            $(pub $name: f32,)*
        }

        impl Row {
            pub fn read(row: &Value) -> Row {
                let number = |name: &str, left_out: f32| match row.get(name) {
                    Some(Value::Bool(yes)) => f32::from(u8::from(*yes)),
                    Some(value) => value.as_f64().map_or(left_out, |v| v as f32),
                    None => left_out,
                };
                let word = |name: &str| row.get(name).and_then(Value::as_str).unwrap_or("");
                Row {
                    how: match word("how") {
                        "body" => How::Body,
                        "walk" => How::Walk,
                        "swing" => How::Swing,
                        "chase" => How::Chase,
                        "steer" => How::Steer,
                        "train" => How::Train,
                        "orbit" => How::Orbit,
                        "drift" => How::Drift,
                        "crowd" => How::Crowd,
                        "bounce" => How::Bounce,
                        "blow" => How::Blow,
                        "path" => How::Path,
                        _ => How::Fixed,
                    },
                    start: match word("start") {
                        "rain" => Start::Rain,
                        "heap" => Start::Heap,
                        "burst" => Start::Burst,
                        "rows" => Start::Rows,
                        _ => Start::Scatter,
                    },
                    $($name: number(stringify!($name), $left_out),)*
                }
            }
        }
    };
}

// Speeds are points a second, pulls are points a second each second, times are seconds, angles degrees.
// `size` in a comment means: times the bigger side of the thing.
numbers! {
    pace: 0.0,        // how fast it goes by itself
    gravity: 0.0,
    terminal: 2000.0, // the fastest a thing of weight 1 falls
    drag: 0.0,        // how fast the air takes speed away
    friction: 0.5,
    springy: 1.0,     // times the material's bounce
    floor: 0.0,       // the bottom of the screen holds it
    walls: 0.0,
    pieces: 0.0,      // it lies on others and they on it
    corners: 0.0,     // a round thing gets this many flat sides, so that heaps stand
    roll_drag: 0.0,
    flutter: 0.0,     // how much light things slide sideways as they fall
    spin: 0.0,        // turns a second, in radians, a thing starts with
    kick: 0.0,        // speed it is thrown with
    slide: 0.0,       // pull off the end of a window top it stands on
    tilt: 0.0,        // pull sideways, as a share of gravity: a tray being tipped
    spread: 1.0,      // share of its place that many things fill
    spring: 0.0,      // how quickly it gets where it is going
    damp: 0.0,
    pull: 0.0,        // magnet: pull towards the goal
    turn: 0.0,        // degrees a second it can turn
    near: 0.0,        // size: closer than this to the pointer it keeps straight on
    gap: 1.0,         // size: from one in a line to the next
    radius: 0.0,      // size
    least: 0.0,       // points: the smallest circle
    period: 4.0,
    flat: 1.0,        // share of the circle's height, under 1 it looks seen from the side
    reach: 0.0,       // size: how far it drifts from where it was put
    rate: 0.3,        // how often the drift changes its mind, a second
    sway: 0.0,        // degrees
    sight: 3.0,       // size: how far a crowd sees each other
    apart: 1.2,       // size
    align: 2.0,
    together: 1.0,
    fear: 0.0,        // points: how close the pointer may come
    run: 1.0,         // times the pace when afraid
    climb: 0.0,
    climbs: 0.0,      // 0 to 1: how often it climbs a window in its way and does not walk behind it
    hops_off: 0.0,    // 0 to 1: how often it climbs down at the end of a window and does not turn round
    bob: 0.0,         // share of its height it rises with each step
    lean: 0.0,        // degrees it rocks with each step
    length: 2.0,      // size: the string it hangs on
    swing: 0.0,       // degrees it starts out to one side
    breeze: 0.0,
    hangs: 0.0,       // 1: the string goes up to the top edge of the screen, and the player draws it
    steep: 20.0,      // degrees: a bouncing thing never flies flatter than this to any edge
    gust: 0.0,        // share of the wind that comes and goes
    churn: 0.0,       // points a second of eddies
    swoop: 0.0,       // share of the screen's height a crossing wanders up and down
    pause: 0.0,       // seconds it stands at an edge before it turns
    face: 0.0,        // 1: the picture turns the way it goes
    solid: 0.0,       // 1: bouncing things bounce off it
    loose: 0.0,       // 1: a window that moves slides out from under it
    round: 0.0,       // 1: a path goes round the edges of the screen
    guard: 0.0,       // 1: put at an edge it slides along it, and what gets past it is out
}

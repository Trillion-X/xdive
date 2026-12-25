use crate::{Answer, Ask};

pub fn ask(_: &Ask) -> Answer {
    Answer::NoWay("On this system xDive's app asks, not this part.".into())
}

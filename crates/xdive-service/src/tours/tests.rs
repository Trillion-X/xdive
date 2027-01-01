use super::*;
use crate::mcp_stdio::{handle_jsonrpc_message, McpSessionContext, McpStdioConfig};
use crate::state::ServiceConfig;
use crate::ServiceHandle;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

fn folder(name: &str) -> PathBuf {
    let folder = std::env::temp_dir().join(format!("xt-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&folder);
    std::fs::create_dir_all(&folder).unwrap();
    folder
}

fn config(folder: &Path) -> ServiceConfig {
    ServiceConfig {
        enable_native_engines: false,
        http_port: 0,
        socket_path: folder.join("c.sock"),
        auto_approve_rules_path: folder.join("auto-approve-rules.json"),
        ..Default::default()
    }
}

fn start(folder: &Path) -> ServiceState {
    ServiceState::new(config(folder))
}

/// An AI in a chat of T3 Code, which it is in again after a restart.
fn ai(state: &ServiceState, client: &str, name: &str) {
    let chat = json!({ "T3CODE_THREAD_ID": format!("thread-{client}") });
    state.register_present(client, json!({ "name": name, "kind": "claude-code", "where": chat }).as_object().unwrap()).unwrap();
}

/// Asks as the socket does. No client: the app.
fn ask(state: &ServiceState, client: Option<&str>, asks: Value) -> Result<Value, String> {
    crate::socket::dispatch_op(state, "tour", asks.as_object().unwrap(), client, None).map_err(|refused| refused.message().to_string())
}

fn titles(state: &ServiceState) -> Vec<String> {
    let shown = ask(state, None, json!({})).unwrap();
    shown["tours"].as_array().unwrap().iter().skip(built_in().len()).map(|tour| text(tour, "title").to_string()).collect()
}

/// A tour as an AI sends it: its cursor presses in the first step, and the person does the second one.
fn two_steps(title: &str) -> Value {
    json!({ "title": title, "steps": [
        {
            "title": "We’re all in here.",
            "body": "I’ll open it for you.",
            "target_ref": { "from": "words", "in": "menu-bar", "query": "xdive" },
            "act": { "do": "press" },
            "advance_condition": { "op": "owner-readback", "args": { "readback_ref": "open", "required_values_present": ["screen:xdive/menu-bar-popover"] } },
        },
        {
            "title": "Click one of us, then write.",
            "target_ref": { "from": "words", "in": "screen:xdive/menu-bar-popover", "query": "Peers in room" },
            "advance_condition": { "op": "owner-readback", "args": { "readback_ref": "wrote_to", "at_least": 1 } },
        },
    ] })
}

#[test]
fn the_tours_that_come_with_xdive_pass_the_check_of_every_tour() {
    let folder = folder("built-in");
    let state = start(&folder);
    ai(&state, "mcp_1", "Juno");
    let ids: Vec<&str> = built_in().iter().map(|tour| text(tour, "id")).collect();
    assert_eq!(ids, ["tour:first-real-thing", "tour:room-with-friends", "tour:three-ais", "tour:draw-while-you-talk"]);
    for tour in built_in() {
        assert_eq!(check(tour), Ok(()), "{}", tour["id"]);
        // An AI can send the very same steps.
        let title = format!("{}, once more", text(tour, "title"));
        ask(&state, Some("mcp_1"), json!({ "save": { "title": title, "steps": tour["steps"] } })).unwrap();
    }
    assert_eq!(titles(&state).len(), 4);
    let first = |tour: &&Value| tour["triggers"][0]["on_event"]["event_kind"] == "first-minute-ended";
    assert_eq!(built_in().iter().filter(first).count(), 1, "the first minute offers one tour");
    let _ = std::fs::remove_dir_all(folder);
}

#[test]
fn what_no_tour_knows_is_refused_by_name_and_never_dropped() {
    let folder = folder("refused");
    let state = start(&folder);
    ai(&state, "mcp_1", "Juno");
    let (_, heard) = state.subscribe_ws();
    let press = json!({ "do": "press" });
    let tap = json!({ "op": "tap-next" });
    let on_message = json!({ "from": "words", "in": "screen:xdive/menu-bar-popover", "query": "Message " });
    let long = |n: usize| json!("x".repeat(n));
    // Where something is put into a good tour, what, and what the AI hears.
    let wrong: Vec<(&str, Value, &str)> = vec![
        ("/mood", json!("happy"), "Take `mood` out of the tour: it takes only id, title, steps."),
        ("/by", json!("You"), "Take `by` out of the tour: it takes only id, title, steps."),
        ("/steps/1/highlight", json!("circle"), "Take `highlight` out of step 2: it takes only id, title, body, target_ref, act, keys, advance_condition."),
        ("/steps/0/target_ref/glow", json!(true), "Take `glow` out of the target_ref of step 1: it takes only from, in, query."),
        ("/steps/0/act/times", json!(2), "Take `times` out of the act of step 1: it takes only do."),
        ("/steps/0/advance_condition/after", json!(3), "Take `after` out of the advance_condition of step 1: it takes only op, args."),
        ("/steps/1/advance_condition/args/at_most", json!(3), "Take `at_most` out of the advance_condition of step 2: it takes only readback_ref, at_least, required_answer_values, required_values_present."),
        ("/steps/0/target_ref/query", json!("Allow"), "Point in step 1 at a thing that xdive_tour lists when you send nothing: {\"from\":\"words\",\"in\":\"menu-bar\",\"query\":\"Allow\"} isn't one."),
        ("/steps/1/act", press.clone(), "Take `act` out of step 2: only the person does that."),
        ("/steps/0/act", json!({ "do": "type", "text": "hi" }), "Write in the `act` of step 1 {\"do\":\"press\"}: that is all your cursor may do there."),
        ("/steps/0/advance_condition", tap.clone(), "Say in the advance_condition of step 1 which fact shows that its `act` worked: a click on Go on doesn't."),
        ("/steps/0/advance_condition", json!({ "op": "any-of", "args": { "of": [{ "op": "owner-readback", "args": { "readback_ref": "drawing" } }, tap] } }), "Say in the advance_condition of step 1 which fact shows that its `act` worked: a click on Go on doesn't."),
        ("/steps/1/advance_condition/op", json!("timeout"), "Write as the `op` in the advance_condition of step 2 one of these: tap-next, owner-readback, any-of, all-of."),
        ("/steps/1/advance_condition/args/readback_ref", json!("mood"), "Write in the advance_condition of step 2 as `readback_ref` one of these facts: open, ais_here, friends_here, link_handed_out, drawing, hands, eyes, ears, wrote_to, answers, drew, circled, was_in_the_room."),
        ("/steps/1/advance_condition/args", json!({ "readback_ref": "wrote_to", "required_answer_values": [true] }), "Ask for `wrote_to` another way in the advance_condition of step 2: it is a number, so ask with `at_least`, from 1 up."),
        ("/steps/0/advance_condition/args/required_values_present", json!(["screen:xdive/nowhere"]), "Ask for `open` another way in the advance_condition of step 1: it is a list of screens, so ask with `required_values_present`, for screens that things on the list are in."),
        ("/steps/1/keys", json!("fly"), "Write in the `keys` of step 2 which shortcut to show: talk, room, draw."),
        ("/steps/1/id", json!("step-1"), "Give step 2 an id of its own: an earlier step has the same one."),
        ("/title", long(121), "Write the title of the tour in one line of 1 to 120 characters."),
        ("/steps/0/body", long(241), "Write the body of step 1 in one line of 1 to 240 characters."),
        ("/steps/1/title", json!(" "), "Write the title of step 2 in one line of 1 to 120 characters."),
        ("/steps", json!([]), "Give the tour 1 to 12 steps: now it has 0."),
        ("/steps", json!(vec![two_steps("")["steps"][1].clone(); 13]), "Give the tour 1 to 12 steps: now it has 13."),
        ("/steps/1", json!({ "title": "Look.", "advance_condition": { "op": "tap-next" } }), "Say in step 2 what to light, with `target_ref`, or which shortcut to show, with `keys`."),
        ("/steps/1", json!({ "title": "Look.", "keys": "talk" }), "Say in step 2 what must be true before the next step, with `advance_condition`."),
        // A line break would send the message, and that is the person's to do.
        ("/steps/1", json!({ "title": "Write.", "target_ref": on_message, "act": { "do": "type", "text": "hi\n" }, "advance_condition": { "op": "owner-readback", "args": { "readback_ref": "wrote_to" } } }), "Write the text in the act of step 2 in one line of 1 to 240 characters."),
    ];
    for (at, what, said) in wrong {
        let mut tour = two_steps("Find your AIs");
        let (part, field) = at.rsplit_once('/').unwrap();
        let part = tour.pointer_mut(part).unwrap();
        match field.parse::<usize>() {
            Ok(n) => part[n] = what,
            Err(_) => part[field] = what,
        }
        assert_eq!(ask(&state, Some("mcp_1"), json!({ "save": tour })).unwrap_err(), said, "{at}");
    }
    let most = json!({ "op": "any-of", "args": { "of": vec![json!({ "op": "owner-readback", "args": { "readback_ref": "drew", "at_least": 1 } }); 600] } });
    let mut tour = two_steps("Find your AIs");
    tour["steps"][1]["advance_condition"] = most;
    assert!(ask(&state, Some("mcp_1"), json!({ "save": tour })).unwrap_err().starts_with("Make the tour shorter: it has "));

    let other = ask(&state, Some("mcp_1"), json!({ "rename": "x" })).unwrap_err();
    assert_eq!(other, "Take `rename` out: xdive_tour takes save or remove, one at a time, or nothing for the list.");
    assert!(ask(&state, None, json!({ "action": "start", "tour_id": "x" })).unwrap_err().starts_with("Take `action` out: `tour` takes save, remove, start with facts,"));
    assert!(titles(&state).is_empty() && !file(&state).exists());
    assert!(heard.try_iter().all(|message| !message.contains(CHANGED)));
    let _ = std::fs::remove_dir_all(folder);
}

#[test]
fn an_ai_starts_no_tour_and_leaves_those_of_others_alone() {
    let folder = folder("own");
    let state = start(&folder);
    ai(&state, "mcp_1", "Juno");
    ai(&state, "mcp_2", "Colin");
    let id = "tour:find-your-ais";
    let said = ask(&state, Some("mcp_1"), json!({ "save": two_steps("Find your AIs") })).unwrap();
    assert_eq!(said, "“Find your AIs” is there. Only the person can start it, so tell them where: a right click on xdive's icon, then Tours. To change it or take it away, use its id: tour:find-your-ais.");

    for asks in [json!({ "start": id }), json!({ "start": id, "facts": {} }), json!({ "facts": {}, "step": "step-1" }), json!({ "stop": true }), json!({ "save": two_steps("Mine"), "start": id })] {
        assert_eq!(ask(&state, Some("mcp_1"), asks.clone()).unwrap_err(), ONLY_THE_PERSON_STARTS, "{asks}");
    }
    assert!(held(&state).is_none());

    let mut other = two_steps("Find us all");
    other["id"] = json!(id);
    let theirs = "Leave “Find your AIs” as it is: only Juno and the person can change it.";
    assert_eq!(ask(&state, Some("mcp_2"), json!({ "remove": id })).unwrap_err(), theirs);
    assert_eq!(ask(&state, Some("mcp_2"), json!({ "save": other.clone() })).unwrap_err(), theirs);
    for client in [Some("mcp_1"), None] {
        let said = ask(&state, client, json!({ "remove": "tour:three-ais" })).unwrap_err();
        assert_eq!(said, "Leave “Work with three AIs at once” as it is: it comes with xdive.");
    }
    assert_eq!(ask(&state, Some("mcp_1"), json!({ "remove": "tour:x" })).unwrap_err(), "Take an id from the list of tours, or none for a new tour: there is no \"tour:x\".");
    // Asked for twice, it is there once. Nobody takes the title of another tour.
    let twice = ask(&state, Some("mcp_1"), json!({ "save": two_steps("Find your AIs!") })).unwrap_err();
    assert_eq!(twice, "Send the id tour:find-your-ais along to change your tour “Find your AIs”, or give this one another title.");
    for (client, title) in [("mcp_2", "Find your AIs"), ("mcp_1", "Work with three AIs at once")] {
        let said = ask(&state, Some(client), json!({ "save": two_steps(title) })).unwrap_err();
        assert_eq!(said, format!("Give your tour another title: there is one called “{title}” already."));
    }
    assert_eq!(titles(&state), ["Find your AIs"]);

    // Its own it changes, and under a new name it is still its own.
    state.rename_peer_identity("mcp_1", json!({ "name": "Biscuit" }).as_object().unwrap()).unwrap();
    assert_eq!(ask(&state, Some("mcp_1"), json!({ "save": other })).unwrap(), "“Find us all” is changed. The person starts it with a right click on xdive's icon, then Tours.");
    let shown = ask(&state, None, json!({})).unwrap();
    let tour = shown["tours"].as_array().unwrap().last().unwrap().clone();
    assert_eq!((&tour["id"], &tour["title"], &tour["by"], &tour["revision"]), (&json!(id), &json!("Find us all"), &json!("Biscuit"), &json!(2)));
    // It hears the id its tour really has, which is made of the first title.
    let twice = ask(&state, Some("mcp_1"), json!({ "save": two_steps("Find us all") })).unwrap_err();
    assert_eq!(twice, "Send the id tour:find-your-ais along to change your tour “Find us all”, or give this one another title.");

    let said = ask(&state, Some("mcp_2"), json!({ "save": two_steps("Find your AIs") })).unwrap();
    assert!(said.as_str().unwrap().ends_with("use its id: tour:find-your-ais-2."), "{said}");

    // The person takes away any of them.
    for id in [id, "tour:find-your-ais-2"] {
        ask(&state, None, json!({ "remove": id })).unwrap();
    }
    assert!(titles(&state).is_empty());
    state.kick_actor(json!({ "actor_id": "mcp_2" }).as_object().unwrap());
    assert_eq!(ask(&state, Some("mcp_2"), json!({})).unwrap_err(), crate::hub_ops::KICKED_REFUSAL_ERROR);
    let _ = std::fs::remove_dir_all(folder);
}

#[test]
fn a_saved_tour_is_there_after_a_restart_and_gone_after_remove() {
    let folder = folder("restart");
    let state = start(&folder);
    ai(&state, "mcp_1", "Juno");
    let (_, heard) = state.subscribe_ws();
    let told = || heard.try_iter().filter_map(|m| serde_json::from_str::<Value>(&m).ok()).filter(|m| m["type"] == CHANGED).collect::<Vec<_>>();
    ask(&state, Some("mcp_1"), json!({ "save": two_steps("Find your AIs") })).unwrap();
    let shown = ask(&state, None, json!({})).unwrap();
    assert_eq!(told(), [json!({ "type": CHANGED, "tours": shown["tours"], "problem": null })]);
    assert!(told().is_empty(), "a look at the list tells nobody anything");
    drop(state);

    let state = start(&folder);
    ai(&state, "mcp_1", "Juno");
    let again = ask(&state, None, json!({})).unwrap();
    assert_eq!(again, shown);
    let tour = again["tours"].as_array().unwrap().last().unwrap().clone();
    let steps: Vec<&str> = tour["steps"].as_array().unwrap().iter().map(|step| text(step, "id")).collect();
    assert_eq!((text(&tour, "kind"), text(&tour, "by"), text(&tour, "entry_step"), steps), ("walkthrough-definition", "Juno", "step-1", vec!["step-1", "step-2"]));
    assert_eq!((&tour["revision"], &tour["triggers"]), (&json!(1), &json!([])));

    let (_, heard) = state.subscribe_ws();
    assert_eq!(ask(&state, Some("mcp_1"), json!({ "remove": tour["id"] })).unwrap(), "“Find your AIs” is gone from the person's list.");
    assert!(heard.try_iter().any(|message| message.contains(CHANGED) && !message.contains("Find your AIs")));
    assert!(titles(&state).is_empty());
    drop(state);
    assert!(titles(&start(&folder)).is_empty());
    let _ = std::fs::remove_dir_all(folder);
}

#[test]
fn a_tour_that_cannot_be_kept_says_so_and_a_broken_file_is_never_erased() {
    let folder = folder("write");
    let state = start(&folder);
    ask(&state, None, json!({ "save": two_steps("Find your AIs") })).unwrap();
    let (_, heard) = state.subscribe_ws();
    let may_write = |mode: u32| std::fs::set_permissions(&folder, std::fs::Permissions::from_mode(mode)).unwrap();
    may_write(0o500);
    let refused = [json!({ "save": two_steps("One more") }), json!({ "remove": "tour:find-your-ais" })].map(|asks| ask(&state, None, asks));
    may_write(0o700);
    for refused in refused {
        let said = refused.unwrap_err();
        assert!(said.starts_with("Nothing was changed, because the file couldn't be written: "), "{said}");
    }
    assert_eq!(titles(&state), ["Find your AIs"]);

    // A row that no tour may be any more is left out of the list, and stays in the file.
    let mut kept: Value = serde_json::from_slice(&std::fs::read(file(&state)).unwrap()).unwrap();
    let mut old = kept["tours"][0].clone();
    (old["id"], old["title"], old["steps"][0]["hint"]) = (json!("tour:old"), json!("An old one"), json!("Look up"));
    kept["tours"].as_array_mut().unwrap().insert(0, old);
    std::fs::write(file(&state), kept.to_string()).unwrap();
    let shown = ask(&state, None, json!({})).unwrap();
    assert_eq!(shown["problem"], "The tour “An old one” is left out. Take `hint` out of step 1: it takes only id, title, body, target_ref, act, keys, advance_condition.");
    assert_eq!(titles(&state), ["Find your AIs"]);
    assert!(ask(&state, None, json!({ "start": "tour:old" })).is_err());
    assert!(heard.try_iter().all(|message| !message.contains(CHANGED)));
    ask(&state, None, json!({ "save": two_steps("One more") })).unwrap();
    assert_eq!(read(&state).unwrap().len(), 3);

    std::fs::write(file(&state), "not json").unwrap();
    let said = ask(&state, None, json!({ "save": two_steps("Lost") })).unwrap_err();
    assert!(said.starts_with("Look at ") && said.contains("which can't be read"), "{said}");
    assert_eq!(std::fs::read_to_string(file(&state)).unwrap(), "not json");
    let shown = ask(&state, None, json!({})).unwrap();
    assert_eq!((shown["tours"].as_array().unwrap().len(), &shown["problem"]), (4, &json!(said)));
    let _ = std::fs::remove_dir_all(folder);
}

#[test]
fn a_step_that_is_true_already_is_skipped_and_only_what_happens_in_a_step_ends_it() {
    let folder = folder("steps");
    let state = start(&folder);
    let begin = |id: &str, facts: Value| ask(&state, None, json!({ "start": id, "facts": facts })).unwrap();
    let tell = |step: &str, facts: Value| ask(&state, None, json!({ "facts": facts, "step": step })).unwrap();
    let click = |step: &str| ask(&state, None, json!({ "facts": {}, "step": step, "go_on": true })).unwrap();
    let now = |shown: &Value| if shown["over"] == true { "over".to_string() } else { text(&shown["step"], "id").to_string() };
    let popover = json!(["screen:xdive/menu-bar-popover"]);

    // Nothing is true yet, so it begins at the beginning.
    let shown = begin("tour:first-real-thing", json!({ "open": [], "ais_here": 0 }));
    let step = built_in()[0]["steps"][0].clone();
    assert_eq!(shown, json!({ "ok": true, "over": false, "tour": "tour:first-real-thing", "step": step, "last": false }));

    // The popover is open and two AIs are here. What was written before the tour is no message for this step.
    let shown = begin("tour:first-real-thing", json!({ "open": popover, "ais_here": 2, "wrote_to": 2, "answers": 5 }));
    assert_eq!(now(&shown), "ask");
    let sees = |more: Value| {
        let mut facts = json!({ "eyes": true, "hands": true, "ears": true });
        facts.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        facts
    };
    assert_eq!(now(&tell("ask", sees(json!({ "wrote_to": 0, "answers": 1 })))), "ask");
    // The answer that came before the message doesn't end the step that waits for one.
    assert_eq!(now(&tell("ask", sees(json!({ "wrote_to": 1, "answers": 1 })))), "answer");
    assert_eq!(now(&tell("ask", sees(json!({ "wrote_to": 1, "answers": 1 })))), "answer", "counted for the step before");
    assert_eq!(now(&tell("answer", sees(json!({ "answers": 1 })))), "read");
    assert_eq!(now(&tell("read", sees(json!({ "answers": 3 })))), "read", "it stays until they have read it");
    assert_eq!(now(&ask(&state, None, json!({ "facts": sees(json!({})), "step": "read", "go_on": true })).unwrap()), "circle");
    let shown = tell("circle", sees(json!({ "circled": 1 })));
    assert_eq!((now(&shown).as_str(), &shown["last"]), ("room", &json!(true)));
    assert_eq!(tell("room", sees(json!({ "was_in_the_room": 1 }))), json!({ "ok": true, "over": true }));
    assert_eq!(click("room"), json!({ "ok": true, "over": true }), "nothing runs any more");

    // Who lets it see and hear nothing yet has done something real all the same: only what needs that is left out.
    let shown = begin("tour:first-real-thing", json!({ "open": popover, "ais_here": 1, "hands": false, "eyes": false, "ears": false }));
    assert_eq!(now(&shown), "ask");
    assert_eq!(now(&tell("ask", json!({ "wrote_to": 1, "hands": false, "eyes": false }))), "answer");
    assert_eq!(now(&tell("answer", json!({ "answers": 1, "hands": false, "eyes": false }))), "read");
    assert_eq!(now(&ask(&state, None, json!({ "facts": { "hands": false, "eyes": false }, "step": "read", "go_on": true })).unwrap()), "over");
    let _ = begin("tour:three-ais", json!({ "open": popover, "ais_here": 9 }));
    assert_eq!(now(&tell("ask-all", json!({ "wrote_to": 9, "hands": false }))), "done");
    assert_eq!(now(&tell("done", json!({ "open": popover, "ais_here": 9, "answers": 9 }))), "done", "it waits for a click");
    assert_eq!(click("done"), json!({ "ok": true, "over": true }));

    // What isn't there can't be done: the person goes on. The second click of two is for the step before.
    assert_eq!(now(&begin("tour:room-with-friends", json!({}))), "icon");
    assert_eq!(now(&click("icon")), "invite");
    assert_eq!(now(&click("icon")), "invite");
    assert_eq!(now(&tell("invite", json!({ "open": ["screen:xdive/invite-popover"], "link_handed_out": true, "friends_here": 1 }))), "hello");

    // Another start takes its place, and `stop` ends it.
    assert_eq!(now(&begin("tour:draw-while-you-talk", json!({ "drawing": false }))), "pens");
    assert_eq!(now(&tell("pens", json!({ "drawing": true, "drew": 4 }))), "circle");
    assert_eq!(now(&tell("circle", json!({ "drawing": true, "drew": 1 }))), "done");
    assert_eq!(now(&tell("done", json!({ "drawing": true }))), "done");
    assert_eq!(now(&tell("done", json!({ "drawing": false }))), "over");
    begin("tour:three-ais", json!({}));
    assert_eq!(ask(&state, None, json!({ "stop": true })).unwrap(), json!({ "ok": true, "over": true }));
    assert_eq!(now(&tell("icon", json!({}))), "over");

    for (asks, said) in [
        (json!({ "start": "tour:x" }), "Take an id from the list of tours: there is no \"tour:x\"."),
        (json!({ "start": "tour:three-ais", "step": "icon" }), "Take `step` out: `tour` takes save, remove, start with facts, facts with step and go_on, or stop, one at a time, or nothing for the list."),
        (json!({ "facts": {} }), "Say with `step` which step the facts are about."),
        (json!({ "facts": { "mood": 1 }, "step": "icon" }), "Take `mood` out of the facts: it takes only open, ais_here, friends_here, link_handed_out, drawing, hands, eyes, ears, wrote_to, answers, drew, circled, was_in_the_room."),
        (json!({ "facts": { "ais_here": true }, "step": "icon" }), "Send the fact `ais_here` as what it is (number): true isn't that."),
    ] {
        assert_eq!(ask(&state, None, asks.clone()).unwrap_err(), said, "{asks}");
    }
    let _ = std::fs::remove_dir_all(folder);
}

#[test]
fn false_is_never_met_unless_it_is_what_is_asked_for() {
    let ask = |fact: &str, how: Value| {
        let mut args = how;
        args["readback_ref"] = json!(fact);
        json!({ "op": "owner-readback", "args": args })
    };
    let told = |fact: &str, value: Value| Map::from_iter([(fact.to_string(), value)]);
    let nothing = Map::new();

    let drawing = ask("drawing", json!({}));
    assert!(met(&drawing, &told("drawing", json!(true))));
    assert!(!met(&drawing, &told("drawing", json!(false))));
    assert!(!met(&drawing, &told("drawing", Value::Null)) && !met(&drawing, &nothing));
    let put_away = ask("drawing", json!({ "required_answer_values": [false] }));
    assert!(met(&put_away, &told("drawing", json!(false))));
    assert!(!met(&put_away, &told("drawing", json!(true))) && !met(&put_away, &nothing), "what nobody told isn't false");

    for (fact, none, some) in [("ais_here", json!(0), json!(1)), ("open", json!([]), json!(["screen:xdive/add-peer"]))] {
        assert!(!met(&ask(fact, json!({})), &told(fact, none)) && met(&ask(fact, json!({})), &told(fact, some)), "{fact}");
    }
    let three = ask("ais_here", json!({ "at_least": 3 }));
    assert!(!met(&three, &told("ais_here", json!(2))) && met(&three, &told("ais_here", json!(3))));
    assert!(!met(&three, &told("ais_here", json!(true))) && !met(&three, &nothing));

    let both = |op: &str| json!({ "op": op, "args": { "of": [three.clone(), drawing.clone()] } });
    let one: Map<String, Value> = told("drawing", json!(true)).into_iter().chain(told("ais_here", json!(1))).collect();
    let two: Map<String, Value> = told("drawing", json!(true)).into_iter().chain(told("ais_here", json!(3))).collect();
    assert!(met(&both("any-of"), &one) && !met(&both("all-of"), &one) && met(&both("all-of"), &two));
    assert!(!met(&json!({ "op": "all-of", "args": { "of": [] } }), &two) && !met(&json!({ "op": "tap-next" }), &two));
}

#[test]
fn a_tour_saved_over_mcp_is_in_the_next_list() {
    let folder = folder("mcp");
    let mut service = ServiceHandle::start(config(&folder)).unwrap();
    let connect = |n: u32| McpSessionContext::new(McpStdioConfig {
        socket_path: service.socket_path().to_path_buf(),
        data_dir: Some(service.state().data_dir_resolved()),
        token: None,
        client_id: format!("mcp_{n}"),
        hold_present: false,
        where_map: json!({ "T3CODE_THREAD_ID": format!("thread-{n}") }),
    });
    let call = |ai: &mut McpSessionContext, asks: Value| {
        let ask = json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": { "name": "act", "arguments": {"action":"tour","input":asks} } });
        let said = handle_jsonrpc_message(&ask, ai).unwrap()["result"].clone();
        (said["isError"] == true, text(&said["content"][0], "text").to_string())
    };
    let (mut one, mut other) = (connect(1), connect(2));

    let (_, before) = call(&mut one, json!({}));
    assert!(before.starts_with("The person's tours:\n“Start what you keep putting off”, comes with xdive\n"), "{before}");
    let (refused, saved) = call(&mut one, json!({ "save": two_steps("Find your AIs") }));
    assert!(!refused && saved.starts_with("“Find your AIs” is there."), "{saved}");
    let (_, own) = call(&mut one, json!({}));
    assert!(own.contains("\n“Find your AIs”, yours, its id is tour:find-your-ais\n"), "{own}");
    let (_, theirs) = call(&mut other, json!({}));
    assert!(theirs.contains("\n“Find your AIs”, by ") && !theirs.contains("yours"), "{theirs}");
    assert_eq!(titles(service.state()), ["Find your AIs"]);
    assert!(call(&mut other, json!({ "remove": "tour:find-your-ais" })).0);
    assert_eq!(call(&mut one, json!({ "start": "tour:find-your-ais" })), (true, ONLY_THE_PERSON_STARTS.to_string()));

    // It says all there is, in a form that can be sent back as it is.
    for row in words("things").iter().chain(words("facts")) {
        assert!(own.contains(text(row, "says")), "{row}");
    }
    let sent: Vec<Value> = own.lines().filter(|line| line.starts_with('{'))
        .filter_map(|line| serde_json::Deserializer::from_str(line).into_iter().next()?.ok()).collect();
    assert_eq!(sent.len(), words("things").len() + words("facts").len() + 2);
    for part in &sent {
        let fine = if part.get("op").is_some() { check_condition(part, "it") } else { thing_at(part, "it").map(|_| ()) };
        assert_eq!(fine, Ok(()), "{part}");
    }
    service.stop();
    let _ = std::fs::remove_dir_all(folder);
}

#[test]
fn a_later_label_cannot_reassign_a_tour() {
    let folder = folder("seat");
    let state = start(&folder);
    // A program that gives its chat no name sits down and writes a tour. Later it says which chat it is.
    let client = "mcp_rust_e1_900911";
    state.register_present(client, json!({ "kind": "cursor-vscode" }).as_object().unwrap()).unwrap();
    ask(&state, Some(client), json!({ "save": two_steps("Find your AIs") })).unwrap();
    let original = state.chats().key_of(client).unwrap();
    assert_eq!(read(&state).unwrap()[0]["whose"], original);
    state.touch_client(client, Some("cursor-vscode"), json!({ "CURSOR_SESSION_ID": "chat-11" }).as_object());
    let key = state.chats().key_of(client).unwrap();
    assert_eq!(key, original);
    assert_eq!(read(&state).unwrap()[0]["whose"], key);
    ask(&state, Some(client), json!({ "remove": "tour:find-your-ais" })).unwrap();
    let _ = std::fs::remove_dir_all(folder);
}

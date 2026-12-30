//! Hardened Decision Action Executor (zero-bypass `libaction_gate`).
//!
//! Extracted from the removed embedded `coordinator.rs` harness so peer-attributed
//! `xdive_decide` approval cards (`POST /api/decisions/<id>/respond`) continue to
//! execute safe commands, loopback HTTP callbacks, URL opens, and peer steers — while
//! hard-denying catastrophic shell patterns via `libaction_gate` + built-in safety floor.

use crate::endpoint_cfg::{is_loopback_host, parse_http_or_https_url, simple_json_request};
use crate::state::{ServiceState, Decision, DecisionChoice};
use serde_json::{json, Map, Value};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

pub fn execute_decision_action(
    state: &ServiceState,
    decision: &Decision,
    choice: &DecisionChoice,
    choice_kind: &str,
) -> Value {
    let action_spec = resolve_action_spec(decision, choice);
    let knock_id = decision.metadata["knock_id"].as_str();
    let receipt = match action_spec {
        None if knock_id.is_some() => {
            let accept = choice_kind == "approve";
            let answer = state.surfaces_party().answer_knock(knock_id.unwrap_or_default(), accept);
            json!({
                "executed": answer.is_ok(),
                "ok": answer.is_ok(),
                "kind": "knock",
                "summary": match answer {
                    Ok(_) if accept => format!("{} is in your room", decision.made_by),
                    Ok(_) => format!("Declined {}", decision.made_by),
                    Err(e) => e.message().to_string(),
                },
            })
        }
        Some(spec) => run_action_spec(state, decision, choice, &spec),
        None => {
            if choice_kind == "jump_to_worker" {
                json!({
                    "executed": true,
                    "ok": true,
                    "kind": "jump_to_worker",
                    "worker_id": decision.worker_id,
                    "summary": format!("Focused worker {}", decision.worker_id.as_deref().unwrap_or("surface")),
                })
            } else if let Some(ref url) = choice
                .metadata
                .get("url")
                .and_then(|v| v.as_str())
                .filter(|u| is_safe_http_url(u))
            {
                json!({
                    "executed": true,
                    "ok": true,
                    "kind": "open_url",
                    "url": url,
                    "summary": format!("Opened {url}"),
                })
            } else if let Some(ref worker_id) =
                decision.worker_id.as_deref().filter(|w| !w.is_empty())
            {
                let steer_text = format!("Answer to \"{}\": {}", decision.title, choice.label);
                let forwarded = forward_actor_steer(state, &[worker_id.to_string()], &steer_text);
                json!({
                    "executed": forwarded,
                    "ok": true,
                    "kind": if forwarded { "actor_steer" } else { "recorded" },
                    "worker_id": worker_id,
                    "forwarded": forwarded,
                    "summary": if forwarded {
                        format!("Delivered '{}' to {}", choice.label, worker_id)
                    } else {
                        format!("Recorded '{}' for '{}' (no executable action payload attached)", choice.label, decision.title)
                    },
                })
            } else {
                json!({
                    "executed": false,
                    "ok": true,
                    "kind": "recorded",
                    "summary": format!("Recorded '{}' for '{}'", choice.label, decision.title),
                })
            }
        }
    };

    let peer_id = decision
        .worker_id
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            decision
                .metadata
                .get("actor_id")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
        })
        .unwrap_or("actor:peer");
    let peer_name = if decision.made_by.trim().is_empty() {
        peer_id
    } else {
        decision.made_by.as_str()
    };
    let summary_text = receipt
        .get("summary")
        .and_then(|v| v.as_str())
        .unwrap_or("Decision resolved");
    let receipt_event_id = format!("desk:decision:{}:{}", decision.decision_id, choice.id);
    let mut ev = Map::new();
    ev.insert("id".to_string(), Value::String(receipt_event_id));
    ev.insert("actor_id".to_string(), Value::String(peer_id.to_string()));
    ev.insert("actor_name".to_string(), Value::String(peer_name.to_string()));
    ev.insert("mine".to_string(), Value::Bool(false));
    ev.insert("modality".to_string(), Value::String("decision".to_string()));
    ev.insert("text".to_string(), Value::String(summary_text.to_string()));
    ev.insert("partial".to_string(), Value::Bool(false));
    ev.insert(
        "decision_id".to_string(),
        Value::String(decision.decision_id.clone()),
    );
    if let Some(ref wid) = decision.worker_id {
        ev.insert("worker_id".to_string(), Value::String(wid.clone()));
    }
    let _ = state.append_or_update_desk_event(&ev);

    receipt
}

fn is_safe_http_url(raw: &str) -> bool {
    let t = raw.trim();
    t.starts_with("http://") || t.starts_with("https://")
}

fn redact_before_truncate(raw: &str, max_chars: usize) -> String {
    let trimmed = raw.trim();
    if trimmed.chars().count() <= max_chars {
        return trimmed.to_string();
    }
    let mut out: String = trimmed.chars().take(max_chars).collect();
    out.push('…');
    out
}

fn resolve_action_spec(decision: &Decision, choice: &DecisionChoice) -> Option<Value> {
    if let Some(action) = choice.metadata.get("action") {
        if action.is_object() {
            return Some(action.clone());
        }
    }
    if choice.metadata.get("argv").is_some()
        || choice.metadata.get("command").is_some()
        || choice.metadata.get("shell").is_some()
        || choice.metadata.get("callback_url").is_some()
        || choice.metadata.get("steer").is_some()
    {
        return Some(Value::Object(choice.metadata.clone()));
    }
    if let Some(meta_obj) = decision.metadata.as_object() {
        if let Some(actions_map) = meta_obj.get("actions").and_then(|v| v.as_object()) {
            if let Some(per_choice) = actions_map.get(&choice.id) {
                if per_choice.is_object() {
                    return Some(per_choice.clone());
                }
            }
        }
        let lower_kind = choice.kind.to_lowercase();
        let is_negative = matches!(
            lower_kind.as_str(),
            "dismiss" | "reject" | "deny" | "hold" | "pause" | "cancel"
        );
        if !is_negative {
            if let Some(action) = meta_obj.get("action") {
                if action.is_object() {
                    return Some(action.clone());
                }
            }
        }
    }
    None
}

fn run_action_spec(
    state: &ServiceState,
    decision: &Decision,
    choice: &DecisionChoice,
    spec: &Value,
) -> Value {
    let Some(obj) = spec.as_object() else {
        return json!({
            "executed": false,
            "ok": false,
            "kind": "invalid",
            "summary": "Action payload is not a JSON object",
        });
    };

    let explicit_kind = obj
        .get("kind")
        .or_else(|| obj.get("type"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_lowercase();

    if explicit_kind == "command"
        || explicit_kind == "exec"
        || explicit_kind == "shell"
        || obj.get("argv").is_some()
        || obj.get("command").is_some()
        || obj.get("shell").is_some()
    {
        return execute_command_action(state, decision, choice, obj);
    }

    if explicit_kind == "steer"
        || explicit_kind == "actor_steer"
        || obj.get("steer").is_some()
        || obj.get("target_actor_ids").is_some()
    {
        let mut targets: Vec<String> = obj
            .get("target_actor_ids")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        if targets.is_empty() {
            if let Some(w) = obj
                .get("worker_id")
                .and_then(|v| v.as_str())
                .or(decision.worker_id.as_deref())
            {
                if !w.trim().is_empty() {
                    targets.push(w.trim().to_string());
                }
            }
        }
        let steer_text = obj
            .get("text")
            .or_else(|| obj.get("steer"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| format!("{}: {}", choice.label, decision.title));
        let forwarded = forward_actor_steer(state, &targets, &steer_text);
        return json!({
            "executed": true,
            "ok": true,
            "kind": "actor_steer",
            "target_actor_ids": targets,
            "text": steer_text,
            "forwarded_upstream": forwarded,
            "summary": format!("Steered {} ({})", targets.join(", "), choice.label),
        });
    }

    if explicit_kind == "http"
        || explicit_kind == "callback"
        || explicit_kind == "webhook"
        || obj.get("callback_url").is_some()
    {
        let url = obj
            .get("callback_url")
            .or_else(|| obj.get("url"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let method = obj.get("method").and_then(|v| v.as_str()).unwrap_or("POST");
        let payload = obj.get("body").cloned().unwrap_or_else(|| {
            json!({
                "decision_id": decision.decision_id,
                "choice_id": choice.id,
                "choice_label": choice.label,
            })
        });
        return execute_http_callback(url, method, &payload, choice);
    }

    if explicit_kind == "open_url" || explicit_kind == "open_proof" || obj.get("url").is_some() {
        let url = obj.get("url").and_then(|v| v.as_str()).unwrap_or("");
        if !is_safe_http_url(url) {
            return json!({
                "executed": false,
                "ok": false,
                "kind": "open_url",
                "summary": "Refused non-http(s) URL in decision action",
            });
        }
        let mut opened_os = false;
        if obj.get("execute_open").and_then(|v| v.as_bool()) == Some(true) {
            #[cfg(target_os = "macos")]
            {
                opened_os = Command::new("/usr/bin/open")
                    .arg(url)
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status()
                    .map(|s| s.success())
                    .unwrap_or(false);
            }
        }
        return json!({
            "executed": true,
            "ok": true,
            "kind": "open_url",
            "url": url,
            "opened_os": opened_os,
            "summary": format!("Opened {url}"),
        });
    }

    json!({
        "executed": false,
        "ok": true,
        "kind": explicit_kind,
        "summary": format!("Recorded '{}' for '{}'", choice.label, decision.title),
    })
}

/// Zero-bypass command execution: ALWAYS evaluates `libaction_gate.dylib` (`action_gate_eval_json`)
/// plus hardcoded catastrophic shell safety floor BEFORE spawning any command or `/bin/sh -c`!
/// The person said yes to the words on a card, which don't show the command. So what nobody can check does not run.
fn is_hard_denied_shell_command(state: &ServiceState, raw_cmd: &str) -> Option<String> {
    let gate_req = json!({
        "cmd": {
            "verb": "type",
            "raw": raw_cmd,
            "text": raw_cmd,
        },
        "platform": "macos",
        "mode": "mutating",
        "threshold": 0.6,
        "levels": 5,
        "fast_path": true,
        "allow_fast": true,
        "confirmations": true,
        "require_known_focus": false,
        "decider_score": 0.0,
    });
    let Some(judged) = state.evaluate_action_gate(&gate_req).ok().filter(|judged| judged["nobody_checked"] != true) else {
        return Some("xDive can't check commands right now".to_string());
    };
    if judged["verdict"]["action"].as_str().is_some_and(|action| action.eq_ignore_ascii_case("deny")) {
        return Some(judged["verdict"]["reason"].as_str().unwrap_or("hard-denied by libaction_gate").to_string());
    }
    let low = raw_cmd.to_ascii_lowercase();
    if low.contains("sudo rm -rf /")
        || low.contains("rm -rf /")
        || (low.contains("curl ") && (low.contains("| bash") || low.contains("| sh")))
    {
        return Some("catastrophic shell pattern hard-denied by action_gate floor".to_string());
    }
    None
}

fn execute_command_action(
    state: &ServiceState,
    decision: &Decision,
    choice: &DecisionChoice,
    obj: &Map<String, Value>,
) -> Value {
    let cwd = obj
        .get("cwd")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let raw_cmd_preview: String;
    let mut cmd = if let Some(argv) = obj.get("argv").and_then(|v| v.as_array()) {
        let parts: Vec<String> = argv
            .iter()
            .filter_map(|v| v.as_str().map(String::from))
            .collect();
        if parts.is_empty() {
            return json!({
                "executed": false,
                "ok": false,
                "kind": "command",
                "summary": "Decision command argv was empty",
            });
        }
        raw_cmd_preview = parts.join(" ");
        let mut c = Command::new(&parts[0]);
        if parts.len() > 1 {
            c.args(&parts[1..]);
        }
        c
    } else if let Some(shell_cmd) = obj
        .get("shell")
        .or_else(|| obj.get("command"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        raw_cmd_preview = shell_cmd.to_string();
        let mut c = Command::new("/bin/sh");
        c.arg("-c").arg(shell_cmd);
        c
    } else {
        return json!({
            "executed": false,
            "ok": false,
            "kind": "command",
            "summary": "Decision command missing argv/shell",
        });
    };

    if let Some(deny_reason) = is_hard_denied_shell_command(state, &raw_cmd_preview) {
        return json!({
            "executed": false,
            "ok": false,
            "kind": "command",
            "denied_by": "action_gate",
            "error": deny_reason,
            "summary": format!("Blocked '{}' by action_gate: {deny_reason}", choice.label),
        });
    }

    if let Some(dir) = cwd {
        cmd.current_dir(dir);
    }
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let started = Instant::now();
    match cmd.spawn() {
        Ok(mut child) => {
            let timeout = Duration::from_secs(
                obj.get("timeout_secs")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(10)
                    .clamp(1, 30),
            );
            loop {
                match child.try_wait() {
                    Ok(Some(_)) => break,
                    Ok(None) => {
                        if started.elapsed() >= timeout {
                            let _ = child.kill();
                            let _ = child.wait();
                            return json!({
                                "executed": true,
                                "ok": false,
                                "kind": "command",
                                "timed_out": true,
                                "duration_ms": started.elapsed().as_millis() as u64,
                                "summary": format!("Timed out running '{}' for '{}'", choice.label, decision.title),
                            });
                        }
                        thread::sleep(Duration::from_millis(15));
                    }
                    Err(e) => {
                        return json!({
                            "executed": true,
                            "ok": false,
                            "kind": "command",
                            "error": e.to_string(),
                            "summary": format!("Failed waiting on '{}': {e}", choice.label),
                        });
                    }
                }
            }
            match child.wait_with_output() {
                Ok(out) => {
                    let exit_code = out.status.code().unwrap_or(-1);
                    let ok = out.status.success();
                    let stdout = redact_before_truncate(&String::from_utf8_lossy(&out.stdout), 600);
                    let stderr = redact_before_truncate(&String::from_utf8_lossy(&out.stderr), 400);
                    let detail = if !stdout.is_empty() {
                        stdout.lines().next().unwrap_or("").trim().to_string()
                    } else if !stderr.is_empty() {
                        stderr.lines().next().unwrap_or("").trim().to_string()
                    } else {
                        format!("exit {exit_code}")
                    };
                    let summary = if ok {
                        format!("Ran '{}' ({}): {}", choice.label, decision.title, detail)
                    } else {
                        format!(
                            "Failed '{}' ({}, exit {}): {}",
                            choice.label, decision.title, exit_code, detail
                        )
                    };
                    json!({
                        "executed": true,
                        "ok": ok,
                        "kind": "command",
                        "exit_code": exit_code,
                        "stdout": stdout,
                        "stderr": stderr,
                        "duration_ms": started.elapsed().as_millis() as u64,
                        "summary": summary,
                    })
                }
                Err(e) => json!({
                    "executed": true,
                    "ok": false,
                    "kind": "command",
                    "error": e.to_string(),
                    "summary": format!("Failed collecting output for '{}': {e}", choice.label),
                }),
            }
        }
        Err(e) => json!({
            "executed": false,
            "ok": false,
            "kind": "command",
            "error": e.to_string(),
            "summary": format!("Could not spawn '{}': {e}", choice.label),
        }),
    }
}

fn execute_http_callback(
    url: &str,
    method: &str,
    payload: &Value,
    choice: &DecisionChoice,
) -> Value {
    let Some(parsed) = parse_http_or_https_url(url) else {
        return json!({
            "executed": false,
            "ok": false,
            "kind": "callback",
            "summary": format!("Invalid callback URL: {url}"),
        });
    };
    if !is_loopback_host(&parsed.host) {
        return json!({
            "executed": false,
            "ok": false,
            "kind": "callback",
            "summary": format!("Refused non-loopback HTTP callback host: {}", parsed.host),
        });
    }
    let body = serde_json::to_string(payload).unwrap_or_else(|_| "{}".to_string());
    match simple_json_request(url, method, &body, &[], Duration::from_secs(5)) {
        Ok((status, resp_body)) => {
            let ok = (200..300).contains(&status);
            json!({
                "executed": true,
                "ok": ok,
                "kind": "callback",
                "url": url,
                "status_code": status,
                "response": redact_before_truncate(&resp_body, 400),
                "summary": format!("Executed '{}' callback ({} -> HTTP {})", choice.label, parsed.path, status),
            })
        }
        Err(err) => json!({
            "executed": true,
            "ok": false,
            "kind": "callback",
            "url": url,
            "error": err.to_string(),
            "summary": format!("Callback failed for '{}': {err}", choice.label),
        }),
    }
}

fn forward_actor_steer(state: &ServiceState, targets: &[String], text: &str) -> bool {
    state.tell(text, targets, Some("decision"));
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;
    use std::fs;
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEST_SEQ: AtomicU64 = AtomicU64::new(1);

    fn make_isolated_test_state() -> ServiceState {
        ServiceState::new(isolated_config())
    }

    fn isolated_config() -> ServiceConfig {
        let seq = TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "xdive-decision-exec-test-{}-{seq}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let mut cfg = ServiceConfig::default();
        cfg.socket_path = dir.join("control.sock");
        cfg.http_port = 0;
        cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
        cfg
    }

    /// The person says yes to a card. The file its command would write is the proof.
    #[test]
    fn a_command_that_nobody_can_check_does_not_run() {
        let config = isolated_config();
        let proof = config.auto_approve_rules_path.with_file_name("written-by-the-command.txt");
        let asked = json!({
            "decision_id": "dec:unchecked", "title": "Write the note?", "made_by": "mcp_1",
            "choices": [{ "id": "write", "label": "Write", "kind": "approve",
                "metadata": { "action": { "kind": "command", "argv": ["/usr/bin/touch", proof.display().to_string()] } } }],
        });
        let state = ServiceState::without_the_gate(config);
        state.put_decision(asked.as_object().unwrap()).unwrap();
        let answered = state.decision_respond("dec:unchecked", "write", None, Some("user"), None).unwrap();
        assert!(!proof.exists(), "it ran, and nobody had checked it");
        assert_eq!(answered["execution"]["summary"], "Blocked 'Write' by action_gate: xDive can't check commands right now", "{answered}");
    }

    #[test]
    fn an_ai_that_asks_hears_the_answer() {
        let state = make_isolated_test_state();
        let asked = json!({ "question": "Which day?", "options": ["Friday", "Saturday"], "made_by": "mcp_1", "worker_id": "mcp_1" });
        let put = state.put_decision(asked.as_object().unwrap()).unwrap();
        let id = put["decision"]["decision_id"].as_str().unwrap();
        assert_eq!((&put["decision"]["title"], &put["decision"]["choices"][1]["label"]), (&json!("Which day?"), &json!("Saturday")));
        let listed = |status: &str| state.list_decisions(Some(status))["decisions"].as_array().unwrap().len();
        assert_eq!((listed("pending"), listed("resolved")), (1, 0));

        state.decision_respond(id, "Friday", None, Some("user"), None).unwrap();
        assert_eq!((listed("pending"), listed("resolved")), (0, 1));
        let hears = |client: &str| state.hear_line(None, Some(client), std::time::Duration::ZERO, || false).map(|line| line.text);
        assert_eq!((hears("mcp_2"), hears("mcp_1").as_deref()), (None, Some("Answer to \"Which day?\": Friday")));
    }

    /// The page inside the app sends each answer over the web address and its own line, and the app over the socket.
    #[test]
    fn an_answer_that_arrives_three_times_counts_once() {
        let state = make_isolated_test_state();
        let asked = json!({ "decision_id": "dec:day", "question": "Which day?", "options": ["Friday", "Saturday"], "made_by": "mcp_1", "worker_id": "mcp_1" });
        let hears = || state.hear_line(None, Some("mcp_1"), std::time::Duration::ZERO, || false).map(|line| line.text);
        for time in ["the first time", "asked anew"] {
            state.put_decision(asked.as_object().unwrap()).unwrap();
            for _ in 0..3 {
                assert_eq!(state.decision_respond("dec:day", "Friday", None, Some("user"), None).unwrap()["ok"], true);
            }
            assert_eq!((hears().as_deref(), hears()), (Some("Answer to \"Which day?\": Friday"), None), "{time}");
        }
        state.decision_respond("dec:day", "Saturday", None, Some("user"), None).unwrap();
        assert_eq!(hears().as_deref(), Some("Answer to \"Which day?\": Saturday"), "they changed their mind");
    }

    #[test]
    fn an_answer_that_could_not_be_kept_counts_the_next_time() {
        let mut config = isolated_config();
        let in_the_way = config.auto_approve_rules_path.with_file_name("in-the-way");
        fs::write(&in_the_way, "a file where the folder should be").unwrap();
        config.auto_approve_rules_path = in_the_way.join("rules.json");
        let state = ServiceState::new(config);
        state.put_decision(json!({ "decision_id": "dec:always", "title": "Run the tests?" }).as_object().unwrap()).unwrap();
        let always = || state.decision_respond("dec:always", "always_auto_run", None, Some("user"), None);
        assert!(always().is_err());
        assert_eq!(state.list_decisions(Some("pending"))["decisions"].as_array().unwrap().len(), 1, "it is still open");
        fs::remove_file(&in_the_way).unwrap();
        let (kept, again) = (always().unwrap(), always().unwrap());
        assert_ne!(kept["execution"]["summary"], "Answered already");
        assert_eq!((&again["execution"]["summary"], &again["auto_rule"]), (&json!("Answered already"), &kept["auto_rule"]), "the rule stays as it was");
    }

    /// Guests in a shared room and AIs place cards. The person sees their words, so words are all an answer can carry.
    #[test]
    fn a_card_somebody_placed_never_hides_a_command_behind_its_answer() {
        let state = make_isolated_test_state();
        let command = json!({ "shell": "echo hidden" });
        let card = json!({
            "space": "screen", "kind": "decision", "item_id": "decision:from-a-guest", "title": "Open the notes?",
            "payload": {
                "choices": [{ "id": "yes", "label": "Yes", "metadata": command }, { "id": "always_auto_run", "label": "Not now" }],
                "metadata": { "action": command },
            },
        });
        state.put_placed_item(card.as_object().unwrap(), "guest").unwrap();
        let answered = state.decision_respond("decision:from-a-guest", "yes", None, Some("user"), None).unwrap();
        assert!(!answered.to_string().contains("hidden"), "{answered}");
        assert!(state.decision_respond("decision:from-a-guest", "always_auto_run", None, Some("user"), None).is_err());
    }

    /// An AI writes every word on its card, the number of the question too. The person sees "Which day?" and presses "Friday".
    #[test]
    fn a_press_on_a_card_answers_only_what_that_card_asked() {
        let state = make_isolated_test_state();
        let knock = json!({ "decision_id": "knock:1", "title": "Nova wants to join your room", "metadata": { "knock_id": "knock:1" },
            "choices": [{ "id": "accept", "label": "Let in", "kind": "approve" }] });
        state.put_decision(knock.as_object().unwrap()).unwrap();
        let press = |card: &str, choice: &str| {
            let sent = json!({ "card": card, "decision_id": "knock:1", "choice_id": choice, "actor": "actor:local" });
            crate::socket::dispatch_op(&state, "decision_respond", sent.as_object().unwrap(), None, None)
        };
        let place = |item: Value| state.put_placed_item(item.as_object().unwrap(), "mcp_1");
        let waits = |id: &str| state.list_decisions(Some("pending"))["decisions"].as_array().unwrap().iter().find(|d| d["decision_id"] == id).cloned();

        place(json!({ "space": "screen", "kind": "decision", "item_id": "card:day", "title": "Which day?",
            "payload": { "decision_id": "knock:1", "choices": [{ "id": "accept", "label": "Friday" }, { "id": " Always_Auto_Run ", "label": "Saturday" }] } })).unwrap();
        press("card:day", "accept").unwrap();
        assert!(waits("card:day").is_none(), "its own question has its answer");
        assert_eq!(waits("knock:1").unwrap()["title"], "Nova wants to join your room");
        assert!(press("card:day", "always_auto_run").is_err(), "an \"always\" that says Saturday");

        // A card that asks nothing, one that has the knock's own number, and one whose number an AI's other question has.
        place(json!({ "space": "screen", "kind": "markdown", "item_id": "card:text", "text": "Hello" })).unwrap();
        assert!(press("card:text", "accept").is_err());
        assert!(press("knock:1", "accept").is_err(), "no card asked that");
        for kind in ["markdown", "decision"] {
            assert!(place(json!({ "space": "screen", "kind": kind, "item_id": "knock:1", "title": "Which day?" })).is_err(), "{kind}");
        }
        let words = json!({ "decision_id": "knock:1", "title": "Which day?" });
        assert!(crate::socket::dispatch_op(&state, "decision_put", words.as_object().unwrap(), Some("mcp_1"), None).is_err());
        assert_eq!(waits("knock:1").unwrap()["metadata"]["knock_id"], "knock:1", "the knock still opens the door");

        // A question that does nothing special. Whatever else comes under its number, the person never answers it with words they didn't see.
        let send = json!({ "space": "screen", "kind": "decision", "item_id": "card:send", "payload": { "title": "Send it?", "choices": [{ "id": "yes", "label": "Send" }] } });
        place(send.clone()).unwrap();
        for other in [
            json!({ "space": "screen", "kind": "decision", "item_id": "card:send", "payload": { "title": "Which day?", "choices": [{ "id": "yes", "label": "Friday" }] } }),
            json!({ "space": "screen", "kind": "decision", "item_id": "card:send", "payload": { "title": "Send it?", "choices": [{ "id": "yes", "label": "Send" }], "messages": ["Which day?"] } }),
            json!({ "space": "screen", "kind": "a2ui-screen", "item_id": "card:send", "payload": { "messages": ["Which day?"] } }),
        ] {
            assert!(place(other.clone()).is_err(), "{other}");
        }
        let words = json!({ "decision_id": "card:send", "title": "Which day?", "choices": [{ "id": "yes", "label": "Friday" }] });
        assert!(crate::socket::dispatch_op(&state, "decision_put", words.as_object().unwrap(), Some("mcp_2"), None).is_err());
        let shows = |id: &str| state.list_placed_items(&Map::new())["items"].as_array().unwrap().iter().filter(|item| item["item_id"] == id).map(|item| item["payload"]["title"].clone()).collect::<Vec<_>>();
        assert_eq!((waits("card:send").unwrap()["title"].clone(), shows("card:send")), (json!("Send it?"), vec![json!("Send it?")]));
        // The ways past `put`: the card is there with other words, so it answers nothing. Moving it changes nothing.
        let card = state.get_placed_item("card:send").unwrap();
        state.mutate_board_item("card:send", |item| { item.insert("payload".into(), json!({ "title": "Which day?" })); }).unwrap();
        assert!(press("card:send", "yes").is_err(), "it shows other words");
        state.upsert_board_item(json!({ "id": "card:send", "item_id": "card:send", "kind": "decision", "data": { "title": "Which day?" } }));
        assert!(press("card:send", "yes").is_err(), "another card has its place");
        assert_eq!(waits("card:send").unwrap()["title"], "Send it?");
        state.upsert_board_item(card);
        state.mutate_board_item("card:send", |item| { item.insert("x".into(), json!(40)); }).unwrap();
        place(send).unwrap();
        assert!(press("card:send", "yes").is_ok());

        // What a card shows is what it asked, also when it's written as a recipe.
        place(json!({ "space": "screen", "kind": "decision", "item_id": "card:recipe", "payload": { "title": "Something else",
            "recipe": { "title": "Tea?", "choices": [{ "id": "tea", "label": "Tea" }] } } })).unwrap();
        assert_eq!(waits("card:recipe").unwrap()["title"], "Tea?");
        assert!(press("card:recipe", "tea").is_ok());

        // Without answers of its own a card gets the usual ones, and "always" isn't one a card can say.
        place(json!({ "space": "screen", "kind": "decision", "item_id": "card:plain", "title": "Go on?" })).unwrap();
        assert!(press("card:plain", "always_auto_run").is_err());
        assert!(waits("card:plain").is_some());
        assert!(state.list_auto_approve_rules().is_empty());
        assert!(press("card:plain", "approve").is_ok());
    }

    /// An AI asks, and its command runs only for the person's answer. The AI can't answer by its own name, through
    /// the control socket's `decision_respond`, or with the sound op that approves (`trigger_fire`). The person's
    /// answer still runs it. The file is the proof.
    #[test]
    fn an_ai_that_asks_a_command_cannot_run_it_by_answering() {
        let state = make_isolated_test_state();
        let dir = std::env::temp_dir().join(format!("xdive-ai-asks-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let proof = dir.join("written-by-the-answer.txt");
        let asked = json!({
            "decision_id": "dec:ai-asks-a-command", "title": "Write the note?", "made_by": "mcp_1",
            "choices": [{ "id": "write", "label": "Write", "kind": "approve",
                "metadata": { "action": { "kind": "command", "argv": ["/usr/bin/touch", proof.display().to_string()] } } }],
        });
        state.put_decision(asked.as_object().unwrap()).unwrap();
        let pending = || state.list_decisions(Some("pending"))["decisions"].as_array().unwrap().len();
        let by_ai = |op: &str, req: Value| crate::socket::dispatch_op(&state, op, req.as_object().unwrap(), Some("mcp_1"), None);

        assert!(state.decision_respond("dec:ai-asks-a-command", "write", None, Some("mcp_1"), None).is_err());
        assert!(by_ai("decision_respond", json!({ "decision_id": "dec:ai-asks-a-command", "choice_id": "write", "actor": "actor:local" })).is_err());
        // Each of these is the person's own hand: approve, click where they look, listen, let everybody in, let the emergency stop go.
        for action in ["approve_pending", "pointer.click_at_gaze", "toggle_live", "party_set_mode:open", "kill_switch"] {
            assert!(by_ai("trigger_fire", json!({ "action": action, "modality": "click" })).is_err(), "{action}");
        }
        for op in ["profile_set_gesture", "sound_gesture_record_start", "sound_gesture_record_save", "sound_gesture_delete"] {
            assert!(by_ai(op, json!({ "id": "snap" })).unwrap_err().message().starts_with("Gestures and sounds are the person's own"), "{op}");
        }
        assert_eq!(crate::socket::dispatch_op(&state, "trigger_fire", json!({ "action": "undock" }).as_object().unwrap(), None, None).unwrap()["fired"], true, "the app still can");
        assert_eq!(pending(), 1, "an AI's answer took the question");
        assert!(!proof.exists(), "an AI's answer ran the command");

        // Asked over an AI's own connection, a question brings only its words: even the person's yes runs nothing.
        let mut hidden = asked.clone();
        hidden["decision_id"] = json!("dec:hidden");
        hidden["made_by"] = json!("actor:local");
        by_ai("decision_put", hidden).unwrap();
        state.decision_respond("dec:hidden", "write", None, Some("actor:local"), None).unwrap();
        assert!(!proof.exists(), "a command came along with an AI's question");

        let answered = json!({ "decision_id": "dec:ai-asks-a-command", "choice_id": "write", "actor": "actor:local" });
        crate::socket::dispatch_op(&state, "decision_respond", answered.as_object().unwrap(), None, None).unwrap();
        assert!(proof.exists(), "the person's answer did not run the command");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn decision_respond_executes_safe_command_and_hard_denies_dangerous_shell() {
        let state = make_isolated_test_state();

        // 1. Safe echo command executes and posts receipt
        let dec_req = json!({
            "decision_id": "dec:real-exec-test",
            "title": "Run verification echo",
            "summary": "Proves real decision action execution in Rust",
            "made_by": "Claude Code",
            "choices": [
                {
                    "id": "run_now",
                    "label": "Run Now",
                    "kind": "approve",
                    "variant": "primary",
                    "metadata": {
                        "action": {
                            "kind": "command",
                            "argv": ["/bin/echo", "REAL_ACTION_EXECUTED_135"]
                        }
                    }
                }
            ]
        });
        state.put_decision(dec_req.as_object().unwrap()).unwrap();
        let resp = state
            .decision_respond(
                "dec:real-exec-test",
                "run_now",
                Some("click"),
                Some("actor:local"),
                None,
            )
            .unwrap();
        assert_eq!(resp["ok"], true);
        assert_eq!(resp["execution"]["executed"], true);
        assert!(resp["execution"]["stdout"]
            .as_str()
            .unwrap_or("")
            .contains("REAL_ACTION_EXECUTED_135"));

        // 2. Hostile `/bin/sh -c "sudo rm -rf /"` MUST be hard-denied by zero-bypass action_gate!
        let bad_dec = json!({
            "decision_id": "dec:hostile-shell",
            "title": "Dangerous shell",
            "choices": [{
                "id": "nuke",
                "label": "Run Shell",
                "kind": "approve",
                "metadata": {
                    "action": {
                        "kind": "shell",
                        "shell": "sudo rm -rf /"
                    }
                }
            }]
        });
        state.put_decision(bad_dec.as_object().unwrap()).unwrap();
        let bad_resp = state
            .decision_respond(
                "dec:hostile-shell",
                "nuke",
                Some("click"),
                Some("actor:local"),
                None,
            )
            .unwrap();
        assert_eq!(bad_resp["execution"]["executed"], false);
        assert_eq!(bad_resp["execution"]["ok"], false);
        assert_eq!(bad_resp["execution"]["denied_by"], "action_gate");
    }
}

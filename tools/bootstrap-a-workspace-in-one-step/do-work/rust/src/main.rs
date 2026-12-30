use bootstrap_workspace::{apply, load_manifest, plan, rollback, verify, BootstrapOptions};
use std::path::PathBuf;

fn print_help() {
    eprintln!(
        "bootstrap-workspace — Single-step transactional workspace bootstrapper\n\n\
         USAGE:\n\
           bootstrap-workspace (--plan | --apply | --verify | --rollback | --prompt) [OPTIONS]\n\n\
         OPTIONS:\n\
           --plan                   Read-only discovery plan (with plan_blake3)\n\
           --apply                  Install ~/.local/bin/xdive shim, wire native 34-tool Rust MCP, write bootstrap-receipt.json\n\
           --verify                 Verify shim, native Rust MCP entries, and receipt integrity\n\
           --rollback               Restore exact pre-state from backup manifest\n\
           --prompt                 Print canonical AI setup prompt from bootstrap-manifest.json\n\
           --home <dir>             Override HOME directory\n\
           --workspace <dir>        Override workspace directory for pointer discovery\n\
           --catalog <path>         Explicit path to agent-harnesses.json\n\
           --service <path>          Explicit path to xdive-service binary\n\
           --harnesses <csv>        Comma-separated harness IDs for per-harness opt-in\n\
           --plan-hash <blake3>     CAS guard for --apply\n\
           --txn <id>               Explicit transaction id for --rollback\n\
           --force                  Allow --rollback to overwrite later manual edits\n\
           --dry-run                Do not modify disk on --apply\n\
           --json                   Print JSON output (default)\n\
           -h, --help               Print this help"
    );
}

fn main() {
    let mut mode: Option<&'static str> = None;
    let mut opts = BootstrapOptions::default();
    let mut txn_id: Option<String> = None;
    let mut force = false;

    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                print_help();
                return;
            }
            "--plan" => mode = Some("plan"),
            "--apply" | "--auto" => mode = Some("apply"),
            "--verify" => mode = Some("verify"),
            "--rollback" => mode = Some("rollback"),
            "--prompt" => mode = Some("prompt"),
            "--dry-run" => opts.dry_run = true,
            "--force" => force = true,
            "--json" => {}
            "--home" => {
                if let Some(v) = args.next() {
                    opts.home = PathBuf::from(v);
                    opts.apps_dirs = vec![PathBuf::from("/Applications"), opts.home.join("Applications")];
                }
            }
            "--workspace" => {
                if let Some(v) = args.next() {
                    opts.workspace = Some(PathBuf::from(v));
                }
            }
            "--catalog" => {
                if let Some(v) = args.next() {
                    opts.catalog_path = Some(PathBuf::from(v));
                }
            }
            "--service" | "--daemon" => { // OP-W5 compatibility for existing scripts.
                if let Some(v) = args.next() {
                    opts.service_binary_override = Some(PathBuf::from(v));
                }
            }
            "--harnesses" => {
                if let Some(v) = args.next() {
                    let list: Vec<String> = v
                        .split(',')
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty())
                        .collect();
                    if !list.is_empty() {
                        opts.harnesses = Some(list);
                    }
                }
            }
            "--plan-hash" => {
                opts.plan_hash = args.next();
            }
            "--txn" => {
                txn_id = args.next();
            }
            other => {
                eprintln!("error: unknown argument: {other}");
                print_help();
                std::process::exit(2);
            }
        }
    }

    match mode.unwrap_or("plan") {
        "prompt" => match load_manifest(opts.manifest_path.as_deref()) {
            Ok((m, _)) => println!("{}", m.ai_setup_prompt),
            Err(e) => {
                eprintln!("error: {e}");
                std::process::exit(1);
            }
        },
        "plan" => match plan(&opts) {
            Ok(p) => println!("{}", serde_json::to_string_pretty(&p).unwrap()),
            Err(e) => {
                eprintln!("error: {e}");
                std::process::exit(1);
            }
        },
        "apply" => match apply(&opts) {
            Ok(res) => println!("{}", serde_json::to_string_pretty(&res).unwrap()),
            Err(e) => {
                eprintln!("error: {e}");
                std::process::exit(1);
            }
        },
        "verify" => match verify(&opts) {
            Ok(res) => {
                println!("{}", serde_json::to_string_pretty(&res).unwrap());
                if !res.ok {
                    std::process::exit(1);
                }
            }
            Err(e) => {
                eprintln!("error: {e}");
                std::process::exit(1);
            }
        },
        "rollback" => match rollback(&opts, txn_id.as_deref(), force) {
            Ok(res) => {
                println!("{}", serde_json::to_string_pretty(&res).unwrap());
                if !res.ok {
                    std::process::exit(1);
                }
            }
            Err(e) => {
                eprintln!("error: {e}");
                std::process::exit(1);
            }
        },
        _ => unreachable!(),
    }
}

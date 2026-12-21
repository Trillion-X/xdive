//! DATA-driven stack instructions and skills progressive-disclosure loader.
//!
//! Full Rust port of `server/stack_instructions.py`:
//! - Zero hardcoded repo paths; configured via DATA JSON, explicit lists, env vars, or opt-in workspace discovery.
//! - Simple YAML frontmatter parser (quoted scalars, folded `>`/`|`, indented continuations).
//! - mtime + byte-size validated UTF-8 file cache (`MtimeTextCache`) with 512 KiB safety ceiling.
//! - Progressive disclosure: `index()`, `prompt_summary()`, `read_instructions(path)`, `read_skill(name)`.

use crate::error::VoiceDeskError;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

pub const DEFAULT_MAX_FILE_BYTES: u64 = 512 * 1024;

pub fn parse_path_list(raw: Option<&Value>) -> Vec<String> {
    let Some(v) = raw else {
        return Vec::new();
    };
    if let Some(arr) = v.as_array() {
        return arr
            .iter()
            .filter_map(|x| x.as_str().map(str::trim).filter(|s| !s.is_empty()).map(String::from))
            .collect();
    }
    if let Some(s) = v.as_str() {
        return parse_path_list_str(s);
    }
    Vec::new()
}

pub fn parse_path_list_str(s: &str) -> Vec<String> {
    let trimmed = s.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    if trimmed.starts_with('[') {
        if let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(trimmed) {
            return arr
                .iter()
                .filter_map(|x| x.as_str().map(str::trim).filter(|p| !p.is_empty()).map(String::from))
                .collect();
        }
    }
    let sep = if trimmed.contains(',') { ',' } else { ':' };
    trimmed
        .split(sep)
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .map(String::from)
        .collect()
}

/// Parse YAML frontmatter (`--- ... ---`) without external YAML crates.
pub fn parse_frontmatter(text: &str) -> (HashMap<String, String>, String) {
    let mut rest_opt: Option<&str> = None;
    if let Some(r) = text.strip_prefix("---\n") {
        rest_opt = Some(r);
    } else if let Some(r) = text.strip_prefix("---\r\n") {
        rest_opt = Some(r);
    }
    let Some(after_open) = rest_opt else {
        return (HashMap::new(), text.to_string());
    };

    let mut fm_lines = Vec::new();
    let mut body_start_byte: Option<usize> = None;
    let mut offset = 0usize;
    for raw_line in after_open.split_inclusive('\n') {
        let stripped = raw_line.trim();
        if stripped == "---" {
            body_start_byte = Some(offset + raw_line.len());
            break;
        }
        fm_lines.push(raw_line.trim_end_matches(['\r', '\n']));
        offset += raw_line.len();
    }
    let Some(bstart) = body_start_byte else {
        return (HashMap::new(), text.to_string());
    };
    let body = after_open[bstart..].to_string();

    let mut meta = HashMap::new();
    let mut i = 0usize;
    while i < fm_lines.len() {
        let line = fm_lines[i];
        let trimmed = line.trim();
        i += 1;
        if trimmed.is_empty() || trimmed.starts_with('#') || !line.contains(':') {
            continue;
        }
        let Some((key_raw, val_raw)) = line.split_once(':') else {
            continue;
        };
        let k = key_raw.trim().to_lowercase();
        let mut val = val_raw.trim().to_string();
        if matches!(val.as_str(), ">" | "|" | ">-" | "|-") {
            let mut folded = Vec::new();
            while i < fm_lines.len()
                && (fm_lines[i].starts_with(' ')
                    || fm_lines[i].starts_with('\t')
                    || fm_lines[i].trim().is_empty())
            {
                let part = fm_lines[i].trim();
                if !part.is_empty() {
                    folded.push(part);
                }
                i += 1;
            }
            val = folded.join(" ");
        } else {
            if val.len() >= 2
                && ((val.starts_with('"') && val.ends_with('"'))
                    || (val.starts_with('\'') && val.ends_with('\'')))
            {
                val = val[1..val.len() - 1].to_string();
            }
            while i < fm_lines.len()
                && (fm_lines[i].starts_with("  ") || fm_lines[i].starts_with('\t'))
            {
                let cont = fm_lines[i].trim();
                let first_word = cont.split(' ').next().unwrap_or("");
                if cont.is_empty() || first_word.contains(':') {
                    break;
                }
                val = format!("{val} {cont}").trim().to_string();
                i += 1;
            }
        }
        if !k.is_empty() {
            meta.insert(k, val);
        }
    }

    (meta, body)
}

pub fn first_description_line(text: &str, limit: usize) -> String {
    for raw in text.lines() {
        let mut line = raw.trim();
        if line.is_empty() || line.starts_with("<!--") || line.starts_with("---") {
            continue;
        }
        line = line.trim_start_matches('#').trim();
        if line.is_empty() {
            continue;
        }
        let collapsed: String = line.split_whitespace().collect::<Vec<_>>().join(" ");
        if collapsed.chars().count() > limit {
            let cut: String = collapsed.chars().take(limit.saturating_sub(1)).collect();
            return format!("{}…", cut.trim_end());
        }
        return collapsed;
    }
    String::new()
}

fn expand_tilde(raw: &str) -> PathBuf {
    if let Some(rest) = raw.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home).join(rest);
        }
    }
    PathBuf::from(raw)
}

#[derive(Debug, Default)]
pub struct MtimeTextCache {
    pub max_bytes: u64,
    entries: HashMap<String, (u128, u64, String)>,
    pub hits: u64,
    pub misses: u64,
}

impl MtimeTextCache {
    pub fn new(max_bytes: u64) -> Self {
        Self {
            max_bytes: max_bytes.max(1024),
            entries: HashMap::new(),
            hits: 0,
            misses: 0,
        }
    }

    pub fn read(&mut self, path: &Path) -> Result<(String, bool), VoiceDeskError> {
        let resolved = path.canonicalize().map_err(|e| VoiceDeskError::Io {
            message: format!("resolve {}: {e}", path.display()),
        })?;
        let meta = fs::metadata(&resolved).map_err(|e| VoiceDeskError::Io {
            message: format!("stat {}: {e}", resolved.display()),
        })?;
        let size = meta.len();
        if size > self.max_bytes {
            return Err(VoiceDeskError::FileTooLarge {
                path: resolved.display().to_string(),
                size,
                max_bytes: self.max_bytes,
            });
        }
        let mtime_ns = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let key = resolved.display().to_string();
        if let Some((cm, cs, content)) = self.entries.get(&key) {
            if *cm == mtime_ns && *cs == size {
                self.hits += 1;
                return Ok((content.clone(), true));
            }
        }
        self.misses += 1;
        let bytes = fs::read(&resolved).map_err(|e| VoiceDeskError::Io {
            message: format!("read {}: {e}", resolved.display()),
        })?;
        let text = String::from_utf8_lossy(&bytes).into_owned();
        self.entries.insert(key, (mtime_ns, size, text.clone()));
        Ok((text, false))
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InstructionIndexEntry {
    pub name: String,
    pub description: String,
    pub path: String,
    pub bytes: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SkillIndexEntry {
    pub name: String,
    pub description: String,
    pub path: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StackIndex {
    pub instruction_files: Vec<InstructionIndexEntry>,
    pub skills: Vec<SkillIndexEntry>,
}

pub struct StackInstructionsLoader {
    pub explicit_instructions: Option<Vec<String>>,
    pub explicit_skill_roots: Option<Vec<String>>,
    pub workspace_root: Option<PathBuf>,
    pub discover_workspace: bool,
    pub data_config_path: Option<PathBuf>,
    pub data_dir: Option<PathBuf>,
    cache: MtimeTextCache,
}

impl StackInstructionsLoader {
    pub fn new(
        instruction_files: Option<Vec<String>>,
        skill_roots: Option<Vec<String>>,
        workspace_root: Option<PathBuf>,
        discover_workspace: bool,
        data_config_path: Option<PathBuf>,
        data_dir: Option<PathBuf>,
        max_file_bytes: u64,
    ) -> Self {
        Self {
            explicit_instructions: instruction_files,
            explicit_skill_roots: skill_roots,
            workspace_root,
            discover_workspace,
            data_config_path,
            data_dir,
            cache: MtimeTextCache::new(max_file_bytes),
        }
    }

    fn load_data_file(&mut self) -> Value {
        let mut candidates = Vec::new();
        if let Some(ref p) = self.data_config_path {
            candidates.push(p.clone());
        } else if let Ok(env_p) = std::env::var("XDIVE_STACK_INSTRUCTIONS_CONFIG") {
            if !env_p.trim().is_empty() {
                candidates.push(expand_tilde(env_p.trim()));
            }
        } else if let Some(ref dd) = self.data_dir {
            candidates.push(dd.join("stack-instructions.json"));
        }

        for p in candidates {
            if !p.is_file() {
                continue;
            }
            if let Ok((raw, _)) = self.cache.read(&p) {
                if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                    if v.is_object() {
                        return v;
                    }
                }
            }
        }
        json!({})
    }

    fn resolved_sources(&mut self) -> (Vec<PathBuf>, Vec<PathBuf>) {
        let data = self.load_data_file();
        let mut inst_raw = Vec::new();
        let mut roots_raw = Vec::new();

        if let Some(ref exp) = self.explicit_instructions {
            inst_raw.extend(exp.clone());
        } else {
            if let Ok(env_i) = std::env::var("XDIVE_INSTRUCTION_FILES") {
                inst_raw.extend(parse_path_list_str(&env_i));
            }
            inst_raw.extend(parse_path_list(data.get("instruction_files")));
        }

        if let Some(ref exp) = self.explicit_skill_roots {
            roots_raw.extend(exp.clone());
        } else {
            if let Ok(env_r) = std::env::var("XDIVE_SKILL_ROOTS") {
                roots_raw.extend(parse_path_list_str(&env_r));
            }
            roots_raw.extend(parse_path_list(data.get("skill_roots")));
        }

        let mut do_discover = self.discover_workspace
            || data
                .get("discover_workspace")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
        if let Ok(ev) = std::env::var("XDIVE_DISCOVER_WORKSPACE_INSTRUCTIONS") {
            if matches!(ev.trim().to_lowercase().as_str(), "1" | "true" | "yes" | "on") {
                do_discover = true;
            }
        }

        if do_discover {
            let ws = self
                .workspace_root
                .clone()
                .unwrap_or_else(|| std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")));
            let agents_md = ws.join("AGENTS.md");
            if agents_md.is_file() {
                inst_raw.push(agents_md.display().to_string());
            }
            let skills_dir = ws.join(".agents").join("skills");
            if skills_dir.is_dir() {
                roots_raw.push(skills_dir.display().to_string());
            }
        }

        let mut inst_paths = Vec::new();
        let mut seen_inst = HashSet::new();
        for raw in inst_raw {
            let mut p = expand_tilde(&raw);
            if !p.is_absolute() {
                if let Some(ref ws) = self.workspace_root {
                    p = ws.join(p);
                }
            }
            if let Ok(resolved) = p.canonicalize() {
                let s = resolved.display().to_string();
                if resolved.is_file() && seen_inst.insert(s) {
                    inst_paths.push(resolved);
                }
            }
        }

        let mut root_paths = Vec::new();
        let mut seen_roots = HashSet::new();
        for raw in roots_raw {
            let mut p = expand_tilde(&raw);
            if !p.is_absolute() {
                if let Some(ref ws) = self.workspace_root {
                    p = ws.join(p);
                }
            }
            if let Ok(resolved) = p.canonicalize() {
                let s = resolved.display().to_string();
                if resolved.is_dir() && seen_roots.insert(s) {
                    root_paths.push(resolved);
                }
            }
        }

        (inst_paths, root_paths)
    }

    fn discover_skills(&mut self, roots: &[PathBuf]) -> Vec<SkillIndexEntry> {
        let mut skills = Vec::new();
        let mut seen_names = HashSet::new();
        for root in roots {
            let Ok(rd) = fs::read_dir(root) else {
                continue;
            };
            let mut entries: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|x| x.path())).collect();
            entries.sort_by(|a, b| {
                a.file_name()
                    .unwrap_or_default()
                    .to_string_lossy()
                    .to_lowercase()
                    .cmp(
                        &b.file_name()
                            .unwrap_or_default()
                            .to_string_lossy()
                            .to_lowercase(),
                    )
            });

            for entry in entries {
                let fname = entry
                    .file_name()
                    .map(|s| s.to_string_lossy().into_owned())
                    .unwrap_or_default();
                if fname.starts_with('.') {
                    continue;
                }
                let (skill_md, fallback_name) = if entry.is_dir() {
                    let cand = entry.join("SKILL.md");
                    if cand.is_file() {
                        (Some(cand), fname)
                    } else {
                        (None, fname)
                    }
                } else if entry.is_file()
                    && entry
                        .extension()
                        .and_then(|e| e.to_str())
                        .map(|e| e.eq_ignore_ascii_case("md"))
                        .unwrap_or(false)
                {
                    let stem = entry
                        .file_stem()
                        .map(|s| s.to_string_lossy().into_owned())
                        .unwrap_or(fname);
                    (Some(entry.clone()), stem)
                } else {
                    (None, fname)
                };

                let Some(md_path) = skill_md else {
                    continue;
                };
                let Ok((raw, _)) = self.cache.read(&md_path) else {
                    continue;
                };
                let (meta, body) = parse_frontmatter(&raw);
                let name = meta
                    .get("name")
                    .map(|s| s.trim())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&fallback_name)
                    .to_string();
                if !seen_names.insert(name.to_lowercase()) {
                    continue;
                }
                let desc_src = meta
                    .get("description")
                    .map(String::as_str)
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or(&body);
                let resolved_str = md_path
                    .canonicalize()
                    .unwrap_or(md_path)
                    .display()
                    .to_string();
                skills.push(SkillIndexEntry {
                    name,
                    description: first_description_line(desc_src, 160),
                    path: resolved_str,
                });
            }
        }
        skills
    }

    pub fn index(&mut self) -> StackIndex {
        let (inst_paths, root_paths) = self.resolved_sources();
        let mut inst_entries = Vec::new();
        for p in inst_paths {
            let Ok((raw, _)) = self.cache.read(&p) else {
                continue;
            };
            let bytes = fs::metadata(&p).map(|m| m.len()).unwrap_or(0);
            let (_, body) = parse_frontmatter(&raw);
            inst_entries.push(InstructionIndexEntry {
                name: p
                    .file_name()
                    .map(|s| s.to_string_lossy().into_owned())
                    .unwrap_or_default(),
                description: first_description_line(&body, 160),
                path: p.display().to_string(),
                bytes,
            });
        }
        let skills = self.discover_skills(&root_paths);
        StackIndex {
            instruction_files: inst_entries,
            skills,
        }
    }

    pub fn prompt_summary(&mut self, max_skills: usize, max_chars: usize) -> String {
        let idx = self.index();
        if idx.instruction_files.is_empty() && idx.skills.is_empty() {
            return String::new();
        }
        let mut lines = Vec::new();
        if !idx.instruction_files.is_empty() {
            lines.push(
                "Available stack instruction files (call read_instructions(path) to load full text):"
                    .to_string(),
            );
            for item in &idx.instruction_files {
                let desc = if item.description.is_empty() {
                    String::new()
                } else {
                    format!(" — {}", item.description)
                };
                lines.push(format!("- {} ({}){desc}", item.name, item.path));
            }
        }
        if !idx.skills.is_empty() {
            let limit = max_skills.max(1);
            let shown = &idx.skills[..idx.skills.len().min(limit)];
            lines.push(
                "Available skills (call read_skill(name) to load full SKILL.md on demand):"
                    .to_string(),
            );
            for item in shown {
                let desc = if item.description.is_empty() {
                    String::new()
                } else {
                    format!(" — {}", item.description)
                };
                lines.push(format!("- {}: {}{desc}", item.name, item.path));
            }
            if idx.skills.len() > shown.len() {
                lines.push(format!(
                    "- ... ({} more skills available via read_skill)",
                    idx.skills.len() - shown.len()
                ));
            }
        }
        let mut out = lines.join("\n");
        if out.chars().count() > max_chars {
            let cut: String = out.chars().take(max_chars.saturating_sub(1)).collect();
            out = format!("{}…", cut.trim_end());
        }
        out
    }

    pub fn read_instructions(&mut self, path: &str) -> Value {
        let (inst_paths, _) = self.resolved_sources();
        if inst_paths.is_empty() {
            return json!({"ok": false, "error": "no instruction_files configured", "available": []});
        }
        let wanted = path.trim();
        let target: Option<PathBuf> = if wanted.is_empty() {
            if inst_paths.len() == 1 {
                Some(inst_paths[0].clone())
            } else {
                return json!({
                    "ok": false,
                    "error": "multiple instruction files configured; pass path",
                    "available": inst_paths.iter().map(|p| p.display().to_string()).collect::<Vec<_>>(),
                });
            }
        } else {
            let wanted_exp = expand_tilde(wanted).display().to_string();
            let wanted_res = expand_tilde(wanted)
                .canonicalize()
                .map(|p| p.display().to_string())
                .unwrap_or_default();
            let suffix = format!("/{}", wanted.trim_start_matches('/'));
            inst_paths
                .iter()
                .find(|p| {
                    let ps = p.display().to_string();
                    let fname = p
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_default();
                    ps == wanted_res
                        || ps == wanted_exp
                        || fname.eq_ignore_ascii_case(wanted)
                        || ps.ends_with(&suffix)
                })
                .cloned()
        };

        let Some(target) = target else {
            return json!({
                "ok": false,
                "error": format!("instruction file not configured or not allowed: {wanted}"),
                "available": inst_paths.iter().map(|p| p.display().to_string()).collect::<Vec<_>>(),
            });
        };

        match self.cache.read(&target) {
            Ok((content, cached)) => json!({
                "ok": true,
                "name": target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
                "path": target.display().to_string(),
                "bytes": content.len(),
                "cached": cached,
                "content": content,
            }),
            Err(e) => json!({
                "ok": false,
                "code": e.code_string(),
                "error": e.to_string(),
                "path": target.display().to_string(),
            }),
        }
    }

    pub fn read_skill(&mut self, name: &str) -> Value {
        let wanted = name.trim();
        if wanted.is_empty() {
            return json!({"ok": false, "error": "skill name is required"});
        }
        let (_, root_paths) = self.resolved_sources();
        let skills = self.discover_skills(&root_paths);
        let low = wanted.to_lowercase();
        let matched = skills.iter().find(|item| {
            let parent_name = Path::new(&item.path)
                .parent()
                .and_then(|p| p.file_name())
                .map(|n| n.to_string_lossy().to_lowercase())
                .unwrap_or_default();
            item.name.to_lowercase() == low || parent_name == low || item.path == wanted
        });
        let Some(item) = matched else {
            let avail: Vec<&str> = skills.iter().take(50).map(|s| s.name.as_str()).collect();
            return json!({
                "ok": false,
                "error": format!("skill not found: {wanted}"),
                "available": avail,
            });
        };

        let target = PathBuf::from(&item.path);
        match self.cache.read(&target) {
            Ok((content, cached)) => json!({
                "ok": true,
                "name": item.name,
                "description": item.description,
                "path": item.path,
                "bytes": content.len(),
                "cached": cached,
                "content": content,
            }),
            Err(e) => json!({
                "ok": false,
                "code": e.code_string(),
                "error": e.to_string(),
                "path": item.path,
            }),
        }
    }

    pub fn cache_stats(&self) -> (u64, u64) {
        (self.cache.hits, self.cache.misses)
    }
}

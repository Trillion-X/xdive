//! Opt-in transactional harness unification (`unify_plan`, `unify_apply`, `unify_rollback`).
//!
//! Invariants (Gate G6):
//! 1. Default mode is read-only pointer mounting; unification is strictly opt-in.
//! 2. `unify_plan` produces a deterministic dry-run diff + CAS `plan_multihash`.
//! 3. `unify_apply` checks `plan_multihash`, snapshots every target's pre-state into
//!    `{backup_root}/unify-<txn_id>/manifest.json` (`fsync`ed) BEFORE modifying any file,
//!    respects read-only target locks (`chmod 0444`), writes via same-dir `O_CREAT|O_EXCL` +
//!    `fsync` + atomic `rename`, and rolls back ALL earlier targets on partial failure.
//! 4. `unify_rollback` verifies current target Multihashes against `after_multihash` and
//!    REFUSES to silently clobber later manual user edits unless `force == true`.

use crate::codecs::{apply_include_directive, apply_markdown_fence, MarkdownFenceSpec};
use crate::paths::{blake3_multihash, resolve_symlink_checked};
use serde::{Deserialize, Serialize};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

#[cfg(unix)]
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};

static TXN_SEQ: AtomicU64 = AtomicU64::new(1);

/// Open unification strategy for a target harness instruction file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UnifyStrategy {
    SymlinkPointer,
    MarkdownFence,
    IncludeDirective,
}

/// Caller-supplied target harness file to unify onto `canonical_source`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnifyTargetSpec {
    pub id: String,
    pub path: PathBuf,
    pub strategy: UnifyStrategy,
}

/// Dry-run classification of a target before apply.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TargetClassification {
    AlreadyLinked,
    Absent,
    HasExistingContent,
    SymlinkOther,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnifyTargetPlan {
    pub id: String,
    pub path: String,
    pub strategy: UnifyStrategy,
    pub classification: TargetClassification,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub current_multihash: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub proposed_multihash: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub proposed_content: Option<String>,
    pub diff_preview: String,
    pub will_change: bool,
}

/// Deterministic dry-run plan with CAS `plan_multihash`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnifyPlan {
    pub schema: String,
    pub canonical_source: String,
    pub canonical_multihash: String,
    pub targets: Vec<UnifyTargetPlan>,
    pub plan_multihash: String,
}

/// Per-target pre-state and post-state backup record inside `BackupReceipt`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackupTargetRecord {
    pub id: String,
    pub path: String,
    pub strategy: UnifyStrategy,
    pub existed: bool,
    pub was_symlink: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub symlink_target: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mode: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub before_multihash: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub backup_blob_relpath: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub after_multihash: Option<String>,
    pub applied: bool,
}

/// Durable `fsync`ed backup receipt persisted at `{backup_root}/unify-<txn_id>/manifest.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackupReceipt {
    pub schema: String,
    pub txn_id: String,
    pub created_at_ms: u64,
    pub canonical_source: String,
    pub plan_multihash: String,
    pub backup_dir: String,
    pub manifest_path: String,
    pub targets: Vec<BackupTargetRecord>,
}

/// Outcome of a clean `unify_apply`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnifyApplyOutcome {
    pub txn_id: String,
    pub applied_targets: Vec<String>,
    pub skipped_targets: Vec<String>,
    pub backup_receipt: BackupReceipt,
}

/// Outcome of a clean `unify_rollback`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnifyRollbackOutcome {
    pub txn_id: String,
    pub restored_targets: Vec<String>,
    pub forced: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UnifyError {
    CanonicalSourceInvalid(String),
    PlanHashMismatch {
        expected: String,
        actual: String,
    },
    PartialFailureRolledBack {
        failed_target_id: String,
        failed_path: String,
        cause: String,
        restored_targets: Vec<String>,
        backup_receipt: BackupReceipt,
    },
    ModifiedSinceApply {
        target_id: String,
        path: String,
        expected_multihash: Option<String>,
        actual_multihash: Option<String>,
    },
    Io(String),
}

impl std::fmt::Display for UnifyError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            UnifyError::CanonicalSourceInvalid(m) => write!(f, "canonical source invalid: {m}"),
            UnifyError::PlanHashMismatch { expected, actual } => {
                write!(f, "CAS plan_multihash mismatch: expected {expected}, got {actual}")
            }
            UnifyError::PartialFailureRolledBack {
                failed_target_id,
                failed_path,
                cause,
                restored_targets,
                ..
            } => write!(
                f,
                "unify failed on target '{failed_target_id}' ({failed_path}): {cause}; atomically rolled back {} target(s)",
                restored_targets.len()
            ),
            UnifyError::ModifiedSinceApply {
                target_id,
                path,
                expected_multihash,
                actual_multihash,
            } => write!(
                f,
                "refusing to clobber manual edits on target '{target_id}' ({path}): expected {:?}, found {:?} (pass force=true to override)",
                expected_multihash, actual_multihash
            ),
            UnifyError::Io(m) => write!(f, "unify IO error: {m}"),
        }
    }
}

impl std::error::Error for UnifyError {}

/// Compute a deterministic dry-run unification plan with CAS `plan_multihash`.
pub fn unify_plan(
    canonical_source: &Path,
    targets: &[UnifyTargetSpec],
    fence_spec: &MarkdownFenceSpec,
) -> Result<UnifyPlan, UnifyError> {
    let canon = resolve_symlink_checked(canonical_source, 32)
        .map_err(|e| UnifyError::CanonicalSourceInvalid(e.message()))?;
    let canon_bytes = fs::read(&canon)
        .map_err(|e| UnifyError::CanonicalSourceInvalid(format!("read {}: {e}", canon.display())))?;
    let canonical_multihash = blake3_multihash(&canon_bytes);

    let mut target_plans: Vec<UnifyTargetPlan> = Vec::with_capacity(targets.len());

    for spec in targets {
        let lmeta = fs::symlink_metadata(&spec.path);
        match lmeta {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let (proposed_content, proposed_multihash, diff_preview) = match spec.strategy {
                    UnifyStrategy::SymlinkPointer => (
                        None,
                        Some(blake3_multihash(canon.to_string_lossy().as_bytes())),
                        format!("+ symlink {} -> {}", spec.path.display(), canon.display()),
                    ),
                    UnifyStrategy::MarkdownFence => {
                        let next = apply_markdown_fence("", &canon, fence_spec);
                        let h = blake3_multihash(next.as_bytes());
                        let diff = format!("+ create fenced pointer in {}", spec.path.display());
                        (Some(next), Some(h), diff)
                    }
                    UnifyStrategy::IncludeDirective => {
                        let next = apply_include_directive("", &canon);
                        let h = blake3_multihash(next.as_bytes());
                        let diff = format!("+ create @include pointer in {}", spec.path.display());
                        (Some(next), Some(h), diff)
                    }
                };
                target_plans.push(UnifyTargetPlan {
                    id: spec.id.clone(),
                    path: spec.path.display().to_string(),
                    strategy: spec.strategy.clone(),
                    classification: TargetClassification::Absent,
                    current_multihash: None,
                    proposed_multihash,
                    proposed_content,
                    diff_preview,
                    will_change: true,
                });
            }
            Err(e) => {
                return Err(UnifyError::Io(format!(
                    "lstat {}: {e}",
                    spec.path.display()
                )));
            }
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    let link_target = fs::read_link(&spec.path).map_err(|e| {
                        UnifyError::Io(format!("read_link {}: {e}", spec.path.display()))
                    })?;
                    let points_to_canon = resolve_symlink_checked(&spec.path, 32)
                        .map(|r| r == canon)
                        .unwrap_or(false);
                    let cur_hash = blake3_multihash(link_target.to_string_lossy().as_bytes());
                    if points_to_canon && spec.strategy == UnifyStrategy::SymlinkPointer {
                        target_plans.push(UnifyTargetPlan {
                            id: spec.id.clone(),
                            path: spec.path.display().to_string(),
                            strategy: spec.strategy.clone(),
                            classification: TargetClassification::AlreadyLinked,
                            current_multihash: Some(cur_hash.clone()),
                            proposed_multihash: Some(cur_hash),
                            proposed_content: None,
                            diff_preview: format!(
                                "= already linked {} -> {}",
                                spec.path.display(),
                                canon.display()
                            ),
                            will_change: false,
                        });
                    } else {
                        let (proposed_content, proposed_multihash, diff_preview) =
                            match spec.strategy {
                                UnifyStrategy::SymlinkPointer => (
                                    None,
                                    Some(blake3_multihash(canon.to_string_lossy().as_bytes())),
                                    format!(
                                        "~ retarget symlink {} ({} -> {})",
                                        spec.path.display(),
                                        link_target.display(),
                                        canon.display()
                                    ),
                                ),
                                UnifyStrategy::MarkdownFence => {
                                    let next = apply_markdown_fence("", &canon, fence_spec);
                                    let h = blake3_multihash(next.as_bytes());
                                    (
                                        Some(next),
                                        Some(h),
                                        format!(
                                            "~ replace symlink {} with fenced pointer",
                                            spec.path.display()
                                        ),
                                    )
                                }
                                UnifyStrategy::IncludeDirective => {
                                    let next = apply_include_directive("", &canon);
                                    let h = blake3_multihash(next.as_bytes());
                                    (
                                        Some(next),
                                        Some(h),
                                        format!(
                                            "~ replace symlink {} with @include pointer",
                                            spec.path.display()
                                        ),
                                    )
                                }
                            };
                        target_plans.push(UnifyTargetPlan {
                            id: spec.id.clone(),
                            path: spec.path.display().to_string(),
                            strategy: spec.strategy.clone(),
                            classification: TargetClassification::SymlinkOther,
                            current_multihash: Some(cur_hash),
                            proposed_multihash,
                            proposed_content,
                            diff_preview,
                            will_change: true,
                        });
                    }
                } else {
                    let cur_bytes = fs::read(&spec.path).map_err(|e| {
                        UnifyError::Io(format!("read {}: {e}", spec.path.display()))
                    })?;
                    let cur_hash = blake3_multihash(&cur_bytes);
                    let cur_text = String::from_utf8_lossy(&cur_bytes).into_owned();

                    match spec.strategy {
                        UnifyStrategy::SymlinkPointer => {
                            target_plans.push(UnifyTargetPlan {
                                id: spec.id.clone(),
                                path: spec.path.display().to_string(),
                                strategy: spec.strategy.clone(),
                                classification: TargetClassification::HasExistingContent,
                                current_multihash: Some(cur_hash),
                                proposed_multihash: Some(blake3_multihash(
                                    canon.to_string_lossy().as_bytes(),
                                )),
                                proposed_content: None,
                                diff_preview: format!(
                                    "~ backup & replace {} with symlink -> {}",
                                    spec.path.display(),
                                    canon.display()
                                ),
                                will_change: true,
                            });
                        }
                        UnifyStrategy::MarkdownFence => {
                            let next = apply_markdown_fence(&cur_text, &canon, fence_spec);
                            let next_hash = blake3_multihash(next.as_bytes());
                            let unchanged = next_hash == cur_hash;
                            target_plans.push(UnifyTargetPlan {
                                id: spec.id.clone(),
                                path: spec.path.display().to_string(),
                                strategy: spec.strategy.clone(),
                                classification: if unchanged {
                                    TargetClassification::AlreadyLinked
                                } else {
                                    TargetClassification::HasExistingContent
                                },
                                current_multihash: Some(cur_hash),
                                proposed_multihash: Some(next_hash),
                                proposed_content: Some(next),
                                diff_preview: if unchanged {
                                    format!("= fence already up-to-date in {}", spec.path.display())
                                } else {
                                    format!(
                                        "~ inject pointer fence into {} (preserving existing content)",
                                        spec.path.display()
                                    )
                                },
                                will_change: !unchanged,
                            });
                        }
                        UnifyStrategy::IncludeDirective => {
                            let next = apply_include_directive(&cur_text, &canon);
                            let next_hash = blake3_multihash(next.as_bytes());
                            let unchanged = next_hash == cur_hash;
                            target_plans.push(UnifyTargetPlan {
                                id: spec.id.clone(),
                                path: spec.path.display().to_string(),
                                strategy: spec.strategy.clone(),
                                classification: if unchanged {
                                    TargetClassification::AlreadyLinked
                                } else {
                                    TargetClassification::HasExistingContent
                                },
                                current_multihash: Some(cur_hash),
                                proposed_multihash: Some(next_hash),
                                proposed_content: Some(next),
                                diff_preview: if unchanged {
                                    format!(
                                        "= @include already present in {}",
                                        spec.path.display()
                                    )
                                } else {
                                    format!(
                                        "~ prepend @include pointer into {} (preserving existing content)",
                                        spec.path.display()
                                    )
                                },
                                will_change: !unchanged,
                            });
                        }
                    }
                }
            }
        }
    }

    let plan_payload = serde_json::json!({
        "canonical_source": canon.display().to_string(),
        "canonical_multihash": canonical_multihash,
        "targets": target_plans,
    });
    let plan_multihash = blake3_multihash(
        serde_json::to_string(&plan_payload)
            .unwrap_or_default()
            .as_bytes(),
    );

    Ok(UnifyPlan {
        schema: "trillion.unify-plan.v1".to_string(),
        canonical_source: canon.display().to_string(),
        canonical_multihash,
        targets: target_plans,
        plan_multihash,
    })
}

/// Apply a verified `UnifyPlan` transactionally:
/// - CAS check on `expected_plan_multihash`
/// - Full pre-state backup + `fsync`ed `manifest.json` BEFORE any target write
/// - Respects read-only locks (`chmod 0444`) and parent write errors
/// - All-or-nothing rollback of earlier targets if target `k` fails!
pub fn unify_apply(
    plan: &UnifyPlan,
    expected_plan_multihash: &str,
    backup_root: &Path,
) -> Result<UnifyApplyOutcome, UnifyError> {
    if plan.plan_multihash != expected_plan_multihash {
        return Err(UnifyError::PlanHashMismatch {
            expected: expected_plan_multihash.to_string(),
            actual: plan.plan_multihash.clone(),
        });
    }

    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    let seq = TXN_SEQ.fetch_add(1, Ordering::Relaxed);
    let txn_id = format!("unify-{now_ms}-{}-{seq}", std::process::id());
    let backup_dir = backup_root.join(&txn_id);
    let blobs_dir = backup_dir.join("blobs");
    fs::create_dir_all(&blobs_dir)
        .map_err(|e| UnifyError::Io(format!("create backup dir {}: {e}", blobs_dir.display())))?;
    #[cfg(unix)]
    {
        let _ = fs::set_permissions(&backup_dir, fs::Permissions::from_mode(0o700));
    }

    // 1. Snapshot EVERY target's pre-state BEFORE touching any target file.
    let mut records: Vec<BackupTargetRecord> = Vec::with_capacity(plan.targets.len());
    for (idx, t) in plan.targets.iter().enumerate() {
        let p = Path::new(&t.path);
        match fs::symlink_metadata(p) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                records.push(BackupTargetRecord {
                    id: t.id.clone(),
                    path: t.path.clone(),
                    strategy: t.strategy.clone(),
                    existed: false,
                    was_symlink: false,
                    symlink_target: None,
                    mode: None,
                    before_multihash: None,
                    backup_blob_relpath: None,
                    after_multihash: None,
                    applied: false,
                });
            }
            Err(e) => {
                return Err(UnifyError::Io(format!("snapshot lstat {}: {e}", t.path)));
            }
            Ok(meta) => {
                #[cfg(unix)]
                let mode = Some(meta.permissions().mode());
                #[cfg(not(unix))]
                let mode = None;

                if meta.file_type().is_symlink() {
                    let link_target = fs::read_link(p).map_err(|e| {
                        UnifyError::Io(format!("snapshot read_link {}: {e}", t.path))
                    })?;
                    let link_str = link_target.to_string_lossy().into_owned();
                    let h = blake3_multihash(link_str.as_bytes());
                    records.push(BackupTargetRecord {
                        id: t.id.clone(),
                        path: t.path.clone(),
                        strategy: t.strategy.clone(),
                        existed: true,
                        was_symlink: true,
                        symlink_target: Some(link_str),
                        mode,
                        before_multihash: Some(h),
                        backup_blob_relpath: None,
                        after_multihash: None,
                        applied: false,
                    });
                } else {
                    let bytes = fs::read(p)
                        .map_err(|e| UnifyError::Io(format!("snapshot read {}: {e}", t.path)))?;
                    let h = blake3_multihash(&bytes);
                    let rel = format!("blobs/{idx:03}-{}.bak", sanitize_filename(&t.id));
                    let blob_path = backup_dir.join(&rel);
                    write_new_file_fsync(&blob_path, &bytes, 0o600)?;
                    records.push(BackupTargetRecord {
                        id: t.id.clone(),
                        path: t.path.clone(),
                        strategy: t.strategy.clone(),
                        existed: true,
                        was_symlink: false,
                        symlink_target: None,
                        mode,
                        before_multihash: Some(h),
                        backup_blob_relpath: Some(rel),
                        after_multihash: None,
                        applied: false,
                    });
                }
            }
        }
    }

    let manifest_path = backup_dir.join("manifest.json");
    let mut receipt = BackupReceipt {
        schema: "trillion.unify-backup-receipt.v1".to_string(),
        txn_id: txn_id.clone(),
        created_at_ms: now_ms,
        canonical_source: plan.canonical_source.clone(),
        plan_multihash: plan.plan_multihash.clone(),
        backup_dir: backup_dir.display().to_string(),
        manifest_path: manifest_path.display().to_string(),
        targets: records,
    };
    persist_manifest_atomic(&manifest_path, &receipt)?;

    // 2. Apply targets sequentially; on ANY failure, atomically roll back 0..k!
    let mut applied_indices: Vec<usize> = Vec::new();
    let mut applied_targets: Vec<String> = Vec::new();
    let mut skipped_targets: Vec<String> = Vec::new();

    for (idx, t) in plan.targets.iter().enumerate() {
        if !t.will_change {
            skipped_targets.push(t.id.clone());
            continue;
        }
        let target_path = Path::new(&t.path);
        let apply_res = apply_single_target(
            target_path,
            Path::new(&plan.canonical_source),
            &t.strategy,
            t.proposed_content.as_deref(),
        );

        match apply_res {
            Ok(after_hash) => {
                receipt.targets[idx].after_multihash = Some(after_hash);
                receipt.targets[idx].applied = true;
                applied_indices.push(idx);
                applied_targets.push(t.id.clone());
            }
            Err(cause) => {
                // All-or-nothing rollback of every target applied so far!
                let mut restored_targets: Vec<String> = Vec::new();
                for &prev_idx in applied_indices.iter().rev() {
                    let rec = &receipt.targets[prev_idx];
                    if restore_single_target(&backup_dir, rec).is_ok() {
                        restored_targets.push(rec.id.clone());
                    }
                    receipt.targets[prev_idx].applied = false;
                }
                let _ = persist_manifest_atomic(&manifest_path, &receipt);
                return Err(UnifyError::PartialFailureRolledBack {
                    failed_target_id: t.id.clone(),
                    failed_path: t.path.clone(),
                    cause,
                    restored_targets,
                    backup_receipt: receipt,
                });
            }
        }
    }

    persist_manifest_atomic(&manifest_path, &receipt)?;

    Ok(UnifyApplyOutcome {
        txn_id,
        applied_targets,
        skipped_targets,
        backup_receipt: receipt,
    })
}

/// Roll back a previously applied unification using its `BackupReceipt`.
/// Refuses to silently overwrite subsequent manual user edits unless `force == true`.
pub fn unify_rollback(
    receipt: &BackupReceipt,
    force: bool,
) -> Result<UnifyRollbackOutcome, UnifyError> {
    let backup_dir = Path::new(&receipt.backup_dir);

    // 1. Pre-flight check: verify every applied target still matches `after_multihash` unless forced.
    if !force {
        for rec in &receipt.targets {
            if !rec.applied {
                continue;
            }
            let current_hash = current_target_multihash(Path::new(&rec.path))?;
            if current_hash != rec.after_multihash {
                return Err(UnifyError::ModifiedSinceApply {
                    target_id: rec.id.clone(),
                    path: rec.path.clone(),
                    expected_multihash: rec.after_multihash.clone(),
                    actual_multihash: current_hash,
                });
            }
        }
    }

    // 2. Restore every applied target atomically to its exact pre-state.
    let mut restored_targets = Vec::new();
    for rec in receipt.targets.iter().rev() {
        if !rec.applied {
            continue;
        }
        restore_single_target(backup_dir, rec)?;
        restored_targets.push(rec.id.clone());
    }

    Ok(UnifyRollbackOutcome {
        txn_id: receipt.txn_id.clone(),
        restored_targets,
        forced: force,
    })
}

/// Load a persisted `BackupReceipt` from `manifest.json`.
pub fn load_backup_receipt(manifest_path: &Path) -> Result<BackupReceipt, UnifyError> {
    let raw = fs::read_to_string(manifest_path)
        .map_err(|e| UnifyError::Io(format!("read manifest {}: {e}", manifest_path.display())))?;
    serde_json::from_str(&raw)
        .map_err(|e| UnifyError::Io(format!("parse manifest {}: {e}", manifest_path.display())))
}

fn apply_single_target(
    target_path: &Path,
    canonical_source: &Path,
    strategy: &UnifyStrategy,
    proposed_content: Option<&str>,
) -> Result<String, String> {
    // Respect explicit read-only file locks (`chmod 0444`) even when the parent directory
    // is writable (on POSIX, `rename()` over a 0444 file would otherwise silently clobber it!).
    if let Ok(meta) = fs::symlink_metadata(target_path) {
        if !meta.file_type().is_symlink() {
            if meta.permissions().readonly() {
                return Err(format!(
                    "target is read-only (permission denied): {}",
                    target_path.display()
                ));
            }
            #[cfg(unix)]
            {
                if meta.permissions().mode() & 0o200 == 0 {
                    return Err(format!(
                        "target lacks owner write bit (mode {:o}): {}",
                        meta.permissions().mode() & 0o777,
                        target_path.display()
                    ));
                }
            }
        }
    }

    if let Some(parent) = target_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("create parent dir {}: {e}", parent.display()))?;
        }
    }

    match strategy {
        UnifyStrategy::SymlinkPointer => {
            #[cfg(unix)]
            {
                let seq = TXN_SEQ.fetch_add(1, Ordering::Relaxed);
                let tmp_link = target_path.with_file_name(format!(
                    ".{}.unify-link.{}.{seq}",
                    target_path
                        .file_name()
                        .and_then(|s| s.to_str())
                        .unwrap_or("target"),
                    std::process::id()
                ));
                std::os::unix::fs::symlink(canonical_source, &tmp_link).map_err(|e| {
                    format!("create temp symlink {}: {e}", tmp_link.display())
                })?;
                if let Err(e) = fs::rename(&tmp_link, target_path) {
                    let _ = fs::remove_file(&tmp_link);
                    return Err(format!(
                        "atomic rename symlink -> {}: {e}",
                        target_path.display()
                    ));
                }
                let link_target = fs::read_link(target_path).map_err(|e| {
                    format!("readback symlink {}: {e}", target_path.display())
                })?;
                Ok(blake3_multihash(link_target.to_string_lossy().as_bytes()))
            }
            #[cfg(not(unix))]
            {
                Err("symlink_pointer strategy requires Unix symlink support".to_string())
            }
        }
        UnifyStrategy::MarkdownFence | UnifyStrategy::IncludeDirective => {
            let content = proposed_content
                .ok_or_else(|| "missing proposed_content for text projection".to_string())?;
            let mode = fs::symlink_metadata(target_path)
                .ok()
                .map(|_m| {
                    #[cfg(unix)]
                    {
                        _m.permissions().mode() & 0o777
                    }
                    #[cfg(not(unix))]
                    {
                        0o644
                    }
                })
                .unwrap_or(0o644);
            atomic_replace_file(target_path, content.as_bytes(), mode)?;
            let readback = fs::read(target_path)
                .map_err(|e| format!("readback {}: {e}", target_path.display()))?;
            let h = blake3_multihash(&readback);
            let expected = blake3_multihash(content.as_bytes());
            if h != expected {
                return Err(format!(
                    "readback hash mismatch on {}: expected {expected}, got {h}",
                    target_path.display()
                ));
            }
            Ok(h)
        }
    }
}

fn restore_single_target(backup_dir: &Path, rec: &BackupTargetRecord) -> Result<(), UnifyError> {
    let target_path = Path::new(&rec.path);
    if !rec.existed {
        match fs::remove_file(target_path) {
            Ok(()) => return Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(e) => {
                return Err(UnifyError::Io(format!(
                    "rollback remove {}: {e}",
                    target_path.display()
                )));
            }
        }
    }

    if rec.was_symlink {
        #[cfg(unix)]
        {
            let link_dest = rec
                .symlink_target
                .as_deref()
                .ok_or_else(|| UnifyError::Io("missing symlink_target in backup".to_string()))?;
            let seq = TXN_SEQ.fetch_add(1, Ordering::Relaxed);
            let tmp_link = target_path.with_file_name(format!(
                ".{}.rollback-link.{}.{seq}",
                target_path
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("target"),
                std::process::id()
            ));
            std::os::unix::fs::symlink(link_dest, &tmp_link).map_err(|e| {
                UnifyError::Io(format!("rollback symlink {}: {e}", tmp_link.display()))
            })?;
            fs::rename(&tmp_link, target_path).map_err(|e| {
                let _ = fs::remove_file(&tmp_link);
                UnifyError::Io(format!(
                    "rollback rename symlink -> {}: {e}",
                    target_path.display()
                ))
            })?;
            return Ok(());
        }
    }

    let rel = rec
        .backup_blob_relpath
        .as_deref()
        .ok_or_else(|| UnifyError::Io("missing backup_blob_relpath in receipt".to_string()))?;
    let blob_path = backup_dir.join(rel);
    let bytes = fs::read(&blob_path)
        .map_err(|e| UnifyError::Io(format!("read backup blob {}: {e}", blob_path.display())))?;
    let mode = rec.mode.map(|m| m & 0o777).unwrap_or(0o644);
    atomic_replace_file(target_path, &bytes, mode).map_err(UnifyError::Io)?;

    // Verify exact BLAKE3 restoration readback!
    if let Some(ref expected) = rec.before_multihash {
        let actual = blake3_multihash(
            &fs::read(target_path)
                .map_err(|e| UnifyError::Io(format!("rollback readback {}: {e}", rec.path)))?,
        );
        if actual != *expected {
            return Err(UnifyError::Io(format!(
                "rollback hash mismatch on {}: expected {expected}, got {actual}",
                rec.path
            )));
        }
    }
    Ok(())
}

fn current_target_multihash(path: &Path) -> Result<Option<String>, UnifyError> {
    match fs::symlink_metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(UnifyError::Io(format!("lstat {}: {e}", path.display()))),
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                let link_target = fs::read_link(path)
                    .map_err(|e| UnifyError::Io(format!("read_link {}: {e}", path.display())))?;
                Ok(Some(blake3_multihash(
                    link_target.to_string_lossy().as_bytes(),
                )))
            } else {
                let bytes = fs::read(path)
                    .map_err(|e| UnifyError::Io(format!("read {}: {e}", path.display())))?;
                Ok(Some(blake3_multihash(&bytes)))
            }
        }
    }
}

fn write_new_file_fsync(path: &Path, bytes: &[u8], mode: u32) -> Result<(), UnifyError> {
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        opts.mode(mode);
    }
    let mut file: File = opts
        .open(path)
        .map_err(|e| UnifyError::Io(format!("create_new {}: {e}", path.display())))?;
    file.write_all(bytes)
        .map_err(|e| UnifyError::Io(format!("write {}: {e}", path.display())))?;
    file.sync_all()
        .map_err(|e| UnifyError::Io(format!("fsync {}: {e}", path.display())))?;
    Ok(())
}

fn atomic_replace_file(target_path: &Path, bytes: &[u8], mode: u32) -> Result<(), String> {
    let seq = TXN_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_path = target_path.with_file_name(format!(
        ".{}.unify-tmp.{}.{seq}",
        target_path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("target"),
        std::process::id()
    ));

    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        opts.mode(mode);
    }
    let write_res = (|| -> std::io::Result<()> {
        let mut f = opts.open(&tmp_path)?;
        f.write_all(bytes)?;
        f.sync_all()?;
        Ok(())
    })();

    if let Err(e) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("write temp {}: {e}", tmp_path.display()));
    }

    if let Err(e) = fs::rename(&tmp_path, target_path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!(
            "atomic rename {} -> {}: {e}",
            tmp_path.display(),
            target_path.display()
        ));
    }

    #[cfg(unix)]
    {
        let _ = fs::set_permissions(target_path, fs::Permissions::from_mode(mode));
    }
    Ok(())
}

fn persist_manifest_atomic(manifest_path: &Path, receipt: &BackupReceipt) -> Result<(), UnifyError> {
    let mut json = serde_json::to_string_pretty(receipt)
        .map_err(|e| UnifyError::Io(format!("serialize manifest: {e}")))?;
    json.push('\n');
    atomic_replace_file(manifest_path, json.as_bytes(), 0o600).map_err(UnifyError::Io)
}

fn sanitize_filename(id: &str) -> String {
    id.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

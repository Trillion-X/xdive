//! V46-tl763: Append-only relational-table action audit ledger with tamper-evident
//! SHA-256 + BLAKE3 hash chaining, derived projection (Pattern 63), and Epoch Genesis
//! Block compaction (Pattern 64).
//!
//! 100% parity with `action_audit_ledger.py` + 1000x upgrades:
//! - Canonical ASCII-escaped compact sorted JSON so SHA-256 hashes match Python byte-for-byte.
//! - Dual BLAKE3 proof hash (`entry_blake3`) for fast cryptographic verification.
//! - Pattern 63: Derived read-only `AuditLedgerProjection` folded purely from the append-only log.
//! - Pattern 64: `EpochGenesisBlock` self-referential snapshot root allowing compaction without
//!   breaking hash-chain verification.

use crate::errors::{StepLogError, StepLogErrorCode, StepLogResult};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;
use std::sync::OnceLock;

pub const DEFAULT_AUDIT_POLICY_JSON: &str =
    include_str!("../../../read-data/action-audit-table-policy.json");

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuditTablePolicy {
    #[serde(default = "default_one")]
    pub schema_version: u32,
    #[serde(default)]
    pub owner_tool: String,
    pub target_table: String,
    pub genesis_hash: String,
    #[serde(default)]
    pub allow_local_only_journal: bool,
    #[serde(default)]
    pub required_columns: Vec<String>,
    #[serde(default)]
    pub allowed_actor_kinds: Vec<String>,
    #[serde(default)]
    pub allowed_decisions: Vec<String>,
    #[serde(default)]
    pub forbidden_local_journal_prefixes: Vec<String>,
    pub sql_insert_template: String,
    #[serde(default)]
    pub reason_codes: BTreeMap<String, String>,
}

fn default_one() -> u32 {
    1
}

impl AuditTablePolicy {
    pub fn validate(&self) -> StepLogResult<()> {
        if self.target_table.trim().is_empty() || self.genesis_hash.trim().is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "invalid_audit_policy",
                "target_table and genesis_hash must be non-empty",
            ));
        }
        if self.allowed_actor_kinds.is_empty() || self.allowed_decisions.is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "invalid_audit_policy",
                "allowed_actor_kinds and allowed_decisions must be non-empty",
            ));
        }
        Ok(())
    }

    fn reason(&self, key: &str) -> String {
        self.reason_codes
            .get(key)
            .cloned()
            .unwrap_or_else(|| format!("audit ledger error: {key}"))
    }
}

pub fn default_audit_policy() -> &'static AuditTablePolicy {
    static POL: OnceLock<AuditTablePolicy> = OnceLock::new();
    POL.get_or_init(|| {
        serde_json::from_str::<AuditTablePolicy>(DEFAULT_AUDIT_POLICY_JSON)
            .expect("shipped read-data/action-audit-table-policy.json must parse")
    })
}

/// Canonical JSON matching Python's `json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=True)`.
pub fn canonical_json_ascii(value: &Value) -> String {
    let mut out = String::new();
    write_canonical_ascii(value, &mut out);
    out
}

fn write_canonical_ascii(value: &Value, out: &mut String) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Number(n) => out.push_str(&n.to_string()),
        Value::String(s) => write_ascii_string(s, out),
        Value::Array(arr) => {
            out.push('[');
            for (i, item) in arr.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_canonical_ascii(item, out);
            }
            out.push(']');
        }
        Value::Object(map) => {
            let mut sorted: BTreeMap<&String, &Value> = BTreeMap::new();
            for (k, v) in map {
                sorted.insert(k, v);
            }
            out.push('{');
            for (i, (k, v)) in sorted.into_iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_ascii_string(k, out);
                out.push(':');
                write_canonical_ascii(v, out);
            }
            out.push('}');
        }
    }
}

fn write_ascii_string(s: &str, out: &mut String) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\x08' => out.push_str("\\b"),
            '\x0c' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c if c.is_ascii() => out.push(c),
            c => {
                let mut buf = [0u16; 2];
                for unit in c.encode_utf16(&mut buf) {
                    out.push_str(&format!("\\u{:04x}", unit));
                }
            }
        }
    }
    out.push('"');
}

pub fn sha256_hex(text: &str) -> String {
    hex::encode(Sha256::digest(text.as_bytes()))
}

pub fn blake3_hex(text: &str) -> String {
    blake3::hash(text.as_bytes()).to_hex().to_string()
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AuditTableRow {
    pub action_id: String,
    pub actor_id: String,
    pub actor_kind: String,
    pub action_kind: String,
    pub target_resource: String,
    pub decision: String,
    pub occurred_at: String,
    #[serde(default)]
    pub metadata: BTreeMap<String, Value>,
    pub payload_sha256: String,
    pub prev_entry_sha256: String,
    pub entry_sha256: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub entry_blake3: Option<String>,
}

impl AuditTableRow {
    pub fn to_sql_params(&self) -> Vec<Value> {
        let meta_val = Value::Object(
            self.metadata
                .iter()
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect::<Map<String, Value>>(),
        );
        vec![
            Value::String(self.action_id.clone()),
            Value::String(self.actor_id.clone()),
            Value::String(self.actor_kind.clone()),
            Value::String(self.action_kind.clone()),
            Value::String(self.target_resource.clone()),
            Value::String(self.decision.clone()),
            Value::String(self.occurred_at.clone()),
            Value::String(canonical_json_ascii(&meta_val)),
            Value::String(self.payload_sha256.clone()),
            Value::String(self.prev_entry_sha256.clone()),
            Value::String(self.entry_sha256.clone()),
        ]
    }

    fn payload_doc(&self) -> Value {
        let meta_obj: Map<String, Value> = self
            .metadata
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        json!({
            "action_id": self.action_id,
            "actor_id": self.actor_id,
            "actor_kind": self.actor_kind,
            "action_kind": self.action_kind,
            "target_resource": self.target_resource,
            "decision": self.decision,
            "occurred_at": self.occurred_at,
            "metadata": Value::Object(meta_obj),
        })
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuditSqlStatementBundle {
    pub table: String,
    pub sql: String,
    pub params: Vec<Value>,
    pub idempotent_hit: bool,
}

/// Pattern 63: Read-only derived projection folded purely from the append-only audit journal.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuditLedgerProjection {
    pub total_rows: usize,
    pub compacted_rows: usize,
    pub by_actor_kind: BTreeMap<String, usize>,
    pub by_decision: BTreeMap<String, usize>,
    pub head_hash: String,
    pub epoch_seq: u64,
}

impl AuditLedgerProjection {
    pub fn from_journal(
        rows: &[AuditTableRow],
        epoch: Option<&EpochGenesisBlock>,
        initial_genesis: &str,
    ) -> Self {
        let mut proj = match epoch {
            Some(ep) => Self {
                total_rows: ep.materialized_projection.total_rows,
                compacted_rows: ep.compacted_row_count,
                by_actor_kind: ep.materialized_projection.by_actor_kind.clone(),
                by_decision: ep.materialized_projection.by_decision.clone(),
                head_hash: ep.entry_sha256.clone(),
                epoch_seq: ep.epoch_seq,
            },
            None => Self {
                head_hash: initial_genesis.to_string(),
                ..Default::default()
            },
        };
        for r in rows {
            proj.total_rows += 1;
            *proj.by_actor_kind.entry(r.actor_kind.clone()).or_insert(0) += 1;
            *proj.by_decision.entry(r.decision.clone()).or_insert(0) += 1;
            proj.head_hash = r.entry_sha256.clone();
        }
        proj
    }
}

/// Pattern 64: Epoch Genesis Block — self-referential compaction snapshot preserving chain continuity.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EpochGenesisBlock {
    pub epoch_seq: u64,
    pub created_at: String,
    pub compacted_row_count: usize,
    pub compacted_head_sha256: String,
    pub materialized_projection: AuditLedgerProjection,
    pub authority_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub authority_signature: Option<String>,
    /// Self-referential hash of snapshot content (excluding prev_hash/entry_sha256).
    pub prev_hash: String,
    pub entry_sha256: String,
    pub entry_blake3: String,
}

impl EpochGenesisBlock {
    fn compute_content_hash(
        epoch_seq: u64,
        created_at: &str,
        compacted_row_count: usize,
        compacted_head_sha256: &str,
        materialized_projection: &AuditLedgerProjection,
        authority_id: &str,
        authority_signature: &str,
    ) -> String {
        let doc = json!({
            "epoch_seq": epoch_seq,
            "created_at": created_at,
            "compacted_row_count": compacted_row_count,
            "compacted_head_sha256": compacted_head_sha256,
            "materialized_projection": materialized_projection,
            "authority_id": authority_id,
            "authority_signature": authority_signature,
        });
        sha256_hex(&canonical_json_ascii(&doc))
    }

    pub fn verify_self(&self) -> StepLogResult<()> {
        if self.authority_id.trim().is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::AuditChainMismatch,
                "epoch_genesis_missing_authority_id",
                "Epoch Genesis Block requires a non-empty authority_id",
            ));
        }
        let sig = self
            .authority_signature
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| {
                StepLogError::new(
                    StepLogErrorCode::AuditChainMismatch,
                    "epoch_genesis_missing_signature",
                    "Epoch Genesis Block requires a non-empty authority_signature",
                )
            })?;
        let expected = Self::compute_content_hash(
            self.epoch_seq,
            &self.created_at,
            self.compacted_row_count,
            &self.compacted_head_sha256,
            &self.materialized_projection,
            &self.authority_id,
            sig,
        );
        if self.prev_hash != expected || self.entry_sha256 != expected {
            return Err(StepLogError::new(
                StepLogErrorCode::AuditChainMismatch,
                "epoch_genesis_tampered",
                "Epoch Genesis Block self-referential hash mismatch",
            )
            .with_context(json!({
                "epoch_seq": self.epoch_seq,
                "expected": expected,
                "actual_prev": self.prev_hash,
                "actual_entry": self.entry_sha256,
            })));
        }
        let expected_b3 = blake3_hex(&format!("epoch:{}:{}:{}", self.epoch_seq, sig, expected));
        if self.entry_blake3 != expected_b3 {
            return Err(StepLogError::new(
                StepLogErrorCode::AuditChainMismatch,
                "epoch_genesis_blake3_tampered",
                "Epoch Genesis Block BLAKE3 proof mismatch",
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChainVerifyReport {
    pub verified: bool,
    pub row_count: usize,
    pub head_hash: String,
    pub table: String,
    pub epoch_seq: u64,
}

#[derive(Debug, Clone, Deserialize)]
pub struct RecordActionInput {
    pub action_id: String,
    pub actor_id: String,
    pub actor_kind: String,
    pub action_kind: String,
    pub target_resource: String,
    pub decision: String,
    #[serde(default)]
    pub occurred_at: Option<String>,
    #[serde(default)]
    pub metadata: Option<BTreeMap<String, Value>>,
}

#[derive(Debug)]
pub struct ActionAuditLedger {
    pub policy: AuditTablePolicy,
    allowed_actor_kinds: BTreeSet<String>,
    allowed_decisions: BTreeSet<String>,
    rows: Vec<AuditTableRow>,
    by_id: BTreeMap<String, usize>,
    epoch_genesis: Option<EpochGenesisBlock>,
    head_hash: String,
}

impl ActionAuditLedger {
    pub fn new(
        policy: Option<AuditTablePolicy>,
        table_sink_configured: bool,
        sink_path: Option<&str>,
    ) -> StepLogResult<Self> {
        let pol = policy.unwrap_or_else(|| default_audit_policy().clone());
        pol.validate()?;

        if !table_sink_configured && !pol.allow_local_only_journal {
            return Err(StepLogError::new(
                StepLogErrorCode::LocalOnlyForbidden,
                "local_only_forbidden",
                pol.reason("local_only_forbidden"),
            ));
        }
        if let Some(sp) = sink_path {
            let norm = sp.replace('\\', "/");
            for forb in &pol.forbidden_local_journal_prefixes {
                if norm.contains(forb.as_str()) {
                    return Err(StepLogError::new(
                        StepLogErrorCode::LocalOnlyForbidden,
                        "local_only_forbidden",
                        format!("{} (path={sp})", pol.reason("local_only_forbidden")),
                    ));
                }
            }
        }

        let allowed_actor_kinds = pol.allowed_actor_kinds.iter().cloned().collect();
        let allowed_decisions = pol.allowed_decisions.iter().cloned().collect();
        let genesis = pol.genesis_hash.clone();
        Ok(Self {
            policy: pol,
            allowed_actor_kinds,
            allowed_decisions,
            rows: Vec::new(),
            by_id: BTreeMap::new(),
            epoch_genesis: None,
            head_hash: genesis,
        })
    }

    pub fn table_name(&self) -> &str {
        &self.policy.target_table
    }

    pub fn head_hash(&self) -> &str {
        &self.head_hash
    }

    pub fn row_count(&self) -> usize {
        self.rows.len()
    }

    pub fn epoch_genesis(&self) -> Option<&EpochGenesisBlock> {
        self.epoch_genesis.as_ref()
    }

    /// Pattern 63: Derive a fresh read-only projection from the append-only journal.
    pub fn projection(&self) -> AuditLedgerProjection {
        AuditLedgerProjection::from_journal(
            &self.rows,
            self.epoch_genesis.as_ref(),
            &self.policy.genesis_hash,
        )
    }

    pub fn record_action(
        &mut self,
        input: RecordActionInput,
    ) -> StepLogResult<(AuditTableRow, AuditSqlStatementBundle)> {
        if input.action_id.is_empty()
            || input.actor_id.is_empty()
            || input.action_kind.is_empty()
            || input.target_resource.is_empty()
        {
            return Err(StepLogError::new(
                StepLogErrorCode::AuditMissingRequiredField,
                "missing_required_field",
                self.policy.reason("missing_required_field"),
            ));
        }
        if !self.allowed_actor_kinds.contains(&input.actor_kind) {
            return Err(StepLogError::new(
                StepLogErrorCode::AuditInvalidActorKind,
                "invalid_actor_kind",
                format!(
                    "{}: '{}'",
                    self.policy.reason("invalid_actor_kind"),
                    input.actor_kind
                ),
            ));
        }
        if !self.allowed_decisions.contains(&input.decision) {
            return Err(StepLogError::new(
                StepLogErrorCode::AuditInvalidDecision,
                "invalid_decision",
                format!(
                    "{}: '{}'",
                    self.policy.reason("invalid_decision"),
                    input.decision
                ),
            ));
        }
        if let Some(&idx) = self.by_id.get(&input.action_id) {
            let existing = self.rows[idx].clone();
            let bundle = AuditSqlStatementBundle {
                table: self.policy.target_table.clone(),
                sql: self.policy.sql_insert_template.clone(),
                params: existing.to_sql_params(),
                idempotent_hit: true,
            };
            return Ok((existing, bundle));
        }

        let ts = input
            .occurred_at
            .unwrap_or_else(|| Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string());
        let meta = input.metadata.unwrap_or_default();
        let meta_obj: Map<String, Value> = meta
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        let payload_doc = json!({
            "action_id": input.action_id,
            "actor_id": input.actor_id,
            "actor_kind": input.actor_kind,
            "action_kind": input.action_kind,
            "target_resource": input.target_resource,
            "decision": input.decision,
            "occurred_at": ts,
            "metadata": Value::Object(meta_obj),
        });
        let payload_sha = sha256_hex(&canonical_json_ascii(&payload_doc));
        let prev_sha = self.head_hash.clone();
        let link_input = format!("{prev_sha}:{payload_sha}");
        let entry_sha = sha256_hex(&link_input);
        let entry_b3 = blake3_hex(&link_input);

        let row = AuditTableRow {
            action_id: input.action_id.clone(),
            actor_id: input.actor_id,
            actor_kind: input.actor_kind,
            action_kind: input.action_kind,
            target_resource: input.target_resource,
            decision: input.decision,
            occurred_at: ts,
            metadata: meta,
            payload_sha256: payload_sha,
            prev_entry_sha256: prev_sha,
            entry_sha256: entry_sha.clone(),
            entry_blake3: Some(entry_b3),
        };
        let idx = self.rows.len();
        self.rows.push(row.clone());
        self.by_id.insert(input.action_id, idx);
        self.head_hash = entry_sha;

        let bundle = AuditSqlStatementBundle {
            table: self.policy.target_table.clone(),
            sql: self.policy.sql_insert_template.clone(),
            params: row.to_sql_params(),
            idempotent_hit: false,
        };
        Ok((row, bundle))
    }

    /// Hydrate ledger state from a verified prior epoch genesis block and/or rows
    /// to support stateless multi-batch and multi-epoch chaining over FFI.
    pub fn hydrate(
        &mut self,
        rows: Vec<AuditTableRow>,
        epoch: Option<EpochGenesisBlock>,
    ) -> StepLogResult<()> {
        let report = self.verify_chain(Some(&rows), epoch.as_ref())?;
        let mut by_id = BTreeMap::new();
        for (idx, row) in rows.iter().enumerate() {
            if by_id.insert(row.action_id.clone(), idx).is_some() {
                return Err(StepLogError::new(
                    StepLogErrorCode::AuditChainMismatch,
                    "duplicate_hydrated_action_id",
                    format!("duplicate action_id '{}' in hydrated audit rows", row.action_id),
                ));
            }
        }
        self.epoch_genesis = epoch;
        self.rows = rows;
        self.by_id = by_id;
        self.head_hash = report.head_hash;
        Ok(())
    }

    /// Pattern 64: Compact the current ledger into a self-validating Epoch Genesis Block.
    /// Verifies current chain integrity first, materializes projection, seals epoch block,
    /// clears pre-epoch rows, and chains subsequent appends cleanly from the new epoch root.
    pub fn compact_to_epoch(
        &mut self,
        authority_id: &str,
        authority_signature: Option<String>,
    ) -> StepLogResult<EpochGenesisBlock> {
        let auth_id = authority_id.trim();
        if auth_id.is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::AuditMissingRequiredField,
                "epoch_genesis_missing_authority_id",
                "compact_to_epoch requires a non-empty authority_id",
            ));
        }
        let sig = authority_signature
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| {
                StepLogError::new(
                    StepLogErrorCode::AuditMissingRequiredField,
                    "epoch_genesis_missing_signature",
                    "compact_to_epoch requires a non-empty authority_signature",
                )
            })?
            .to_string();
        self.verify_chain(None, None)?;
        let proj = self.projection();
        let next_epoch = proj.epoch_seq + 1;
        let compacted_count = proj.total_rows;
        let created_at = Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string();
        let content_hash = EpochGenesisBlock::compute_content_hash(
            next_epoch,
            &created_at,
            compacted_count,
            &self.head_hash,
            &proj,
            auth_id,
            &sig,
        );
        let b3 = blake3_hex(&format!("epoch:{next_epoch}:{sig}:{content_hash}"));
        let genesis = EpochGenesisBlock {
            epoch_seq: next_epoch,
            created_at,
            compacted_row_count: compacted_count,
            compacted_head_sha256: self.head_hash.clone(),
            materialized_projection: proj,
            authority_id: auth_id.to_string(),
            authority_signature: Some(sig),
            prev_hash: content_hash.clone(),
            entry_sha256: content_hash.clone(),
            entry_blake3: b3,
        };
        self.rows.clear();
        self.by_id.clear();
        self.head_hash = content_hash;
        self.epoch_genesis = Some(genesis.clone());
        Ok(genesis)
    }

    /// Recompute and verify every link in the hash chain (SHA-256 + BLAKE3 + optional Epoch Genesis).
    pub fn verify_chain(
        &self,
        external_rows: Option<&[AuditTableRow]>,
        external_epoch: Option<&EpochGenesisBlock>,
    ) -> StepLogResult<ChainVerifyReport> {
        let epoch = external_epoch.or(self.epoch_genesis.as_ref());
        let mut expected_prev = match epoch {
            Some(ep) => {
                ep.verify_self()?;
                ep.entry_sha256.clone()
            }
            None => self.policy.genesis_hash.clone(),
        };
        let target = external_rows.unwrap_or(&self.rows);
        for (idx, row) in target.iter().enumerate() {
            if row.prev_entry_sha256 != expected_prev {
                return Err(StepLogError::new(
                    StepLogErrorCode::AuditChainMismatch,
                    "chain_mismatch",
                    self.policy.reason("chain_mismatch"),
                )
                .with_context(json!({
                    "index": idx,
                    "field": "prev_entry_sha256",
                    "expected": expected_prev,
                    "actual": row.prev_entry_sha256,
                })));
            }
            let recomputed_payload = sha256_hex(&canonical_json_ascii(&row.payload_doc()));
            if recomputed_payload != row.payload_sha256 {
                return Err(StepLogError::new(
                    StepLogErrorCode::AuditChainMismatch,
                    "chain_mismatch",
                    self.policy.reason("chain_mismatch"),
                )
                .with_context(json!({
                    "index": idx,
                    "field": "payload_sha256",
                    "expected": recomputed_payload,
                    "actual": row.payload_sha256,
                })));
            }
            let link_input = format!("{expected_prev}:{recomputed_payload}");
            let recomputed_entry = sha256_hex(&link_input);
            if recomputed_entry != row.entry_sha256 {
                return Err(StepLogError::new(
                    StepLogErrorCode::AuditChainMismatch,
                    "chain_mismatch",
                    self.policy.reason("chain_mismatch"),
                )
                .with_context(json!({
                    "index": idx,
                    "field": "entry_sha256",
                    "expected": recomputed_entry,
                    "actual": row.entry_sha256,
                })));
            }
            if let Some(ref actual_b3) = row.entry_blake3 {
                let expected_b3 = blake3_hex(&link_input);
                if actual_b3 != &expected_b3 {
                    return Err(StepLogError::new(
                        StepLogErrorCode::AuditChainMismatch,
                        "chain_mismatch",
                        self.policy.reason("chain_mismatch"),
                    )
                    .with_context(json!({
                        "index": idx,
                        "field": "entry_blake3",
                        "expected": expected_b3,
                        "actual": actual_b3,
                    })));
                }
            }
            expected_prev = row.entry_sha256.clone();
        }
        Ok(ChainVerifyReport {
            verified: true,
            row_count: target.len(),
            head_hash: expected_prev,
            table: self.policy.target_table.clone(),
            epoch_seq: epoch.map(|e| e.epoch_seq).unwrap_or(0),
        })
    }

    /// Import legacy step-log JSONL lines into canonical parameterized SQL table rows.
    pub fn migrate_legacy_jsonl(
        &mut self,
        jsonl_path: impl AsRef<Path>,
    ) -> StepLogResult<Vec<AuditSqlStatementBundle>> {
        let path = jsonl_path.as_ref();
        let raw = fs::read_to_string(path).map_err(|e| {
            StepLogError::new(
                StepLogErrorCode::IoError,
                "legacy_read_failed",
                format!("failed reading {}: {e}", path.display()),
            )
        })?;
        let fname = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("legacy.jsonl");
        let mut statements = Vec::new();
        for (i, line) in raw.lines().enumerate() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let lineno = i + 1;
            let item: Value = serde_json::from_str(trimmed).map_err(|e| {
                StepLogError::new(
                    StepLogErrorCode::SerializationError,
                    "legacy_parse_failed",
                    format!("line {lineno}: {e}"),
                )
            })?;
            let str_or = |keys: &[&str], fallback: String| -> String {
                for k in keys {
                    if let Some(s) = item.get(*k).and_then(|v| v.as_str()) {
                        if !s.is_empty() {
                            return s.to_string();
                        }
                    }
                }
                fallback
            };
            let metadata = match item.get("metadata").and_then(|v| v.as_object()) {
                Some(obj) => obj.iter().map(|(k, v)| (k.clone(), v.clone())).collect(),
                None => BTreeMap::from([("legacy_line".to_string(), json!(lineno))]),
            };
            let (_, stmt) = self.record_action(RecordActionInput {
                action_id: str_or(&["action_id"], format!("migrated:{fname}:{lineno}")),
                actor_id: str_or(&["actor_id", "made_by"], "actor:unknown".to_string()),
                actor_kind: str_or(&["actor_kind"], "system".to_string()),
                action_kind: str_or(&["action_kind", "step"], "legacy_step".to_string()),
                target_resource: str_or(&["target_resource", "target"], "workspace:default".to_string()),
                decision: str_or(&["decision"], "recorded".to_string()),
                occurred_at: item
                    .get("occurred_at")
                    .or_else(|| item.get("timestamp"))
                    .and_then(|v| v.as_str())
                    .map(String::from),
                metadata: Some(metadata),
            })?;
            statements.push(stmt);
        }
        Ok(statements)
    }

    pub fn export_rows(&self) -> Vec<AuditTableRow> {
        self.rows.clone()
    }
}

#[derive(Debug, Deserialize)]
pub struct AuditOpRequest {
    pub op: String, // "record_batch" | "verify_chain" | "migrate_jsonl" | "compact_epoch"
    #[serde(default = "default_true")]
    pub table_sink_configured: bool,
    #[serde(default)]
    pub sink_path: Option<String>,
    #[serde(default)]
    pub actions: Vec<RecordActionInput>,
    #[serde(default)]
    pub rows: Vec<AuditTableRow>,
    #[serde(default)]
    pub epoch_genesis: Option<EpochGenesisBlock>,
    #[serde(default)]
    pub jsonl_path: Option<String>,
    #[serde(default)]
    pub authority_id: Option<String>,
    #[serde(default)]
    pub authority_signature: Option<String>,
    #[serde(default)]
    pub policy: Option<AuditTablePolicy>,
}

fn default_true() -> bool {
    true
}

pub fn handle_audit_op(req: &AuditOpRequest) -> Value {
    let mut ledger = match ActionAuditLedger::new(
        req.policy.clone(),
        req.table_sink_configured,
        req.sink_path.as_deref(),
    ) {
        Ok(l) => l,
        Err(e) => return json!({ "ok": false, "error": e }),
    };
    match req.op.as_str() {
        "record_batch" => {
            if req.epoch_genesis.is_some() || !req.rows.is_empty() {
                if let Err(e) = ledger.hydrate(req.rows.clone(), req.epoch_genesis.clone()) {
                    return json!({ "ok": false, "error": e });
                }
            }
            let mut recorded = Vec::with_capacity(req.actions.len());
            let mut statements = Vec::with_capacity(req.actions.len());
            for act in &req.actions {
                match ledger.record_action(act.clone()) {
                    Ok((row, stmt)) => {
                        recorded.push(row);
                        statements.push(stmt);
                    }
                    Err(e) => return json!({ "ok": false, "error": e }),
                }
            }
            json!({
                "ok": true,
                "rows": recorded,
                "all_rows": ledger.export_rows(),
                "statements": statements,
                "head_hash": ledger.head_hash(),
                "epoch_genesis": ledger.epoch_genesis(),
                "projection": ledger.projection(),
            })
        }
        "verify_chain" => match ledger.verify_chain(Some(&req.rows), req.epoch_genesis.as_ref()) {
            Ok(report) => json!({ "ok": true, "report": report }),
            Err(e) => json!({ "ok": false, "verified": false, "error": e }),
        },
        "compact_epoch" => {
            if req.epoch_genesis.is_some() || !req.rows.is_empty() {
                if let Err(e) = ledger.hydrate(req.rows.clone(), req.epoch_genesis.clone()) {
                    return json!({ "ok": false, "error": e });
                }
            }
            for act in &req.actions {
                if let Err(e) = ledger.record_action(act.clone()) {
                    return json!({ "ok": false, "error": e });
                }
            }
            let auth = req.authority_id.as_deref().unwrap_or("");
            match ledger.compact_to_epoch(auth, req.authority_signature.clone()) {
                Ok(ep) => json!({ "ok": true, "epoch_genesis": ep, "head_hash": ledger.head_hash() }),
                Err(e) => json!({ "ok": false, "error": e }),
            }
        }
        "migrate_jsonl" => {
            if req.epoch_genesis.is_some() || !req.rows.is_empty() {
                if let Err(e) = ledger.hydrate(req.rows.clone(), req.epoch_genesis.clone()) {
                    return json!({ "ok": false, "error": e });
                }
            }
            let Some(p) = req.jsonl_path.as_deref() else {
                return json!({
                    "ok": false,
                    "error": StepLogError::new(StepLogErrorCode::InvalidInput, "missing_jsonl_path", "migrate_jsonl requires jsonl_path")
                });
            };
            match ledger.migrate_legacy_jsonl(p) {
                Ok(stmts) => json!({
                    "ok": true,
                    "migrated_count": stmts.len(),
                    "statements": stmts,
                    "rows": ledger.export_rows(),
                    "head_hash": ledger.head_hash(),
                    "epoch_genesis": ledger.epoch_genesis(),
                }),
                Err(e) => json!({ "ok": false, "error": e }),
            }
        }
        other => json!({
            "ok": false,
            "error": StepLogError::new(StepLogErrorCode::InvalidInput, "unknown_op", format!("unsupported audit op: {other}"))
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hash_chain_verifies_detects_tampering_and_compacts_via_epoch_genesis() {
        // Local-only journal refused fail-closed
        assert_eq!(
            ActionAuditLedger::new(None, false, None).unwrap_err().code,
            StepLogErrorCode::LocalOnlyForbidden
        );
        assert_eq!(
            ActionAuditLedger::new(None, true, Some("/home/u/.local/state/wf/log.jsonl"))
                .unwrap_err()
                .code,
            StepLogErrorCode::LocalOnlyForbidden
        );

        let mut ledger = ActionAuditLedger::new(None, true, None).unwrap();
        let (r1, s1) = ledger
            .record_action(RecordActionInput {
                action_id: "act-1".into(),
                actor_id: "person:brian".into(),
                actor_kind: "person".into(),
                action_kind: "click".into(),
                target_resource: "button:save".into(),
                decision: "allowed".into(),
                occurred_at: Some("2026-12-20T12:00:00Z".into()),
                metadata: Some(BTreeMap::from([("note".into(), json!("ok"))])),
            })
            .unwrap();
        assert!(!s1.idempotent_hit);
        assert_eq!(r1.prev_entry_sha256, ledger.policy.genesis_hash);

        // Idempotent replay returns identical row
        let (r1_dup, s1_dup) = ledger
            .record_action(RecordActionInput {
                action_id: "act-1".into(),
                actor_id: "person:brian".into(),
                actor_kind: "person".into(),
                action_kind: "click".into(),
                target_resource: "button:save".into(),
                decision: "allowed".into(),
                occurred_at: Some("2026-12-20T12:00:00Z".into()),
                metadata: None,
            })
            .unwrap();
        assert!(s1_dup.idempotent_hit);
        assert_eq!(r1_dup.entry_sha256, r1.entry_sha256);

        let (_r2, _) = ledger
            .record_action(RecordActionInput {
                action_id: "act-2".into(),
                actor_id: "agent:neon".into(),
                actor_kind: "agent".into(),
                action_kind: "shell".into(),
                target_resource: "cmd:rm".into(),
                decision: "denied".into(),
                occurred_at: Some("2026-12-20T12:01:00Z".into()),
                metadata: None,
            })
            .unwrap();

        let verified = ledger.verify_chain(None, None).unwrap();
        assert!(verified.verified);
        assert_eq!(verified.row_count, 2);

        // Tamper detection on exported rows
        let mut tampered = ledger.export_rows();
        tampered[1].decision = "allowed".into();
        let err = ledger.verify_chain(Some(&tampered), None).unwrap_err();
        assert_eq!(err.code, StepLogErrorCode::AuditChainMismatch);

        // Pattern 64: Compact into Epoch Genesis Block, append new row, verify continuity!
        let epoch = ledger
            .compact_to_epoch("authority:trillion-x", Some("sig:ed25519:abc".into()))
            .unwrap();
        assert_eq!(epoch.epoch_seq, 1);
        assert_eq!(epoch.compacted_row_count, 2);
        assert_eq!(epoch.prev_hash, epoch.entry_sha256);
        assert_eq!(ledger.row_count(), 0);

        let (r3, _) = ledger
            .record_action(RecordActionInput {
                action_id: "act-3".into(),
                actor_id: "script:ci".into(),
                actor_kind: "script".into(),
                action_kind: "verify".into(),
                target_resource: "repo:xdive".into(),
                decision: "recorded".into(),
                occurred_at: Some("2026-12-20T12:05:00Z".into()),
                metadata: None,
            })
            .unwrap();
        assert_eq!(r3.prev_entry_sha256, epoch.entry_sha256);
        let post_verify = ledger.verify_chain(None, None).unwrap();
        assert!(post_verify.verified);
        assert_eq!(post_verify.epoch_seq, 1);
        assert_eq!(ledger.projection().total_rows, 3);

        // Hardened EpochGenesisBlock::verify_self rejects empty authority_id, stripped sig, and tampered sig
        let mut bad_auth = epoch.clone();
        bad_auth.authority_id = "   ".into();
        assert_eq!(
            bad_auth.verify_self().unwrap_err().reason_code,
            "epoch_genesis_missing_authority_id"
        );

        let mut stripped_sig = epoch.clone();
        stripped_sig.authority_signature = None;
        assert_eq!(
            stripped_sig.verify_self().unwrap_err().reason_code,
            "epoch_genesis_missing_signature"
        );

        let mut tampered_sig = epoch.clone();
        tampered_sig.authority_signature = Some("sig:ed25519:forged".into());
        assert_eq!(
            tampered_sig.verify_self().unwrap_err().reason_code,
            "epoch_genesis_tampered"
        );

        // compact_to_epoch rejects empty authority_id or missing signature
        assert_eq!(
            ledger.compact_to_epoch("", Some("sig:ok".into())).unwrap_err().reason_code,
            "epoch_genesis_missing_authority_id"
        );
        assert_eq!(
            ledger.compact_to_epoch("authority:ok", None).unwrap_err().reason_code,
            "epoch_genesis_missing_signature"
        );
    }

    #[test]
    fn ffi_handle_audit_op_supports_multi_batch_and_multi_epoch_chaining() {
        let act = |id: &str| RecordActionInput {
            action_id: id.into(),
            actor_id: "agent:neon".into(),
            actor_kind: "agent".into(),
            action_kind: "step".into(),
            target_resource: "repo:xdive".into(),
            decision: "recorded".into(),
            occurred_at: Some("2026-12-20T12:00:00Z".into()),
            metadata: None,
        };

        // Batch 1
        let r1 = handle_audit_op(&AuditOpRequest {
            op: "record_batch".into(),
            table_sink_configured: true,
            sink_path: None,
            actions: vec![act("b1-1")],
            rows: vec![],
            epoch_genesis: None,
            jsonl_path: None,
            authority_id: None,
            authority_signature: None,
            policy: None,
        });
        assert_eq!(r1["ok"], true);
        let rows1: Vec<AuditTableRow> = serde_json::from_value(r1["all_rows"].clone()).unwrap();

        // Batch 2 continues from Batch 1 rows
        let r2 = handle_audit_op(&AuditOpRequest {
            op: "record_batch".into(),
            table_sink_configured: true,
            sink_path: None,
            actions: vec![act("b2-1")],
            rows: rows1,
            epoch_genesis: None,
            jsonl_path: None,
            authority_id: None,
            authority_signature: None,
            policy: None,
        });
        assert_eq!(r2["ok"], true);
        let all_rows2: Vec<AuditTableRow> = serde_json::from_value(r2["all_rows"].clone()).unwrap();
        assert_eq!(all_rows2.len(), 2);
        assert_eq!(all_rows2[1].prev_entry_sha256, all_rows2[0].entry_sha256);

        // Compact Epoch 1 from all_rows2
        let ep1_res = handle_audit_op(&AuditOpRequest {
            op: "compact_epoch".into(),
            table_sink_configured: true,
            sink_path: None,
            actions: vec![],
            rows: all_rows2,
            epoch_genesis: None,
            jsonl_path: None,
            authority_id: Some("authority:trillion-x".into()),
            authority_signature: Some("sig:ed25519:epoch1".into()),
            policy: None,
        });
        assert_eq!(ep1_res["ok"], true);
        let ep1: EpochGenesisBlock =
            serde_json::from_value(ep1_res["epoch_genesis"].clone()).unwrap();
        assert_eq!(ep1.epoch_seq, 1);
        assert_eq!(ep1.compacted_row_count, 2);

        // Batch 3 chains directly off Epoch 1
        let r3 = handle_audit_op(&AuditOpRequest {
            op: "record_batch".into(),
            table_sink_configured: true,
            sink_path: None,
            actions: vec![act("b3-1")],
            rows: vec![],
            epoch_genesis: Some(ep1.clone()),
            jsonl_path: None,
            authority_id: None,
            authority_signature: None,
            policy: None,
        });
        assert_eq!(r3["ok"], true);
        assert_eq!(r3["projection"]["total_rows"], 3);
        let rows3: Vec<AuditTableRow> = serde_json::from_value(r3["all_rows"].clone()).unwrap();
        assert_eq!(rows3[0].prev_entry_sha256, ep1.entry_sha256);

        // Compact Epoch 2 continuing from Epoch 1 + rows3
        let ep2_res = handle_audit_op(&AuditOpRequest {
            op: "compact_epoch".into(),
            table_sink_configured: true,
            sink_path: None,
            actions: vec![],
            rows: rows3,
            epoch_genesis: Some(ep1),
            jsonl_path: None,
            authority_id: Some("authority:trillion-x".into()),
            authority_signature: Some("sig:ed25519:epoch2".into()),
            policy: None,
        });
        assert_eq!(ep2_res["ok"], true);
        let ep2: EpochGenesisBlock =
            serde_json::from_value(ep2_res["epoch_genesis"].clone()).unwrap();
        assert_eq!(ep2.epoch_seq, 2);
        assert_eq!(ep2.compacted_row_count, 3);
    }
}

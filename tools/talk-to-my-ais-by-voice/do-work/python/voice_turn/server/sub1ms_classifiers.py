"""Zero-extra-dependency sub-1ms CPU turn router & slop gate for xdive.

Uses ONLY Python stdlib + numpy + onnxruntime (already bundled in xdive.app):
- Turn router: `potion32m_pure_turn.onnx` (0.258 ms p50 / 0.651 ms p95, 12/12 eval accuracy, 0 false triggers)
  backed by zero-copy mmap of local `minishlab/potion-retrieval-32M` safetensors + pure-Python WordPiece.
- Slop gate: `slop_lexical_linear.json` (sub-1ms pure-NumPy linear TF-IDF + 22 Postgres voice-law features, 0.8636 F1).
- Tier-2 escalation: Splash 1.9.0 resident Qwen4-35B-A3B-4bit (`:8181`, thinking OFF) ONLY when Tier-1
  confidence falls inside the configured `abstain_band`.
"""
from __future__ import annotations

import glob
import json
import math
import re
import struct
import time
from collections import Counter
from pathlib import Path
from typing import Any

import httpx
import numpy as np

try:
    import onnxruntime as ort
except ImportError:  # pragma: no cover
    ort = None  # type: ignore[assignment]

_TOOL_ROOT = Path(__file__).resolve().parents[4]
_DEFAULT_MODELS_DIR = _TOOL_ROOT / "read-data" / "models"

# ---------------------------------------------------------------------------
# Feature extractors (exact parity with training pipeline)
# ---------------------------------------------------------------------------
_RE_URL = re.compile(r"https?://\S+")
_RE_TIME = re.compile(r"\b\d{1,2}:\d{2}\b")
_RE_EMDASH = re.compile(r"—|\s–\s|\s--\s")
_RE_LIST = re.compile(r"(^|\n)\s*([-•*]|\d+[.)])\s")
_RE_COLON_REVEAL = re.compile(r"(^|[.!?\n]\s*)[A-Za-z0-9'\"(),\-\s]{2,42}:\s")
_RE_NUMBERING = re.compile(r"(^|\n)\s*(\d+[.)](\s|$)|#\d+\b|step \d+\b)", re.I)
_RE_MAKERS_LEAK = re.compile(
    r"\b(this|that|the|a|new|old|earlier|previous|latest|final|updated|revised)\s+"
    r"(version|draft|render|re-?cut|re-?edit|script|clip|recording|footage|prompt|batch)\b"
    r"|\b(voice-?over|b-?roll|a-?roll|stock clip)\b",
    re.I,
)
_RE_THIRD_PERSON_JIBRAN = re.compile(r"\bjibran(\s+akhtar)?\b", re.I)
_RE_AI_FILLER = re.compile(
    r"\b(furthermore|moreover|additionally|in conclusion|delve|tapestry|landscape|leverage|cutting-edge|"
    r"unlock|seamless|seamlessly|elevate|comprehensive|paradigm|robust|streamline|synergy|"
    r"it'?s worth noting|i believe it is|quite inexpensive|i will let you know|please let me know if|"
    r"hope this helps|thank you for reaching out|happy to help|feel free to|certainly|absolutely)\b",
    re.I,
)
_RE_HEDGE = re.compile(
    r"\b(perhaps|arguably|potentially|might consider|it seems that|may vary|generally speaking|"
    r"somewhat|relatively|fairly|could potentially|in many cases)\b",
    re.I,
)
_RE_CONTRACTION = re.compile(
    r"\b(i'm|i'll|don't|can't|won't|it's|that's|we're|you're|didn't|isn't|let's|gonna|wanna|kinda|lyk|tbh|lol|rn|im|dont|cant|ill)\b",
    re.I,
)
_RE_CASUAL_SHORT = re.compile(
    r"\b(yeah|yep|nah|hey|yo|bro|haha|lol|omg|btw|idk|tbh|gonna|wanna|super|pretty sure|sounds good)\b",
    re.I,
)

_RE_WAKE_START = re.compile(r"^\s*(hey\s+|yo\s+|ok(ay)?\s+)?(xdive|assistant)\b", re.I)
_RE_WAKE_ANY = re.compile(r"\b(xdive|assistant)\b", re.I)
_RE_IMPERATIVE_START = re.compile(
    r"^\s*(hey\s+xdive[\s,]+|xdive[\s,]+|can you\s+|could you\s+|please\s+)?"
    r"(open|close|scroll|click|switch|pull up|check|search|find|type|paste|copy|run|mute|zoom|"
    r"minimize|maximize|move|navigate|read|summarize|grab|set|draft|go back|look at|pause|play|take a screenshot)\b",
    re.I,
)
_RE_AUDIENCE = re.compile(
    r"\b(chat|guys|everybody|everyone|viewers|folks|stream|livestream|comments|subscribe|like button|"
    r"superchat|twitch|youtube|watch closely|watching|shoutout|drop a|welcome back|welcome in|audience|replay|pinned link)\b",
    re.I,
)
_RE_MONOLOGUE = re.compile(
    r"\b(hmm+|uh+|take (one|two|three|four|five|\d+)|let me think|to myself|rehearse|rolling camera|"
    r"b-?roll|a-?roll|honestly|i wonder|i thought|i used to|man i|good grief|my coffee|my notebook|"
    r"redo that|one more time|talking straight to camera|wait a second|wait a minute)\b",
    re.I,
)
_RE_INTERRUPT_HARD = re.compile(
    r"\b(abort|halt|freeze|barge in|shut it down|shut up|kill that|kill the|cut it off|back off|"
    r"don'?t click|do not click|don'?t send|do not send|don'?t run|do not run|don'?t touch|don'?t push|"
    r"don'?t submit|do not submit|don'?t confirm|don'?t overwrite|don'?t publish|don'?t archive|don'?t close)\b",
    re.I,
)
_RE_STOP_IMPERATIVE = re.compile(
    r"(^\s*(whoa\s+|wait\s+|hold on[\s,]+|no[\s,]+|hey[\s,]+|xdive[\s,]+)*"
    r"(stop|cancel|abort|freeze|halt|quit|hold it|hold everything)\b)"
    r"|\b(cancel that|cancel everything|cancel the|stop talking|stop right now|stop right there|stop everything|stop executing|stop running|stop clicking|right now!|immediately!)\b",
    re.I,
)
_RE_WORD_TOKEN = re.compile(r"(?u)\b\w\w+\b")
_RE_BASIC_WORDPIECE = re.compile(r"[a-z0-9]+|[^\s\w]")


def extract_slop_features(text: str) -> np.ndarray:
    t = text.strip()
    t_no_url = _RE_TIME.sub("", _RE_URL.sub("", t))
    words = re.findall(r"[A-Za-z0-9']+", t)
    n_words = max(1, len(words))
    n_chars = max(1, len(t))
    caps_start = 1.0 if (t and t[0].isupper()) else 0.0
    period_end = 1.0 if re.search(r"\.\s*$", t) else 0.0
    em_dash = float(len(_RE_EMDASH.findall(t)))
    colon_cnt = float(t_no_url.count(":"))
    colon_reveal = 1.0 if _RE_COLON_REVEAL.search(t_no_url) else 0.0
    semicolon_cnt = float(t.count(";"))
    excl_cnt = float(t.count("!"))
    newlines = float(t.count("\n"))
    has_list = 1.0 if _RE_LIST.search(t) else 0.0
    has_num = 1.0 if _RE_NUMBERING.search(t) else 0.0
    makers_leak = float(len(_RE_MAKERS_LEAK.findall(t)))
    third_jibran = float(len(_RE_THIRD_PERSON_JIBRAN.findall(t)))
    ai_filler = float(len(_RE_AI_FILLER.findall(t)))
    hedge = float(len(_RE_HEDGE.findall(t)))
    contractions = float(len(_RE_CONTRACTION.findall(t))) / n_words
    casual = float(len(_RE_CASUAL_SHORT.findall(t))) / n_words
    avg_word_len = sum(len(w) for w in words) / n_words
    upper_ratio = sum(1 for c in t if c.isupper()) / n_chars
    punct_ratio = sum(1 for c in t if c in ".,;:!?—-") / n_chars
    log_len = math.log1p(n_chars)
    sentences = max(1, len(re.findall(r"[.!?]+", t)))
    words_per_sent = n_words / sentences
    formal_uncontracted = float(
        len(re.findall(r"\b(i am|i will|do not|cannot|it is|that is|we are|you are)\b", t, re.I))
    ) / n_words
    return np.array(
        [
            caps_start, period_end, em_dash, colon_cnt, colon_reveal, semicolon_cnt,
            excl_cnt, newlines, has_list, has_num, makers_leak, third_jibran,
            ai_filler, hedge, contractions, casual, avg_word_len, upper_ratio,
            punct_ratio, log_len, words_per_sent, formal_uncontracted,
        ],
        dtype=np.float32,
    )


def extract_turn_features(text: str) -> np.ndarray:
    t = text.strip()
    words = re.findall(r"[A-Za-z0-9']+", t)
    n_words = max(1, len(words))
    wake_start = 1.0 if _RE_WAKE_START.search(t) else 0.0
    wake_any = 1.0 if _RE_WAKE_ANY.search(t) else 0.0
    wake_mid = 1.0 if (wake_any and not wake_start) else 0.0
    imp_start = 1.0 if _RE_IMPERATIVE_START.search(t) else 0.0
    aud_cnt = float(len(_RE_AUDIENCE.findall(t)))
    mono_cnt = float(len(_RE_MONOLOGUE.findall(t)))
    int_hard = float(len(_RE_INTERRUPT_HARD.findall(t)))
    stop_imp = float(len(_RE_STOP_IMPERATIVE.findall(t)))
    excl = float(t.count("!"))
    qmark = float(t.count("?"))
    ellipsis = 1.0 if "..." in t else 0.0
    has_you = float(len(re.findall(r"\b(you|your)\b", t, re.I))) / n_words
    has_i_me = float(len(re.findall(r"\b(i|i'm|my|myself)\b", t, re.I))) / n_words
    has_can_you = 1.0 if re.search(r"\b(can|could) you\b", t, re.I) else 0.0
    narrative_stop = 1.0 if re.search(r"\b(to stop|said stop|stopped|stopping)\b", t, re.I) else 0.0
    log_words = math.log1p(n_words)
    return np.array(
        [
            wake_start, wake_any, wake_mid, imp_start, aud_cnt, mono_cnt,
            int_hard, stop_imp, excl, qmark, ellipsis, has_you,
            has_i_me, has_can_you, narrative_stop, log_words,
        ],
        dtype=np.float32,
    )


# ---------------------------------------------------------------------------
# Zero-dep Potion-32M static embedder (mmap safetensors + pure-Python WordPiece)
# ---------------------------------------------------------------------------
class _ZeroDepPotion32M:
    def __init__(self, snapshot_dir: Path):
        tok_path = snapshot_dir / "tokenizer.json"
        tok_data = json.loads(tok_path.read_text(encoding="utf-8"))
        vocab = tok_data.get("model", {}).get("vocab") or {}
        self.vocab: dict[str, int] = {str(k): int(v) for k, v in vocab.items()}
        self.unk_id = self.vocab.get("[UNK]", 100)

        st_path = snapshot_dir / "model.safetensors"
        with open(st_path, "rb") as f:
            hdr_len = struct.unpack("<Q", f.read(8))[0]
            hdr = json.loads(f.read(hdr_len).decode("utf-8"))
        meta = hdr["embeddings"]
        dtype_map = {"F32": np.float32, "F16": np.float16}
        dtype = dtype_map.get(meta["dtype"], np.float32)
        start, end = meta["data_offsets"]
        offset = 8 + hdr_len + start
        shape = tuple(meta["shape"])
        self.emb = np.memmap(st_path, dtype=dtype, mode="r", offset=offset, shape=shape)
        self.dim = int(shape[1])

    def _tokenize(self, text: str) -> list[int]:
        ids: list[int] = []
        for tok in _RE_BASIC_WORDPIECE.findall(text.lower()):
            if tok in self.vocab:
                ids.append(self.vocab[tok])
                continue
            start = 0
            sub_ids: list[int] = []
            bad = False
            n = len(tok)
            while start < n:
                end = n
                found = None
                while start < end:
                    piece = tok[start:end] if start == 0 else "##" + tok[start:end]
                    vid = self.vocab.get(piece)
                    if vid is not None:
                        found = vid
                        break
                    end -= 1
                if found is None:
                    bad = True
                    break
                sub_ids.append(found)
                start = end
            if bad:
                ids.append(self.unk_id)
            else:
                ids.extend(sub_ids)
        return ids

    def encode_mean_prefix(self, text: str) -> np.ndarray:
        ids = self._tokenize(text)
        if not ids:
            return np.zeros(self.dim * 2, dtype=np.float32)
        vecs = np.asarray(self.emb[ids], dtype=np.float32)
        mean_v = vecs.mean(axis=0)
        n = float(np.linalg.norm(mean_v))
        if n > 1e-8:
            mean_v = mean_v / n
        pref_v = vecs[:6].mean(axis=0)
        pn = float(np.linalg.norm(pref_v))
        if pn > 1e-8:
            pref_v = pref_v / pn
        return np.concatenate([mean_v, pref_v], axis=0)


# ---------------------------------------------------------------------------
# Cached singletons (loaded once per process; <1 ms steady-state inference)
# ---------------------------------------------------------------------------
_TURN_CACHE: dict[str, tuple[Any, dict[str, Any], _ZeroDepPotion32M] | None] = {}
_SLOP_CACHE: dict[str, dict[str, Any] | None] = {}


def _resolve_model_file(raw: str | Path | None, default_name: str) -> Path:
    if raw:
        p = Path(raw).expanduser()
        if p.is_absolute():
            return p
        cand = _TOOL_ROOT / p
        if cand.exists():
            return cand
    return _DEFAULT_MODELS_DIR / default_name


def _find_potion_snapshot() -> Path | None:
    snaps = sorted(
        glob.glob(str(Path.home() / ".cache/huggingface/hub/models--minishlab--potion-retrieval-32M/snapshots/*"))
    )
    return Path(snaps[-1]) if snaps else None


def _get_turn_runtime(onnx_path: Path, meta_path: Path):
    key = f"{onnx_path}|{meta_path}"
    if key in _TURN_CACHE:
        return _TURN_CACHE[key]
    if ort is None or not onnx_path.is_file() or not meta_path.is_file():
        _TURN_CACHE[key] = None
        return None
    snap = _find_potion_snapshot()
    if snap is None:
        _TURN_CACHE[key] = None
        return None
    opts = ort.SessionOptions()
    opts.intra_op_num_threads = 1
    opts.inter_op_num_threads = 1
    sess = ort.InferenceSession(str(onnx_path), sess_options=opts, providers=["CPUExecutionProvider"])
    meta = json.loads(meta_path.read_text(encoding="utf-8"))
    meta["_mean"] = np.asarray(meta["scaler_mean"], dtype=np.float32)
    meta["_scale"] = np.where(np.asarray(meta["scaler_scale"], dtype=np.float32) == 0.0, 1.0, np.asarray(meta["scaler_scale"], dtype=np.float32))
    emb = _ZeroDepPotion32M(snap)
    _TURN_CACHE[key] = (sess, meta, emb)
    return _TURN_CACHE[key]


def classify_turn(
    text: str,
    *,
    onnx_path: str | Path | None = None,
    meta_path: str | Path | None = None,
) -> dict[str, Any] | None:
    """Run sub-1ms ONNX turn classification. Returns None if model/cache is absent."""
    t0 = time.perf_counter()
    rt = _get_turn_runtime(
        _resolve_model_file(onnx_path, "potion32m_pure_turn.onnx"),
        _resolve_model_file(meta_path, "potion32m_pure_turn.meta.json"),
    )
    if rt is None:
        return None
    sess, meta, emb = rt
    vec = emb.encode_mean_prefix(text)
    struct_v = (extract_turn_features(text) - meta["_mean"]) / meta["_scale"]
    feats = np.concatenate([vec, struct_v], axis=0).astype(np.float32)[None, :]
    in_name = sess.get_inputs()[0].name
    logits = sess.run(None, {in_name: feats})[0][0]
    logits = logits - float(np.max(logits))
    exp = np.exp(logits)
    probs_arr = exp / float(np.sum(exp))
    classes: list[str] = meta["classes"]
    probs = {c: float(probs_arr[i]) for i, c in enumerate(classes)}
    order = np.argsort(probs_arr)[::-1]
    top1 = int(order[0])
    top2 = int(order[1]) if len(order) > 1 else top1
    return {
        "label": classes[top1],
        "probs": probs,
        "confidence": float(probs_arr[top1]),
        "margin": float(probs_arr[top1] - probs_arr[top2]),
        "latency_ms": (time.perf_counter() - t0) * 1000.0,
        "model_ref": "onnx:potion32m_pure_turn",
    }


def _get_slop_weights(weights_path: Path) -> dict[str, Any] | None:
    key = str(weights_path)
    if key in _SLOP_CACHE:
        return _SLOP_CACHE[key]
    if not weights_path.is_file():
        _SLOP_CACHE[key] = None
        return None
    data = json.loads(weights_path.read_text(encoding="utf-8"))
    data["_mean"] = np.asarray(data["struct_mean"], dtype=np.float32)
    scale = np.asarray(data["struct_scale"], dtype=np.float32)
    data["_scale"] = np.where(scale == 0.0, 1.0, scale)
    data["_sw"] = np.asarray(data["struct_weights"], dtype=np.float32)
    _SLOP_CACHE[key] = data
    return data


def _tfidf_dot(counts: Counter[str], idf: dict[str, float], weights: dict[str, float], sublinear: bool) -> float:
    if not counts:
        return 0.0
    sq_norm = 0.0
    dot = 0.0
    for tok, c in counts.items():
        iv = idf.get(tok)
        if iv is None:
            continue
        tf = (1.0 + math.log(c)) if sublinear else float(c)
        val = tf * iv
        sq_norm += val * val
        w = weights.get(tok)
        if w is not None:
            dot += val * w
    if sq_norm <= 0.0:
        return 0.0
    return dot / math.sqrt(sq_norm)


def score_slop(
    text: str,
    *,
    weights_path: str | Path | None = None,
    threshold: float | None = None,
) -> tuple[bool, float, float] | None:
    """Sub-1ms pure-NumPy linear slop gate. Returns (is_slop, prob, latency_ms) or None if absent."""
    t0 = time.perf_counter()
    w = _get_slop_weights(_resolve_model_file(weights_path, "slop_lexical_linear.json"))
    if w is None:
        return None
    low = (text or "").lower()

    # Word 1..N n-grams matching sklearn TfidfVectorizer(token_pattern=r"(?u)\b\w\w+\b")
    wtoks = _RE_WORD_TOKEN.findall(low)
    w_min, w_max = w.get("word_ngram_range", [1, 3])
    w_counts: Counter[str] = Counter()
    nw = len(wtoks)
    for n in range(w_min, w_max + 1):
        for i in range(0, nw - n + 1):
            w_counts[" ".join(wtoks[i : i + n])] += 1

    # Char_wb n-grams
    c_min, c_max = w.get("char_ngram_range", [3, 5])
    c_counts: Counter[str] = Counter()
    for word in low.split():
        padded = f" {word} "
        lw = len(padded)
        for n in range(c_min, c_max + 1):
            for i in range(0, lw - n + 1):
                c_counts[padded[i : i + n]] += 1

    z = float(w["intercept"])
    z += _tfidf_dot(w_counts, w["word_idf"], w["word_weights"], bool(w.get("word_sublinear_tf", True)))
    z += _tfidf_dot(c_counts, w["char_idf"], w["char_weights"], bool(w.get("char_sublinear_tf", True)))
    sv = (extract_slop_features(text) - w["_mean"]) / w["_scale"]
    z += float(np.dot(sv, w["_sw"]))
    prob = 1.0 / (1.0 + math.exp(-max(-30.0, min(30.0, z))))
    thr = float(threshold if threshold is not None else w.get("threshold", 0.55))
    return (prob >= thr, prob, (time.perf_counter() - t0) * 1000.0)


async def escalate_turn_splash(
    text: str,
    *,
    url: str = "http://127.0.0.1:8181/v1/chat/completions",
    model: str = "mlx-community/Qwen4-35B-A3B-4bit",
    timeout_s: float = 0.45,
    extra_body: dict[str, Any] | None = None,
) -> str | None:
    """Tier-2 nuance escalation to Splash 1.9.0 Qwen4-35B-A3B (thinking OFF) ONLY on uncertain lines."""
    body: dict[str, Any] = {
        "model": model,
        "max_tokens": 12,
        "temperature": 0.0,
        "messages": [
            {
                "role": "system",
                "content": (
                    "Classify the spoken line into exactly one token: "
                    "answer_now, real_work, or stay_quiet. Reply with only that single token."
                ),
            },
            {"role": "user", "content": text},
        ],
        **(extra_body or {"chat_template_kwargs": {"enable_thinking": False}, "reasoning_effort": "low"}),
    }
    try:
        async with httpx.AsyncClient(timeout=timeout_s) as client:
            resp = await client.post(url, json=body)
            resp.raise_for_status()
            content = resp.json()["choices"][0]["message"]["content"].strip().lower()
        if "stay_quiet" in content:
            return "stay_quiet"
        if "answer" in content:
            return "answer now"
        if "real" in content:
            return "real work"
        return None
    except (httpx.HTTPError, ValueError, KeyError, TypeError, IndexError):
        return None

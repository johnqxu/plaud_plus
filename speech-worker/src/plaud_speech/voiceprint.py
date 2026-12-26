# SPDX-License-Identifier: MPL-2.0
"""Local Voiceprint Registry based on 3D-Speaker ERes2NetV2.

Features:
- Pure non-overlapping segment selector: filters out cross-speaker overlap intervals,
  prefers clean segments >= min_segment_sec, ranks by RMS energy (top 60%), and caps
  at `max_segments` per speaker.
- L2-normalized embedding extraction with pluggable extractor interface (defaults to
  verified local 3D-Speaker ERes2NetV2).
- Persistent storage on external disk (`registry.json` + `embeddings/<id>.npy`) with
  full CRUD: `enroll`, `list_speakers`, `rename_speaker`, `delete_speaker`, `merge_speakers`.
- Cross-recording speaker matching using Hungarian one-to-one optimal assignment
  (`scipy.optimize.linear_sum_assignment`) with dual thresholds:
    - `sim >= auto_threshold` (default 0.72): auto-named (`matched`)
    - `suggest_threshold <= sim < auto_threshold` (default 0.58): suggestion (`suggested`)
    - `< suggest_threshold`: remains anonymous (`unknown`)
"""

from __future__ import annotations

import hashlib
import os
import tempfile
import json
import uuid
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Dict, List, Optional, Protocol, Sequence, Tuple

import numpy as np
import soundfile as sf
from scipy.optimize import linear_sum_assignment

from .models import TranscriptionResult

BEIJING_TZ = timezone(timedelta(hours=8))
DEFAULT_ERES2NETV2_MODEL = "iic/speech_eres2netv2_sv_zh-cn_16k-common"
WEIGHTS_SHA256 = "0eb4057106b2573dd7b132cf0c36273ab29afd192c1610f80baa9c556dbb963c"


def _atomic_write(path: Path, data: bytes) -> None:
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        tmp = Path(f.name)
        try:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
            os.replace(tmp, path)
        finally:
            tmp.unlink(missing_ok=True)


class SpeakerEmbeddingExtractor(Protocol):
    """Protocol for extracting a 1-D float32 L2-normalized speaker embedding from 16 kHz PCM."""

    model_id: str

    def extract_embedding(self, waveform_16k: np.ndarray, sample_rate: int = 16000) -> np.ndarray:
        ...

    def unload(self) -> None:
        ...


def l2_normalize(vec: np.ndarray) -> np.ndarray:
    arr = np.asarray(vec, dtype=np.float32).reshape(-1)
    norm = float(np.linalg.norm(arr))
    if norm <= 1e-12:
        return arr
    return (arr / norm).astype(np.float32)


def cosine_similarity(a: np.ndarray, b: np.ndarray) -> float:
    na = l2_normalize(a)
    nb = l2_normalize(b)
    if na.shape != nb.shape or na.size == 0:
        return 0.0
    return float(np.clip(np.dot(na, nb), -1.0, 1.0))


class ThreeDSpeakerExtractor:
    """Strictly local 192-D speaker verification. Never substitute another embedding space."""

    model_id = DEFAULT_ERES2NETV2_MODEL

    def __init__(self) -> None:
        self._runner = None

    def _ensure_loaded(self) -> None:
        if self._runner is not None:
            return
        cache = os.environ.get("MODELSCOPE_CACHE")
        if not cache:
            raise RuntimeError("未配置外置声纹权重路径。")
        root = Path(cache) / "models"
        filename = "pretrained_eres2netv2.ckpt"
        path = root / self.model_id / filename
        if not path.is_file():
            path = root / self.model_id.replace("/", "--") / "snapshots/master" / filename
        if not path.is_file():
            raise RuntimeError("外置盘缺少 ERes2NetV2 预训练权重，请检查语音模型目录。")
        with path.open("rb") as f:
            if hashlib.file_digest(f, "sha256").hexdigest() != WEIGHTS_SHA256:
                raise RuntimeError("声纹权重校验失败，请检查模型版本或文件完整性。")
            import torch
            from funasr.models.eres2net.model import ERes2NetV2SV

            torch.set_num_threads(min(torch.get_num_threads(), 4))
            f.seek(0)
            weights = torch.load(f, map_location="cpu", weights_only=True)
            runner = ERes2NetV2SV()
            runner.model.load_state_dict(weights, strict=True)
            self._runner = runner.eval()

    def extract_embedding(self, waveform_16k: np.ndarray, sample_rate: int = 16000) -> np.ndarray:
        self._ensure_loaded()
        import torch

        wav = np.asarray(waveform_16k, dtype=np.float32)
        if sample_rate != 16000 or wav.ndim != 1 or wav.size < 3200:
            raise ValueError("需要足够长的 16 kHz 单声道片段。")
        with torch.inference_mode():
            result, _ = self._runner.inference([wav], device="cpu", fs=16000)
        vector = result[0]["spk_embedding"].detach().cpu().numpy().reshape(-1)
        if vector.size != 192 or not np.isfinite(vector).all() or np.linalg.norm(vector) < 1e-8:
            raise RuntimeError("声纹特征无效，未使用该样本。")
        return l2_normalize(vector)

    def unload(self) -> None:
        self._runner = None


@dataclass(frozen=True)
class CleanSegmentWindow:
    start: float
    end: float
    rms_energy: float


@dataclass(frozen=True)
class SpeakerProfile:
    speaker_uuid: str
    name: str
    model_id: str
    sample_count: int
    created_at: str
    updated_at: str
    color_tag: str = "#4F46E5"


@dataclass(frozen=True)
class SpeakerMatchDecision:
    cluster_id: str
    status: str  # matched | suggested | unknown
    similarity: float
    matched_uuid: Optional[str] = None
    matched_name: Optional[str] = None


def subtract_intervals(
    interval: Tuple[float, float],
    exclusions: Sequence[Tuple[float, float]],
) -> List[Tuple[float, float]]:
    """Subtract overlapping intervals from `[start, end]`, returning non-overlapping pieces."""
    pieces = [interval]
    for ex_start, ex_end in exclusions:
        next_pieces: List[Tuple[float, float]] = []
        for s, e in pieces:
            if ex_end <= s or ex_start >= e:
                next_pieces.append((s, e))
            else:
                if ex_start > s:
                    next_pieces.append((s, ex_start))
                if ex_end < e:
                    next_pieces.append((ex_end, e))
        pieces = next_pieces
    return [(round(s, 3), round(e, 3)) for s, e in pieces if e - s > 1e-3]


def select_pure_speaker_windows(
    waveform_16k: np.ndarray,
    sample_rate: int,
    target_segments: Sequence[Tuple[float, float]],
    all_other_segments: Sequence[Tuple[float, float]] = (),
    *,
    min_segment_sec: float = 1.5,
    max_segment_sec: float = 8.0,
    max_windows: int = 5,
    energy_top_fraction: float = 0.6,
) -> List[CleanSegmentWindow]:
    """Select clean non-overlapping high-energy windows for reliable voiceprint extraction."""
    total_dur = len(waveform_16k) / float(sample_rate)
    clean_intervals: List[Tuple[float, float]] = []
    for s, e in target_segments:
        clamped = (max(0.0, s), min(total_dur, e))
        if clamped[1] <= clamped[0]:
            continue
        clean_intervals.extend(subtract_intervals(clamped, all_other_segments))

    if not clean_intervals:
        return []

    scored: List[CleanSegmentWindow] = []
    for s, e in clean_intervals:
        # Cap window to max_segment_sec centered on segment
        if e - s > max_segment_sec:
            mid = 0.5 * (s + e)
            s = max(0.0, mid - 0.5 * max_segment_sec)
            e = min(total_dur, s + max_segment_sec)
        i0 = int(round(s * sample_rate))
        i1 = int(round(e * sample_rate))
        chunk = waveform_16k[i0:i1]
        if chunk.size < int(0.3 * sample_rate):
            continue
        rms = float(np.sqrt(np.mean(np.square(chunk, dtype=np.float64))))
        if not np.isfinite(rms) or rms < 0.0003:  # Below roughly -70 dBFS
            continue
        scored.append(CleanSegmentWindow(start=round(s, 3), end=round(e, 3), rms_energy=rms))

    if not scored:
        return []

    long_enough = [w for w in scored if (w.end - w.start) >= min_segment_sec]
    candidates = long_enough

    # Top-60% RMS energy filter when enough candidates exist
    candidates_by_energy = sorted(candidates, key=lambda w: -w.rms_energy)
    if len(candidates_by_energy) >= 3:
        keep_n = max(2, int(np.ceil(len(candidates_by_energy) * energy_top_fraction)))
        candidates_by_energy = candidates_by_energy[:keep_n]

    return candidates_by_energy[:max_windows]


class VoiceprintRegistry:
    """Persistent local speaker voiceprint store with enrollment and cross-recording matching."""

    def __init__(
        self,
        store_dir: Path | str,
        extractor: Optional[SpeakerEmbeddingExtractor] = None,
        *,
        max_samples_per_speaker: int = 5,
    ) -> None:
        self.store_dir = Path(store_dir).expanduser().resolve()
        self.embeddings_dir = self.store_dir / "embeddings"
        self.registry_path = self.store_dir / "registry.json"
        self.max_samples_per_speaker = max_samples_per_speaker
        self.extractor: SpeakerEmbeddingExtractor = extractor or ThreeDSpeakerExtractor()

        self.store_dir.mkdir(parents=True, exist_ok=True)
        self.embeddings_dir.mkdir(parents=True, exist_ok=True)
        self._records: Dict[str, dict] = self._load_registry()

    def _load_registry(self) -> Dict[str, dict]:
        if not self.registry_path.is_file():
            return {}
        data = json.loads(self.registry_path.read_text(encoding="utf-8"))
        return data.get("speakers", {})

    def _save_registry(self) -> None:
        payload = {
            "schema_version": 1,
            "updated_at": datetime.now(BEIJING_TZ).isoformat(timespec="seconds"),
            "speakers": self._records,
        }
        _atomic_write(self.registry_path, json.dumps(payload, ensure_ascii=False, indent=2).encode())

    def _emb_file(self, speaker_uuid: str) -> Path:
        return self.embeddings_dir / f"{speaker_uuid}.npy"

    def _load_samples(self, speaker_uuid: str) -> np.ndarray:
        path = self._emb_file(speaker_uuid)
        if not path.is_file():
            return np.empty((0, 0), dtype=np.float32)
        arr = np.load(str(path))
        if arr.ndim == 1:
            arr = arr.reshape(1, -1)
        return arr.astype(np.float32)

    def _save_samples(self, speaker_uuid: str, samples: np.ndarray) -> None:
        from io import BytesIO
        buffer = BytesIO()
        np.save(buffer, samples.astype(np.float32), allow_pickle=False)
        _atomic_write(self._emb_file(speaker_uuid), buffer.getvalue())

    def list_speakers(self) -> List[SpeakerProfile]:
        profiles = [
            SpeakerProfile(
                speaker_uuid=uid,
                name=rec["name"],
                model_id=rec["model_id"],
                sample_count=int(rec.get("sample_count", 0)),
                created_at=rec["created_at"],
                updated_at=rec["updated_at"],
                color_tag=rec.get("color_tag", "#4F46E5"),
            )
            for uid, rec in self._records.items()
        ]
        return sorted(profiles, key=lambda p: p.name)

    def get_by_name(self, name: str) -> Optional[SpeakerProfile]:
        for prof in self.list_speakers():
            if prof.name == name:
                return prof
        return None

    def extract_speaker_embedding(
        self,
        wav_16k_path: Path | str,
        target_segments: Sequence[Tuple[float, float]],
        all_other_segments: Sequence[Tuple[float, float]] = (),
        *,
        min_segment_sec: float = 1.5,
    ) -> np.ndarray:
        """Extract an L2-normalized centroid embedding from clean non-overlapping segments."""
        wav, sr = sf.read(str(wav_16k_path), dtype="float32")
        if wav.ndim > 1:
            wav = wav.mean(axis=1)
        if sr != 16000:
            raise ValueError(f"Expected 16 kHz WAV for voiceprint extraction, got {sr} Hz")

        windows = select_pure_speaker_windows(
            wav,
            sr,
            target_segments=target_segments,
            all_other_segments=all_other_segments,
            min_segment_sec=min_segment_sec,
        )
        if not windows:
            raise ValueError("没有足够长的清晰单人发言，请换一段至少 1.5 秒、非静音且无重叠的录音。")

        vectors: List[np.ndarray] = []
        for win in windows:
            i0 = int(round(win.start * sr))
            i1 = int(round(win.end * sr))
            emb = self.extractor.extract_embedding(wav[i0:i1], sample_rate=sr)
            vectors.append(l2_normalize(emb))

        centroid = l2_normalize(np.mean(np.stack(vectors, axis=0), axis=0))
        return centroid

    def enroll(
        self,
        name: str,
        wav_16k_path: Path | str,
        audio_segments: Sequence[Tuple[float, float]],
        *,
        all_other_segments: Sequence[Tuple[float, float]] = (),
        color_tag: str = "#4F46E5",
        min_segment_sec: float = 1.5,
    ) -> SpeakerProfile:
        """Enroll or update a named speaker profile from clean non-overlapping segments."""
        clean_name = name.strip()
        if not clean_name:
            raise ValueError("Speaker name cannot be empty")

        emb = self.extract_speaker_embedding(
            wav_16k_path,
            target_segments=audio_segments,
            all_other_segments=all_other_segments,
            min_segment_sec=min_segment_sec,
        )
        return self.enroll_embedding(clean_name, emb, color_tag=color_tag)

    def enroll_embedding(
        self,
        name: str,
        embedding: np.ndarray,
        *,
        color_tag: str = "#4F46E5",
    ) -> SpeakerProfile:
        """Enroll or append an L2-normalized embedding directly."""
        clean_name = name.strip()
        if not clean_name:
            raise ValueError("Speaker name cannot be empty")
        vec = l2_normalize(embedding)
        now = datetime.now(BEIJING_TZ).isoformat(timespec="seconds")
        model_id = self.extractor.model_id

        existing = self.get_by_name(clean_name)
        if existing is not None:
            if existing.model_id != model_id:
                raise ValueError(
                    f"Voiceprint model mismatch for {clean_name}: stored={existing.model_id}, active={model_id}"
                )
            samples = self._load_samples(existing.speaker_uuid)
            combined = np.vstack([samples, vec.reshape(1, -1)]) if samples.size else vec.reshape(1, -1)
            if combined.shape[0] > self.max_samples_per_speaker:
                combined = combined[-self.max_samples_per_speaker :]
            self._save_samples(existing.speaker_uuid, combined)
            rec = self._records[existing.speaker_uuid]
            rec["sample_count"] = int(combined.shape[0])
            rec["updated_at"] = now
            self._save_registry()
            return SpeakerProfile(
                speaker_uuid=existing.speaker_uuid,
                name=clean_name,
                model_id=model_id,
                sample_count=int(combined.shape[0]),
                created_at=rec["created_at"],
                updated_at=now,
                color_tag=rec.get("color_tag", color_tag),
            )

        uid = str(uuid.uuid4())
        self._save_samples(uid, vec.reshape(1, -1))
        self._records[uid] = {
            "name": clean_name,
            "model_id": model_id,
            "sample_count": 1,
            "created_at": now,
            "updated_at": now,
            "color_tag": color_tag,
        }
        self._save_registry()
        return SpeakerProfile(
            speaker_uuid=uid,
            name=clean_name,
            model_id=model_id,
            sample_count=1,
            created_at=now,
            updated_at=now,
            color_tag=color_tag,
        )

    def rename_speaker(self, speaker_uuid: str, new_name: str) -> SpeakerProfile:
        clean_name = new_name.strip()
        if not clean_name:
            raise ValueError("New speaker name cannot be empty")
        if speaker_uuid not in self._records:
            raise KeyError(f"Speaker UUID not found: {speaker_uuid}")
        rec = self._records[speaker_uuid]
        rec["name"] = clean_name
        rec["updated_at"] = datetime.now(BEIJING_TZ).isoformat(timespec="seconds")
        self._save_registry()
        return SpeakerProfile(
            speaker_uuid=speaker_uuid,
            name=rec["name"],
            model_id=rec["model_id"],
            sample_count=int(rec["sample_count"]),
            created_at=rec["created_at"],
            updated_at=rec["updated_at"],
            color_tag=rec.get("color_tag", "#4F46E5"),
        )

    def delete_speaker(self, speaker_uuid: str) -> bool:
        if speaker_uuid not in self._records:
            return False
        del self._records[speaker_uuid]
        emb_file = self._emb_file(speaker_uuid)
        if emb_file.exists():
            emb_file.unlink()
        self._save_registry()
        return True

    def match_embeddings(
        self,
        cluster_embeddings: Dict[str, np.ndarray],
        *,
        auto_threshold: float = 0.72,
        suggest_threshold: float = 0.58,
    ) -> Dict[str, SpeakerMatchDecision]:
        """Match unknown speaker clusters to enrolled speakers using one-to-one Hungarian assignment."""
        if not cluster_embeddings:
            return {}

        active_model = self.extractor.model_id
        compatible_uids = [
            uid for uid, rec in self._records.items() if rec.get("model_id") == active_model
        ]
        if not compatible_uids:
            return {
                cid: SpeakerMatchDecision(cluster_id=cid, status="unknown", similarity=0.0)
                for cid in cluster_embeddings
            }

        cluster_ids = list(cluster_embeddings.keys())
        sim_matrix = np.zeros((len(cluster_ids), len(compatible_uids)), dtype=np.float32)

        for r, cid in enumerate(cluster_ids):
            cand = l2_normalize(cluster_embeddings[cid])
            for c, uid in enumerate(compatible_uids):
                samples = self._load_samples(uid)
                if samples.size == 0:
                    continue
                centroid = l2_normalize(np.mean(samples, axis=0))
                centroid_sim = cosine_similarity(cand, centroid)
                sample_sims = sorted([cosine_similarity(cand, s) for s in samples], reverse=True)
                top2_sim = float(np.mean(sample_sims[:2]))
                sim_matrix[r, c] = max(centroid_sim, top2_sim)

        # Hungarian maximization via minimizing (1 - sim)
        row_ind, col_ind = linear_sum_assignment(1.0 - sim_matrix)
        decisions: Dict[str, SpeakerMatchDecision] = {
            cid: SpeakerMatchDecision(cluster_id=cid, status="unknown", similarity=0.0)
            for cid in cluster_ids
        }

        for r, c in zip(row_ind, col_ind):
            cid = cluster_ids[r]
            uid = compatible_uids[c]
            sim = round(float(sim_matrix[r, c]), 4)
            name = self._records[uid]["name"]
            if sim >= auto_threshold:
                decisions[cid] = SpeakerMatchDecision(
                    cluster_id=cid,
                    status="matched",
                    similarity=sim,
                    matched_uuid=uid,
                    matched_name=name,
                )
            elif sim >= suggest_threshold:
                decisions[cid] = SpeakerMatchDecision(
                    cluster_id=cid,
                    status="suggested",
                    similarity=sim,
                    matched_uuid=uid,
                    matched_name=name,
                )
            else:
                decisions[cid] = SpeakerMatchDecision(
                    cluster_id=cid,
                    status="unknown",
                    similarity=sim,
                )

        return decisions

    def identify_result(
        self,
        result: TranscriptionResult,
        wav_16k_path: Path | str,
        *,
        auto_threshold: float = 0.72,
        suggest_threshold: float = 0.58,
        min_segment_sec: float = 1.5,
    ) -> Tuple[TranscriptionResult, Dict[str, SpeakerMatchDecision]]:
        """Extract voiceprints for each speaker cluster in `result` and annotate matched names."""
        updated = result.model_copy(deep=True)
        if not updated.segments or not self._records:
            return updated, {}
        if not any(rec.get("model_id") == self.extractor.model_id for rec in self._records.values()):
            updated.warnings.append("声纹库中没有兼容的样本。请用新姓名登记 ERes2NetV2 声纹，旧库已保留。")
            return updated, {}

        by_speaker: Dict[str, List[Tuple[float, float]]] = {}
        for seg in updated.segments:
            if seg.is_overlap:
                continue
            by_speaker.setdefault(seg.speaker_id, []).append((seg.start, seg.end))

        cluster_embs: Dict[str, np.ndarray] = {}
        overlap = [(s.start, s.end) for s in updated.segments if s.is_overlap]
        for spk_id, segs in by_speaker.items():
            others = overlap + [iv for other_id, ivs in by_speaker.items() if other_id != spk_id for iv in ivs]
            try:
                cluster_embs[spk_id] = self.extract_speaker_embedding(
                    wav_16k_path,
                    target_segments=segs,
                    all_other_segments=others,
                    min_segment_sec=min_segment_sec,
                )
            except ValueError as error:
                updated.warnings.append(f"{spk_id}：{error}")
                continue

        decisions = self.match_embeddings(
            cluster_embs,
            auto_threshold=auto_threshold,
            suggest_threshold=suggest_threshold,
        )

        for seg in updated.segments:
            dec = decisions.get(seg.speaker_id)
            if dec is None:
                continue
            seg.match_status = dec.status
            seg.match_confidence = dec.similarity
            if dec.status in ("matched", "suggested") and dec.matched_name:
                seg.speaker_name = dec.matched_name

        updated.engine.voiceprint_model = self.extractor.model_id
        return updated, decisions

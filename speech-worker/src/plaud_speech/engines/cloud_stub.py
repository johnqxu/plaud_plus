# SPDX-License-Identifier: MPL-2.0
"""Reserved cloud transcription & diarization engine interfaces (Phase 1 stubs).

Defines clean adapter contracts for Aliyun Tingwu / DashScope Bailian (Paraformer-v2 /
Qwen-ASR) and Volcengine Doubao Speech without requiring API keys or issuing any
unauthorized network requests.
"""

from __future__ import annotations

import os
from abc import ABC
from pathlib import Path
from typing import Optional

from pydantic import BaseModel, Field

from ..env_guard import SpeechStoragePaths
from ..models import TranscriptionResult
from .base import EngineAvailability, EngineUnavailableError, TranscriptionEngine


class CloudEngineNotConfiguredError(EngineUnavailableError):
    """Raised when a cloud engine is invoked without explicit credentials/config."""


class CloudTranscriptionEngine(TranscriptionEngine, ABC):
    """Abstract base for optional cloud ASR + speaker diarization providers."""

    mode: str = "cloud"
    price_cny_per_hour: float = 0.0

    def estimate_cost_cny(self, audio_duration_sec: float) -> float:
        hours = max(0.0, audio_duration_sec) / 3600.0
        return round(hours * self.price_cny_per_hour, 4)


class AliyunBailianConfig(BaseModel):
    provider: str = "aliyun_bailian"
    model: str = "paraformer-v2"  # paraformer-v2 | fun-asr | qwen-asr-flash-filetrans
    api_key_env: str = "DASHSCOPE_API_KEY"
    endpoint: str = "https://dashscope.aliyuncs.com/api/v1/services/audio/asr/transcription"
    oss_bucket: Optional[str] = None
    diarization_enabled: bool = True
    speaker_count: Optional[int] = None
    language_hints: list[str] = Field(default_factory=lambda: ["zh", "en"])
    allow_upload: bool = False


class AliyunTingwuBailianEngine(CloudTranscriptionEngine):
    """Stub adapter for Aliyun Tingwu / DashScope Bailian async file transcription."""

    engine_id = "cloud_aliyun_bailian"
    engine_name = "Aliyun Tingwu / Bailian (Paraformer-v2 / Qwen-ASR)"
    price_cny_per_hour = 0.60

    def __init__(
        self,
        config: Optional[AliyunBailianConfig] = None,
        storage_paths: Optional[SpeechStoragePaths] = None,
        *,
        enforce_storage: bool = False,
    ) -> None:
        super().__init__(storage_paths=storage_paths, enforce_storage=enforce_storage)
        self.config = config or AliyunBailianConfig()

    def check_availability(self) -> EngineAvailability:
        has_key = bool(os.environ.get(self.config.api_key_env, "").strip())
        if not self.config.allow_upload:
            return EngineAvailability(
                engine_id=self.engine_id,
                available=False,
                reason="云端上传默认关闭（需显式设置 allow_upload=True 并配置 DASHSCOPE_API_KEY）",
                mode="cloud",
            )
        if not has_key:
            return EngineAvailability(
                engine_id=self.engine_id,
                available=False,
                reason=f"缺少环境变量 {self.config.api_key_env}（Phase 1 预留云端接口，未发起任何网络请求）",
                mode="cloud",
            )
        return EngineAvailability(
            engine_id=self.engine_id,
            available=False,
            reason="Phase 1 仅预留接口与配置契约，云端提交链路将在 0.8 启用",
            mode="cloud",
        )

    def transcribe(
        self,
        wav_16k_path: Path,
        *,
        source_audio_path: Optional[Path] = None,
        language: str = "zh",
        min_speakers: Optional[int] = None,
        max_speakers: Optional[int] = None,
    ) -> TranscriptionResult:
        avail = self.check_availability()
        raise CloudEngineNotConfiguredError(f"{self.engine_name}: {avail.reason}")


class VolcengineDoubaoConfig(BaseModel):
    provider: str = "volcengine_doubao"
    resource_id: str = "volc.bigasr.auc"
    app_key_env: str = "VOLC_ASR_APP_KEY"
    access_key_env: str = "VOLC_ASR_ACCESS_KEY"
    endpoint: str = "https://openspeech.bytedance.com/api/v3/auc/bigmodel/submit"
    enable_speaker_info: bool = True
    enable_itn: bool = True
    allow_upload: bool = False


class VolcengineDoubaoEngine(CloudTranscriptionEngine):
    """Stub adapter for Volcengine Doubao BigModel async file transcription."""

    engine_id = "cloud_volcengine_doubao"
    engine_name = "Volcengine Doubao Speech BigModel"
    price_cny_per_hour = 1.00

    def __init__(
        self,
        config: Optional[VolcengineDoubaoConfig] = None,
        storage_paths: Optional[SpeechStoragePaths] = None,
        *,
        enforce_storage: bool = False,
    ) -> None:
        super().__init__(storage_paths=storage_paths, enforce_storage=enforce_storage)
        self.config = config or VolcengineDoubaoConfig()

    def check_availability(self) -> EngineAvailability:
        has_app = bool(os.environ.get(self.config.app_key_env, "").strip())
        has_ak = bool(os.environ.get(self.config.access_key_env, "").strip())
        if not self.config.allow_upload:
            return EngineAvailability(
                engine_id=self.engine_id,
                available=False,
                reason="云端上传默认关闭（需显式设置 allow_upload=True 并配置火山引擎凭据）",
                mode="cloud",
            )
        if not (has_app and has_ak):
            return EngineAvailability(
                engine_id=self.engine_id,
                available=False,
                reason=f"缺少环境变量 {self.config.app_key_env}/{self.config.access_key_env}（Phase 1 预留接口，未发起任何请求）",
                mode="cloud",
            )
        return EngineAvailability(
            engine_id=self.engine_id,
            available=False,
            reason="Phase 1 仅预留接口与配置契约，云端提交链路将在 0.8 启用",
            mode="cloud",
        )

    def transcribe(
        self,
        wav_16k_path: Path,
        *,
        source_audio_path: Optional[Path] = None,
        language: str = "zh",
        min_speakers: Optional[int] = None,
        max_speakers: Optional[int] = None,
    ) -> TranscriptionResult:
        avail = self.check_availability()
        raise CloudEngineNotConfiguredError(f"{self.engine_name}: {avail.reason}")

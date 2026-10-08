import json
import logging
from functools import lru_cache
from typing import Annotated
from urllib.parse import urlsplit

from pydantic import Field, field_validator, model_validator
from pydantic_settings import BaseSettings, NoDecode, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_prefix="VOICEPROMPT_", env_file=".env")

    environment: str = "production"
    storage_account_name: str = ""
    storage_endpoint_suffix: str = "core.windows.net"
    sessions_table: str = "sessions"
    transcripts_table: str = "transcripts"
    transcript_expiry_table: str = "transcriptexpiry"
    chunks_container: str = "audio"
    transcripts_container: str = "transcripts"
    work_queue: str = "voice-work"
    poison_queue: str = "voice-work-poison"
    entra_tenant_id: str = ""
    entra_audience: str = ""
    entra_required_scope: str = "VoicePrompt.Access"
    allowed_entra_object_ids: Annotated[set[str], NoDecode] = Field(default_factory=set)
    allow_development_auth: bool = False
    max_chunk_bytes: int = 8 * 1024 * 1024
    max_immediate_recording_bytes: int = 64 * 1024 * 1024
    max_segments: int = 120
    transcript_ttl_hours: int = Field(default=48, ge=1)
    foundry_endpoint: str = ""
    speech_endpoint: str = ""
    speech_model: str = "MAI-Transcribe-2"
    speech_api_version: str = "2025-10-15"
    dictation_stream_enabled: bool = True
    dictation_stream_deployment: str = "MAI-Transcribe-2-Streaming"
    # Optional Foundry resource root; defaults to speech_endpoint.
    dictation_stream_endpoint: str = ""
    dictation_stream_max_sessions: int = Field(default=4, ge=1, le=64)
    cleanup_deployment: str = "gpt-5.6-luna"
    summary_deployment: str = "gpt-6-sol"
    cleanup_temperature: float | None = Field(default=None, ge=0, le=2)
    foundry_api_version: str = "2025-04-01-preview"
    web_pubsub_endpoint: str = ""
    web_pubsub_hub: str = "voiceprompt"
    technical_glossary: list[str] = Field(
        default_factory=lambda: [
            "Microsoft", "Azure", "GitHub", "GitHub Copilot", "Swift", "SwiftUI",
            "Xcode", "SDK", "API", "AI", "LLM", "Python", "Terraform",
            "Container Apps", "Managed Identity", "Entra ID", "Microsoft Foundry",
            "iOS", "macOS",
        ]
    )

    @field_validator("allowed_entra_object_ids", mode="before")
    @classmethod
    def split_set(cls, value: object) -> object:
        if not isinstance(value, str):
            return value
        if value.lstrip().startswith("["):
            return json.loads(value)
        return {part.strip() for part in value.split(",") if part.strip()}

    @property
    def use_memory_store(self) -> bool:
        return self.environment in {"test", "development"} and not self.storage_account_name

    @model_validator(mode="after")
    def development_auth_is_never_production(self) -> "Settings":
        if self.environment == "production" and self.allow_development_auth:
            raise ValueError("Development authentication cannot be enabled in production")
        return self


_FOUNDRY_HOST_SUFFIXES = (
    ".cognitiveservices.azure.com",
    ".openai.azure.com",
    ".services.ai.azure.com",
)


def dictation_stream_url(settings: Settings) -> str | None:
    """Return the MAI realtime transcription URL, or None when streaming is unavailable."""
    if not settings.dictation_stream_enabled or not settings.dictation_stream_deployment.strip():
        return None
    root = settings.dictation_stream_endpoint.strip() or settings.speech_endpoint.strip()
    if not root:
        return None
    parsed = urlsplit(root)
    try:
        port = parsed.port
    except ValueError:
        port = -1
    if (
        parsed.scheme != "https"
        or not parsed.hostname
        or parsed.username
        or parsed.password
        or port is not None
        or parsed.query
        or parsed.fragment
        or parsed.path not in ("", "/")
    ):
        logging.getLogger(__name__).warning(
            "Dictation streaming disabled: the Foundry endpoint must be an HTTPS resource root"
        )
        return None
    host = parsed.hostname.lower()
    for suffix in _FOUNDRY_HOST_SUFFIXES:
        if host.endswith(suffix):
            host = host.removesuffix(suffix) + ".services.ai.azure.com"
            break
    return f"wss://{host}/mai/v1/realtime?intent=transcription"


@lru_cache
def get_settings() -> Settings:
    return Settings()

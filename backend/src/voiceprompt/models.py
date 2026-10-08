from datetime import UTC, datetime
from enum import StrEnum
from typing import Literal
from uuid import UUID, uuid4

from pydantic import BaseModel, Field, field_validator


class SessionStatus(StrEnum):
    CREATED = "created"
    RECORDING = "recording"
    UPLOADING = "uploading"
    TRANSCRIBING = "transcribing"
    REFINING = "refining"
    COMPLETED = "completed"
    FAILED = "failed"


class SessionCreate(BaseModel):
    id: UUID
    audio_format: str = Field(pattern=r"^(m4a|aac)$")
    locale: str = Field(default="cs-CZ", max_length=32)


class SessionComplete(BaseModel):
    expected_segment_count: int = Field(ge=1, le=120)


class DictationTranscriptCreate(BaseModel):
    """Text a client already transcribed through the live dictation stream."""

    session_id: UUID
    text: str = Field(min_length=1, max_length=200_000)
    locale: str = Field(default="cs-CZ", max_length=32)
    refine: bool = False
    refinement_instructions: str | None = Field(default=None, max_length=4_000)

    @field_validator("text")
    @classmethod
    def text_is_not_blank(cls, value: str) -> str:
        if not value.strip():
            raise ValueError("Dictation text must not be blank")
        return value

    @field_validator("refinement_instructions")
    @classmethod
    def normalize_instructions(cls, value: str | None) -> str | None:
        return (value or "").strip() or None


class MeetingAnalysisCreate(BaseModel):
    """A newly confirmed transcript span plus a small overlapping context window."""

    context: str = Field(default="", max_length=4_000)
    text: str = Field(min_length=1, max_length=12_000)

    @field_validator("context", "text")
    @classmethod
    def normalize_analysis_text(cls, value: str) -> str:
        return " ".join(value.split())

    @field_validator("text")
    @classmethod
    def analysis_text_is_not_blank(cls, value: str) -> str:
        if not value:
            raise ValueError("Meeting analysis text must not be blank")
        return value


class MeetingInsight(BaseModel):
    kind: Literal["decision", "action_item", "open_question"]
    text: str = Field(min_length=1, max_length=1_000)

    @field_validator("text")
    @classmethod
    def normalize_insight_text(cls, value: str) -> str:
        normalized = " ".join(value.split())
        if not normalized:
            raise ValueError("Meeting insight text must not be blank")
        return normalized


class MeetingAnalysis(BaseModel):
    items: list[MeetingInsight] = Field(default_factory=list, max_length=24)


class SessionView(BaseModel):
    id: UUID
    status: SessionStatus
    accepted_segments: list[int]
    expected_segment_count: int | None = None
    error_code: str | None = None
    created_at: datetime
    updated_at: datetime


class ChunkReceipt(BaseModel):
    sequence: int
    checksum: str
    accepted: bool = True
    duplicate: bool = False


class TranscriptSummary(BaseModel):
    id: UUID
    session_id: UUID
    created_at: datetime
    expires_at: datetime
    kind: Literal["transcript", "meeting_summary"] = "transcript"
    source_transcript_id: UUID | None = None


class Transcript(TranscriptSummary):
    markdown: str
    refined: bool | None = None


class TranscriptList(BaseModel):
    items: list[TranscriptSummary]


class PubSubToken(BaseModel):
    url: str
    expires_at: datetime


class SessionRecord(BaseModel):
    id: UUID
    owner: str
    audio_format: str
    locale: str
    status: SessionStatus = SessionStatus.CREATED
    accepted_segments: list[int] = Field(default_factory=list)
    expected_segment_count: int | None = None
    error_code: str | None = None
    created_at: datetime = Field(default_factory=lambda: datetime.now(UTC))
    updated_at: datetime = Field(default_factory=lambda: datetime.now(UTC))


class TranscriptRecord(Transcript):
    owner: str


class TranscriptionCheckpoint(BaseModel):
    id: UUID = Field(default_factory=uuid4)
    session_id: UUID
    owner: str
    markdown: str
    created_at: datetime
    expires_at: datetime

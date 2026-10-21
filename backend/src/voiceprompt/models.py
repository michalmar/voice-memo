import unicodedata
from datetime import UTC, datetime
from enum import StrEnum
from typing import Annotated, Literal
from uuid import UUID, uuid4

from pydantic import AfterValidator, BaseModel, Field, field_validator, model_validator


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


MeetingItemKind = Literal["decision", "action_item", "open_question"]
MeetingResolution = Literal["answered", "done", "superseded"]


def _required_text(value: str) -> str:
    normalized = " ".join(value.split())
    if not normalized:
        raise ValueError("Meeting text must not be blank")
    return normalized


def _optional_text(value: str | None) -> str | None:
    return " ".join((value or "").split()) or None


MeetingText = Annotated[str, Field(min_length=1, max_length=1_000), AfterValidator(_required_text)]
MeetingNote = Annotated[str | None, Field(max_length=500), AfterValidator(_optional_text)]


def meeting_text_key(value: str) -> str:
    """Case-, accent-, and whitespace-insensitive key used to detect duplicate meeting items."""
    decomposed = unicodedata.normalize("NFKD", value.casefold())
    return " ".join("".join(char for char in decomposed if not unicodedata.combining(char)).split())


class MeetingItem(BaseModel):
    """One entry of the meeting minutes the client keeps across analyses."""

    id: str = Field(pattern=r"^[A-Za-z0-9_-]{1,16}$")
    kind: MeetingItemKind
    status: Literal["open", "answered", "done", "superseded"] = "open"
    text: MeetingText
    note: MeetingNote = None


class MeetingAnalysisCreate(BaseModel):
    """The client-held meeting state: a recent transcript window, new speech, and the current minutes."""

    digest: str = Field(default="", max_length=4_000)
    expired_transcript: str = Field(default="", max_length=32_000)
    transcript: str = Field(default="", max_length=32_000)
    new_transcript: Annotated[str, Field(min_length=1, max_length=16_000), AfterValidator(_required_text)]
    items: list[MeetingItem] = Field(default_factory=list, max_length=150)
    dismissed: list[str] = Field(default_factory=list, max_length=50)

    @field_validator("digest")
    @classmethod
    def strip_digest(cls, value: str) -> str:
        return value.strip()

    @field_validator("expired_transcript", "transcript")
    @classmethod
    def normalize_transcript(cls, value: str) -> str:
        return " ".join(value.split())

    @field_validator("dismissed")
    @classmethod
    def normalize_dismissed(cls, value: list[str]) -> list[str]:
        normalized = [" ".join(text.split())[:1_000] for text in value]
        return [text for text in normalized if text]

    @model_validator(mode="after")
    def item_ids_are_unique(self) -> "MeetingAnalysisCreate":
        if len({item.id for item in self.items}) != len(self.items):
            raise ValueError("Meeting item ids must be unique")
        return self


class MeetingAddOperation(BaseModel):
    op: Literal["add"]
    kind: MeetingItemKind
    text: MeetingText


class MeetingUpdateOperation(BaseModel):
    op: Literal["update"]
    id: str = Field(min_length=1, max_length=16)
    text: MeetingText


class MeetingResolveOperation(BaseModel):
    op: Literal["resolve"]
    id: str = Field(min_length=1, max_length=16)
    status: MeetingResolution
    note: MeetingNote = None


MeetingOperation = Annotated[
    MeetingAddOperation | MeetingUpdateOperation | MeetingResolveOperation,
    Field(discriminator="op"),
]


class MeetingAnalysis(BaseModel):
    """Changes to apply to the client's meeting minutes, plus a refreshed digest when one was requested."""

    operations: list[MeetingOperation] = Field(default_factory=list, max_length=40)
    digest: str | None = Field(default=None, max_length=4_000)


def reconcile_meeting_analysis(request: MeetingAnalysisCreate, analysis: MeetingAnalysis) -> MeetingAnalysis:
    """Drops operations that target unknown items or repeat current or dismissed ones."""
    known_ids = {item.id for item in request.items}
    seen = {meeting_text_key(item.text) for item in request.items}
    seen |= {meeting_text_key(text) for text in request.dismissed}
    operations: list[MeetingOperation] = []
    for operation in analysis.operations:
        if isinstance(operation, MeetingAddOperation):
            key = meeting_text_key(operation.text)
            if key in seen:
                continue
            seen.add(key)
        elif operation.id not in known_ids:
            continue
        operations.append(operation)
    digest = analysis.digest.strip() if analysis.digest and request.expired_transcript else None
    return MeetingAnalysis(operations=operations, digest=digest or None)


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

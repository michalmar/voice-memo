import asyncio
import json
from collections.abc import Awaitable, Callable
from datetime import UTC, datetime
from typing import Protocol
from uuid import UUID

import httpx
from azure.core.credentials_async import AsyncTokenCredential
from pydantic import BaseModel, Field, TypeAdapter, ValidationError

from .audio import to_speech_wav
from .config import Settings
from .models import MeetingAnalysis, MeetingAnalysisCreate, MeetingOperation, SessionStatus
from .repository import Repository
from .service import SessionService
from .stitching import stitch_segments


MEETING_ANALYSIS_PROMPT = """You keep the live minutes of a meeting from a streaming transcript. The transcript is not \
diarized, may contain recognition errors, and may be in any language.

The user message contains these sections:
- EARLIER SUMMARY: a digest of the meeting before the transcript window; may be empty.
- EXPIRED TRANSCRIPT: present only when speech has just left the transcript window.
- TRANSCRIPT WINDOW: recent speech you already analyzed. Use it as context only.
- CURRENT ITEMS: the minutes so far, one JSON object per line with id, kind, status, text, and optional note.
- DISMISSED ITEMS: items the user deleted as unwanted.
- NEW TRANSCRIPT: speech since your last analysis.

Item kinds: decision is an explicit choice or agreement; action_item is concrete follow-up work, naming the \
owner or deadline only when stated; open_question is an unresolved question, doubt, or blocker that needs an answer.

Update the minutes for NEW TRANSCRIPT, read in the light of all earlier sections, by returning operations:
- {"op":"add","kind":"decision|action_item|open_question","text":"..."} for an important item that no \
current item covers.
- {"op":"update","id":"...","text":"..."} when NEW TRANSCRIPT refines or corrects a current item, for example \
with an owner, deadline, or scope. Give the complete new text.
- {"op":"resolve","id":"...","status":"answered|done|superseded","note":"..."} when NEW TRANSCRIPT answers \
a question (answered; the note states the answer), reports an action as completed (done), or reverses or \
replaces an item (superseded; the note says by what).

Rules:
- Prefer updating a current item over adding a similar one. Never add a duplicate or paraphrase of a current \
or dismissed item.
- Use only ids that appear in CURRENT ITEMS.
- Resolve only on explicit evidence; a question that is merely discussed stays open.
- When a decision answers an open question, resolve the question and add the decision.
- Keep texts short and self-contained, in the language of the transcript. Never invent owners, deadlines, \
decisions, or facts.
- Return an empty operations array when nothing important changed.

When EXPIRED TRANSCRIPT is present, also return "digest": EARLIER SUMMARY rewritten to include EXPIRED \
TRANSCRIPT, as compact prose of at most 1,200 characters in the language of the transcript, covering topics, \
context, positions, and conclusions; it need not repeat CURRENT ITEMS. Otherwise omit digest.

Return only strict JSON: {"operations":[...],"digest":"..."}"""

_meeting_operation = TypeAdapter(MeetingOperation)


def meeting_analysis_prompt(request: MeetingAnalysisCreate) -> str:
    """Orders sections from most to least stable so consecutive requests share a cacheable prefix."""
    sections = [("EARLIER SUMMARY", request.digest)]
    if request.expired_transcript:
        sections.append(("EXPIRED TRANSCRIPT", request.expired_transcript))
    sections += [
        ("TRANSCRIPT WINDOW", request.transcript),
        ("CURRENT ITEMS", "\n".join(
            json.dumps(item.model_dump(exclude_none=True), ensure_ascii=False) for item in request.items
        )),
        ("DISMISSED ITEMS", "\n".join(json.dumps(text, ensure_ascii=False) for text in request.dismissed)),
        ("NEW TRANSCRIPT", request.new_transcript),
    ]
    return "\n\n".join(f"{title}:\n{content or '(none)'}" for title, content in sections)


def parse_meeting_analysis(content: str) -> MeetingAnalysis:
    """Parses the model's JSON, skipping individual malformed operations instead of failing the analysis."""
    content = content.strip()
    if content.startswith("```") and content.endswith("```"):
        content = "\n".join(content.splitlines()[1:-1]).strip()
    data = json.loads(content)
    if not isinstance(data, dict):
        raise ValueError("Foundry returned a meeting analysis that is not a JSON object")
    raw_operations = data.get("operations")
    operations = []
    for raw in raw_operations if isinstance(raw_operations, list) else []:
        try:
            operations.append(_meeting_operation.validate_python(raw))
        except ValidationError:
            continue
    digest = data.get("digest")
    digest = digest.strip()[:4_000] if isinstance(digest, str) else ""
    return MeetingAnalysis(operations=operations[:40], digest=digest or None)


class SpeechClient(Protocol):
    async def transcribe(self, audio: bytes, locale: str, context: str | None) -> str: ...


class RefinementClient(Protocol):
    async def refine(self, transcript: str, custom_instructions: str | None = None) -> str: ...


class SummaryClient(Protocol):
    async def summarize(self, transcript: str) -> str: ...


class MeetingAnalysisClient(Protocol):
    async def analyze_meeting(self, request: MeetingAnalysisCreate) -> MeetingAnalysis: ...


class CombinedPhrase(BaseModel):
    text: str


class SpeechTranscription(BaseModel):
    combined_phrases: list[CombinedPhrase] = Field(alias="combinedPhrases")


class ChatMessage(BaseModel):
    content: str


class ChatChoice(BaseModel):
    message: ChatMessage


class ChatCompletion(BaseModel):
    choices: list[ChatChoice] = Field(min_length=1)


class FoundryClient:
    def __init__(self, settings: Settings, credential: AsyncTokenCredential) -> None:
        self.settings = settings
        self.credential = credential

    async def _headers(self) -> dict[str, str]:
        token = await self.credential.get_token("https://cognitiveservices.azure.com/.default")
        return {"Authorization": "Bearer " + token.token}

    async def transcribe(self, audio: bytes, locale: str, context: str | None) -> str:
        # Keep the session API compatible, but let Speech identify the audio language.
        # Speech supports phrase hints, not the previous OpenAI free-form context prompt.
        del locale, context
        if not self.settings.speech_endpoint:
            raise ValueError("VOICEPROMPT_SPEECH_ENDPOINT must be the Foundry resource's custom Speech endpoint")
        wav = await to_speech_wav(audio)
        definition = {
            "enhancedMode": {
                "enabled": True,
                "model": self.settings.speech_model,
                "modelOptions": {"transcribeStyle": "verbatim"},
            },
            "phraseList": {"phrases": self.settings.technical_glossary},
        }
        url = f"{self.settings.speech_endpoint.rstrip('/')}/speechtotext/transcriptions:transcribe"
        async with httpx.AsyncClient(timeout=120) as client:
            response = await client.post(
                url,
                params={"api-version": self.settings.speech_api_version},
                headers=await self._headers(),
                files={
                    "audio": ("segment.wav", wav, "audio/wav"),
                    "definition": (None, json.dumps(definition), "application/json"),
                },
            )
            response.raise_for_status()
            result = SpeechTranscription.model_validate(response.json())
            return " ".join(phrase.text.strip() for phrase in result.combined_phrases if phrase.text.strip())

    async def refine(self, transcript: str, custom_instructions: str | None = None) -> str:
        system = (
            "Polish the transcript into copy-ready Markdown in its original language. Preserve every intent, "
            "requirement, decision, caveat, uncertainty, explicit negation, value, identifier, code fragment, "
            "URL, command, product name, and technical detail. Correct obvious transcription errors from context. "
            "Remove filler words, stuttering, accidental repetition, and abandoned formulations; prefer a later "
            "explicit correction. Never invent facts, resolve genuine ambiguity, or summarize. Return only Markdown. "
            f"Technical glossary: {', '.join(self.settings.technical_glossary)}."
        )
        if custom_instructions:
            system += (
                "\n\nAdditional user instructions for this transcript follow. Apply them only when they do not "
                "conflict with the preservation and accuracy requirements above:\n"
                + custom_instructions
            )
        url = (
            f"{self.settings.foundry_endpoint.rstrip('/')}/openai/deployments/"
            f"{self.settings.cleanup_deployment}/chat/completions"
        )
        payload: dict[str, object] = {
            "messages": [{"role": "system", "content": system}, {"role": "user", "content": transcript}],
        }
        if self.settings.cleanup_temperature is not None:
            payload["temperature"] = self.settings.cleanup_temperature
        async with httpx.AsyncClient(timeout=180) as client:
            response = await client.post(
                url,
                params={"api-version": self.settings.foundry_api_version},
                headers={**await self._headers(), "Content-Type": "application/json"},
                json=payload,
            )
            response.raise_for_status()
            return response.json()["choices"][0]["message"]["content"].strip()

    async def summarize(self, transcript: str) -> str:
        system = (
            "summarize meeting transcript (not diarized, multiple participans) - just into a short "
            "bullet points what was the topics/logical parts and if there were some questions that "
            "left unanswered and tasks as output.\n\n"
            "Return only concise Markdown with bullet points grouped under Topics, Unanswered questions, "
            "and Tasks. Omit empty groups. Do not invent questions, tasks, or speakers."
        )
        url = (
            f"{self.settings.foundry_endpoint.rstrip('/')}/openai/deployments/"
            f"{self.settings.summary_deployment}/chat/completions"
        )
        async with httpx.AsyncClient(timeout=180) as client:
            response = await client.post(
                url,
                params={"api-version": self.settings.foundry_api_version},
                headers={**await self._headers(), "Content-Type": "application/json"},
                json={"messages": [
                    {"role": "system", "content": system},
                    {"role": "user", "content": transcript},
                ]},
            )
            response.raise_for_status()
            summary = ChatCompletion.model_validate(response.json()).choices[0].message.content.strip()
            if not summary:
                raise ValueError("Foundry returned an empty meeting summary")
            return summary

    async def analyze_meeting(self, request: MeetingAnalysisCreate) -> MeetingAnalysis:
        url = (
            f"{self.settings.foundry_endpoint.rstrip('/')}/openai/deployments/"
            f"{self.settings.cleanup_deployment}/chat/completions"
        )
        async with httpx.AsyncClient(timeout=60) as client:
            response = await client.post(
                url,
                params={"api-version": self.settings.foundry_api_version},
                headers={**await self._headers(), "Content-Type": "application/json"},
                json={"messages": [
                    {"role": "system", "content": MEETING_ANALYSIS_PROMPT},
                    {"role": "user", "content": meeting_analysis_prompt(request)},
                ]},
            )
            response.raise_for_status()
            content = ChatCompletion.model_validate(response.json()).choices[0].message.content
            return parse_meeting_analysis(content)


class Processor:
    def __init__(
        self,
        repository: Repository,
        settings: Settings,
        speech: SpeechClient,
        refinement: RefinementClient,
        notify: Callable[[str, UUID], Awaitable[None]] | None = None,
    ) -> None:
        self.repository = repository
        self.settings = settings
        self.speech = speech
        self.refinement = refinement
        self.notify = notify

    async def process(self, message: dict[str, object]) -> None:
        owner = str(message["owner"])
        session_id = UUID(str(message["session_id"]))
        session = await self.repository.get_session(owner, session_id)
        if not session or session.status == SessionStatus.COMPLETED:
            return
        if message["kind"] == "transcribe":
            sequence = int(message["sequence"])
            existing = await self.repository.get_segment_texts(owner, session_id, sequence + 1)
            if existing[sequence] is not None:
                await self.repository.delete_chunk(owner, session_id, sequence)
                return
            audio = await self.repository.get_chunk(owner, session_id, sequence)
            if audio is None:
                return
            context = existing[sequence - 1] if sequence > 0 else None
            text = await self.speech.transcribe(audio, session.locale, context)
            await self.repository.save_segment_text(owner, session_id, sequence, text)
            await self.repository.delete_chunk(owner, session_id, sequence)
            return
        if message["kind"] == "finalize":
            if session.expected_segment_count is None:
                return
            segments = await self.repository.get_segment_texts(owner, session_id, session.expected_segment_count)
            if any(segment is None for segment in segments):
                wait_count = int(message.get("wait_count", 0))
                if wait_count >= 20:
                    session.status = SessionStatus.FAILED
                    session.error_code = "segment_transcription_missing"
                    await self.repository.save_session(session)
                    return
                await asyncio.sleep(1)
                await self.repository.enqueue({**message, "wait_count": wait_count + 1})
                return
            session.status = SessionStatus.REFINING
            await self.repository.save_session(session)
            markdown = await self.refinement.refine(stitch_segments([part or "" for part in segments]))
            transcript = await SessionService(self.repository, self.settings).create_transcript(
                session,
                markdown,
                refined=True,
            )
            await self.repository.delete_segment_texts(owner, session_id)
            session.status = SessionStatus.COMPLETED
            await self.repository.save_session(session)
            if self.notify:
                await self.notify(owner, transcript.id)

    async def process_safely(self, message: dict[str, object]) -> None:
        try:
            await self.process(message)
        except Exception:
            owner = str(message.get("owner", ""))
            session_id = UUID(str(message["session_id"]))
            session = await self.repository.get_session(owner, session_id)
            if session:
                session.status = SessionStatus.FAILED
                session.error_code = "processing_failed"
                await self.repository.save_session(session)
            raise

import hashlib
import json
from email.parser import BytesParser
from email.policy import default
from unittest.mock import AsyncMock
from uuid import uuid4

import httpx
import pytest
from azure.core.credentials import AccessToken
from azure.core.credentials_async import AsyncTokenCredential
from pydantic import ValidationError

from voiceprompt.config import Settings
from voiceprompt.models import MeetingAnalysisCreate, SessionComplete, SessionCreate, SessionStatus
from voiceprompt.processing import (
    MEETING_ANALYSIS_PROMPT,
    FoundryClient,
    Processor,
    meeting_analysis_prompt,
    parse_meeting_analysis,
)
from voiceprompt.repository import MemoryRepository
from voiceprompt.service import SessionService
from voiceprompt.stitching import stitch_segments


class FakeModels:
    async def transcribe(self, audio: bytes, locale: str, context: str | None) -> str:
        del locale, context
        return audio.decode()

    async def refine(self, transcript: str, custom_instructions: str | None = None) -> str:
        assert custom_instructions is None
        return f"# Prompt\n\n{transcript}"


@pytest.mark.asyncio
@pytest.mark.parametrize("locale", ["cs-CZ", "en-US", "de-DE"])
async def test_mai_transcribe_uses_speech_rest_with_entra_and_wav(monkeypatch, locale):
    settings = Settings(
        environment="test",
        speech_endpoint="https://example.cognitiveservices.azure.com/",
        technical_glossary=["Azure", "GitHub Copilot"],
    )
    credential = AsyncMock(spec=AsyncTokenCredential)
    credential.get_token.return_value = AccessToken("test-token", 9999999999)
    convert = AsyncMock(return_value=b"RIFF-WAV-audio")
    monkeypatch.setattr("voiceprompt.processing.to_speech_wav", convert)

    def respond(request: httpx.Request) -> httpx.Response:
        assert str(request.url) == (
            "https://example.cognitiveservices.azure.com/speechtotext/transcriptions:transcribe"
            "?api-version=2025-10-15"
        )
        assert request.headers["Authorization"] == "Bearer test-token"
        assert "Ocp-Apim-Subscription-Key" not in request.headers
        message = BytesParser(policy=default).parsebytes(
            f"Content-Type: {request.headers['Content-Type']}\r\n\r\n".encode() + request.content
        )
        parts = {part.get_param("name", header="Content-Disposition"): part for part in message.iter_parts()}
        assert set(parts) == {"audio", "definition"}
        assert parts["audio"].get_filename() == "segment.wav"
        assert parts["audio"].get_content_type() == "audio/wav"
        assert parts["audio"].get_payload(decode=True) == b"RIFF-WAV-audio"
        definition = json.loads(parts["definition"].get_payload(decode=True))
        assert "locales" not in definition
        assert definition == {
            "enhancedMode": {
                "enabled": True, "model": "MAI-Transcribe-2",
                "modelOptions": {"transcribeStyle": "verbatim"},
            },
            "phraseList": {"phrases": ["Azure", "GitHub Copilot"]},
        }
        return httpx.Response(200, json={
            "combinedPhrases": [{"text": " Pouzij Azure. "}, {"text": "Potom GitHub Copilot.\n"}],
            "phrases": [{"text": "Do not duplicate individual phrases."}],
        })

    http_client = httpx.AsyncClient(transport=httpx.MockTransport(respond))
    monkeypatch.setattr("voiceprompt.processing.httpx.AsyncClient", lambda **kwargs: http_client)
    result = await FoundryClient(settings, credential).transcribe(b"m4a-input", locale, "previous segment")
    assert result == "Pouzij Azure. Potom GitHub Copilot."
    convert.assert_awaited_once_with(b"m4a-input")
    credential.get_token.assert_awaited_once_with("https://cognitiveservices.azure.com/.default")


@pytest.mark.asyncio
@pytest.mark.parametrize("payload", [{}, {"text": "old OpenAI response"}, {"combinedPhrases": [{}]}])
async def test_mai_transcribe_rejects_malformed_success_response(monkeypatch, payload):
    settings = Settings(environment="test", speech_endpoint="https://example.cognitiveservices.azure.com")
    credential = AsyncMock(spec=AsyncTokenCredential)
    credential.get_token.return_value = AccessToken("test-token", 9999999999)
    monkeypatch.setattr("voiceprompt.processing.to_speech_wav", AsyncMock(return_value=b"wav"))
    http_client = httpx.AsyncClient(transport=httpx.MockTransport(lambda _: httpx.Response(200, json=payload)))
    monkeypatch.setattr("voiceprompt.processing.httpx.AsyncClient", lambda **kwargs: http_client)
    with pytest.raises(ValidationError):
        await FoundryClient(settings, credential).transcribe(b"audio", "cs-CZ", None)


@pytest.mark.asyncio
@pytest.mark.parametrize("status", [401, 403, 429, 500])
async def test_mai_transcribe_propagates_http_failures(monkeypatch, status):
    settings = Settings(environment="test", speech_endpoint="https://example.cognitiveservices.azure.com")
    credential = AsyncMock(spec=AsyncTokenCredential)
    credential.get_token.return_value = AccessToken("test-token", 9999999999)
    monkeypatch.setattr("voiceprompt.processing.to_speech_wav", AsyncMock(return_value=b"wav"))
    http_client = httpx.AsyncClient(transport=httpx.MockTransport(lambda _: httpx.Response(status)))
    monkeypatch.setattr("voiceprompt.processing.httpx.AsyncClient", lambda **kwargs: http_client)
    with pytest.raises(httpx.HTTPStatusError) as error:
        await FoundryClient(settings, credential).transcribe(b"audio", "cs-CZ", None)
    assert error.value.response.status_code == status


@pytest.mark.asyncio
async def test_mai_transcribe_accepts_empty_speech_result(monkeypatch):
    settings = Settings(environment="test", speech_endpoint="https://example.cognitiveservices.azure.com")
    credential = AsyncMock(spec=AsyncTokenCredential)
    credential.get_token.return_value = AccessToken("test-token", 9999999999)
    monkeypatch.setattr("voiceprompt.processing.to_speech_wav", AsyncMock(return_value=b"wav"))
    http_client = httpx.AsyncClient(transport=httpx.MockTransport(
        lambda _: httpx.Response(200, json={"combinedPhrases": []})
    ))
    monkeypatch.setattr("voiceprompt.processing.httpx.AsyncClient", lambda **kwargs: http_client)
    assert await FoundryClient(settings, credential).transcribe(b"audio", "cs-CZ", None) == ""


@pytest.mark.asyncio
async def test_mai_transcribe_requires_explicit_speech_endpoint():
    credential = AsyncMock(spec=AsyncTokenCredential)
    with pytest.raises(ValueError, match="VOICEPROMPT_SPEECH_ENDPOINT"):
        await FoundryClient(Settings(environment="test"), credential).transcribe(b"audio", "cs-CZ", None)
    credential.get_token.assert_not_awaited()


@pytest.mark.asyncio
@pytest.mark.parametrize("temperature", [None, 0, 0.5, 2])
async def test_foundry_cleanup_temperature_is_opt_in(monkeypatch, temperature):
    settings = Settings(
        environment="test",
        foundry_endpoint="https://example.openai.azure.com/",
        cleanup_temperature=temperature,
    )
    credential = AsyncMock(spec=AsyncTokenCredential)
    credential.get_token.return_value = AccessToken("test-token", 9999999999)

    def respond(request: httpx.Request) -> httpx.Response:
        assert request.url.path == "/openai/deployments/gpt-5.6-luna/chat/completions"
        assert request.url.params["api-version"] == settings.foundry_api_version
        assert request.headers["Authorization"] == "Bearer test-token"
        payload = json.loads(request.content)
        assert payload["messages"][0]["role"] == "system"
        assert "Use bullet points." in payload["messages"][0]["content"]
        assert payload["messages"][1] == {"role": "user", "content": "Keep this detail."}
        if temperature is None:
            assert "temperature" not in payload
        else:
            assert payload["temperature"] == temperature
        return httpx.Response(200, json={"choices": [{"message": {"content": "  Keep this detail.\n"}}]})

    http_client = httpx.AsyncClient(transport=httpx.MockTransport(respond))
    monkeypatch.setattr("voiceprompt.processing.httpx.AsyncClient", lambda **kwargs: http_client)
    assert await FoundryClient(settings, credential).refine(
        "Keep this detail.",
        "Use bullet points.",
    ) == "Keep this detail."
    credential.get_token.assert_awaited_once_with("https://cognitiveservices.azure.com/.default")


def test_cleanup_temperature_defaults_to_model_default():
    assert Settings(environment="test").cleanup_temperature is None


@pytest.mark.asyncio
async def test_foundry_meeting_summary_uses_sol_and_requested_prompt(monkeypatch):
    settings = Settings(
        environment="test", foundry_endpoint="https://example.openai.azure.com/",
    )
    credential = AsyncMock(spec=AsyncTokenCredential)
    credential.get_token.return_value = AccessToken("test-token", 9999999999)

    def respond(request: httpx.Request) -> httpx.Response:
        assert request.url.path == "/openai/deployments/gpt-6-sol/chat/completions"
        assert request.url.params["api-version"] == settings.foundry_api_version
        assert request.headers["Authorization"].startswith("Bearer ")
        payload = json.loads(request.content)
        assert "temperature" not in payload
        assert payload["messages"][0]["role"] == "system"
        assert "summarize meeting transcript (not diarized, multiple participans)" in payload["messages"][0]["content"]
        assert all(section in payload["messages"][0]["content"] for section in
                   ("Topics", "Unanswered questions", "Tasks"))
        assert payload["messages"][1] == {"role": "user", "content": "A meeting transcript"}
        return httpx.Response(200, json={"choices": [
            {"message": {"content": "  ## Topics\n- A topic\n"}}
        ]})

    http_client = httpx.AsyncClient(transport=httpx.MockTransport(respond))
    monkeypatch.setattr("voiceprompt.processing.httpx.AsyncClient", lambda **kwargs: http_client)
    assert await FoundryClient(settings, credential).summarize("A meeting transcript") == "## Topics\n- A topic"
    credential.get_token.assert_awaited_once_with("https://cognitiveservices.azure.com/.default")


@pytest.mark.asyncio
async def test_foundry_meeting_analysis_sends_window_and_minutes_to_luna(monkeypatch):
    settings = Settings(
        environment="test", foundry_endpoint="https://example.openai.azure.com/",
    )
    credential = AsyncMock(spec=AsyncTokenCredential)
    credential.get_token.return_value = AccessToken("test-token", 9999999999)

    def respond(request: httpx.Request) -> httpx.Response:
        assert request.url.path == "/openai/deployments/gpt-5.6-luna/chat/completions"
        payload = json.loads(request.content)
        assert "temperature" not in payload
        assert payload["messages"][0] == {"role": "system", "content": MEETING_ANALYSIS_PROMPT}
        assert payload["messages"][1]["content"] == (
            "EARLIER SUMMARY:\nScope was agreed.\n\n"
            "EXPIRED TRANSCRIPT:\nWe opened with scope.\n\n"
            "TRANSCRIPT WINDOW:\nWho owns monitoring?\n\n"
            "CURRENT ITEMS:\n"
            '{"id": "Q1", "kind": "open_question", "status": "open", "text": "Who owns monitoring?"}\n\n'
            'DISMISSED ITEMS:\n"Order pizza."\n\n'
            "NEW TRANSCRIPT:\nPetr owns monitoring. We ship Friday."
        )
        content = "```json\n" + json.dumps({
            "operations": [
                {"op": "resolve", "id": "Q1", "status": "answered", "note": "Petr"},
                {"op": "add", "kind": "decision", "text": "Ship Friday."},
                {"op": "add", "kind": "summary", "text": "Unsupported kind."},
                {"op": "delete", "id": "Q1"},
                "not an operation",
            ],
            "digest": " The team agreed the scope. ",
        }) + "\n```"
        return httpx.Response(200, json={"choices": [{"message": {"content": content}}]})

    http_client = httpx.AsyncClient(transport=httpx.MockTransport(respond))
    monkeypatch.setattr("voiceprompt.processing.httpx.AsyncClient", lambda **kwargs: http_client)

    result = await FoundryClient(settings, credential).analyze_meeting(MeetingAnalysisCreate(
        digest="Scope was agreed.",
        expired_transcript="We opened with scope.",
        transcript="Who owns monitoring?",
        new_transcript="Petr owns monitoring. We ship Friday.",
        items=[{"id": "Q1", "kind": "open_question", "text": "Who owns monitoring?"}],
        dismissed=["Order pizza."],
    ))

    assert [operation.op for operation in result.operations] == ["resolve", "add"]
    assert result.digest == "The team agreed the scope."


def test_meeting_analysis_prompt_marks_empty_sections_and_omits_absent_expiry():
    prompt = meeting_analysis_prompt(MeetingAnalysisCreate(new_transcript="Hello"))
    assert prompt == (
        "EARLIER SUMMARY:\n(none)\n\nTRANSCRIPT WINDOW:\n(none)\n\nCURRENT ITEMS:\n(none)\n\n"
        "DISMISSED ITEMS:\n(none)\n\nNEW TRANSCRIPT:\nHello"
    )


@pytest.mark.parametrize("content", ["not json", "[]", '"text"'])
def test_meeting_analysis_parser_rejects_non_object_output(content):
    with pytest.raises(ValueError):
        parse_meeting_analysis(content)


def test_meeting_analysis_parser_tolerates_missing_operations():
    assert parse_meeting_analysis('{"digest": 3}').model_dump() == {"operations": [], "digest": None}


@pytest.mark.asyncio
@pytest.mark.parametrize("payload", [{}, {"choices": []}, {"choices": [{"message": {"content": ""}}]}])
async def test_foundry_meeting_summary_rejects_invalid_result(monkeypatch, payload):
    credential = AsyncMock(spec=AsyncTokenCredential)
    credential.get_token.return_value = AccessToken("test-token", 9999999999)
    http_client = httpx.AsyncClient(transport=httpx.MockTransport(
        lambda _: httpx.Response(200, json=payload)
    ))
    monkeypatch.setattr("voiceprompt.processing.httpx.AsyncClient", lambda **kwargs: http_client)
    with pytest.raises((ValidationError, ValueError)):
        await FoundryClient(Settings(environment="test"), credential).summarize("Meeting")


@pytest.mark.parametrize("temperature", [-0.1, 2.1, float("nan"), float("inf")])
def test_cleanup_temperature_rejects_invalid_values(temperature):
    with pytest.raises(ValidationError):
        Settings(environment="test", cleanup_temperature=temperature)


def test_stitching_removes_boundary_overlap():
    assert stitch_segments(["Použij Azure Container Apps", "Azure Container Apps s Managed Identity"]) == (
        "Použij Azure Container Apps s Managed Identity"
    )


@pytest.mark.asyncio
async def test_local_end_to_end_deletes_intermediate_data():
    settings = Settings(environment="test", allow_development_auth=True)
    repository = MemoryRepository()
    service = SessionService(repository, settings)
    session_id = uuid4()
    await service.create("owner", SessionCreate(id=session_id, audio_format="m4a"))
    chunks = [b"Vytvor API pomoci", b"API pomoci FastAPI"]
    for sequence, audio in enumerate(chunks):
        await service.upload(
            "owner", session_id, sequence, audio, hashlib.sha256(audio).hexdigest(),
            sequence * 30_000, 30_000, "audio/mp4",
        )
    await service.complete("owner", session_id, SessionComplete(expected_segment_count=2))

    processor = Processor(repository, settings, FakeModels(), FakeModels())
    while not repository.queue.empty():
        await processor.process(await repository.queue.get())

    session = await service.get("owner", session_id)
    assert session.status == SessionStatus.COMPLETED
    transcripts = await repository.list_transcripts("owner", session.created_at)
    transcript = await repository.get_transcript("owner", transcripts[0].id)
    assert transcript.markdown == "# Prompt\n\nVytvor API pomoci FastAPI"
    assert transcript.refined is True
    assert repository.chunks == {}
    assert repository.segment_texts == {}


@pytest.mark.asyncio
async def test_finalization_fails_after_bounded_waits():
    settings = Settings(environment="test", allow_development_auth=True)
    repository = MemoryRepository()
    service = SessionService(repository, settings)
    session_id = uuid4()
    await service.create("owner", SessionCreate(id=session_id, audio_format="m4a"))
    session = await service.get("owner", session_id)
    session.expected_segment_count = 1
    session.status = SessionStatus.TRANSCRIBING
    await repository.save_session(session)

    processor = Processor(repository, settings, FakeModels(), FakeModels())
    await processor.process({
        "kind": "finalize", "owner": "owner", "session_id": str(session_id), "wait_count": 20
    })
    failed = await service.get("owner", session_id)
    assert failed.status == SessionStatus.FAILED
    assert failed.error_code == "segment_transcription_missing"
    assert repository.queue.empty()

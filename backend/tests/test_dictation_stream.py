import asyncio
import base64
import json
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from http import HTTPStatus
from uuid import uuid4

import pytest
from azure.core.credentials import AccessToken
from fastapi.testclient import TestClient
from websockets.asyncio.server import serve
from websockets.datastructures import Headers
from websockets.exceptions import InvalidStatus
from websockets.http11 import Response

from voiceprompt import streaming
from voiceprompt.app import create_app
from voiceprompt.config import Settings
from voiceprompt.repository import MemoryRepository
from voiceprompt.streaming import MaiStreamingProvider, UpstreamError, UpstreamStream

PREFIX = "conversation.item.input_audio_transcription."
AUTH = {"Authorization": "Bearer " + "dev:test-owner"}
SPEECH = b"\x01\x00" * 1600  # 100 ms of non-silent PCM16


class FakeStream:
    def __init__(self, *, fail_on_append: bool = False, reverse_pairs: bool = False) -> None:
        self.events: asyncio.Queue[str] = asyncio.Queue()
        self.audio: list[bytes] = []
        self.commits = 0
        self.fail_on_append = fail_on_append
        self.reverse_pairs = reverse_pairs
        self.held: list[str] = []

    async def emit(self, event: dict) -> None:
        await self.events.put(json.dumps(event))

    async def send(self, message: str) -> None:
        data = json.loads(message)
        if data["type"] == "input_audio_buffer.append":
            audio = base64.b64decode(data["audio"])
            self.audio.append(audio)
            if self.fail_on_append:
                await self.emit({"type": "error", "error": {"code": "rate_limited", "message": "private"}})
            elif any(audio):
                identity = f"item-{self.commits}"
                await self.emit({"type": PREFIX + "intermediate", "item_id": identity, "intermediate": "old"})
                await self.emit({"type": PREFIX + "intermediate", "item_id": identity, "intermediate": "new"})
        elif data["type"] == "input_audio_buffer.commit":
            identity = f"item-{self.commits}"
            self.commits += 1
            await self.emit({"type": "input_audio_buffer.committed", "item_id": identity})
            completed = json.dumps({"type": PREFIX + "completed", "item_id": identity, "transcript": identity})
            if not self.reverse_pairs:
                await self.events.put(completed)
                return
            self.held.append(completed)
            if len(self.held) == 2:
                for event in reversed(self.held):
                    await self.events.put(event)
                self.held.clear()

    async def recv(self) -> str:
        return await self.events.get()


class FakeProvider:
    def __init__(self, **options) -> None:
        self.options = options
        self.languages: list[str] = []
        self.streams: list[FakeStream] = []

    @asynccontextmanager
    async def session(self, language: str) -> AsyncIterator[UpstreamStream]:
        self.languages.append(language)
        stream = FakeStream(**self.options)
        self.streams.append(stream)
        yield stream


class FakeRefinement:
    def __init__(self, expected: str, instructions: str | None = None) -> None:
        self.expected = expected
        self.instructions = instructions
        self.calls = 0

    async def refine(self, transcript: str, custom_instructions: str | None = None) -> str:
        self.calls += 1
        assert transcript == self.expected
        assert custom_instructions == self.instructions
        return "# Refined dictation"


class FailingRefinement:
    async def refine(self, transcript: str, custom_instructions: str | None = None) -> str:
        raise RuntimeError("Synthetic failure")


class UnusedSpeech:
    async def transcribe(self, audio: bytes, locale: str, context: str | None) -> str:
        raise AssertionError("Dictation text must not be transcribed again")


def stream_client(provider: FakeProvider | None, **settings) -> TestClient:
    return TestClient(
        create_app(
            MemoryRepository(),
            Settings(environment="test", allow_development_auth=True, **settings),
            UnusedSpeech(),
            FakeRefinement("unused"),
            streaming_provider=provider,
        )
    )


def test_relay_tracks_absolute_cursor_and_forwards_hypotheses():
    provider = FakeProvider()
    with stream_client(provider).websocket_connect(
        "/v1/dictation/stream?language=cs&start_byte=32000", headers=AUTH
    ) as ws:
        assert ws.receive_json() == {"type": "ready", "start_byte": 32000, "protocol": 1}
        ws.send_bytes(SPEECH * 2)
        assert ws.receive_json() == {"type": "intermediate", "item_id": "item-0", "text": "old"}
        assert ws.receive_json() == {"type": "intermediate", "item_id": "item-0", "text": "new"}
        ws.send_json({"type": "finish"})
        assert ws.receive_json() == {
            "type": "confirmed",
            "item_id": "item-0",
            "byte_end": 32000 + len(SPEECH) * 2,
            "text": "item-0",
        }
        assert ws.receive_json() == {"type": "done", "byte_end": 32000 + len(SPEECH) * 2}
    assert provider.languages == ["cs"]
    assert provider.streams[0].audio == [SPEECH * 2]


def test_short_commit_is_padded_with_silence_without_moving_the_cursor():
    provider = FakeProvider()
    with stream_client(provider).websocket_connect("/v1/dictation/stream", headers=AUTH) as ws:
        ws.receive_json()
        ws.send_bytes(b"\x01\x00" * 640)
        ws.receive_json()
        ws.receive_json()
        ws.send_json({"type": "finish"})
        assert ws.receive_json()["byte_end"] == 1280
        assert ws.receive_json() == {"type": "done", "byte_end": 1280}
    assert provider.languages == ["auto"]
    assert [len(audio) for audio in provider.streams[0].audio] == [1280, 1920]
    assert not any(provider.streams[0].audio[1])


def test_confirmations_follow_commit_order_and_empty_commits_are_ignored():
    provider = FakeProvider(reverse_pairs=True)
    with stream_client(provider).websocket_connect("/v1/dictation/stream", headers=AUTH) as ws:
        ws.receive_json()
        ws.send_bytes(SPEECH)
        ws.receive_json()
        ws.receive_json()
        ws.send_json({"type": "commit"})
        ws.send_json({"type": "commit"})
        ws.send_bytes(SPEECH)
        ws.receive_json()
        ws.receive_json()
        ws.send_json({"type": "finish"})
        first, second = ws.receive_json(), ws.receive_json()
        assert (first["item_id"], first["byte_end"]) == ("item-0", len(SPEECH))
        assert (second["item_id"], second["byte_end"]) == ("item-1", len(SPEECH) * 2)
        assert ws.receive_json() == {"type": "done", "byte_end": len(SPEECH) * 2}
    assert provider.streams[0].commits == 2


@pytest.mark.parametrize(
    "headers,code",
    [
        ({}, "unauthorized"),
        ({"Authorization": "Basic " + "dev:test-owner"}, "unauthorized"),
        ({"Authorization": "Bearer not-a-jwt"}, "unavailable"),
    ],
)
def test_authentication_is_checked_before_upstream_access(headers, code):
    provider = FakeProvider()
    with stream_client(provider).websocket_connect("/v1/dictation/stream", headers=headers) as ws:
        assert ws.receive_json() == {"type": "error", "code": code}
    assert not provider.languages


def test_invalid_entra_token_is_unauthorized():
    provider = FakeProvider()
    client = stream_client(provider, entra_tenant_id="tenant", entra_audience="api://voiceprompt")
    with client.websocket_connect(
        "/v1/dictation/stream", headers={"Authorization": "Bearer not-a-jwt"}
    ) as ws:
        assert ws.receive_json() == {"type": "error", "code": "unauthorized"}
    assert not provider.languages


@pytest.mark.parametrize(
    "query",
    ["start_byte=-2", "start_byte=3", "start_byte=abc", "start_byte=9999999999999", "language=CS", "language=english"],
)
def test_invalid_stream_parameters_are_rejected(query):
    provider = FakeProvider()
    with stream_client(provider).websocket_connect(f"/v1/dictation/stream?{query}", headers=AUTH) as ws:
        assert ws.receive_json() == {"type": "error", "code": "invalid_request"}
    assert not provider.languages


def test_stream_is_unavailable_without_a_provider():
    with stream_client(None).websocket_connect("/v1/dictation/stream", headers=AUTH) as ws:
        assert ws.receive_json() == {"type": "error", "code": "unavailable"}


def test_concurrent_streams_are_limited():
    provider = FakeProvider()
    client = stream_client(provider, dictation_stream_max_sessions=1)
    with client.websocket_connect("/v1/dictation/stream", headers=AUTH) as first:
        assert first.receive_json()["type"] == "ready"
        with client.websocket_connect("/v1/dictation/stream", headers=AUTH) as second:
            assert second.receive_json() == {"type": "error", "code": "too_many_requests"}
        first.send_json({"type": "finish"})
        assert first.receive_json() == {"type": "done", "byte_end": 0}
    with client.websocket_connect("/v1/dictation/stream", headers=AUTH) as third:
        assert third.receive_json()["type"] == "ready"


@pytest.mark.parametrize("packet", [b"", b"\x00", bytes(16_386)], ids=["empty", "odd", "oversized"])
def test_invalid_pcm_is_rejected_and_never_sent_upstream(packet):
    provider = FakeProvider()
    with stream_client(provider).websocket_connect("/v1/dictation/stream", headers=AUTH) as ws:
        ws.receive_json()
        ws.send_bytes(packet)
        assert ws.receive_json() == {"type": "error", "code": "invalid_request"}
    assert provider.streams[0].audio == []


@pytest.mark.parametrize(
    "control",
    ['{"type":"commit","type":"commit"}', '{"type":"pause"}', '{"type":"commit","force":true}', "commit", "[]"],
)
def test_unknown_or_ambiguous_controls_are_rejected(control):
    provider = FakeProvider()
    with stream_client(provider).websocket_connect("/v1/dictation/stream", headers=AUTH) as ws:
        ws.receive_json()
        ws.send_text(control)
        assert ws.receive_json() == {"type": "error", "code": "invalid_request"}
    assert provider.streams[0].commits == 0


def test_pending_commit_limit_is_enforced(monkeypatch):
    monkeypatch.setattr(streaming, "MAX_PENDING_COMMITS", 1)
    provider = FakeProvider(reverse_pairs=True)
    with stream_client(provider).websocket_connect("/v1/dictation/stream", headers=AUTH) as ws:
        ws.receive_json()
        ws.send_bytes(SPEECH)
        ws.receive_json()
        ws.receive_json()
        ws.send_json({"type": "commit"})
        ws.send_bytes(SPEECH)
        ws.receive_json()
        ws.receive_json()
        ws.send_json({"type": "commit"})
        assert ws.receive_json() == {"type": "error", "code": "invalid_request"}


def test_upstream_errors_are_reported_without_provider_detail(caplog):
    provider = FakeProvider(fail_on_append=True)
    with stream_client(provider).websocket_connect("/v1/dictation/stream", headers=AUTH) as ws:
        ws.receive_json()
        ws.send_bytes(SPEECH)
        assert ws.receive_json() == {"type": "error", "code": "stream_failed"}
    assert "UpstreamError(rate_limited)" in caplog.text
    assert "private" not in caplog.text


class RefusingProvider:
    def __init__(self, error: BaseException) -> None:
        self.error = error
        self.sessions = 0

    @asynccontextmanager
    async def session(self, language: str) -> AsyncIterator[UpstreamStream]:
        self.sessions += 1
        raise self.error
        yield FakeStream()  # pragma: no cover - makes this an async generator


def handshake_status(status: int) -> InvalidStatus:
    return InvalidStatus(Response(status, "private", Headers()))


@pytest.mark.parametrize(
    "error,code,close_code",
    [
        (UpstreamError("DeploymentNotFound"), "unavailable", 4503),
        (handshake_status(401), "unavailable", 4503),
        (handshake_status(403), "unavailable", 4503),
        (handshake_status(404), "unavailable", 4503),
        (handshake_status(429), "stream_failed", 1011),
        (handshake_status(503), "stream_failed", 1011),
        (TimeoutError(), "stream_failed", 1011),
    ],
    ids=["error-event", "401", "403", "404", "429", "503", "timeout"],
)
def test_provider_refusals_are_permanent_and_outages_are_retryable(error, code, close_code, caplog):
    provider = RefusingProvider(error)
    with stream_client(provider).websocket_connect("/v1/dictation/stream", headers=AUTH) as ws:
        assert ws.receive_json() == {"type": "error", "code": code}
        assert ws.receive()["code"] == close_code
    assert provider.sessions == 1
    assert "private" not in caplog.text


async def test_mai_handshake_rejection_is_a_refusal():
    async def handler(connection) -> None:
        raise AssertionError("A rejected handshake must not open a session")

    def reject(connection, request):
        return connection.respond(HTTPStatus.UNAUTHORIZED, "private\n")

    async with serve(handler, "127.0.0.1", 0, process_request=reject) as server:
        port = server.sockets[0].getsockname()[1]
        provider = MaiStreamingProvider(f"ws://127.0.0.1:{port}/", "MAI-Transcribe-2-Streaming", FakeCredential())
        with pytest.raises(InvalidStatus) as failure:
            async with provider.session("auto"):
                pass
    assert streaming._refused_by_provider(failure.value)
    assert streaming._describe(failure.value) == "InvalidStatus(status=401)"


class FakeCredential:
    def __init__(self) -> None:
        self.scopes: list[str] = []

    async def get_token(self, *scopes: str, **kwargs) -> AccessToken:
        self.scopes.extend(scopes)
        return AccessToken("entra-token", 4_102_444_800)


@pytest.mark.parametrize("language,expected", [("auto", None), ("cs", "cs")])
async def test_mai_provider_authenticates_and_configures_a_transcription_session(language, expected):
    seen: dict = {}
    appended = asyncio.Event()

    async def handler(connection) -> None:
        seen["authorization"] = connection.request.headers.get("Authorization")
        seen["path"] = connection.request.path
        await connection.send(json.dumps({"type": "session.created"}))
        seen["update"] = json.loads(await connection.recv())
        await connection.send(json.dumps({"type": "session.updated"}))
        seen["append"] = json.loads(await connection.recv())
        appended.set()
        await connection.wait_closed()

    credential = FakeCredential()
    async with serve(handler, "127.0.0.1", 0) as server:
        port = server.sockets[0].getsockname()[1]
        provider = MaiStreamingProvider(
            f"ws://127.0.0.1:{port}/mai/v1/realtime?intent=transcription",
            "MAI-Transcribe-2-Streaming",
            credential,
        )
        async with provider.session(language) as upstream:
            await upstream.send(json.dumps({"type": "input_audio_buffer.append", "audio": "AAA="}))
            await asyncio.wait_for(appended.wait(), 5)

    assert credential.scopes == ["https://cognitiveservices.azure.com/.default"]
    assert seen["authorization"] == "Bearer entra-token"
    assert seen["path"] == "/mai/v1/realtime?intent=transcription"
    session = seen["update"]["session"]
    assert seen["update"]["type"] == "session.update"
    assert session["type"] == "transcription"
    assert session["audio"]["input"]["format"] == {"type": "audio/pcm", "rate": 16000}
    assert session["audio"]["input"]["turn_detection"] is None
    assert session["audio"]["input"]["transcription"].get("language") == expected
    assert session["audio"]["input"]["transcription"]["model"] == "MAI-Transcribe-2-Streaming"
    assert seen["append"]["type"] == "input_audio_buffer.append"


async def test_mai_provider_surfaces_a_sanitized_handshake_error():
    async def handler(connection) -> None:
        await connection.send(json.dumps({"type": "session.created"}))
        await connection.recv()
        await connection.send(
            json.dumps({"type": "error", "error": {"code": "DeploymentNotFound", "message": "private"}})
        )
        await connection.wait_closed()

    async with serve(handler, "127.0.0.1", 0) as server:
        port = server.sockets[0].getsockname()[1]
        provider = MaiStreamingProvider(f"ws://127.0.0.1:{port}/", "missing", FakeCredential())
        with pytest.raises(UpstreamError) as failure:
            async with provider.session("auto"):
                pass
    assert failure.value.code == "DeploymentNotFound"


def dictation_client(repository: MemoryRepository, refinement) -> TestClient:
    return TestClient(
        create_app(
            repository,
            Settings(environment="test", allow_development_auth=True),
            UnusedSpeech(),
            refinement,
        ),
        raise_server_exceptions=False,
    )


def test_dictation_text_is_stored_verbatim_without_speech_or_refinement():
    repository = MemoryRepository()
    refinement = FakeRefinement("unused")
    client = dictation_client(repository, refinement)
    session_id = uuid4()
    response = client.post(
        "/v1/dictation/transcripts",
        headers=AUTH,
        json={"session_id": str(session_id), "text": "Live raw dictation.", "locale": "en-US"},
    )
    assert response.status_code == 201
    assert response.json()["session_id"] == str(session_id)
    assert response.json()["markdown"] == "Live raw dictation."
    assert response.json()["refined"] is False
    assert refinement.calls == 0
    session = client.get(f"/v1/sessions/{session_id}", headers=AUTH).json()
    assert session["status"] == "completed"
    assert repository.sessions[("test-owner", session_id)].audio_format == "pcm16"
    listed = client.get("/v1/transcripts", headers=AUTH).json()["items"]
    assert [item["id"] for item in listed] == [response.json()["id"]]


def test_dictation_text_can_be_refined_with_custom_instructions():
    repository = MemoryRepository()
    refinement = FakeRefinement("Live raw dictation.", "Use bullet points.")
    client = dictation_client(repository, refinement)
    session_id = uuid4()
    response = client.post(
        "/v1/dictation/transcripts",
        headers=AUTH,
        json={
            "session_id": str(session_id),
            "text": "Live raw dictation.",
            "refine": True,
            "refinement_instructions": "  Use bullet points.  ",
        },
    )
    assert response.status_code == 201
    assert response.json()["markdown"] == "# Refined dictation"
    assert response.json()["refined"] is True
    assert repository.transcription_checkpoints == {}
    assert client.get(f"/v1/sessions/{session_id}", headers=AUTH).json()["status"] == "completed"


def test_dictation_refinement_failure_marks_session_and_keeps_raw_text():
    repository = MemoryRepository()
    client = dictation_client(repository, FailingRefinement())
    session_id = uuid4()
    response = client.post(
        "/v1/dictation/transcripts",
        headers=AUTH,
        json={"session_id": str(session_id), "text": "Live raw dictation.", "refine": True},
    )
    assert response.status_code == 500
    session = client.get(f"/v1/sessions/{session_id}", headers=AUTH).json()
    assert (session["status"], session["error_code"]) == ("failed", "refinement_failed")
    assert next(iter(repository.transcription_checkpoints.values())).markdown == "Live raw dictation."


@pytest.mark.parametrize(
    "body",
    [
        {"text": "   "},
        {"text": ""},
        {"text": "x" * 200_001},
        {"text": "ok", "refinement_instructions": "x" * 4_001},
        {"text": "ok", "locale": "x" * 33},
    ],
)
def test_dictation_rejects_invalid_text(body):
    client = dictation_client(MemoryRepository(), FakeRefinement("unused"))
    response = client.post(
        "/v1/dictation/transcripts", headers=AUTH, json={"session_id": str(uuid4())} | body
    )
    assert response.status_code == 422


def test_dictation_requires_authentication_and_rejects_conflicting_sessions():
    client = dictation_client(MemoryRepository(), FakeRefinement("unused"))
    session_id = uuid4()
    body = {"session_id": str(session_id), "text": "Live raw dictation."}
    assert client.post("/v1/dictation/transcripts", json=body).status_code == 401
    created = client.post(
        "/v1/sessions", headers=AUTH, json={"id": str(session_id), "audio_format": "m4a", "locale": "cs-CZ"}
    )
    assert created.status_code == 201
    assert client.post("/v1/dictation/transcripts", headers=AUTH, json=body).status_code == 409

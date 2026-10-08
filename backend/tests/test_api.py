from uuid import uuid4
from datetime import UTC, datetime, timedelta
from unittest.mock import AsyncMock

import httpx

from fastapi.testclient import TestClient

from voiceprompt.app import create_app
from voiceprompt.config import Settings
from voiceprompt.models import TranscriptRecord
from voiceprompt.repository import MemoryRepository


class FakeSpeech:
    async def transcribe(self, audio: bytes, locale: str, context: str | None) -> str:
        assert audio == b"recording"
        assert locale == "en-US"
        assert context is None
        return "Fast raw transcript."


class FakeRefinement:
    def __init__(self, expected_instructions: str | None = None) -> None:
        self.expected_instructions = expected_instructions

    async def refine(self, transcript: str, custom_instructions: str | None = None) -> str:
        assert transcript == "Fast raw transcript."
        assert custom_instructions == self.expected_instructions
        return "# Refined transcript"


def test_health_and_openapi_contract():
    app = create_app(
        MemoryRepository(),
        Settings(environment="test", allow_development_auth=True),
    )
    client = TestClient(app)
    assert client.get("/health/live").status_code == 200
    schema = client.get("/openapi.json").json()
    assert "/v1/sessions" in schema["paths"]
    assert "/v1/sessions/{session_id}/chunks/{sequence}" in schema["paths"]
    assert "/v1/transcriptions" in schema["paths"]
    assert "/v1/meeting/analyze" in schema["paths"]
    assert "/v1/transcripts/{transcript_id}/summarize" in schema["paths"]


def test_meeting_analysis_returns_typed_luna_items():
    analyzer = AsyncMock()
    analyzer.analyze_meeting.return_value = {
        "items": [
            {"kind": "decision", "text": "Ship on Friday."},
            {"kind": "action_item", "text": "Marta will prepare the release notes."},
            {"kind": "open_question", "text": "Who will monitor the rollout?"},
        ]
    }
    client = TestClient(create_app(
        MemoryRepository(),
        Settings(environment="test", allow_development_auth=True),
        meeting_analysis_client=analyzer,
    ))

    response = client.post(
        "/v1/meeting/analyze",
        headers={"Authorization": "Bearer " + "dev:test-owner"},
        json={"context": "Earlier discussion.", "text": "New confirmed transcript."},
    )

    assert response.status_code == 200
    assert response.json()["items"][0] == {"kind": "decision", "text": "Ship on Friday."}
    analyzer.analyze_meeting.assert_awaited_once_with(
        "Earlier discussion.", "New confirmed transcript."
    )


def test_meeting_analysis_rejects_blank_or_oversized_chunks():
    client = TestClient(create_app(
        MemoryRepository(),
        Settings(environment="test", allow_development_auth=True),
        meeting_analysis_client=AsyncMock(),
    ))
    headers = {"Authorization": "Bearer " + "dev:test-owner"}

    assert client.post(
        "/v1/meeting/analyze", headers=headers, json={"context": "", "text": "   "}
    ).status_code == 422
    assert client.post(
        "/v1/meeting/analyze", headers=headers, json={"context": "x" * 4_001, "text": "Meeting"}
    ).status_code == 422


def test_development_auth_is_explicit():
    app = create_app(MemoryRepository(), Settings(environment="test", allow_development_auth=True))
    client = TestClient(app)
    response = client.post(
        "/v1/sessions",
        headers={"Authorization": "Bearer " + "dev:test-owner"},
        json={"id": str(uuid4()), "audio_format": "m4a", "locale": "cs-CZ"},
    )
    assert response.status_code == 201
    assert response.json()["status"] == "created"


def test_immediate_transcription_stores_verbatim_result():
    repository = MemoryRepository()
    app = create_app(
        repository,
        Settings(environment="test", allow_development_auth=True),
        FakeSpeech(),
        FakeRefinement(),
    )
    client = TestClient(app)
    session_id = uuid4()
    response = client.post(
        "/v1/transcriptions",
        headers={
            "Authorization": "Bearer dev:test-owner",
            "Content-Type": "audio/mp4",
            "X-Session-ID": str(session_id),
            "X-Duration-Ms": "1200",
            "X-Locale": "en-US",
        },
        content=b"recording",
    )
    assert response.status_code == 201
    assert response.json()["session_id"] == str(session_id)
    assert response.json()["markdown"] == "Fast raw transcript."
    assert response.json()["refined"] is False

    session = client.get(
        f"/v1/sessions/{session_id}",
        headers={"Authorization": "Bearer dev:test-owner"},
    )
    assert session.json()["status"] == "completed"


def test_immediate_transcription_can_refine_result():
    repository = MemoryRepository()
    app = create_app(
        repository,
        Settings(environment="test", allow_development_auth=True),
        FakeSpeech(),
        FakeRefinement(),
    )
    client = TestClient(app)
    session_id = uuid4()
    response = client.post(
        "/v1/transcriptions",
        headers={
            "Authorization": "Bearer " + "dev:test-owner",
            "Content-Type": "audio/mp4",
            "X-Session-ID": str(session_id),
            "X-Duration-Ms": "1200",
            "X-Locale": "en-US",
            "X-Refine": "true",
        },
        content=b"recording",
    )
    assert response.status_code == 201
    assert response.json()["markdown"] == "# Refined transcript"
    assert response.json()["refined"] is True

    session = client.get(
        f"/v1/sessions/{session_id}",
        headers={"Authorization": "Bearer " + "dev:test-owner"},
    )
    assert session.json()["status"] == "completed"


def test_immediate_transcription_adds_custom_refinement_instructions():
    repository = MemoryRepository()
    instructions = "Use concise bullet points."
    app = create_app(
        repository,
        Settings(environment="test", allow_development_auth=True),
        FakeSpeech(),
        FakeRefinement(instructions),
    )
    client = TestClient(app)
    session_id = uuid4()
    response = client.post(
        "/v1/transcriptions",
        headers={
            "Authorization": "Bearer " + "dev:test-owner",
            "X-Session-ID": str(session_id),
            "X-Duration-Ms": "1200",
            "X-Locale": "en-US",
            "X-Refine": "true",
        },
        files={"audio": ("recording.m4a", b"recording", "audio/mp4")},
        data={"refinement_instructions": instructions},
    )

    assert response.status_code == 201
    assert response.json()["markdown"] == "# Refined transcript"
    assert response.json()["refined"] is True


def test_immediate_transcription_rejects_refinement_instructions_over_limit():
    app = create_app(
        MemoryRepository(),
        Settings(environment="test", allow_development_auth=True),
        FakeSpeech(),
        FakeRefinement(),
    )
    client = TestClient(app)
    response = client.post(
        "/v1/transcriptions",
        headers={
            "Authorization": "Bearer " + "dev:test-owner",
            "X-Session-ID": str(uuid4()),
            "X-Duration-Ms": "1200",
            "X-Locale": "en-US",
            "X-Refine": "true",
        },
        files={"audio": ("recording.m4a", b"recording", "audio/mp4")},
        data={"refinement_instructions": "a" * 4_001},
    )

    assert response.status_code == 422
    assert response.json()["detail"] == "Refinement instructions exceed 4,000 characters"


def test_summary_creates_distinct_owned_row_without_changing_source():
    repository = MemoryRepository()
    summary_client = AsyncMock()
    summary_client.summarize.return_value = (
        "## Topics\n- Budget review\n\n## Unanswered questions\n- Who owns the launch?\n\n"
        "## Tasks\n- Share the forecast"
    )
    client = TestClient(create_app(
        repository, Settings(environment="test", allow_development_auth=True),
        FakeSpeech(), FakeRefinement(), summary_client,
    ))
    headers = {"Authorization": "Bearer dev:owner"}
    source = client.post(
        "/v1/transcriptions",
        headers={**headers, "Content-Type": "audio/mp4", "X-Session-ID": str(uuid4()),
                 "X-Duration-Ms": "1200", "X-Locale": "en-US"},
        content=b"recording",
    ).json()
    response = client.post(f"/v1/transcripts/{source['id']}/summarize", headers=headers)
    assert response.status_code == 201
    summary = response.json()
    summary_client.summarize.assert_awaited_once_with("Fast raw transcript.")
    assert summary["id"] != source["id"]
    assert summary["session_id"] == source["session_id"]
    assert summary["source_transcript_id"] == source["id"]
    assert summary["kind"] == "meeting_summary"
    assert summary["markdown"] == summary_client.summarize.return_value
    assert summary["refined"] is None
    assert client.get(f"/v1/transcripts/{source['id']}", headers=headers).json() == source
    assert client.get(f"/v1/transcripts/{summary['id']}", headers=headers).json() == summary
    items = client.get("/v1/transcripts", headers=headers).json()["items"]
    assert [item["id"] for item in items] == [summary["id"], source["id"]]
    assert [item["kind"] for item in items] == ["meeting_summary", "transcript"]
    assert all("markdown" not in item for item in items)
    assert client.post(f"/v1/transcripts/{summary['id']}/summarize", headers=headers).status_code == 409
    assert client.delete(f"/v1/transcripts/{source['id']}", headers=headers).status_code == 204
    assert client.get(f"/v1/transcripts/{summary['id']}", headers=headers).status_code == 200
    assert client.get("/v1/transcripts", headers={"Authorization": "Bearer dev:other"}).json()["items"] == []


def test_summary_rejects_missing_foreign_expired_and_empty_sources():
    repository = MemoryRepository()
    summary_client = AsyncMock()
    client = TestClient(create_app(
        repository, Settings(environment="test", allow_development_auth=True),
        FakeSpeech(), FakeRefinement(), summary_client,
    ))
    now = datetime.now(UTC)
    records = [
        TranscriptRecord(
            id=uuid4(), session_id=uuid4(), owner="owner",
            markdown=text, created_at=now - timedelta(hours=1), expires_at=expires,
        )
        for text, expires in [("Meeting", now + timedelta(hours=1)),
                              ("Meeting", now - timedelta(seconds=1)),
                              ("  ", now + timedelta(hours=1))]
    ]
    for item in records:
        repository.transcripts[(item.owner, item.id)] = item
    headers = {"Authorization": "Bearer dev:owner"}
    assert client.post(f"/v1/transcripts/{uuid4()}/summarize", headers=headers).status_code == 404
    assert client.post(
        f"/v1/transcripts/{records[0].id}/summarize",
        headers={"Authorization": "Bearer dev:other"},
    ).status_code == 404
    assert client.post(f"/v1/transcripts/{records[1].id}/summarize", headers=headers).status_code == 404
    assert client.post(f"/v1/transcripts/{records[2].id}/summarize", headers=headers).status_code == 422
    assert client.post(f"/v1/transcripts/{records[0].id}/summarize").status_code == 401
    summary_client.summarize.assert_not_awaited()


def test_summary_failure_does_not_create_success_shaped_record():
    repository = MemoryRepository()
    now = datetime.now(UTC)
    source = TranscriptRecord(
        id=uuid4(), session_id=uuid4(), owner="owner", markdown="Meeting",
        created_at=now, expires_at=now + timedelta(hours=48),
    )
    repository.transcripts[(source.owner, source.id)] = source
    summary_client = AsyncMock()
    client = TestClient(create_app(
        repository, Settings(environment="test", allow_development_auth=True),
        FakeSpeech(), FakeRefinement(), summary_client,
    ))
    headers = {"Authorization": "Bearer dev:owner"}
    for result in [" ", ValueError("Model output invalid"), httpx.ConnectError("unavailable")]:
        summary_client.summarize.side_effect = result if isinstance(result, Exception) else None
        summary_client.summarize.return_value = result if isinstance(result, str) else None
        response = client.post(f"/v1/transcripts/{source.id}/summarize", headers=headers)
        assert response.status_code == 502
        assert response.json()["detail"] == "Meeting summary generation failed"
        assert list(repository.transcripts.values()) == [source]

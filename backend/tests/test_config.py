import pytest
from pydantic import ValidationError

from voiceprompt.config import Settings, dictation_stream_url


@pytest.mark.parametrize(
    ("value", "expected"),
    [
        ("", set()),
        ("user-a", {"user-a"}),
        (" user-a, user-b, user-a, ", {"user-a", "user-b"}),
        ('["user-a", "user-b"]', {"user-a", "user-b"}),
        ("[]", set()),
    ],
)
def test_allowlist_environment_accepts_csv_and_json(monkeypatch, value, expected):
    monkeypatch.setenv("VOICEPROMPT_ALLOWED_ENTRA_OBJECT_IDS", value)
    assert Settings(_env_file=None).allowed_entra_object_ids == expected


def test_allowlist_accepts_explicit_set():
    assert Settings(allowed_entra_object_ids={"user-a"}).allowed_entra_object_ids == {"user-a"}


def test_allowlist_rejects_malformed_json(monkeypatch):
    monkeypatch.setenv("VOICEPROMPT_ALLOWED_ENTRA_OBJECT_IDS", '["user-a"')
    with pytest.raises(ValidationError):
        Settings(_env_file=None)


@pytest.mark.parametrize("hours", [0, -1, 1.5])
def test_transcript_retention_requires_positive_whole_hours(hours):
    with pytest.raises(ValidationError):
        Settings(transcript_ttl_hours=hours)


def test_transcript_storage_configuration(monkeypatch):
    monkeypatch.setenv("VOICEPROMPT_TRANSCRIPTS_CONTAINER", "private-transcripts")
    monkeypatch.setenv("VOICEPROMPT_TRANSCRIPT_TTL_HOURS", "72")
    settings = Settings(_env_file=None)
    assert settings.transcripts_container == "private-transcripts"
    assert settings.transcript_ttl_hours == 72


REALTIME = "wss://demo-swe.services.ai.azure.com/mai/v1/realtime?intent=transcription"


@pytest.mark.parametrize(
    "speech_endpoint,stream_endpoint",
    [
        ("https://demo-swe.cognitiveservices.azure.com/", ""),
        ("https://demo-swe.cognitiveservices.azure.com", ""),
        ("", "https://demo-swe.openai.azure.com"),
        ("https://other.cognitiveservices.azure.com", "https://DEMO-SWE.services.ai.azure.com/"),
    ],
)
def test_dictation_stream_url_derives_the_foundry_realtime_endpoint(speech_endpoint, stream_endpoint):
    settings = Settings(_env_file=None, speech_endpoint=speech_endpoint, dictation_stream_endpoint=stream_endpoint)
    assert dictation_stream_url(settings) == REALTIME


@pytest.mark.parametrize(
    "overrides",
    [
        {"dictation_stream_enabled": False},
        {"dictation_stream_deployment": " "},
        {"speech_endpoint": ""},
        {"speech_endpoint": "http://demo-swe.cognitiveservices.azure.com"},
        {"speech_endpoint": "https://demo-swe.cognitiveservices.azure.com/speechtotext"},
        {"speech_endpoint": "https://demo-swe.cognitiveservices.azure.com:8443"},
        {"speech_endpoint": "https://demo-swe.cognitiveservices.azure.com/?key=secret"},
        {"speech_endpoint": "https://user@demo-swe.cognitiveservices.azure.com"},
    ],
)
def test_dictation_stream_url_is_disabled_for_unusable_configuration(overrides):
    values = {"speech_endpoint": "https://demo-swe.cognitiveservices.azure.com"} | overrides
    assert dictation_stream_url(Settings(_env_file=None, **values)) is None


def test_dictation_stream_session_limit_is_bounded():
    with pytest.raises(ValidationError):
        Settings(dictation_stream_max_sessions=0)

"""Authenticated PCM relay from VoicePrompt clients to MAI-Transcribe-2-Streaming.

The Foundry credential never leaves the API, and neither audio nor transcript text is logged.

Client protocol (version 1), over ``/v1/dictation/stream?language=auto&start_byte=0``:

* Server → client first message: ``ready`` with the accepted ``start_byte``, or ``error``.
* Client → server: binary frames of 16 kHz mono PCM16 little-endian audio, and the text
  controls ``{"type": "commit"}`` or ``{"type": "finish"}``.
* Server → client: ``delta`` and ``intermediate`` hypotheses, ``confirmed`` text in commit
  order with the absolute ``byte_end`` it covers, then ``done`` after ``finish``.
"""

from __future__ import annotations

import asyncio
import base64
import json
import logging
import re
from collections import deque
from collections.abc import AsyncIterator
from contextlib import AbstractAsyncContextManager, asynccontextmanager
from typing import Any, Protocol

from azure.core.credentials_async import AsyncTokenCredential
from fastapi import HTTPException, WebSocket, WebSocketDisconnect
from starlette.websockets import WebSocketState
from websockets.asyncio.client import connect

from .auth import authenticate, bearer_token
from .config import Settings

logger = logging.getLogger(__name__)

PROTOCOL_VERSION = 1
BYTES_PER_SECOND = 16_000 * 2
MAX_PACKET_BYTES = 16_384
MAX_CONTROL_CHARS = 256
MAX_TEXT_CHARS = 1_048_576
MAX_PENDING_COMMITS = 32
MAX_CONNECTION_AUDIO_BYTES = BYTES_PER_SECOND * 3600
MAX_START_BYTE = BYTES_PER_SECOND * 3600 * 48
MIN_COMMIT_BYTES = BYTES_PER_SECOND // 10
CONNECTION_LIMIT_SECONDS = 55 * 60
FINAL_DRAIN_SECONDS = 30
_EVENT = "conversation.item.input_audio_transcription."
_RELAYED = {_EVENT + "delta", _EVENT + "intermediate", _EVENT + "completed", "input_audio_buffer.committed"}
_LANGUAGE = re.compile(r"auto|[a-z]{2,3}")
_SAFE_CODE = re.compile(r"[A-Za-z0-9_.\-]{1,64}")


class UpstreamStream(Protocol):
    async def send(self, message: str) -> None: ...
    async def recv(self) -> str | bytes: ...


class StreamingProvider(Protocol):
    def session(self, language: str) -> AbstractAsyncContextManager[UpstreamStream]: ...


class UpstreamError(RuntimeError):
    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


class ProtocolViolation(ValueError):
    """The client sent something the relay protocol does not allow."""


def _error_code(event: dict[str, Any]) -> str:
    error = event.get("error")
    if isinstance(error, dict):
        for key in ("code", "type"):
            value = error.get(key)
            if isinstance(value, str) and _SAFE_CODE.fullmatch(value):
                return value
    return str(event.get("type", "error"))[:64]


def _describe(exc: BaseException) -> str:
    """Return a log-safe failure description without provider text."""
    if isinstance(exc, UpstreamError):
        return f"UpstreamError({exc.code})"
    response = getattr(exc, "response", None)
    status = getattr(response, "status_code", None)
    if isinstance(status, int):
        return f"{type(exc).__name__}(status={status})"
    return type(exc).__name__


def _refused_by_provider(exc: BaseException) -> bool:
    """Whether MAI explicitly refused the session setup, which a reconnect would only repeat."""
    if isinstance(exc, UpstreamError):
        return True
    status = getattr(getattr(exc, "response", None), "status_code", None)
    return isinstance(status, int) and 400 <= status < 500 and status not in (408, 429)


async def _wait_for(upstream: UpstreamStream, kind: str) -> None:
    async with asyncio.timeout(15):
        while True:
            event = json.loads(await upstream.recv())
            if not isinstance(event, dict):
                raise UpstreamError("invalid_event")
            if event.get("type") == "error":
                raise UpstreamError(_error_code(event))
            if event.get("type") == kind:
                return


class MaiStreamingProvider:
    def __init__(self, url: str, deployment: str, credential: AsyncTokenCredential) -> None:
        self._url = url
        self._deployment = deployment
        self._credential = credential

    @asynccontextmanager
    async def session(self, language: str) -> AsyncIterator[UpstreamStream]:
        token = await self._credential.get_token("https://cognitiveservices.azure.com/.default")
        async with connect(
            self._url,
            additional_headers={"Authorization": "Bearer " + token.token},
            open_timeout=15,
            close_timeout=3,
            max_size=2 * 1024 * 1024,
            max_queue=16,
        ) as upstream:
            await _wait_for(upstream, "session.created")
            transcription = {"model": self._deployment}
            if language != "auto":
                transcription["language"] = language
            await upstream.send(
                json.dumps(
                    {
                        "type": "session.update",
                        "session": {
                            "type": "transcription",
                            "audio": {
                                "input": {
                                    "format": {"type": "audio/pcm", "rate": 16000},
                                    "transcription": transcription,
                                    "turn_detection": None,
                                    "noise_reduction": None,
                                }
                            },
                        },
                    }
                )
            )
            await _wait_for(upstream, "session.updated")
            yield upstream


def _reject_duplicate_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ProtocolViolation("Duplicate control key")
        result[key] = value
    return result


def _parse_control(text: object) -> str:
    if not isinstance(text, str) or len(text) > MAX_CONTROL_CHARS:
        raise ProtocolViolation("Invalid streaming control")
    try:
        data = json.loads(text, object_pairs_hook=_reject_duplicate_keys)
    except json.JSONDecodeError as exc:
        raise ProtocolViolation("Invalid streaming control") from exc
    if data not in ({"type": "commit"}, {"type": "finish"}):
        raise ProtocolViolation("Unsupported streaming control")
    return data["type"]


async def _stop(*tasks: asyncio.Task[Any]) -> None:
    """Cancel helper tasks without replacing the caller's own cancellation."""
    for task in tasks:
        task.cancel()
    await asyncio.wait(tasks)
    for task in tasks:
        if not task.cancelled():
            task.exception()


async def relay(client: WebSocket, upstream: UpstreamStream, start_byte: int) -> None:
    """Relay one client connection; byte cursors are absolute positions in the client recording."""
    cursor = start_byte
    committed_through = start_byte
    pending: deque[int] = deque()
    order: deque[int] = deque()
    by_item: dict[str, int] = {}
    completed: dict[int, tuple[str, str]] = {}
    finish = asyncio.Event()
    all_done = asyncio.Event()
    all_done.set()

    async def append(audio: bytes) -> None:
        await upstream.send(
            json.dumps(
                {"type": "input_audio_buffer.append", "audio": base64.b64encode(audio).decode("ascii")}
            )
        )

    async def commit() -> None:
        nonlocal committed_through
        uncommitted = cursor - committed_through
        if uncommitted == 0:
            return
        if len(order) >= MAX_PENDING_COMMITS:
            raise ProtocolViolation("Too many pending transcription commits")
        if uncommitted < MIN_COMMIT_BYTES:
            # Realtime-style services can reject commits under 100 ms; silence keeps the text unchanged.
            await append(bytes(MIN_COMMIT_BYTES - uncommitted))
        pending.append(cursor)
        order.append(cursor)
        all_done.clear()
        committed_through = cursor
        await upstream.send(json.dumps({"type": "input_audio_buffer.commit"}))

    async def send_audio() -> None:
        nonlocal cursor
        while True:
            message = await client.receive()
            if message["type"] == "websocket.disconnect":
                raise WebSocketDisconnect(message.get("code", 1006))
            audio = message.get("bytes")
            if audio is not None:
                if not audio or len(audio) > MAX_PACKET_BYTES or len(audio) % 2:
                    raise ProtocolViolation("Invalid PCM packet")
                if cursor + len(audio) - start_byte > MAX_CONNECTION_AUDIO_BYTES:
                    raise ProtocolViolation("Streaming connection audio limit exceeded")
                cursor += len(audio)
                await append(audio)
                continue
            control = _parse_control(message.get("text"))
            await commit()
            if control == "finish":
                finish.set()
                return

    async def receive_text() -> None:
        while True:
            event = json.loads(await upstream.recv())
            if not isinstance(event, dict):
                raise UpstreamError("invalid_event")
            kind = event.get("type")
            if kind in {"error", _EVENT + "failed"}:
                raise UpstreamError(_error_code(event))
            if kind not in _RELAYED:
                continue
            item = event.get("item_id")
            if not isinstance(item, str) or not item:
                raise UpstreamError("missing_item_id")
            if kind in {_EVENT + "delta", _EVENT + "intermediate"}:
                field = "delta" if kind.endswith(".delta") else "intermediate"
                value = event.get(field)
                if not isinstance(value, str) or len(value) > MAX_TEXT_CHARS:
                    raise UpstreamError("invalid_hypothesis")
                await client.send_json({"type": field, "item_id": item, "text": value})
            elif kind == "input_audio_buffer.committed":
                if not pending or item in by_item:
                    raise UpstreamError("unexpected_commit")
                by_item[item] = pending.popleft()
            else:
                value = event.get("transcript")
                if item not in by_item or not isinstance(value, str) or len(value) > MAX_TEXT_CHARS:
                    raise UpstreamError("invalid_completion")
                completed[by_item.pop(item)] = (item, value)
                while order and order[0] in completed:
                    through = order.popleft()
                    identity, transcript = completed.pop(through)
                    await client.send_json(
                        {"type": "confirmed", "item_id": identity, "byte_end": through, "text": transcript}
                    )
                if not order:
                    all_done.set()

    async with asyncio.timeout(CONNECTION_LIMIT_SECONDS):
        sender = asyncio.create_task(send_audio())
        receiver = asyncio.create_task(receive_text())
        try:
            done, _ = await asyncio.wait((sender, receiver), return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                await task
            if not finish.is_set():
                raise UpstreamError("receiver_ended")
            drain = asyncio.create_task(all_done.wait())
            try:
                done, _ = await asyncio.wait(
                    (drain, receiver), timeout=FINAL_DRAIN_SECONDS, return_when=asyncio.FIRST_COMPLETED
                )
                for task in done:
                    await task
                if drain not in done:
                    raise TimeoutError("Streaming completion deadline exceeded")
                await client.send_json({"type": "done", "byte_end": cursor})
            finally:
                await _stop(drain)
        finally:
            await _stop(sender, receiver)


async def _close_quietly(websocket: WebSocket, close_code: int) -> None:
    if (
        websocket.application_state != WebSocketState.CONNECTED
        or websocket.client_state != WebSocketState.CONNECTED
    ):
        return
    try:
        await websocket.close(code=close_code)
    except (RuntimeError, WebSocketDisconnect, OSError):
        logger.info("Dictation stream close was not delivered")


async def _close_with_error(websocket: WebSocket, code: str, close_code: int) -> None:
    if (
        websocket.application_state != WebSocketState.CONNECTED
        or websocket.client_state != WebSocketState.CONNECTED
    ):
        return
    try:
        await websocket.send_json({"type": "error", "code": code})
        await websocket.close(code=close_code)
    except (RuntimeError, WebSocketDisconnect, OSError):
        logger.info("Dictation stream error delivery failed")


async def serve_dictation_stream(
    websocket: WebSocket,
    settings: Settings,
    provider: StreamingProvider | None,
    slots: asyncio.Semaphore,
) -> None:
    async def reject(code: str, close_code: int) -> None:
        await websocket.accept()
        await websocket.send_json({"type": "error", "code": code})
        await websocket.close(code=close_code)

    try:
        await authenticate(bearer_token(websocket.headers.get("authorization")), settings)
    except HTTPException as exc:
        if exc.status_code == 503:
            await reject("unavailable", 4503)
        else:
            await reject("unauthorized", 4401)
        return
    language = websocket.query_params.get("language", "auto")
    try:
        start = int(websocket.query_params.get("start_byte", "0"))
    except ValueError:
        start = -1
    if not _LANGUAGE.fullmatch(language) or start < 0 or start % 2 or start > MAX_START_BYTE:
        await reject("invalid_request", 4400)
        return
    if provider is None:
        await reject("unavailable", 4503)
        return
    if slots.locked():
        await reject("too_many_requests", 4429)
        return
    async with slots:
        await websocket.accept()
        ready = False
        try:
            async with provider.session(language) as upstream:
                await websocket.send_json({"type": "ready", "start_byte": start, "protocol": PROTOCOL_VERSION})
                ready = True
                await relay(websocket, upstream, start)
                await _close_quietly(websocket, 1000)
        except WebSocketDisconnect:
            logger.info("Dictation stream client disconnected")
        except ProtocolViolation as exc:
            logger.info("Dictation stream rejected client input: %s", exc)
            await _close_with_error(websocket, "invalid_request", 4400)
        except Exception as exc:
            if not ready and _refused_by_provider(exc):
                # "unavailable" is permanent for clients, so they stop retrying and upload the audio instead.
                logger.warning("Dictation stream refused by the provider: %s", _describe(exc))
                await _close_with_error(websocket, "unavailable", 4503)
            else:
                logger.warning("Dictation stream failed: %s", _describe(exc))
                await _close_with_error(websocket, "stream_failed", 1011)

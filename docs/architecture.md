# Architecture decisions

## Capture and delivery

Recording is a local-first operation. The iOS app creates a UUID and starts
`AVAudioRecorder` before it performs any API call. AAC-LC mono audio at 16 kHz and
48 kbit/s is rotated into boundary-safe 30-second M4A files. Each file is hashed
and persisted independently, so a 20-minute note never needs to reside in memory.
The queue deletes a local file only after the API acknowledges its idempotent PUT.

The macOS quick-transcription path is intentionally latency-first. The configurable
global shortcut (`Shift-Command-Space` by default) or the menu-bar action opens a
compact HUD and records one local M4A file. When live dictation is available, the
same audio also streams to MAI-Transcribe-2-Streaming and Stop saves the confirmed
text without an upload; see [Live dictation](#live-dictation). Otherwise, Stop
sends that recording to the synchronous `POST /v1/transcriptions` endpoint, which
calls MAI-Transcribe-2 and stores the verbatim result directly when refinement is
disabled. The same hotkey stops capture. Key repeats are ignored until release.
The compact HUD keeps a single width during startup, listening and processing.
Click the bars or chevron for details. A hidden panel stays hidden during processing;
the menu item remains available to stop recording.
The timer uses the recorder's audio duration, not the view's lifetime or a wall clock,
so opening the microphone and resizing the HUD do not affect the elapsed time.
Luna refinement is enabled by default and adds `X-Refine: true` (or
`"refine": true` for a live transcript), which runs the same
Luna cleanup used by the iOS pipeline before the transcript is stored. The
microphone is released before the request begins, so another recording can start
while earlier requests remain in flight. The menu-bar app is usually inactive while
the non-activating HUD is visible, so the panel sets
`allowsToolTipsWhenApplicationIsInactive`; otherwise AppKit suppresses its hover text.

Meeting helper is off by default and requires confirmed live-transcription text.
The Mac owns the meeting state, so the endpoint stays stateless. A ledger holds the
minutes: decisions, action items, and open questions with stable per-kind IDs (`D1`,
`A1`, `Q1`, never reused) and a status (`open`, `answered`, `done`, `superseded`) with
an optional note. A rolling window stamps confirmed text with its arrival time.
An analysis becomes due after a finished sentence of at least 20 characters, but no
sooner than 10 seconds after the previous one, or once the oldest unanalyzed text has
waited 20 seconds, or when the recording stops. Each request carries:

- `new_transcript`: confirmed text not analyzed yet, up to 12,000 characters.
- `transcript`: the analyzed text from the last 15 minutes, up to 24,000 characters,
  trimmed in two-minute or 4,000-character steps so consecutive prompts share a prefix.
- `expired_transcript` and `digest`: text that left the window, plus Luna's running
  summary of the earlier meeting.
- `items`: the ledger, up to 120 items with resolved items dropped first.
- `dismissed`: up to 40 texts of items the user deleted.

`POST /v1/meeting/analyze` asks the existing Luna deployment for JSON operations:
`add` an item introduced in the new text, `update` an item's wording when the new text
refines it, or `resolve` one as answered, done, or superseded with a short note. When
expired text is present, Luna also returns a digest that folds it into the summary.
The backend drops operations for unknown IDs, adds that duplicate current or dismissed
items, and a digest that no expired text required. Only one analysis runs at a time,
so each sees the minutes the previous one produced. A failed analysis leaves its text
pending, so the next analysis covers it. Analyses run in tasks separate from audio
streaming, so model latency or failure cannot backpressure PCM streaming. The Mac
applies operations idempotently. The expanded HUD groups rows by type in a bounded
scroll view, with open items first and changed rows highlighted for five seconds; the
minimized HUD counts distinct changed items not yet seen. A deletion adds the item
to `dismissed` and can be undone. The analysis endpoint does not persist meeting data.
Each recording owns a separate meeting session. Stop releases the microphone, then
drains the stream and passes its final confirmed text to that session. The last
analysis follows any outstanding analysis. The local history row exposes finishing,
ready or partial notes, not a new cloud summary. Local notes are removed at expiry
(at most 48 hours), on deletion and on sign-out.

Mac users can also save up to 4,000 characters of optional refinement instructions
in Settings. Non-empty instructions are sent beside the audio as multipart form
data, or in the JSON body of a live transcript, and appended to the built-in Luna
system prompt at lower priority than its accuracy and preservation requirements.
Empty instructions retain the raw-audio request format and use the built-in prompt
unchanged.

Completion uses Azure Web PubSub serverless delivery. The API issues ten-minute,
user-scoped WebSocket URLs; the worker sends only the transcript identifier to the
validated Entra tenant/object identity. The Mac performs low-frequency reconciliation on launch,
wake, and reconnect. It fetches every missed item but automatically copies only
the newest unseen completion.

## macOS quick-transcription sequence

The direct Mac path optimizes time-to-clipboard. Audio is not written to Azure Blob
Storage and no queue message is created. Luna refinement is optional and enabled
by default. This sequence shows the upload path, which is used when live dictation
is off, unavailable, or cannot deliver a complete transcript.

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant Hotkey as Global hotkey
    participant HUD as Mac HUD
    participant Recorder as Local recorder
    participant API as Container Apps API
    participant Convert as FFmpeg conversion
    participant Speech as Foundry Speech<br/>MAI-Transcribe-2
    participant Luna as Foundry Chat<br/>Luna
    participant Blob as Private transcript blobs
    participant Table as Azure Table Storage
    participant Clipboard as macOS clipboard
    participant Target as Previously active app

    User->>Hotkey: Press configured shortcut<br/>or choose menu action
    Hotkey->>Target: Remember active app and cursor target
    Hotkey->>HUD: Open compact listening overlay
    HUD->>Recorder: Start 16 kHz mono M4A recording
    loop While listening
        Recorder-->>HUD: Current microphone level
        HUD-->>User: Animate sound bars
    end

    alt User cancels
        User->>HUD: Cancel
        HUD->>Recorder: Stop and delete local M4A
        Recorder-->>HUD: Recording discarded
    else User stops
        User->>HUD: Stop
        HUD->>Recorder: Stop and close microphone
        Recorder-->>HUD: Local M4A, session ID, duration
        Note over Recorder,HUD: Microphone is free before network processing starts
        HUD->>API: POST /v1/transcriptions<br/>Bearer token + M4A
        API->>Table: Create session in transcribing state
        API->>Convert: Convert M4A to temporary WAV
        Convert-->>API: 16 kHz mono PCM WAV
        API->>Speech: Transcribe with managed identity<br/>verbatim mode
        Speech-->>API: Raw transcript
        opt Refine with Luna is enabled
            API->>Blob: Save raw recovery checkpoint with expiry
            API->>Table: Mark session refining
            API->>Luna: Polish raw transcript
            Luna-->>API: Copy-ready Markdown
        end
        API->>Blob: Save complete Markdown
        API->>Table: Save expiry index, metadata and blob reference
        API->>Blob: Delete raw checkpoint after durable save
        API->>Table: Mark session completed
        API-->>HUD: 201 Created + saved transcript
        HUD->>HUD: Add to history; suppress later automatic delivery
        opt Ordinary dictation, still current, unchanged clipboard and eligible target
            HUD->>Clipboard: Copy and verify text
            opt Direct paste enabled and original field and selection verified
                HUD->>Target: Insert the recording's own text without reactivation
            end
        end
        HUD-->>User: Quiet success, clipboard hint or history action
        HUD->>Recorder: Delete local M4A
    end
```

Failures retain the Mac M4A and retry metadata in Application Support. The user
can retry after restart. The Mac checks for an existing result by session ID and
does not submit a second request for a session still being processed. Live text
retries use the original confirmed text, not a different audio format. Retries
go to history only. Failure to remove delivered audio is a cleanup issue, not a retry.
Refinement failures retain the raw checkpoint; persistence failures mark the
session `failed` with a stage-specific code rather than leaving it `refining`.
The synchronous response and clipboard delivery occur only after storage succeeds.

Every stopped recording owns an independent asynchronous request. The controller
tracks the number of requests in flight, while permitting one new active recording.
Only the current recording owns the HUD. Older failures are listed in the menu.
For requests using Luna, the client polls the session status to identify refinement.
Resizing preserves the panel's top-center anchor and keeps it on-screen.
The API also marks the returned transcript as refined, which keeps a sparkle badge
in macOS history and lets the app warn when an older backend does not confirm Luna.

Every capture owns its delivery context, including its order, initial pasteboard
change count and destination. Direct insertion requires Accessibility access and
is enabled by default. A newer capture or changed destination prevents insertion.
The history-only fallback does not steal focus or post Command-V to another app.
Routine local completion is silent; phone delivery remains separate.

The history menu starts at its content's intrinsic height and retains its history
area height while open, even as rows are deleted or the empty state appears. This
prevents the native menu window from repeatedly shrinking and leaving stale outlines
behind it. When the menu is reopened or other content changes size, an AppKit
background view fits the native window to its content and refreshes its shadow;
the menu stays anchored beneath the menu bar.

The wand action on a transcript row sends its ID to the authenticated
`POST /v1/transcripts/{id}/summarize` endpoint. The API reads that user's existing
Markdown transcript, calls the configured `gpt-6-sol` Foundry chat deployment with
the meeting-summary prompt, and persists the result as a distinct `meeting_summary`
record in the same private blob, metadata, and expiry stores. The summary carries
its source transcript ID and gets a fresh 48-hour expiry; the source is not modified
and can be deleted independently. Legacy rows without a kind remain transcripts.
Summaries have a separate icon and can be copied on demand, but reconciliation and
completion events never auto-copy or paste them over a transcription. The Mac
displays an inline error if processing fails and allows retry.

## Live dictation

Live dictation shows words while the user speaks and removes the audio upload from
the Stop path. It is on by default; users can turn it off in Mac Settings, and
operators can turn it off for every client with `dictation_stream_enabled = false`.
MAI-Transcribe-2-Streaming is in public preview without an SLA, so the upload path
remains complete and every recording keeps its local M4A until its transcript is saved.

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant Mac as Mac app
    participant API as Container Apps API<br/>WebSocket relay
    participant MAI as Foundry<br/>MAI-Transcribe-2-Streaming
    participant Luna as Foundry Chat<br/>Luna

    User->>Mac: Start recording
    Mac->>API: WS /v1/dictation/stream<br/>Entra bearer token, start_byte=0
    API->>MAI: Configure transcription session<br/>with managed identity
    API-->>Mac: ready
    loop While speaking
        Mac->>API: PCM16 frames, commit at pauses
        API->>MAI: Append and commit audio
        MAI-->>API: Provisional and completed text
        API-->>Mac: delta, intermediate, confirmed with byte_end
        Mac-->>User: Live words in the HUD
    end
    opt Connection ends
        Mac->>API: Reconnect with start_byte set to the last confirmed byte
        Mac->>API: Replay unconfirmed audio
    end
    User->>Mac: Stop
    Mac->>API: finish
    API-->>Mac: Remaining confirmed text, then done
    alt Complete, non-empty live transcript
        Mac->>API: POST /v1/dictation/transcripts<br/>text only
        opt Refine with Luna is enabled
            API->>Luna: Polish the streamed text
            Luna-->>API: Copy-ready Markdown
        end
        API-->>Mac: 201 Created + saved transcript
    else Live transcript unavailable or incomplete
        Mac->>API: POST /v1/transcriptions<br/>M4A upload
    end
```

The Mac records with `AVAudioEngine`. Each buffer is written to the local M4A and
converted to 16 kHz mono PCM16 for `DictationStreamSession` in VoicePromptKit. The
session authenticates the WebSocket upgrade with the user's Entra bearer token. The
API relays audio to `wss://<resource>.services.ai.azure.com/mai/v1/realtime?intent=transcription`
with its managed identity, so Foundry credentials never reach the Mac. The relay
neither stores nor logs audio or transcript text; its logs contain only sanitized
error codes and HTTP statuses.

The relay protocol, version 1, uses `/v1/dictation/stream?language=auto&start_byte=0`:

| Direction | Message | Meaning |
|-----------|---------|---------|
| API to Mac | `ready` with `start_byte` and `protocol` | The upstream session is configured; audio may flow. |
| API to Mac | `error` with `code`, then close | `unauthorized` (4401), `invalid_request` (4400), `too_many_requests` (4429), `unavailable` (4503), or `stream_failed` (1011). |
| Mac to API | Binary frame | Up to 16 KiB of 16 kHz mono PCM16 little-endian audio. |
| Mac to API | `{"type": "commit"}` | Ends a segment. The API pads segments shorter than 100 ms with silence. |
| Mac to API | `{"type": "finish"}` | Commits the remainder and requests `done`. |
| API to Mac | `delta`, `intermediate` | Provisional text that MAI may still revise. |
| API to Mac | `confirmed` with `item_id`, `byte_end`, and `text` | Final text for a segment, in commit order. |
| API to Mac | `done` with `byte_end`, then close 1000 | All committed audio is confirmed. |

The Mac commits after 400 ms of quiet once a segment holds at least 2 seconds of
audio, and after 30 seconds regardless. Byte positions are absolute offsets into the
recording's PCM, so each confirmed segment states exactly which audio it covers.

Connections can end during long recordings. Networks change, Container Apps ingress
documents a 240-second request timeout, and MAI sessions last at most an hour, so
the API ends each connection after 55 minutes and the Mac reconnects proactively
after 50. After a transient failure, the Mac waits 2 seconds, reconnects with
`start_byte` set to the last confirmed byte, and replays the unconfirmed audio it
still holds. Confirmed words are kept; provisional words are rebuilt.

`unauthorized`, `forbidden`, `unavailable`, and `invalid_request` are permanent. The
Mac stops streaming, the HUD indicates transcription after Stop, and Stop uploads
the recording without waiting. The API reports `unavailable` when live dictation is
disabled, and when MAI refuses session setup with an HTTP 4xx handshake status other
than 408 or 429 or with an error event. A missing role or deployment therefore does
not delay every Stop. Backends without live dictation reject the WebSocket upgrade
with HTTP 403, which the Mac reports as `forbidden`. `too_many_requests`,
`stream_failed`, and network failures are retried.

At Stop, the Mac closes the microphone, sends `finish`, and waits until every
captured byte is confirmed. It falls back to the upload after 10 seconds without
progress or 90 seconds in total. A complete, non-empty transcript is posted as JSON
to `POST /v1/dictation/transcripts` with the session ID, text, locale, and refinement
choice. The API saves it through the same path as an uploaded recording, including
the checkpoint of the raw text before optional Luna refinement, and returns the
saved transcript. If that request fails, the app shows the error and keeps the M4A
on disk, as it does when an upload fails.

Each API replica relays at most four concurrent streams
(`VOICEPROMPT_DICTATION_STREAM_MAX_SESSIONS`); additional connections receive
`too_many_requests` and retry. With the API's two-replica maximum, eight recordings
can stream at once. Keeping one replica warm with `api_min_replicas = 1` prevents a
cold start from delaying the first live words.

## iOS-to-Mac detailed sequence

The iOS path prioritizes durable long recordings and refined output. It transcribes
segments as they arrive, but final completion waits until every expected segment is
present and the assembled text has passed through the cleanup model.

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant IOS as iOS app
    participant Queue as Durable local upload queue
    participant API as Container Apps API
    participant Blob as Private Blob Storage
    participant Work as Azure Queue
    participant Worker as Container Apps worker job
    participant Speech as Foundry Speech<br/>MAI-Transcribe-2
    participant Segments as Segment text storage
    participant Cleanup as Foundry cleanup model
    participant Table as Transcript Table Storage
    participant PubSub as Azure Web PubSub
    participant Mac as macOS menu-bar app
    participant Clipboard as macOS clipboard
    participant Notification as macOS notification

    User->>IOS: Start recording
    IOS->>IOS: Create session UUID immediately
    loop Every 30 seconds
        IOS->>IOS: Finish M4A chunk and calculate SHA-256
        IOS->>Queue: Persist chunk metadata and local file
    end
    User->>IOS: Stop recording
    IOS->>Queue: Persist final chunk and expected count

    IOS->>API: POST /v1/sessions
    loop Each pending chunk
        Queue->>API: Idempotent PUT chunk + checksum
        API->>Blob: Store private audio chunk
        API->>Work: Enqueue transcribe message
        API-->>Queue: Chunk accepted
        Queue->>Queue: Delete acknowledged local file

        Work->>Worker: Start/scale worker execution
        Worker->>Blob: Read audio chunk
        Worker->>Speech: Convert to WAV and transcribe
        Speech-->>Worker: Verbatim segment text
        Worker->>Segments: Save segment text idempotently
        Worker->>Blob: Delete processed audio chunk
    end

    IOS->>API: POST /v1/sessions/{id}/complete
    API->>Work: Enqueue finalize message
    Work->>Worker: Finalize session
    Worker->>Segments: Load every expected segment
    alt A segment is still processing
        Worker->>Work: Requeue finalize with bounded retry
    else All segments are ready
        Worker->>Worker: Remove deterministic boundary overlap
        Worker->>Cleanup: Refine assembled transcript
        Cleanup-->>Worker: Copy-ready Markdown
        Worker->>Blob: Store complete Markdown
        Worker->>Table: Store metadata, blob reference and 48-hour expiry
        Worker->>Segments: Delete intermediate raw segment text
        Worker->>Table: Mark session completed
        Worker->>PubSub: Send transcript ID to authenticated user
        PubSub-->>Mac: transcript.completed event
        Mac->>API: GET /v1/transcripts/{id}
        API->>Table: Read owned transcript metadata
        Table-->>API: Private blob reference
        API->>Blob: Read Markdown
        Blob-->>API: Markdown transcript
        API-->>Mac: Transcript
        Mac->>Clipboard: Copy exactly once
        Mac->>Notification: Post completion notification
    end
```

Web PubSub carries only the transcript identifier, never transcript text. The Mac
uses its own Entra access token to retrieve the record, and the API rechecks
ownership. If the socket is disconnected or an event is lost, the Mac reconciles
the last 48 hours on launch, wake, reconnect, manual sync, and its low-frequency
poll. It fetches all missed records but automatically copies only the newest unseen
completion.

## State and processing

The explicit state path is `created -> uploading -> transcribing -> refining ->
completed`, with `failed` preserving an actionable error code. Blob names and
Table partitions contain a one-way subject hash. Queue messages contain only owner,
session, sequence, and work kind identifiers.

Transcription starts as each segment arrives. Segment text is idempotently stored,
the audio Blob is then deleted, and finalization waits for every sequence. Assembly
removes deterministic boundary overlap. The full raw text is refined once and
deleted immediately after the cleaned transcript is durable. Transcript expiry is
enforced by hourly cleanup at 48 hours; a one-day Blob lifecycle rule is a safety
net for abandoned audio.

## Transcript storage and recovery

Table Storage contains session state, transcript metadata and expiry indexes,
not new full transcript bodies. Azure limits each string property to 64 KiB
in UTF-16, so storing the complete Markdown in a table payload fails for long
recordings. New transcript metadata retains the existing JSON `payload` without
`markdown` and adds a `blob_name` reference.

The private `transcripts` blob container holds UTF-8 Markdown at
`completed/<owner-hash>/<transcript-id>.md`. Its blobs also carry session ID,
transcript ID and expiry metadata for recovery if the table write fails.
History listing reads only table metadata; fetching one transcript validates
ownership through its table partition before downloading the body. Legacy rows
with embedded Markdown remain readable, listable, deletable and expirable;
there is no destructive migration and no client API contract change.

For Mac refinement, the raw transcript is first saved as a JSON checkpoint at
`checkpoints/<owner-hash>/<session-id>/<checkpoint-id>.json` in the same private
container. Each attempt has its own checkpoint so expiry of an earlier failed
attempt cannot delete newer recovery text. Checkpoints do not appear as completed
history or trigger clipboard delivery. Successful saves remove their checkpoint;
failed attempts retain it for the configured transcript lifetime (48 hours by
default). iOS already retains its individual raw segments until final storage
succeeds.

Content is written before its expiry index, then the completed-history metadata
is published last. This keeps model output recoverable during table outages and
avoids publishing a history entry without its content. These writes are not a
cross-service transaction: an interrupted write can leave an orphan blob. An
independent transcript-container lifecycle rule removes such orphans after at
least the configured retention duration, rounded up to whole days. It is separate
from the audio container's one-day policy.

Explicit deletion removes both the body and the metadata. Hourly expiry cleanup
does the same for transcripts and removes expired checkpoints. Storage errors
leave expiry entries in place and fail the cleanup run so deletion can be retried.
Azure Blob soft-delete protection can retain deleted content for its configured
additional recovery window (one day in this infrastructure); lifecycle execution
is asynchronous, not an exact deletion deadline.

## Identity and network

Clients use Microsoft Entra ID Authorization Code with PKCE through the system
browser. They request a delegated API scope and keep refresh credentials in
Keychain. The backend accepts Entra access tokens only after signature, exact
tenant, issuer, audience, expiry, object ID, delegated scope, and allow-list
validation. Resource ownership is checked on every operation.

Azure workloads use a user-assigned Managed Identity. Storage shared-key access and
public networking are disabled. Blob, Queue, and Table use private endpoints and
linked private DNS zones inside the Container Apps VNet. Web PubSub remains public
only as the selected authenticated client-notification endpoint and has local auth
disabled. RBAC grants only AcrPull on the registry, Storage Blob/Queue/Table Data
Contributor, Web PubSub Service Owner, Cognitive Services Speech User, and Cognitive
Services OpenAI User. Live dictation also needs the broader Cognitive Services User
role, because MAI realtime transcription requires a data action that the Speech and
OpenAI roles lack. That role can also list account keys, so Terraform grants it only
when `grant_cognitive_services_user` is enabled.

Microsoft Foundry deployments are external inputs so Terraform cannot accidentally
create a model deployment. The speech deployment must be selected after evaluating
available speech-capable models against the Czech fixture. Cleanup defaults to the
existing `gpt-5.6-luna` deployment and should be changed to Terra only if the
quality gate fails. Live dictation uses a separate MAI-Transcribe-2-Streaming
deployment on the same Foundry resource unless `dictation_stream_endpoint` names
another one.

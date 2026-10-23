# VoicePrompt

VoicePrompt privately converts long Czech/mixed-English voice notes into polished,
copy-ready Markdown. The monorepo contains native iOS and macOS apps, a shared
Swift package, a FastAPI backend, and private Azure infrastructure.

## Layout

- `Apple/VoicePromptIOS` — immediate local recording, 30-second AAC/M4A segments,
  resilient upload queue, background-audio capability, hold-to-talk and start/stop UI.
- `Apple/VoicePromptMac` — Dockless menu-bar app, live dictation HUD, Web PubSub
  completion listener, exactly-once clipboard delivery, native notification, and
  48-hour history.
- `Packages/VoicePromptKit` — versioned models, API client, Keychain storage, retries,
  and durable upload metadata.
- `backend` — authenticated FastAPI API, idempotent worker, retention job, Foundry
  speech/refinement client, and Managed Identity Azure adapters.
- `infrastructure` — Terraform for VNet-integrated Container Apps, private Storage,
  private DNS, Managed Identity/RBAC, Web PubSub, and telemetry.
- `api/openapi.json` — committed API contract.

## Guided deployment and installation

The recommended installation path is the repository's Copilot deployment skill.
After cloning the repository, open it with GitHub Copilot and enter:

```text
/deployment-helper go
```

The helper first asks whether you want the macOS app and backend only, or also
want the optional iOS app. It then checks prerequisites, configures Entra and the
Foundry connection, prepares and applies the Azure infrastructure with your
approval, deploys and verifies the backend, and builds and installs the macOS
menu-bar app.

You should already be signed in to Azure with resource-creation, role-assignment,
and app-registration permissions. Interactive sign-in, admin consent, Terraform
plan approval, Foundry model availability, and macOS privacy permissions remain
under your control. See the
[complete setup guide](docs/configuration.md#recommended-copilot-assisted-setup)
for prerequisites, the manual alternative, and troubleshooting.

## Data flows

VoicePrompt has two transcription paths. The Mac path prioritizes immediate
delivery with optional Luna refinement, while the iOS path supports long,
resilient recordings and produces refined Markdown.

### Mac quick transcription

Press the configurable global shortcut—**Shift-Command-Space** by default—or choose
**Start Quick Transcription** from the menu-bar panel. Stopping releases the
microphone before the authenticated request begins, so another recording can start
while earlier audio is transcribing. Cancel deletes the local recording without
sending it.

Recording starts with a minimized HUD showing a 17-bar, audio-reactive waveform,
icon-labeled **Refine with Luna** and **Meeting helper** switches, and a small
**Stop** button. Meeting helper is off by default. Click the waveform to expand it to the
full HUD, which adds an elapsed **MM:SS** timer, **Cancel**, and a minimize control.
Both switches stay visible in both layouts; hover over either icon to see what it does.
Drag the dotted grip to move the HUD, including while minimized. When expanded,
drag the bottom-right resize handle to resize the whole HUD and give meeting decisions,
actions, and open questions more room. Your chosen size is retained when you minimize
and reopen the HUD.
Use the menu-bar icon button in the compact HUD to hide it while recording continues,
then choose **Show Recording HUD** in the menu-bar menu to restore it. Both actions
take effect immediately without waiting for transcription or Meeting helper updates.
The timer tracks
recorded audio from the beginning and keeps counting while minimized. Processing
and errors automatically use the expanded HUD.

With **Show live transcription while recording** enabled in Settings (the default),
words appear while you speak. The Mac streams 16 kHz PCM audio through the API's
authenticated WebSocket relay to MAI-Transcribe-2-Streaming, a public-preview model.
The minimized HUD widens to show the latest words, and the expanded HUD shows the
full transcript as it scrolls. Stop saves the confirmed live text with
`POST /v1/dictation/transcripts`, applying the same optional Luna refinement, without
uploading the audio. If live dictation is off, unavailable, or refused, or the live
transcript is incomplete or empty, Stop uploads the local recording as before.

When **Meeting helper** is enabled, the Mac keeps running meeting minutes: every
decision, action item, and open question has a stable ID (`D1`, `A1`, `Q1`) and a
status. After a finished sentence (at most every 10 seconds) or about 20 seconds of
unpunctuated speech, it sends `POST /v1/meeting/analyze` the newly confirmed text,
the last 15 minutes of transcript, a Luna-written summary of anything older, the
current items, and items you deleted. Luna answers with operations: add an item,
refine one, or resolve one as answered, done, or superseded. Analyses run one at a time
and independently of the live audio stream, so each sees the minutes the previous one
produced. The expanded HUD groups items into a scrollable area, lists open items first,
and briefly highlights new or changed rows; the minimized HUD shows a badge when items
change. The helper header copies the minutes to the clipboard as grouped Markdown, with
action items as checkboxes, and each row has an immediate delete action; deleted items
are not suggested again. Analysis failures stay inline in the helper section and never
interrupt streaming transcription. The API does not persist meeting text or items.

```mermaid
flowchart LR
    Start["Configured shortcut<br/>or menu action"] --> Record["Record M4A locally"]
    Record -.->|"Live transcription on"| Live["WebSocket relay to<br/>MAI-Transcribe-2-Streaming"]
    Live -.-> Words["Live words in HUD"]
    Words -.->|"Meeting helper on"| Analyze["New text + 15-min window + summary + items<br/>POST /v1/meeting/analyze"]
    Analyze -.-> HelperLuna["GPT-5.6 Luna"]
    HelperLuna -.-> Insights["Add, refine, or resolve<br/>decisions, actions, questions"]
    Record --> Stop{"Stop or cancel?"}
    Stop -->|Cancel| Delete["Delete local audio"]
    Stop -->|Stop| Complete{"Complete live<br/>transcript?"}
    Complete -->|Yes| Text["POST /v1/dictation/transcripts<br/>text only"]
    Complete -->|No| API["POST /v1/transcriptions<br/>M4A upload"]
    API --> MAI["MAI-Transcribe-2"]
    MAI --> Choice{"Refine enabled?"}
    Text --> Choice
    Choice -->|Yes| Luna["GPT-5.6 Luna"]
    Choice -->|No| Store["Store private transcript blob<br/>+ Table metadata; 48-hour expiry"]
    Luna --> Store
    Store --> Response["Return transcript"]
    Response --> Clipboard["Copy to clipboard"]
    Clipboard --> Paste["Paste at saved cursor<br/>when enabled"]
    Response --> Notice["macOS notification"]
```

The direct Mac request does not upload audio to Blob Storage. The API temporarily converts
the request audio to WAV, sends it to the Foundry Speech endpoint, and optionally
runs Luna with the built-in prompt plus the user's Mac-specific instructions.
Live audio passes through the relay to Foundry and is neither stored nor logged.
The resulting text is stored in private Blob Storage, with small metadata and a
blob reference in Table Storage, and returned in the same HTTP
response. Raw text is checkpointed before Luna runs so a refinement or final-save
failure does not discard the transcription. Failed Mac recordings remain in
`~/Library/Application Support/VoicePrompt/QuickRecordings/`; the error includes
the saved path. Audio is deleted only after a successful response with any requested
refinement confirmed, or when the user cancels an active recording.

The successful response triggers clipboard delivery and, by default, inserts the
text at the cursor in the app that was active when recording started. Direct paste
can be disabled in Mac settings. Web PubSub is not required for this immediate path.

In the Mac history menu, the wand button beside a transcript's trash button calls
`POST /v1/transcripts/{id}/summarize`. The existing `gpt-6-sol` Foundry deployment
produces short Markdown bullets for meeting topics, unanswered questions, and tasks.
The response is saved as a separate, 48-hour cloud history row with a meeting-summary
icon; the original transcript remains unchanged. Click the new row to copy its full
summary. Unlike a new transcription, it is not automatically copied or pasted.

### iOS recording to Mac delivery

```mermaid
flowchart LR
    IOS["iOS records<br/>30-second M4A chunks"] --> Upload["Authenticated,<br/>resumable upload"]
    Upload --> Storage["Private Blob Storage"]
    Storage --> Worker["Container Apps worker"]
    Worker --> MAI["MAI-Transcribe-2"]
    MAI --> Refine["Stitch + refine Markdown"]
    Refine --> Content["Private transcript blob"]
    Content --> Table["Store metadata + blob reference<br/>48-hour expiry"]
    Table --> PubSub["Web PubSub sends<br/>transcript ID"]
    PubSub --> Mac["Mac downloads transcript"]
    Mac --> Clipboard["Copy to clipboard"]
    Mac --> Notice["macOS notification"]
```

If the Mac misses a Web PubSub event, it reconciles transcript history on launch,
wake, reconnect, and periodic polling. See
[Architecture decisions](docs/architecture.md) for detailed sequence diagrams,
state transitions, storage cleanup, and notification behavior.

## Local validation

```bash
python3 -m venv .venv
.venv/bin/pip install -e 'backend[test]'
.venv/bin/pytest backend/tests
.venv/bin/python scripts/export-openapi.py
(cd Packages/VoicePromptKit && swift test)
docker build -t voiceprompt:local backend
```

On macOS, install XcodeGen, run `make apple-project`, then build the iOS simulator
and macOS schemes in `Apple/VoicePrompt.xcodeproj`.
For a guided backend deployment and menu-bar app installation, use
`/deployment-helper go`. For only the local app build, see
[Local Mac installation](docs/configuration.md#local-mac-installation).

Development authentication is disabled by default. For local-only API work, copy
`backend/.env.example`, leave Azure resource fields empty, and explicitly set
`VOICEPROMPT_ALLOW_DEVELOPMENT_AUTH=true`; a development credential prefixed with
`dev:` is then accepted. Never enable this setting in a deployed environment.

See `docs/architecture.md`, `docs/configuration.md`, and `docs/validation.md`.

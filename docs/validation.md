# Validation record

Validated in the repository's Linux cloud environment:

- Python 3.12 backend unit, authentication, ownership, finalization, idempotency,
  stitching, retention, contract, and mocked local end-to-end tests.
- Swift 6.3 shared package build and tests.
- Terraform provider initialization, formatting, and static validation.
- OpenAPI generation and container image build.

Not executable in this environment:

- Xcode, iOS Simulator, native macOS build, archive, `.ipa`, `.app`, and `.dmg`
  because the runner is Linux and has no Xcode.
- Azure discovery, plan/apply, smoke tests, or model evaluation because Azure CLI
  has no authenticated account.
- Entra sign-in because the API and native client app registrations do not exist.
- Signing/notarization because Apple credentials are unavailable.
- Lock-screen/background recording and a 20-minute physical-device recording,
  which must be verified on a real registered iPhone and must not be inferred from
  simulator tests.

Never expect recording to continue after force-quit or operating-system termination.

## Mac dictation acceptance checks

Run `make apple-project`, then:

```bash
xcodebuild -project Apple/VoicePrompt.xcodeproj -scheme VoicePromptMac \
  -destination 'platform=macOS' CODE_SIGN_IDENTITY=- test
```

Run `build-for-testing` instead of `test` to compile without launching windows.
The Xcode test host does not start the production account sync, read the login
Keychain or register a shortcut. Test audio belongs in the system temporary
directory, not the checkout. Do not authorize login Keychain or Documents
access on behalf of a test build.

Use a test account, non-sensitive recordings and disposable documents for the
following checks on a Mac. Automated tests use simulated inputs and cannot
establish the behavior of real devices, Accessibility clients or the service.

1. Sign out, try the shortcut, then sign in. Check microphone denial and the
   System Settings action. Without Accessibility permission verify clipboard-only
   delivery. Try a conflicting shortcut, a held shortcut and menu-only operation.
2. With a cursor in an editable field, start and stop using two presses and no
   clicks. Verify the first words, focus and silent insertion. Repeat with the HUD
   hidden. Check Stop in the menu, Escape in the detail view and explicit discard.
3. Stop A, start B immediately, and vary which completes first. Use two windows,
   two fields in one window, a changed selection and a closed target. Copy unrelated
   text or finish a phone recording mid-request. Check the destination, history and
   clipboard. No delayed insertions, overwritten manual copies or duplicate results.
4. Compare silence, a transient network outage, disabled streaming and disconnecting
   the microphone. Verify reconnection or Finish. Retry a failed job after restart;
   a failed cleanup must offer the file, not a second transcription.
5. During a meeting scroll back, resume following, delete and undo a row, and
   dictate a final action immediately before Stop. Start another dictation.
   Verify final vs partial notes, both copy actions and removal on deletion,
   sign-out and expiry. Compare HUD snapshots in both appearances, at screen
   edges, in full screen, and on an external display. Check keyboard navigation,
   VoiceOver, larger type, increased contrast and reduced motion/transparency.
6. Compare the previous and new builds on the same Mac, microphone, network and
   recordings. Measure shortcut to first captured sample, Stop to microphone
   release, and Stop to usable text in the destination or clipboard. Record sample
   count, median and p95 separately for live vs uploaded audio and Luna on vs off.
   A posted key event is not evidence of insertion. Do not log audio or text.

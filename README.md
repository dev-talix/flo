<p align="center">
  <img src="docs/images/flo-banner.png" alt="Flo: dictation that never leaves your Mac" width="720">
</p>

<p align="center">Push-to-talk dictation for Apple Silicon Macs. Fully on-device.</p>

<p align="center">
  <a href="https://flo.talix.app">flo.talix.app</a> ·
  <a href="https://github.com/dev-talix/flo/releases/latest">Download</a> ·
  <a href="SECURITY.md">Security</a>
</p>

Hold a key, speak, let go. Flo pastes the text into the focused app.
[WhisperKit](https://github.com/argmaxinc/WhisperKit) or Parakeet via
[FluidAudio](https://github.com/FluidInference/FluidAudio) transcribes on-device,
with optional cleanup by a local LLM. No audio leaves your Mac.

## Requirements

- Apple Silicon Mac (M1 or later). Intel isn't supported.
- macOS 14 or later. Apple Intelligence cleanup and command mode need macOS 26.
- About 2 GB for the model cache. Default Large v3 Turbo is about 1.5 GB.
- Internet on first launch only, to download the model.

## Install

Download `Flo-<version>.dmg` from the [releases page](../../releases)
and drag Flo to Applications. Builds are signed and notarized.

On first launch, grant two permissions:

1. **Microphone**, to record while you hold the key.
2. **Accessibility**, for the global hotkey and synthesized paste. The menubar
   warns until it's granted. No relaunch needed.

Model download and Core ML preparation can take a few minutes. Once Flo is
ready, try a sentence in the Setup Guide. A check appears when your dictated
text reaches the field. You can skip this step or reopen the guide from the menu.

Flo lives in the menubar and starts at login. Its dots form a still wave when
ready, move while you talk, and fill in while transcribing. Daily updates use
[Sparkle](https://sparkle-project.org); you can turn them off in Settings.
To uninstall, quit Flo, delete the app, and delete `~/Library/Application Support/LocalFlow/`.

Flo was LocalFlow before 1.8.0, then Walkie until 1.10.0.
[Upgrades](docs/development.md#app-naming-and-upgrades) keep settings, permissions, and data.

To check a download came from this repo's release workflow:

```bash
gh attestation verify Flo-<version>.dmg --repo dev-talix/flo
shasum -a 256 -c SHA256SUMS.txt   # attached to each release
```

## Using it

Hold **Right Option**, speak, release. **Escape** cancels before the text is ready.
Change the hotkey, speech model, microphone, and HUD theme in Settings.

For a **private dictation**, hold Shift first, then hold your dictation key.
A lock appears in the menu bar. Flo skips Recent Dictations, daily logs,
diagnostic recordings, personal voice clips and manual retry for this hold.
The destination app still receives the text.

Flo can insert text directly into native Mac text fields. In web editors
like T3 Code's chat box, Flo uses Command-V and restores your clipboard
unless you copied something else during the paste.

If you switch apps before delivery, Flo stops and offers **Copy Dictation**.
When your clipboard exceeds 25 MiB, Flo can type a single line directly
without replacing the clipboard. For multiline text, voice edits or a
clipboard change during the read, Flo offers to copy the result instead.
Declining leaves your clipboard intact and discards any private result.

- **Live transcript.** A panel above the HUD previews recent speech, starting after
  about a second of captured audio and refreshing as recognition finishes. It keeps
  updating without a pause. This text is raw; Flo pastes the final text after release.
- **Formatting.** Long pauses start paragraphs; "first... second..." makes
  numbered lists. Say "new line", "new paragraph", "bullet point", "numbered
  list", or "thumbs up emoji". Commands apply even mid-sentence. Enable
  **Literal formatting** in Settings to keep command phrases as text and disable
  automatic numbered lists.
- **Vocabulary and corrections.** Add names and jargon in Settings. Whisper is
  biased toward them; Parakeet replaces near misses when the audio matches.
  In **Settings > History**, click **Edit** beside a recent dictation. Fix
  a name like "get hub" to "GitHub" and click **Save**. Review proposed
  corrections and choose **Save and Learn** or **Save Only**. This updates
  the recent item. Your original daily log and pasted text stay as they were.
  You can also copy an edit and choose **Fix Last Dictation...** in the menu.
- **Snippets.** Say a trigger phrase and it's replaced with saved text.
- **History.** Flo saves daily Markdown files under
  `~/Library/Application Support/LocalFlow/History/` by default. In Settings >
  History, turn off logging or keep the last 7, 30 or 90 days. **Forever**
  is the default. After confirmation, Flo deletes expired logs immediately,
  on launch and when the day changes. Today counts as one day.
- **Retry.** Use the menu to retry up to three failed non-private dictations
  before you quit. Flo keeps this audio in memory.

### Cleanup (optional)

Cleanup strips fillers, fixes false starts, and adapts to the app: casual in
Slack, identifier-safe in editors. It's off by default because it adds latency.
It uses Apple Intelligence when available, otherwise [Ollama](https://ollama.com)
with Superwhisper's [s1-mini](https://huggingface.co/superwhisper/s1-mini):

```bash
brew install ollama
brew services start ollama
./scripts/setup-s1-mini.sh   # also attached to each release
```

If the cleanup backend is down, Flo pastes the raw transcript.

### Command mode

Hold the command key and ask to rewrite selected text: "make this shorter" or
"translate to Spanish". With no selection, Flo writes at the cursor. It uses Apple
Intelligence or a local Ollama instruct model, `gemma3:4b` by default.

## Privacy

There's no account, server, or telemetry. Flo's only network requests on its own
are model downloads and enabled update checks. The hotkey monitor sees modifier
keys only, never characters. Diagnostic recordings are off by default and stay local. See
[SECURITY.md](SECURITY.md) for details and how to report a vulnerability.

## Limitations

- Whisper models are English-only by default.
- In password fields, Flo types instead of pasting, and some apps
  ignore synthesized keystrokes. Escape doesn't work there either.
- Recordings stop at 5 minutes.

## Development

See [docs/development.md](docs/development.md) for builds, the local test channel,
diagnostics, and benchmarks. Feature notes live in [docs/flows](docs/flows).

See [Releases](docs/development.md#releases) for the release flow and required secrets.

## License

MIT. See [LICENSE](LICENSE).

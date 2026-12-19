# Contributing to Open Voice Cursor

Open Voice Cursor captures the main display and sends real macOS mouse and keyboard events. Contributions must preserve its safety guardrails, privacy boundaries, and offline testability.

## Development Setup

Requirements:

- macOS 14.0 or later
- Swift 5.10 or newer (built and tested with Swift 6.3 and 6.4; older versions are untested): Xcode Command Line Tools (`xcode-select --install`) are sufficient to build and package `Open Voice Cursor.app` (`swift build`, `Scripts/package.sh`); running the offline `XCTest` suite (`swift test`) requires a full Xcode installation selected via `xcode-select`.

Build and run the offline test suite from the repository root:

```sh
unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI
swift build
swift test
```

Package a local `Open Voice Cursor.app` bundle:

```sh
CODESIGN_IDENTITY=- Scripts/package.sh --skip-cli
```

`Scripts/package.sh` keeps `--skip-cli` compatibility for app-only builds. Setting `CODESIGN_IDENTITY=-` uses ad-hoc signing so local builds do not auto-select an existing `Apple Development` or `Developer ID Application` certificate from your keychain. Without `CODESIGN_IDENTITY`, the script auto-detects a valid `SkySteer Local Development`, `Apple Development`, or `Developer ID Application` certificate before falling back to `-`. Packaging verifies the plist and signature, not the UI.

Unit tests in `swift test` must stay offline: use fake screens, fake models, and fake input sinks. Never capture a real desktop, call external APIs, or inject OS events during `swift build` or `swift test`. Live provider smoke tests must stay opt-in behind environment variables.

## Architecture Focus

Open Voice Cursor focuses on a single native macOS menu-bar app built around `LiveBrain`, OpenAI Responses tasks, and OpenAI Realtime voice transcription. There is no CLI or offline demo product to expand, while `Scripts/package.sh` keeps `--skip-cli` compatibility.

`Package.swift` uses Apple frameworks and the Swift standard library only. Open an issue before proposing any external Swift dependency.

## Branch Naming

Use short, lowercase, hyphen-separated branch names:

- `feat/<short-description>`
- `fix/<short-description>`
- `perf/<short-description>`
- `refactor/<short-description>`
- `test/<short-description>`
- `docs/<short-description>`
- `chore/<short-description>`

## Commit Messages

Follow [Conventional Commits](https://www.conventionalcommits.org/) in English:

```text
<type>(<scope>): <subject>

[optional body explaining why the change is needed]

[optional footer, e.g. BREAKING CHANGE: <description>]
```

Allowed types: `feat`, `fix`, `perf`, `refactor`, `test`, `docs`, `build`, `ci`, `chore`.

Allowed scopes:

- `live`: `Sources/LiveBrain` and `Tests/LiveBrainTests`
- `app`: `Sources/SkySteerApp`, `Tests/AppTests`, and `Support/`
- `mac`: `Sources/MacDesktop` and `Tests/MacTests`
- `providers`: `Sources/Providers` and `Tests/ProviderTests`
- `core`: `Sources/SkySteerCore` and `Tests/CoreTests`
- `scripts`: `Scripts/`
- `docs`: documentation, templates, changelog, and repository metadata

Formatting rules:

- Write commit messages in English.
- Use imperative mood in `<subject>`, lowercase start, no trailing period, at most 72 characters.
- Do not include internal ticket IDs, local user paths, or non-English text.

## Safety and Privacy Red Lines

Pull requests that violate any of the following will not be merged:

1. **No secrets or private data.** Never commit API keys, tokens, user paths, private logs, real screenshots, audio, transcripts, or task content into code, fixtures, tests, or git history.
2. **No weakening safety checks.** Keep blocked apps (script editors, password managers, system authentication dialogs), blocked key chords, password-field checks, and target/focus/pixel checks intact. A target that cannot be read is not refused, so do not weaken what is still known about it.
3. **Preserve explicit Execute consent and takeover.** Only the user's press of **Start Now** starts real input. Stop, takeover, speech, new words and the end of a session must invalidate pending input, including late callbacks, and release a held button. Before the first task, the takeover listener must observe one user mouse or keyboard event. During a task, only `Esc` pauses execution (clicks, drags, scrolls, other key presses and mouse movement do not). Standard hands-free and hold-to-talk wait for the complete spoken sentence. Only the experimental GPT-Live hands-free modes may begin acting on a complete independent instruction while later words are still arriving. An incomplete fragment must not run, and nothing sent is repeated by itself.
4. **No remote telemetry.** Trace logs in `~/Library/Logs/SkySteer/` may store timings, action names, counts, fixed reason codes, and the build revision only. Task content such as screenshots, transcripts, replies, commands, answers, and notes may only be written to the opt-in, off-by-default local session recording in `~/Library/Logs/SkySteer/recordings/`. Keep keys and audio out of every file.
5. **English public surface.** Code, comments, UI copy, logs, tests, and docs must be in clear English. Test inputs may use other languages where that is what they test. Do not add word lists or language checks to decide what the user means; that is the model's job.

## Pull Request Checklist

Before opening a PR:

- Rebase on or merge the latest `main`.
- Confirm `swift build`, `swift test`, and `CODESIGN_IDENTITY=- Scripts/package.sh --skip-cli` pass offline.
- Keep diffs focused and complete the PR template.
- Update [CHANGELOG.md](CHANGELOG.md) under `## [Unreleased]` for user-visible changes.

## License and Code of Conduct

Contributions are licensed under the [MIT License](LICENSE). Participation is governed by the [Code of Conduct](CODE_OF_CONDUCT.md).

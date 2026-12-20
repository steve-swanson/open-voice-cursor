# Security Policy

Open Voice Cursor captures your main display and, once you choose **Start Now**, sends real mouse and keyboard input on macOS. Treat it with the same care as any privileged automation tool.

## Reporting a Vulnerability

**Do not publish vulnerability details in a public issue.**

- If GitHub Private Vulnerability Reporting is enabled on this repository, open a private security advisory under the **Security** tab.
- Otherwise, use a private contact listed on the organization or maintainer profile.
- If no private contact is listed, open a public issue asking only for a private contact channel and do not include exploit details, logs, or reproduction steps.

Once you have a private channel, share reproduction steps, the commit SHA, your macOS version, and the expected impact. Never send API keys, private screenshots, or real user logs.

## Release Status

Open Voice Cursor is pre-release. Each [GitHub Release](https://github.com/voice-cursor/open-voice-cursor/releases) has a disk image signed with a Developer ID and notarized by Apple, with its SHA-256 in the release notes. You can also build from source on `main`.

## Threat Model and Known Limits

Open Voice Cursor uses defense-in-depth guardrails to reduce accidental or adversarial actions. It is not a hardened OS sandbox.

### macOS Permissions

- **Screen Recording**: captures the main display during an active session, including notifications and background windows. Screenshots are sent to your chosen model provider (`api.openai.com`, or `http://127.0.0.1:<port>/v1/chat/completions` for **Local model**) while a task runs, even when a blocked app is visible on screen. With OpenAI, a request that starts its context over also sends up to three earlier screenshots of the same task again, never one taken while a blocked app was in front; **Local model** sends only the current screenshot.
- **Accessibility**: used to inspect UI targets (such as password fields), to compare typed text with the field it went to, and to synthesize input. Revoking it ends Execute; you can do so anytime in **System Settings → Privacy & Security → Accessibility**.
- **Takeover and the talk key** (also Accessibility, no Input Monitoring): an event tap hands every mouse and keyboard event on unchanged and only looks at its kind. Before the first task, the listener must observe one user mouse or keyboard event to confirm it is active. During a task, ordinary mouse movement does not pause execution; only `Esc` pauses it, wherever it is pressed. Clicks, drags, scrolls and other key presses do not. The same listener notices the talk key, Right Command unless you change it, which does not pause a task either. With hands-free off, input is on hold while it is held. Only the kind of input is logged, never keys or positions.
- **Microphone**: optional and available with OpenAI. Audio streams to `api.openai.com` for realtime transcription. Hold-to-talk sends sound only while the talk key is held and can send language and open-app hints. If microphone access is already granted, the silent hold-to-talk connection can open when Execute starts. A session starts with hands-free off. While hands-free is on, one microphone stream sends audio continuously. Standard uses GPT-Transcribe and waits for whole sentences. The optional Live modes use GPT-Live 1.2 or GPT-Live Transcribe at Minimal delay and send transcript and recent context to the Responses boundary models with storage off. Decisions in the specified GPT-Live 1.2 mode can suggest earlier checks. A boundary can start real input while speech continues, and later corrections cannot recall input already sent.
- **Early plan preparation**: a separate, off-by-default OpenAI setting for explicitly started Live Talk. It can submit verbatim partial transcripts and extra main-display images to the configured OpenAI planner with storage off before boundary confirmation, including words that never become instructions. Extra requests may be billed. A reply is eligible for reuse only after exact confirmation and matching request, screen and focus checks. Input still uses the ordinary takeover and target checks. Session recording disables preparation. [Privacy and request limits](docs/privacy-and-safety.md)

### Prompt Injection and Untrusted Screen Content

- Vision models cannot reliably separate user instructions from text shown inside web pages, emails, documents, or chat messages.
- Hardcoded checks block listed apps (script editors, Keychain, password managers, system authentication dialogs), recognized password fields, and the log out and lock screen shortcuts (`cmd+shift+q`, `cmd+opt+shift+q`, `ctrl+cmd+q`). Other key chords are sent as the model asks. Targets and fields that Accessibility cannot read are not refused: Open Voice Cursor clicks and types there without knowing what they are. In an app without Accessibility a password field cannot be recognized unless secure input is on, so Open Voice Cursor may click it or type into it.
- **Terminals are not blocked.** The model can open a terminal and run commands with your account's rights, also when text on the screen misled it into doing so.
- **There is no approval step.** Sending, deleting, buying, dragging and changing System Settings run directly once Execute is on. Nothing local recognizes risky actions.
- Stopping a task by voice or text depends on transcription and on the model's understanding. Standard voice holds input locally from the start of speech. GPT-Live holds nothing for silence or partial words and can act as soon as it classifies a complete instruction. Use `Esc` to pause or **Stop** to end the task. Both end the GPT-Live stream and discard pending speech.
- **Known limits**: a short time-of-check-to-time-of-use (TOCTOU) gap exists between final pre-click verification and macOS delivering the synthetic `CGEvent`.

### Credentials and Data Boundaries

- A pasted OpenAI API key that passes **Check Model** is saved in your login Keychain as a generic password, readable only while the Mac is unlocked and never synced to other devices, and is filled in again at the next launch. A key that fails the check is not saved. If no key is pasted, Open Voice Cursor falls back to `OPENAI_API_KEY` from its launch environment (`Scripts/try.sh` explicitly unsets it); that key is never saved. Changing the key, model or speed ends the session. Changing the model keeps the key. **Forget Key** empties the key field, removes the saved key from the Keychain and ends the session, but a key from the launch environment stays available until you quit. Open Voice Cursor writes keys nowhere else and does not claim to erase them securely from memory.
- Open Voice Cursor has no remote telemetry. Local trace logs stay in `~/Library/Logs/SkySteer/` and record timings, action names, counts, fixed reason codes, and the packaged build commit only — never API keys, screenshots, audio, transcripts, or task content.
- **Record Sessions for Review** in the menu bar is off by default. Once turned on it stays on, also after a restart, until you turn it off, and a small red dot marks the cloud icon on the capsule while a session is open. Recordings are never uploaded. While enabled, subsequent tasks write local review recordings under `~/Library/Logs/SkySteer/recordings/<session>/` (`0700` directories, `0600` files) containing typed or transcribed instructions, the exact JPEG screenshots uploaded per request (about 170 KB each, plus any full-resolution `inspect` crop; an earlier screenshot sent again is the file already saved for it), raw model replies, commands with arguments and outcomes, notes, answers, and `ask_user` questions and replies — never audio, API keys, request headers, or environment variables. Even when typing into a password field is refused, the attempted text remains in `command.args.text` and `model_reply`, and any password you speak or type yourself stays in the recorded instruction text — do not type or speak passwords while recording is on. Delete recordings at any time by removing session folders or all of `~/Library/Logs/SkySteer/recordings/` (via **Show Recordings in Finder**).
- Requests sent to `api.openai.com` (synthetic model checks, connection warm-up, task turns, and Talk) are governed by OpenAI's data policies. When **Local model** is selected, Open Voice Cursor reads no OpenAI key, opens no OpenAI connection, refuses HTTP redirects, and sends screenshots and instructions directly to the server you chose on `http://127.0.0.1:<port>/v1/chat/completions`; because that server is external to Open Voice Cursor, Open Voice Cursor does not promise that data sent to it stays on your Mac.

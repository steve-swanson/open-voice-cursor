# Changelog

All notable changes to this project will be documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Fixed

- Live Talk shows why a target could not be found, accepts a spoken clarification, and keeps listening after a double-click or Finder Open shortcut brings up a safe window with an unverified result. The capsule keeps the outcome visible alongside microphone notices. Fresh instructions can run after the previous plan and its pending follow-ons are dropped.
- Live Talk gives delayed results a short window to appear, with up to two read-only checks before showing **Not Verified**. Queued instructions stay in order when the result is confirmed.
- Live Talk can recover from a changed target, window, or focus in the same app by replanning from a fresh screen. Earlier input stays recorded and later confirmed instructions keep their order.
- Minimal delay can keep listening after an idle fragment expires. The capsule shows when it is waiting for the existing transcript item to close and asks you to repeat speech from that item. A later instruction must be independently confirmed.
- Minimal delay recognizes sustained soft audio and can check for an independent instruction after a reconciled speech break. Live Talk distinguishes microphone activity without words from unresolved instructions. A capture or transport stall stops the active task and clears queued speech.

### Changed

- The app is now called Open Voice Cursor and the repository is `voice-cursor/open-voice-cursor`. It was developed as SkySteer; the bundle ID, executable name, Swift modules and the `~/Library/Logs/SkySteer` folder keep the old name, so existing permissions, saved keys and logs carry over.

### Added

- OpenAI **Hands-Free Speech** adds experimental **GPT-Live 1.2 without Decisions**, **GPT-Live 1.2 with Decisions**, and **GPT-Live Transcribe (Minimal delay)**. Each complete instruction can reach the planner as you keep speaking. Minimal delay can return partial text sooner with lower transcription accuracy. GPT-Transcribe stays the default. Esc, Stop, typing a new task, and ending the session drop the pending Live speech.
- Added **Prepare Plans Early** as a separate, off-by-default choice for all three GPT-Live modes. During Talk it can send partial transcripts and extra screen images to OpenAI before confirmation, with possible extra charges. Input still requires a confirmed instruction and passes the normal safety checks.

- Experimental **Local model** provider in **Connect a Model** alongside OpenAI: connects to a user-run OpenAI-compatible Chat Completions server fixed to `http://127.0.0.1:<port>/v1/chat/completions` (default port `8080`, 300 s timeout, no API key or `Authorization` header, `temperature: 0`, and `max_tokens` cap). **Check Model** automatically detects whether the local model answers in image pixels or 0–1000 normalized coordinates in a single request (using a marker positioned so both readings cannot overlap, skipping prose and `<think>` text the same way a task turn does, and cancelling an in-flight check when another check starts or settings change), with no user-facing Coordinates picker. Local mode never reads an OpenAI key or opens an OpenAI connection, keeps voice off (typing only), skips warm-up and `TierMemory`, sends only the current screenshot, executes one buffered command per turn from the local subset (`click`, `key`, `type`, `wait`, `done`, `finish`, `ask_user`, `cancel_current_task`), and limits tasks to 40 turns. Settings persist under `provider`, `localPort`, and `localModel`; the detected coordinate unit is stored under `localCoordinates` only for the verified model and cleared whenever provider, port, or model changes.
- `LiveBrain` captures the main display with ScreenCaptureKit, sends task requests and connection warm-ups to OpenAI, checks targets on screen before acting, and keeps a local task history.
- `MacDesktop` handles macOS permissions, takeover monitoring, and real mouse and keyboard input through `CGEvent`.
- `Providers` handles OpenAI model verification, warm-up throttling, and OpenAI Realtime voice transcription.
- Native macOS menu-bar app (`SkySteerApp`) with Connect OpenAI setup, explicit start of Execute, floating status capsule, and Task History viewer.
- Local packaging and trial scripts (`Scripts/package.sh`, `Scripts/try.sh`) with automatic local/Apple certificate detection, ad-hoc fallback, and `--skip-cli` compatibility.
- Open-source documentation and GitHub templates (`CONTRIBUTING.md`, `SECURITY.md`, `CODE_OF_CONDUCT.md`, `CHANGELOG.md`, and `.github/` issue and pull request templates).
- **Connect OpenAI** offers GPT-6.1 Terra (default), GPT-6.2 Sol and GPT-6.3 Astra, or any model typed under **Other…**, with an **Effort** picker that shows only the `reasoning.effort` values the chosen model takes. `low` is the default; tasks only use it, and Check Model and warm-ups always send `low`. It replaces **Execute Speed** (**Standard** was `low`, **Quick** was `none`).
- Speech and text in any language, detected automatically. The model decides what words mean, including stopping the current task.
- **Continue** goes on with a paused task from the current screen without repeating input. **Add to Task** corrects a running one. Task, microphone and session end separately.
- The capsule tells **Done** from **No Action**, **Not Verified** and **Question**, and names how you took over.
- Hold Right Command to talk; letting go ends the sentence. The microphone is closed otherwise, and the capsule says how to talk while no task runs. macOS asks for microphone access the first time.
- Hands-free is off when a session starts. Pressing the talk key twice, the microphone button or **Talk** in the menu bar turns it on or off.
- Transcription gets the languages and keyboards set up on the Mac and the names of open apps as hints, so app names are recognized better.
- If the microphone is allowed, a connection for transcription opens when a session starts and is kept ready until it ends, so a short command no longer waits about two seconds for a new one. It carries no audio and nothing about your Mac until you hold the talk key.
- The capsule shows **Listening** while you speak and **Transcribing** while your words are turned into text.
- The talk key is a setting. Right Command stays the default; `defaults write io.github.withalignai.skysteer talkKey rightOption` picks another modifier key.
- The model can look at a part of the screen in full resolution, list running apps, move the pointer, and hold and release the mouse button.
- Opt-in **Record Sessions for Review** menu-bar switch (off by default, remembered until you turn it off, with a red dot on the capsule during a session and **Show Recordings in Finder**) that saves local-only session recordings (`events.jsonl`, `meta.json`, and uploaded request JPEGs) under `~/Library/Logs/SkySteer/recordings/`, and packaged build revision stamping (`SkySteerRevision`) recorded in trace `session_started` events and recording metadata.
- Task notes: the model can `note` what a screen shows and keep it for the rest of the task, up to 6,000 characters, then rewrite them shorter. Notes survive new words, pauses and Continue, and are cleared when a new task starts or you stop. They stay in memory and never reach the task log; only a recording you turn on saves them.
- **Answer** bubble: the model can end a task with a reply, such as the summary of a page, shown as a frosted-glass card next to what it is about, or under the capsule when it is about nothing on the screen. Long answers scroll; right-click copies. A close button appears over its corner on hover, and it also closes with the next task or the end of the session.
- Terminal apps can be used in tasks. Script editors, Keychain, password managers and system authentication dialogs stay blocked.
- A pasted key that passes **Check Model** is saved in the Keychain and filled in again at the next launch, so restarting SkySteer no longer asks for it. **Forget Key** removes it.

### Removed

- The list of allowed keyboard shortcuts. The model can press any key chord it can name; only log out (`cmd+shift+q`, `cmd+opt+shift+q`) and lock screen (`ctrl+cmd+q`) are refused.
- Rehearsal, ghost-cursor previews and approval prompts. Execute is the only way to run a task and does not ask before each step. Task History still reads older logs.
- The **Stop** button on the capsule. **Stop** is in the menu bar.
- **Show Answer**. A closed answer bubble is not opened again.

### Changed

- The README is shorter: a real-time recording, three numbers, the speed table and a short start guide. The first task, voice and controls and known limits moved to `docs/setup.md`, and cost, privacy and safety details to `docs/privacy-and-safety.md`.
- SkySteer asks fewer questions. It acts on the most likely meaning, and asks only when what to send or type is missing or a wrong guess could not be taken back. Talk that is not meant for it gets no question and does not change a running task.
- A task has no limit on requests any more. It goes on until it is done, needs you, cannot go on, or you stop it. It used to fail after 30.
- The floating HUD is now a compact frosted-glass pill with the animated Viki cloud avatar, reactive four-bar voice waveform (and marquee dots while thinking or working), hands-free, type, and end-session controls, and a clean floating status bubble below the pill.
- Hands-free lets OpenAI decide where a sentence starts and ends (`gpt-transcribe` with semantic turn detection and near-field noise reduction) instead of a local loudness check. A short pause in the middle of a phrase no longer cuts it in two, and sound nearby no longer has to stop before a sentence can end. While hands-free is on, all microphone audio streams to OpenAI, not only speech. Turning it off closes the microphone at once and still carries out a sentence you were saying. Its connection is replaced before it expires and once when it is lost, between sentences.
- Opening the task field or turning on hands-free connects to OpenAI again if the connection was lost, as holding the talk key already did, so the first action after Send does not wait for it. Trace logs record when and why a connection closed as `socket_closed`.
- Sound without words, such as music or a cough, no longer pauses a running task. It goes on from a new picture. Words that were heard and then lost still pause it.
- Setup reads from top to bottom: allow Mac access, connect OpenAI, choose the speed, start. A finished step folds to one line, **Execute Speed** is always in view, and what Execute does stands in one short paragraph above **Start Now**, which was called **Start Execute**.
- The status bubble appears only when there is something to say. **Done** goes away by itself after 2 seconds. Advice about moving the mouse shows only when SkySteer has not seen any input.
- The capsule stays after **End Session** and says **SkySteer Is Off**, with **Start Now** to go on, or **Open Settings** when something is missing. It also takes over when the setup window is closed or behind other windows.
- **Talk Key** in setup: press or click one of six modifier keys. The keycap lights up when the key reaches SkySteer.
- SkySteer has an app icon, Viki the cloud, which also greets you in setup, so it can be told apart in Finder, Spotlight and Launchpad. Opening it again while it runs brings back setup, or during a session opens the task field when no task is running and hands-free is off.
- Takeover pauses only on `Esc`. Mouse movement, clicks, drags, scrolls and other key presses leave the task running. The listener must see one user input event before the first task.
- SkySteer clicks and types also where Accessibility cannot read the target or the focused field, instead of refusing. A password field in such an app is not recognized unless secure input is on.
- A spoken sentence is planned on only once it is complete.
- Changes on the screen no longer cancel a request that is under way. Keys are checked right before they are sent, as clicks were, so a dialog that opens between typing and Return does not get the Return.
- `Scripts/package.sh` and `Scripts/try.sh` prefer a valid `SkySteer Local Development`, `Apple Development`, or `Developer ID Application` certificate when available so macOS preserves permissions across rebuilds.

### Fixed

- The microphone keeps working when the audio input changes, such as AirPods connecting, a headset being plugged in or another default input being chosen. It used to go silent until Talk was turned off and on. SkySteer starts it again on the new input, trying for about five seconds. If it still cannot, voice stops with **Failed** and what was held is stopped, as when the connection is lost.
- Sound without words no longer erases a **Failed** or **Stopped** card. **Listening** covers it while the microphone hears something or the words are being transcribed, and the card comes back, with **Continue** where it had it, when no words came. Turning on hands-free no longer hides such a card. A **Done** card is not brought back.
- SkySteer can refer back to a checklist or form after switching apps. It waits for the new window to settle and keeps the conversation going when a command is refused or a wait ends early, if the reply finishes in time. When it needs fresh context, it can resend up to three earlier screenshots from the same task. Each context holds at most six images.
- A shortcut or text right after opening an app goes to that app in the same reply. It used to be refused because the screen had changed, although the change was the app opening, and cost another request. Clicks and other points planned before the app opened are dropped, and an app that was already in front gets no such exception.
- A page that finishes loading while SkySteer checks the result is looked at again instead of ending the task as **Not Verified**. A screen that keeps changing still ends that way, after three looks.
- With hands-free on, music or other sound that goes on without a pause no longer keeps a running task waiting. After eight seconds in one sentence the task goes on from a new picture. Words that come later still stop what is running.
- Typing into Electron apps such as Slack, VS Code or chat apps. SkySteer asks each app to expose its accessibility tree, so their focused field can be read.
- Sound without words, such as music, a cough or typing near the microphone, no longer pauses a task as speech that could not be understood. The task goes on from a new picture. Words that were heard and then lost still pause it.
- Typing into web-based apps that ignore that request, such as Spotify. When an app's focused field cannot be read, SkySteer asks that app once for its accessibility tree the way VoiceOver does (`AXEnhancedUserInterface`), then reads the field again. Apps that ship the Chromium Embedded Framework are asked at once. No app that reads fine is asked.

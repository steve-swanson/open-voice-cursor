# Setup, Permissions, and Troubleshooting

This guide covers the first task, using a local model, voice and controls, known limits, keeping macOS permissions across rebuilds, troubleshooting permission or model-check errors, and exporting single-task diagnostics. What is sent to your chosen provider and what a task may do by itself is in [Privacy, cost and safety](privacy-and-safety.md).

## First task

You need your own OpenAI API key with billing and access to an image-capable model, or an OpenAI-compatible local model server on this Mac (see [Use a local model](#use-a-local-model)). For OpenAI, the default is `gpt-6.1-terra`. Under **Connect a Model** in the setup window you can pick GPT-6.1 Terra, GPT-6.2 Sol or GPT-6.3 Astra, or choose **Other…** and type another model. Model checks and warm-up requests send synthetic images and can incur charges before your first task.

**Execute controls your Mac for real and does not ask before each step.** A step can send, delete or buy something. Start with a blank document, and hide private windows and notifications: each planning turn sends a screenshot of your main display to your chosen model provider.

1. Under **Allow Mac Access**, choose **Allow** for **Screen Recording** and **Accessibility**, before pasting your key. macOS may ask to quit and reopen Open Voice Cursor, which clears a pasted key that has not been checked yet.
2. Paste your key, choose **Check Model**, and wait for **Connected**.
3. Read the lines above **Start Now** and choose **Start Now**. The floating capsule then shows a keyboard, a microphone and an ✕ button, and says how to talk. The microphone stays closed until you do. Move the mouse or press a key once, so Open Voice Cursor knows it can notice you.
4. Bring a blank TextEdit document to the front on your main display and choose the keyboard button, **Type a task**, on the capsule.
5. Enter `Type hello in the document.` and press **Send**.

Choose **End Session**, the ✕ button on the capsule, to turn Execute off and stop screen capture, or **Quit Open Voice Cursor** to exit. Open Voice Cursor never starts Execute by itself: after a changed key, model, reasoning effort or permission, or an ended session, you start it again with **Start Now** on the capsule, which stays on screen, or in **Settings…**.

### Building from source

The three commands are in the [README](../README.md#build-from-source). Building from source needs **macOS 14+** with **Swift 5.10+**. It has been built and tested with Swift 6.3 and 6.4 (Xcode 26 and 27); older versions are untested. Install Xcode Command Line Tools with `xcode-select --install` if needed.

`CODESIGN_IDENTITY=-` uses ad-hoc signing so the build does not pick up an existing signing certificate from your keychain. The script builds, signs, verifies, and opens `dist/try/Open Voice Cursor.app` with `OPENAI_API_KEY` cleared from the launch environment. Look for the cursor icon in the menu bar. If Open Voice Cursor is already running, choose **Quit Open Voice Cursor** first. To keep permissions across rebuilds with a personal local certificate, see [Keeping permissions across rebuilds](#keeping-permissions-across-rebuilds).

## Voice and controls

**To speak a task**, hold **Right Command**, speak, and let go. The microphone is open only while you hold the key, and letting go ends the sentence. The first time, macOS asks for microphone access: allow it, then hold the key again. A tap does nothing, and Right Command still works in shortcuts, which drop what you were saying.

For **hands-free**, press Right Command twice, or choose the microphone button in the capsule or **Talk** in the menu bar. The microphone stays open and continuously streams audio to OpenAI. **GPT-Transcribe (Standard)** waits for the end of each sentence. Holding the key while hands-free is on does nothing more. The same button or double press, or **Stop Talking** in the menu bar, turns it off. Every session starts with hands-free off.

The capsule shows **Listening** while you speak and **Transcribing** while your words are turned into text. Speech is streamed to OpenAI Realtime transcription, which detects the language, so you can speak or type in English, Chinese, Spanish or a mix. The languages and keyboards set up on your Mac and the names of open apps go with it as hints, so app names are easier to get right. The interface is in English. In Standard hands-free and hold-to-talk, a running task suspends input when you start speaking. Open Voice Cursor plans and acts only once your sentence is complete. When no words were heard, the task goes on by itself from a new picture.

If another app already uses Right Command, choose **Change** next to **Talk Key** in **Settings…** and press the key you want: the right Command, Option, Control or Shift, or the left Option or Control. It works at once and is remembered.

The task, the microphone and the session end separately:

| To do this | Use this |
| --- | --- |
| Take over | Press **Esc**. Input stops at once and the task pauses with what it has done. Clicking, dragging, scrolling, typing in another app and moving the mouse do not pause it. **Esc** also drops a sentence you are still saying. |
| Go on after taking over | **Continue**. Open Voice Cursor looks at the screen as it is now and does not repeat what it already sent. |
| Add to or correct a task | The keyboard button, now **Add to task**, pauses it while you type. Or hold **Right Command** and say it. |
| Stop a task by button | **Stop** in the menu bar. The task ends. With GPT-Live, Stop also closes the stream and discards pending instructions. Execute stays open. |
| Stop a task by voice or text | Say or type it in your own words. In Standard hands-free or hold-to-talk, input pauses as soon as you start speaking. In GPT-Live, the boundary model must recognize the cancellation first. The model distinguishes stopping the work from pressing a Cancel button. Use **Esc** or **Stop** when it must not depend on that. |
| Turn hands-free off | The microphone button, Right Command twice or **Stop Talking** in the menu bar. Standard closes the microphone and finishes transcribing the sentence it was already hearing. GPT-Live stops the current instruction and drops pending speech. Hands-free stays off until you turn it on again. |
| Turn Execute off | **End Session**. |
| Try faster replies | With GPT-6.1 Terra, set [**Effort**](setup.md#reasoning-effort) under **Connect a Model** in **Settings…** to `none`. It skips reasoning and may make more mistakes. |

Ask about what is on the screen, such as "Summarize this page", and the answer appears in a bubble next to what it is about, or under the capsule when it is about nothing on the screen. Long answers scroll, and right-click copies. Open Voice Cursor takes notes as it scrolls through a long page and answers from them. The bubble stays until you close it with the button that appears when you point at it, the next task begins or the session ends.

**Done** means that a picture taken after the last step, or the text field itself, showed the result. Otherwise the status under the capsule says **No Action**, **Not Verified**, **Question**, or **Failed** and why. Only **Done** goes away by itself, after 2 seconds. The final look only looks: it never sends input.

## Experimental GPT-Live hands-free

With **OpenAI** selected, open **Settings… → Hands-Free Speech** before starting Execute. **GPT-Transcribe (Standard)** waits for a complete sentence. **GPT-Live 1.2 without Decisions** checks for complete independent instructions as speech arrives. **GPT-Live 1.2 with Decisions** adds hints that can trigger an earlier check. **GPT-Live Transcribe (Minimal delay)** uses OpenAI's transcription-only stream and the same boundary checks. It can return partial text sooner with lower transcription accuracy. Every Live option can start real actions while you are still speaking. Commands already sent to macOS cannot be recalled. [OpenAI realtime transcription](https://developers.openai.com/api/docs/guides/realtime-transcription)

**Prepare Plans Early** is a separate, off-by-default option in all three Live modes. Turn it on before Execute. After you choose **Talk**, it can send partial words and extra images of your main display to OpenAI before an instruction is confirmed, including instructions that never run. These requests can add charges. Only confirmed instructions can run, and they can run before you finish speaking. When an already-sent request exactly matches the confirmed instruction and current screen, it can have up to 150 ms to finish before ordinary planning takes over. Preparation is off during local session recording. If you turn recording on during Talk, start a new Talk with recording off to use preparation again.

1. Choose a Live mode. Execute still needs Screen Recording and Accessibility. Choose **Start Now**, then move the mouse or press a key so the takeover listener sees you. Allow Microphone when prompted. Your OpenAI key needs access to the selected speech model, the Responses boundary models and your planning model.
2. From an idle session, press Right Command twice or use **Talk**. Wait for **Connecting GPT-Live** to give way to **Listening**. The microphone continuously streams to OpenAI while Live Talk is on. A single talk-key hold keeps the current stream and does not interrupt the task.
3. Open [Voice Click Test](voice-test.html) as a local HTML file and keep the browser in front on your main display. When the capsule shows **Listening**, click **Start trial** and say this in one flow at a normal pace.

   > Click the button labeled Sun, then click the button labeled Tree, then click the button labeled Moon, then click the button labeled Fish, and finally click the button labeled Star.

   Click **Mark speech ended** by hand as soon as you finish speaking. The first click can lag and the last click can arrive after the marker. Compare **Before marker** with the numbered click log. Elapsed times start at **Start trial**. Choose **Reset** before the next trial.
4. Press **Esc** to drop pending speech and pause any active task, or **Stop** to end it. Opening the task field also closes Live Talk and drops pending speech. Safety, capture and connection failures end the stream and require **Talk** to try again. For rollback, choose **End Session**, switch to **GPT-Transcribe (Standard)** in **Settings…**, and choose **Start Now** again.

The classifier gets the transcript and speech context, including earlier confirmed speech, via OpenAI Responses with storage off. It uses `gpt-6.1-terra` for ordinary checks and `gpt-5.6-luna` for quiet and scope checks. Checks can start in a short burst, then refill at one request every 600 ms after the burst allowance is used. OpenAI charges for streaming voice and each boundary request at the selected model and service-tier rates. Fast service where available and optional Decisions can add cost.

Live Talk can replan a refused command up to twice per instruction if that command sent no input and a target, window, or focus changed within the same app. Recovery needs a freshly checked screen and a target or keyboard focus that Accessibility can read. The planner sees the input already sent. Later lines from the old reply are discarded.

If the planner cannot find the requested target, the capsule shows **Not Completed** and what it could see. If earlier input went out and a stale click cannot be safely retried, Live Talk can ask the planner once to explain the latest screen without sending input. The unfinished instruction and any queued follow-ons are dropped. When the current screen and input checks allow Talk to stay on, say a fresh instruction. If Talk has to end, the capsule shows why.

When Live Talk asks a question, you can say the action and clarify the target aloud. If a double-click or Finder’s **Open** shortcut brings a different, safe window to the front but the result is unclear, the capsule shows **Not Verified**. Use a Finder window when opening a file with the shortcut. Talk can wait up to 0.8 seconds for the new window’s focus and screen image. If they are ready, Talk stays on for fresh instructions and drops queued follow-ons. If Minimal delay shows **Waiting for a speech break**, wait for the capsule to say it is still listening. Check what already happened and give any remaining instruction. The capsule keeps the question or task outcome visible alongside the microphone status.

If Live Talk sends input and the result is unverified, it can watch for a changed, settled screen in the same app, window, and display for up to 4.5 seconds from the last input. It can send up to two extra screenshots for read-only checks, with up to two more seconds for the last reply. The extra requests can add charges. Input is never repeated by these checks. Talk keeps listening, and queued instructions run only once the model confirms the result on a fresh screen. If the result stays unverified, Talk closes and drops pending speech. **Continue** remains available for resuming the task deliberately.

Unresolved words expire after 20 seconds. If work is active or queued, Live Talk stops because the words may be a correction or cancellation. In Minimal delay, an idle fragment can expire while Talk stays open. If the transcript item is still open, the capsule shows **Waiting for a speech break**. The wait ends after eight seconds without a verified break or continued transcript progress. Speech that arrives in that item stays available only as context. When the item closes, the capsule says **Still listening**. Reconciled fragments can remain as context. When a check leaves words unresolved across a reconciled item boundary while idle, Talk can check for an independent instruction beyond that boundary. The later words must pass a separate confirmation that the earlier speech does not govern them. Talk ends if it cannot verify the speech break or the combined transcript buffer exceeds 16 KiB.

Minimal delay uses a quiet interval to commit each audio turn and stops if a turn reaches its two-minute audio buffer limit. The classifier can use deltas throughout a turn. A confirmed instruction ending at an unresolved word waits for a visible delimiter or a matching completed transcript item. A match can also trigger one new boundary check on the same words. The capsule distinguishes microphone activity without words from words waiting for a usable instruction boundary. If capture, audio sending, or transcript confirmation stalls, Talk ends and stops active and queued work. Check what already happened before starting Talk from idle and giving any remaining instruction. **Continue** can resume a paused task using its recorded progress.

## Known limits

- **Hands-free hears the room.** With music, a video or other people talking nearby, it can still take their words for an instruction; use the talk key there.
- **A keychain prompt after each rebuild.** A build signed without an Apple team identity, as with `CODESIGN_IDENTITY=-`, counts as a new app to the keychain. Once you have saved a key, macOS asks for your login keychain password at the first launch after a rebuild, and Open Voice Cursor shows no window until you answer. **Always Allow** stops the prompt for that build.
- **Voice needs more models.** The talk key uses `gpt-live-transcribe` and Standard hands-free uses `gpt-transcribe`. Check Model tests the planning model. GPT-Live, its classifier and voice access are established when you use those features. Typed tasks work without it.

## Everyday controls

- **Start another task:** Choose **Type a Task** from the floating panel or the menu-bar cursor icon, or reopen Open Voice Cursor from Finder or Spotlight. During a session, reopening Open Voice Cursor jumps straight to the task field when no task is running and hands-free is off.
- **Close the input field without losing text:** Press **Esc** to close the task field while keeping your draft.
- **Settings and session lifecycle:** **Settings…** stays in the menu-bar cursor menu. Choose **End Session** on the capsule or in **Settings…** to stop screen capture. The capsule stays, with **Start Now** to begin again. **Stop** in the menu bar interrupts an active task while keeping the session open.
- **Pause, continue, stop:** See [Voice and controls](#voice-and-controls) for what each control ends and what it keeps.

## Use a local model

**Experimental.** Typed instructions only; voice is off with a local model even if an OpenAI key is saved. Tested with `mlx-vlm` 0.8.5 serving `mlx-community/Qwen3-VL-4B-Instruct-4bit` on a 24 GB Apple M5, where it passes a 10-target click test in 22 s but fails tasks that need planning several steps.

Open Voice Cursor can talk to a local server on this Mac that speaks the OpenAI-compatible streaming Chat Completions API (`POST http://127.0.0.1:<port>/v1/chat/completions`), such as `mlx-vlm`, LM Studio, Ollama, or llama.cpp. Screenshots and instructions are sent directly to the local server you chose on this Mac; Open Voice Cursor never reads an OpenAI key or connects to OpenAI while **Local model** is selected. Because the local server is outside Open Voice Cursor, what that server logs or forwards is controlled by how you configure it.

1. Start an OpenAI-compatible Chat Completions server on `127.0.0.1` with a vision-capable model loaded, for example:

```sh
python -m mlx_vlm.server --model <model> --host 127.0.0.1 --port 8080
```

2. Open **Settings…**, expand **Connect a Model**, and select **Local model**.
3. Enter the server **port** (default `8080`) and the exact **model** name your server expects. No API key is needed or sent.
4. Choose **Check Model** (this sends a synthetic test image to your local server with a 300-second timeout and automatically finds whether the model answers in image pixels or 0–1000 coordinates), then choose **Start Now**.

With **Local model**, tasks are typing-only, send only the current screenshot, run one command per turn (`click`, `key`, `type`, `wait`, `done`, `finish`, `ask_user`, `cancel_current_task`), skip warm-up requests, and stop after 40 turns.

For scripted runs, set these defaults before launch (**Check Model** is still needed after each launch):

```sh
defaults write io.github.withalignai.skysteer provider local
defaults write io.github.withalignai.skysteer localPort -int 8080
defaults write io.github.withalignai.skysteer localModel my-vision-model
```

## Reasoning effort

Set **Effort** under **Connect a Model** (with **OpenAI** selected) in **Settings…** to choose how much the model reasons during tasks. The setting changes one request field, `reasoning.effort`, and the picker shows the values that field takes. It offers only the values the chosen model's [OpenAI model page](https://developers.openai.com/api/docs/models) lists:

| Model | Efforts |
| --- | --- |
| GPT-6.1 Terra (`gpt-6.1-terra`) | `none`, `low`, `medium`, `high`, `xhigh`, `max` |
| GPT-6.2 Sol (`gpt-6.2-sol`) | `low`, `medium`, `high`, `xhigh`, `max` |
| GPT-6.3 Astra (`gpt-6.3-astra`) | `low`, `medium`, `high`, `xhigh`, `max` |
| A model typed under **Other…** | `none`, `low` |

`low` is the default. `none` skips reasoning and may make more mistakes on complex tasks; Sol and Astra reject it. Higher values are slower and more careful.

The model and effort you choose are remembered for the next launch; the key stays in the Keychain. For scripted runs, set them before launch; **Check Model** is still needed after each launch:

```sh
defaults write io.github.withalignai.skysteer model gpt-6.3-astra
defaults write io.github.withalignai.skysteer effort medium
```

Only tasks use this setting. **Check Model** and warm-up requests always send `low`, so passing **Check Model** does not show that a typed model supports `none`. The service tier, screenshot quality, context, and every safety check stay the same.

Once **Check Model** passes, the step folds to the model and effort, such as `GPT-6.1 Terra · low`; open it to change them. Switching ends a running session, so choose **Start Now** again. If **Check Model** already passed for the same key and model, the result still counts. Changing the model returns to `low`.

## Keeping permissions across rebuilds

Quickstart passes `CODESIGN_IDENTITY=-` (ad-hoc signing) so local builds do not automatically sign with an existing `Apple Development` or `Developer ID Application` certificate in your keychain (such as a work or company certificate). Because ad-hoc signing changes the bundle’s code hash on every rebuild, macOS may ask for Privacy & Security permissions again after you rebuild.

If you want macOS to keep permissions across rebuilds without touching a company certificate, create a personal local self-signed Code Signing certificate and pass it explicitly:

1. Open **Keychain Access → Certificate Assistant → Create a Certificate…**.
2. Set **Name** to `SkySteer Local Development`.
3. Set **Identity Type** to **Self Signed Root** and **Certificate Type** to **Code Signing**.
4. Build and launch with:

```sh
CODESIGN_IDENTITY="SkySteer Local Development" Scripts/try.sh
```

- When switching from ad-hoc signing to a certificate for the first time, remove the old Open Voice Cursor entry in **System Settings → Privacy & Security** and grant permissions once more. Subsequent rebuilds with that certificate keep them.
- Note: if you run `Scripts/try.sh` or `Scripts/package.sh` with `CODESIGN_IDENTITY` unset, packaging auto-detects the first valid **SkySteer Local Development**, **Apple Development**, or **Developer ID Application** certificate in your keychain before falling back to ad-hoc signing (`-`). Keep `CODESIGN_IDENTITY=-` (or your personal `SkySteer Local Development` name) when you do not want auto-detection.

## Troubleshooting permissions

Open **System Settings → Privacy & Security** and check the entry for the Open Voice Cursor bundle you built (for `Scripts/try.sh`, that is `dist/try/Open Voice Cursor.app`). If macOS asks for a restart, quit and reopen Open Voice Cursor, then check the permission again.

| Permission | Symptom | What to do |
| --- | --- | --- |
| **Screen Recording** *(Screen & System Audio Recording on some Macs)* | Execute cannot start | Allow Open Voice Cursor to capture the display, then retry **Start Now**. If it is already enabled, quit and reopen Open Voice Cursor. |
| **Accessibility** | Execute cannot start, or a task stops because Open Voice Cursor has not seen your mouse or keyboard | Enable Open Voice Cursor in **Accessibility**, then retry **Start Now**. After **Start Now**, move the mouse or press a key once before the first task. |
| **Microphone** | Holding the talk key or hands-free does nothing | Allow Open Voice Cursor in **Microphone**, check the selected sound input, or use **Type a Task**. |

Turning Screen Recording or Accessibility off ends Execute. Turning it on again does not start it: choose **Start Now**.

## Check Model and Gatekeeper

`Scripts/try.sh` ignores your shell’s `OPENAI_API_KEY`. If you launch Open Voice Cursor another way and it inherits that variable, Open Voice Cursor can use it when the key field is empty. **Forget Key** ends the session, clears the pasted key and removes it from the Keychain, where Open Voice Cursor saves a key once it passes **Check Model**. To remove an inherited key, quit and reopen the app without that variable.

- **Check Model fails:** For OpenAI, verify billing, access to the selected image-capable model (default `gpt-6.1-terra`), and the key pasted in the app; if your account does not have access to the default model, open **Connect a Model** in **Settings…** and enter another image-capable OpenAI model. For a local model, make sure the server is running on `127.0.0.1` at the configured port with the named vision model loaded.
- **macOS blocks a copied app:** Build from a checkout you trust on your own Mac instead of copying an unsigned or ad-hoc bundle from elsewhere. Keep Gatekeeper enabled.

## Task History and diagnostics

Choose **Task History…** from the menu-bar cursor icon to inspect recent tasks. Each row shows the date, duration, time into the task when real input first occurred, and how the task ended. A GPT-Live task starts after its words reach the planner, so the row excludes time from the first spoken sound to word delivery. Open a row to inspect its step timeline. Tasks from older versions may still show previews and approvals.

To report a slow or failed task, choose **Export This Task…** and attach the exported file yourself. The export contains that single task only.

Local trace logs live in `~/Library/Logs/SkySteer/` and are never uploaded. They record timings, action names, counts, fixed reason codes, and the packaged build revision only — never API keys, screenshots, audio, transcripts, or task text.

With **Prepare Plans Early** on and session recording off, each eligible reuse check writes one `plan_preparation_reused` or `plan_preparation_missed` event. Misses carry a fixed reason such as `scene_mismatch`. The events have no transcript offsets, coordinates, or task identifiers. To count them in one session, choose its `*-live-*.jsonl` file from the local log folder and replace the path below.

```sh
ovc_trace="/path/to/session-live-log.jsonl"
awk '
  /"event":"plan_preparation_reused"/ { reused++ }
  /"event":"plan_preparation_missed"/ {
    missed++
    if (match($0, /"reason":"[^"]+"/)) reasons[substr($0, RSTART+10, RLENGTH-11)]++
  }
  END {
    printf "Reused %d\nMissed %d\n", reused, missed
    for (reason in reasons) print reason, reasons[reason]
  }
' "$ovc_trace"
```

### Session recordings for review

To review what a task saw and did, turn on **Record Sessions for Review** in the menu bar. It is off by default, stays on across restarts once you turn it on, until you turn it off, and never uploads anything. While it is on, a small red dot marks the cloud icon on the capsule during a session. Turning it on affects only subsequent sessions or tasks; turning it off lets events already queued finish writing and records nothing new after that.

- **Location and permissions:** Each recorded session creates a `0700` folder at `~/Library/Logs/SkySteer/recordings/<session>/` with `0600` files.
- **What is saved:** `meta.json` (build revision, model, and matching trace filename), `events.jsonl` (typed or final spoken instructions, mid-task additions, requests, raw `model_reply` entries with every received line in `lines`/`text`, `processed_lines`, `stream_complete`, and optional `cancelled`/`failure`, `line_rejected` entries, commands with full arguments and outcomes, notes, answers, `ask_user` questions and replies, and task outcomes), and the exact JPEG bytes uploaded on each request (plus any full-resolution `inspect` crop). Earlier screenshots that a request sends again are files already saved with the request that first sent them. Audio, API keys, request headers, and environment variables are never recorded.
- **Passwords:** Even when typing into a password field is refused, the attempted text stays in `command.args.text` and `model_reply`, and any password you speak or type yourself stays in the recorded instruction text. Do not enter or speak passwords while recording is on.
- **Disk space:** Roughly 170 KB per model request (one JPEG per request), plus a small JSONL log.
- **How to delete:** Choose **Show Recordings in Finder** from the menu bar and delete individual session folders or the entire `recordings` folder.

## Building with an AI coding agent

If you want a coding agent to build `dist/try/Open Voice Cursor.app` without launching it or touching keys or permissions, have it follow [AGENTS.md](../AGENTS.md#when-someone-asks-you-to-install), or paste this into an agent with access to the checked-out repository. Keep your API key out of chat.

```text
In this Open Voice Cursor checkout, check macOS and Swift first. Read
Scripts/try.sh and Scripts/package.sh. Stop if this is an old checkout,
Open Voice Cursor is running, or the output would replace an existing app.
Build only with:
  unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI
  CODESIGN_IDENTITY=- Scripts/package.sh --skip-cli --out "$PWD/dist/try"
Report the verified app path and explain how I can open it. Do not
launch anything, request or read keys, grant permissions, change
security settings, or start Execute.
```

# Hands-free voice timing probe

Run from the repository root on macOS. Verify synthetic speech generation offline first.

```sh
env -u OPENAI_API_KEY -u SKYSTEER_LIVE_OPENAI swift run VoiceTimingProbe --check-audio
```

To opt in to a billable run, supply `OPENAI_API_KEY` to your process through the environment and run `swift run VoiceTimingProbe --live`. The key needs access to GPT-Live, Realtime transcription, and `api.decisions.write`. The probe uses the two fixed OpenAI endpoints and enables `store: false` for GPT-Live. It synthesizes two fixed English clauses in memory, uses no microphone or desktop permissions, and emits timings and counts only. The synthetic audio goes to OpenAI. GPT-Live storage settings and project data policies are described in the API guide. [OpenAI data controls](https://developers.openai.com/api/docs/guides/your-data)

Each of the 20 trials opens fresh sessions and waits for both to be ready. The same 24 kHz mono PCM16 is paced into both sessions with 12,000 zero samples (500 ms) between trimmed clauses and four seconds of trailing silence. GPT-Live uses `gpt-live-1.2` with high speech eagerness and an input transcript Decisions trigger. The baseline uses the app's hands-free `VoiceInput` with `gpt-transcribe` and high-eagerness semantic VAD. Its final delivery goes to an inert sink. The probe observes delegation independently from Decisions and consumes neither as an action. [GPT-Live WebSockets](https://developers.openai.com/api/docs/guides/voice-websockets), [Decisions transcript triggers](https://developers.openai.com/api/docs/guides/decisions-voice#react-to-transcripts)

- Times are local monotonic milliseconds relative to the last sample of clause one. Clause two starts at +500 ms on that schedule. The run reports the maximum scheduling slip and per-provider lag to local send completion.
- The first word-bearing transcript delta, the first transcript containing the labeled clause, the first correlated affirmative decision for that clause, delegation, and the baseline's first and matching final deliveries have separate fields. A dash means the event was unobserved or the timing origin was unavailable.
- A hit requires a valid affirmative decision for a known input transcript source that includes the labeled clause and arrives strictly before +500 ms. Duplicate, stale, wrong-trigger, unknown-source, and invalid-answer receipts are counted separately. Earlier affirmative decisions from a source without the full label appear under `premature_yes`.
- The criterion is at least 18 early hits in 20 measured pairs. Missing events in an otherwise measured pair count as timing misses. An incomplete transport, undecoded Live event, dropped audio, or scheduling slip over 50 ms makes a pair unmeasurable. A run with any unmeasurable pair reports `incomplete`, with per-pair evidence and the full attempted denominator. A complete run takes roughly three minutes on healthy connections.

This experiment measures one synthetic positive scenario on the running Mac and network. It does not estimate false-positive rates on natural speech or show that acting before the user finishes would be safe.

## Five-clause execution timing

Run both gap conditions offline with the same Swift toolchain used to build the app.

```sh
env -u OPENAI_API_KEY -u SKYSTEER_LIVE_OPENAI -u SKYSTEER_LIVE_SMOKE swift run VoiceTimingProbe --check-stream --mode all --gap-ms 0
env -u OPENAI_API_KEY -u SKYSTEER_LIVE_OPENAI -u SKYSTEER_LIVE_SMOKE swift run VoiceTimingProbe --check-stream --mode all --gap-ms 500
```

The probe renders five clauses once per invocation and replays the same 24 kHz mono PCM16 in each selected mode and trial within that invocation. The clauses ask to open a new tab, go to Google, reload, zoom in once, and return to the previous tab. The default gap is 0 ms. Invocations for different gaps render the clauses afresh with the same settings and four seconds of trailing silence.

| Mode | Voice path |
| --- | --- |
| `baseline` | Production hands-free `VoiceInput` and final speech tickets. The billable condition retains the original first-input configuration. |
| `live` | Production `ContinuousVoiceInput` with GPT-Live transcript deltas and timed boundary checks. |
| `decisions` | The same continuous provider with Decisions enabled to advance eligible checks. The boundary classifier still has to return a valid instruction. |
| `all` | A fresh session for each of the three rows. |

The offline check defaults to `all`. Scripted sockets feed the real providers. The baseline fixture splits clauses into separate finals, and the GPT-Live fixture emits partial words and completed clause prefixes, with synthetic Decisions when the trigger is present. A fixture classifier proposes complete prefixes to the production validator. The check requires all five single-label deliveries and completed steps while input remains open, with full PCM accounting and at least one post before the end of the speech. This measures local wiring. The fixture determines when transcription and classification become available. A separate offline regression sends all five clauses in one baseline final and verifies that the planner completes them across turns.

### Billable runs

Supply `OPENAI_API_KEY` in the process environment. `--live-stream` defaults to `--mode baseline --planner openai --gap-ms 0 --trials 1`. `--trials N` accepts 1–20 repetitions **per selected mode**. The following example uses live voice and classification with a deterministic planner to observe all five steps.

```sh
swift run VoiceTimingProbe --live-stream --mode all --planner deterministic --gap-ms 500 --trials 1
```

- `--planner openai` admits at most one billable Responses planner request per trial over the production WebSocket with the app's default model, effort and tier. It closes that connection at the first inert post, or eight seconds after request handoff if no post occurs. The probe allows zero sends when startup or instruction delivery fails. There is no paid retry, warm-up or HTTPS fallback. This measures first-input latency. The planner cap can end the incremental task and cause later gate refusals while voice detection continues. `planner_stopped_after_post=true` identifies a deliberate close in any mode. The expected stream-ended event after that close is omitted from failure counts. Other failures and refusals are still counted.
- `--planner deterministic` uses only the current instructions in the assembled planner request. It emits matching fixture commands in order, including repeats. When a batch reaches the command limit, it carries the unsent commands on the same response chain after LiveBrain confirms the batch was sent. A superseding instruction discards the old remainder. The planner answers verification turns with `done`. LiveBrain still parses and gates each command. Use this planner to measure five-step progression with live voice. It makes no paid planner calls.
- Live and Decisions modes use the production boundary classifier, which can make up to 48 additional billable HTTPS Responses requests per trial. The budget applies independently of the planner. Decisions may also fire provider-side on transcript deltas. The continuous provider exposes boundary timings and outcomes, without direct Decisions correlation metrics.
- The probe sends only the fixed synthetic audio, its derived text and, for the OpenAI planner, a synthetic browser frame and fixture context. Desktop and input are inert and in memory. Output contains timing, fixture label IDs, counts and fixed reason codes. The probe writes no recordings or traces.
- Startup waits up to seven seconds in baseline and nine seconds in the continuous modes. After the PCM tail, baseline observes for 1.5 seconds and the continuous modes observe for up to eight seconds. An admitted planner request can extend that deadline to its own eight-second limit. Closing fences callbacks and posts. The continuous transport has a two-second close deadline after abort.

### Reading a trial

All timestamps are local monotonic milliseconds relative to the scheduled end of clause one. `starts_ms` and `ends_ms` come from PCM sample offsets. Negative times precede the end of clause one. A dash means the event or value is unavailable.

- `first_word_delta_ms` is the first word-bearing partial observed from the voice path. `boundaries` logs each classifier handoff as `ordinal/transcript-byte-offset@request-ms>outcome@result-ms`. `unresolved` means no result was observed by the trial cutoff. `classifier_calls` counts calls admitted to the classifier, including any whose response was fenced.
- `deliveries` records voice detections as `label/kind@ms`, with `!` marking a gate refusal. Labels 1–5 identify the fixed clauses. `+` indicates multiple labels and `_` an unmatched event. `noncanonical_deliveries` counts normalized word sequences that differ from the corresponding full fixture clauses. Genuine transcription wording differences can count here.
- `incremental` lists `sequence:accepted-ms/request-ms/handoff-ms`, using the earliest production mark at each stage. The request mark precedes transport handoff. `requests` records each Responses transport send attempt admitted by the probe and `sends` counts local completions. `posts` records each actual inert sink call. Google navigation completes only when the fixture address entry is followed by Return.
- `steps_before_speech_end` counts distinct completed labels before the end of clause five, including inserted gaps. `steps_during_later_clauses` excludes the gaps. `five_while_open` requires all five completion labels in order, without repeats, early labels or extra posts. The fifth clause cannot be complete before the speech ends. A result may therefore count four steps before speech end and five while input remains open.
- `detected_missing` lists labels absent from all voice deliveries, including refused deliveries in that accounting. `missing_labels` lists labels absent from accepted deliveries. `post_missing` lists labels absent from completed input steps. Compare these stages separately, especially when the first-post cap ends the planner.
- Compare live end counts only through the shared cutoff of 5,500 ms after the last clause's `ends_ms` marker. This is the four-second PCM tail plus the baseline's 1.5-second observation window. Recount timestamped deliveries and posts through that cutoff. Summary counts include each mode's full observation window. The original paid baseline first-input deadline can extend past the shared cutoff.
- Keep every attempted trial in the denominator and report the number with valid coverage separately. For the shared window, require `voice_ready=true`, `audio_ok=true`, and an `input_ended_ms` at or after the cutoff. `audio_ok` requires all bytes to complete local sends, zero queue drops and at most 50 ms of pacing slip. A missing expected event in a covered trial is a miss. Report unmeasurable trials and planner failures using the recorded reason codes, and compute latency medians from observed posts with valid audio.

The static browser frame cannot establish that a real browser changed state. This positive fixture does not establish natural-speech segmentation accuracy or false-positive rates. Compare the two continuous modes with the same gap and planner, and use repeated trials before drawing latency conclusions.

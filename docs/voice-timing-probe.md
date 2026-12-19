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

```sh
env -u OPENAI_API_KEY -u SKYSTEER_LIVE_OPENAI swift run VoiceTimingProbe --check-stream
```

`--check-stream` drives production hands-free VoiceInput and LiveBrain with scripted transcription and a deterministic Responses planner. It verifies delivery of all five labels through the real executor to an inert input sink, including an early new-tab post. The fixture explicitly scripts the clause boundaries. This check measures the local wiring and does not predict when OpenAI will return a transcript.

For billable baseline trials, supply `OPENAI_API_KEY` in the process environment and run `swift run VoiceTimingProbe --live-stream`. This streams the same synthetic speech to the app's hands-free `gpt-transcribe` connection. The five clauses ask to open a new tab, go to Google, reload, zoom in once, and return to the previous tab. Each clause is synthesized and trimmed in memory. The default plays the clauses back to back, followed by four seconds of silence. Use `--gap-ms 500` to insert 500 ms between each pair. Use `--trials N` for 1–20 repetitions of the same rendered PCM. A trial usually takes under 30 seconds, plus connection setup.

- The default `--planner openai` sends one request at most over the production Responses WebSocket with the app's default model, reasoning effort and tier. There is no HTTPS fallback, warm-up, or paid retry. It closes the planner at the first inert input post, with a deadline of eight seconds from request handoff. It scores the first post as expected if it opens the new tab. Transcription continues through the stimulus even if the planner has ended.
- `--planner deterministic` uses live transcription and scripted Responses output. It emits commands for fixture labels present in the assembled planner request, so it can demonstrate all five steps when baseline transcription delivers the words. The real executor still makes the posting decision. This measures progression with a fast planner fixture.
- The browser image, desktop, and input sink exist entirely in memory. The sink counts input posts and never forwards them to the OS. The probe writes no session content or traces. The paid mode sends synthetic PCM to transcription and, with the OpenAI planner, sends the resulting instruction and synthetic browser image to Responses.
- All event times are local monotonic milliseconds from the scheduled end of clause one. `starts_ms` and `ends_ms` come from sample offsets. Event arrays use `label@ms`, with labels numbered 1–5 in spoken order, `+` for combined labels, `_` for an unclassified event, and `!` for a refused delivery. A dash means unobserved. `requests` records Responses send attempts and `sends` counts local send completions. `posts` measures the actual sink call. Navigation counts as a completed step only after the inert address entry and Return.
- Compute medians from observed per-trial values and retain the attempted-trial denominator and missing, combined, unexpected, and early counts. `audio_ok` requires all bytes locally sent, zero queue drops, and at most 50 ms of pacing slip. `first_post_during_later_clause` excludes the inserted gaps. `steps_before_speech_end` counts completed steps by the end of the final spoken clause. These are first-input and delivery measurements on a static screen, with no evidence of browser state changes or VAD accuracy on natural speech.

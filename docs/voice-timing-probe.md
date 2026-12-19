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

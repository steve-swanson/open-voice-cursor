<p align="center">
  <img src="docs/assets/icon.png" width="80" height="80" alt="">
</p>

<h1 align="center">Open Voice Cursor</h1>

<p align="center">
  <b>Control your Mac with your voice. Open source, and fast.</b><br>
  An open-source alternative to OpenAI’s Skydive.<br>
  Say what you want, and it clicks, types, drags and scrolls in any app.
</p>

<p align="center">
  <a href="https://github.com/voice-cursor/open-voice-cursor/releases/latest"><b>Download for Mac</b></a> · <a href="#build-from-source">Build from source</a> · <a href="#get-started">Get started</a>
</p>

![Open Voice Cursor and OpenAI’s Skydive playing 2048 side by side, each trying to reach a 256 tile. Skydive showed a slow connection warning throughout.](docs/assets/2048-vs-skydive.gif)

<sub>Same starting board, same typed prompt, one take each. Shown at 6× speed with real-time clocks (<a href="docs/assets/2048-vs-skydive.mp4">original speed MP4</a>). Skydive showed “Slow connection” throughout this run on our proxy, so read it as a demo, not a race. <a href="docs/arena.md#2048-next-to-skydive">How it was run</a></sub>

- **Fastest open-source agent we tested.** 912 ms median between clicks in our Speed Grid test, all ten targets hit. Skydive’s closed model took 704 ms.
- **Beat Skydive to 256 in our 2048 demo:** 28.3 s against 82.5 s.
- **Free and open source.** A native Swift menu-bar app, MIT licensed. Bring your own OpenAI key. No account, backend or telemetry.

<p>
  <a href="https://www.voicecursor.ai/"><img alt="Made by Voice Cursor" src="https://img.shields.io/badge/Made_by-Voice_Cursor-111111?logo=data%3Aimage%2Fpng%3Bbase64%2CiVBORw0KGgoAAAANSUhEUgAAABwAAAAcCAYAAAByDd%2BUAAAABGdBTUEAALGPC%2FxhBQAAACBjSFJNAAB6JgAAgIQAAPoAAACA6AAAdTAAAOpgAAA6mAAAF3CculE8AAAARGVYSWZNTQAqAAAACAABh2kABAAAAAEAAAAaAAAAAAADoAEAAwAAAAEAAQAAoAIABAAAAAEAAAAcoAMABAAAAAEAAAAcAAAAAGS99KIAAAHLaVRYdFhNTDpjb20uYWRvYmUueG1wAAAAAAA8eDp4bXBtZXRhIHhtbG5zOng9ImFkb2JlOm5zOm1ldGEvIiB4OnhtcHRrPSJYTVAgQ29yZSA2LjAuMCI%2BCiAgIDxyZGY6UkRGIHhtbG5zOnJkZj0iaHR0cDovL3d3dy53My5vcmcvMTk5OS8wMi8yMi1yZGYtc3ludGF4LW5zIyI%2BCiAgICAgIDxyZGY6RGVzY3JpcHRpb24gcmRmOmFib3V0PSIiCiAgICAgICAgICAgIHhtbG5zOmV4aWY9Imh0dHA6Ly9ucy5hZG9iZS5jb20vZXhpZi8xLjAvIj4KICAgICAgICAgPGV4aWY6Q29sb3JTcGFjZT4xPC9leGlmOkNvbG9yU3BhY2U%2BCiAgICAgICAgIDxleGlmOlBpeGVsWERpbWVuc2lvbj4yNTY8L2V4aWY6UGl4ZWxYRGltZW5zaW9uPgogICAgICAgICA8ZXhpZjpQaXhlbFlEaW1lbnNpb24%2BMjU2PC9leGlmOlBpeGVsWURpbWVuc2lvbj4KICAgICAgPC9yZGY6RGVzY3JpcHRpb24%2BCiAgIDwvcmRmOlJERj4KPC94OnhtcG1ldGE%2BCuYattQAAAOSSURBVEgNzVZNbxRHEH09MzveCAnLfMgCX9iccCDCh0jABSTORCGCfwBXcoBTEpKgKEquwDUKEpyNxBUkPuMbkZwIcwLBxZJt4Qv4Y3fnq%2FNer6cZ1mMw0QqlpN6p6ql%2Br6q6uneAjyzmA%2Fje52s3g1ULEsfx%2FgI4AZgJY7AD1nxCsJBjI1Dh5DC2bS0W6fZ3ANxMkmSmP4h%2BQhPF8XcG5ls6bul3%2FkB7xcL%2BliXJr1znA1XUXkj2Pcl%2B4UTsJ%2F%2B7EhPrWBCGaZHnf5YwPkOWcZ%2BF%2BYsvmuXLAT07BvYLlveJ8FjqnhQITlIbNJnAm%2BwHYTvxhAHsgXJy0M8AxmN7QqtuXJM8z5EmXRQFY3uPWLalfNM03dCziu0J2fqunEWRo9Vq4ezZb7BtZMSRijjLMg%2BogDRE1mhEOH36DA4fOgQ2h%2Fd5S1nDrs6ZRtx81IiH1L72woUfiGXtyVOnnD2ybbtttT61UdRwY9fuMasBY%2By%2B%2FZ%2FbTqdtJycn6WusMKJG7J7Se6P5iLiuQd9kWKE3gXElCoPeqbn404%2B4ffsWdo%2BNIQxDXL92zQ12NoIgwMrKKjNm%2BXlLqBrNZtNlX4H0ai1hnnEP0wQ5yysZHR3F8PAwhrduBSPGzp073IiHmo5A%2B5dl3ENbYGJiAvfu3sGXx48jI0a%2F1BOSKElS3zTdbhedTocBqIksddldqrxLOHjG%2FB639uzB%2BN69GP9svDbLqD8C2cpQIEXRu5HUMLIFrqHsJaVdJVRJu%2FQVRp3UE%2BYZlJU6VlJ2aXktqUNL6c%2Fw%2BYvnmJ6exsyTGW5puaL0BjYgZJSOsJfh7Ows5ubm8Or1a9dMsiUpM5HIN9WxMQEeP57BVye%2BdnPsVve%2B%2BlNLKADL0qhUkkuXr%2BCPq1exsLBAy%2BLc%2BfN89jpZ5VYFSl91rdbXZScs%2F28RhtEZ2mOGUc7Pz%2BPps2eYmppip2n%2FUiwtLbkjIKDV1VW0222EUYTl5WUo4%2Fv37mNxcZFJ8iJbV0ozW%2BTZ7yL0RW4MDT1g8Ec0qT2iA1SS9Yvl8bboajM8sxEDqBWDh2m3e1TvvIfhP3Vvx5g2D7fGZkVn810i7PK9P4cF7D%2Fl5KCfVWxPSOUGiTqDJhPmGraD9nXjvr3k5wA31RwbJCmvios8PkrGiSeUxb%2BXKX2DkPQgzfWHyC3Z9I8%2Bon5e%2B4jyi3yX%2BhkqH%2FMzscrbr9cGV3Eqm7wy9T9Q%2FwVpt9rD9mRRoQAAAABJRU5ErkJggg%3D%3D"></a>
  <a href="https://www.producthunt.com/products/voice-cursor"><img alt="#1 Product of the Day on Product Hunt" src="https://img.shields.io/badge/Product_Hunt-%231_Product_of_the_Day-DA552F?logo=producthunt&amp;logoColor=white"></a>
  <a href="https://x.com/VoiceCursor"><img alt="Follow @VoiceCursor on X" src="https://img.shields.io/badge/Follow-@VoiceCursor-000000?logo=x&amp;logoColor=white"></a>
</p>

## What's new

- **Dec 18 · Experimental local model support.** [Build from source](#build-from-source) · [Setup guide](docs/setup.md#use-a-local-model)
- **Dec 17 · v0.1.0.** [Download for Mac](https://github.com/voice-cursor/open-voice-cursor/releases/latest)

## Speed

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/speed-chart-dark.svg">
  <img src="docs/assets/speed-chart-light.svg" width="840" alt="Speed Grid median time between hits. Skydive was fastest at 704 ms. Open Voice Cursor Quick led the open-source agents at 912 ms, followed by Standard at 1,166 ms and NanoSkydive at 1,884 ms. All hit 10 of 10 targets. Freefall hit 5 of 10 at 5,798 ms. OpenSky hit only one, so it had no median.">
</picture>

Our Speed Grid test shows ten targets one at a time on an 8 × 8 grid. The agent has to look again before each click. Skydive had the shortest median gap between hits (704 ms in one run). Open Voice Cursor Quick led the open-source agents at 912 ms and hit all ten targets in all three runs.

We ran all four open-source agents on `gpt-6.1-terra`. Skydive’s model is not public. To try Quick, set [Effort](docs/setup.md#reasoning-effort) to `none` on Terra. This skips reasoning. Standard uses `low`, the default. [See all runs and conditions](docs/arena.md#numbers-used-in-the-readme).

## Why it is fast

- **Streaming.** Open Voice Cursor checks and runs each command as soon as the model finishes writing its line.
- **Up to six actions per screenshot.** In 2048, one reply can carry a sequence of arrow keys.
- **Reused planner connection.** OpenAI task turns share a WebSocket and send only what changed. The optional **Prepare Plans Early** setting can use a separate connection during GPT-Live Talk. [Setup and data disclosure](docs/setup.md#experimental-gpt-live-hands-free)

[Follow a task from screenshot to click](docs/architecture.md#streaming-and-pre-click-verification).

## What it can do

Open Voice Cursor is an open-source macOS menu-bar app written in Swift. It uses the screen, mouse and keyboard, so your apps need no plug-ins.

- **Talk or type.** Hold **Right Command** to speak or press it twice for hands-free. Use English, Chinese, Spanish or a mix. [Experimental GPT-Live hands-free](docs/setup.md#experimental-gpt-live-hands-free) can take real actions on complete instructions while you are still speaking.
- **Read and answer.** Ask it to summarize a page. It scrolls, takes notes and shows the answer on screen.
- **Change course.** Speak or type a correction while it works. Press **Esc** to take over immediately.

## About Voice Cursor

**[Voice Cursor](https://www.voicecursor.ai/)** is a voice interface for your computer: speak to it, and it handles the rest. Its dictation turns speech into clean, formatted text, lets you edit by voice and learns how you spell names. Its **Action Mode** goes further: say what you want done, and Voice Cursor works out the steps, carries them out across your connected apps and shows you the result. Open Voice Cursor is our voice-to-action work in the open, and we’ll keep making it faster and more capable.

- **Open Voice Cursor** (this repository): open source, for macOS. It uses your own OpenAI key and controls the screen, mouse and keyboard directly.
- **[Voice Cursor](https://www.voicecursor.ai/)**: dictation, editing by voice and Action Mode across your connected apps, with no API key to set up.

## Get started

1. [Download Open Voice Cursor](https://github.com/voice-cursor/open-voice-cursor/releases/latest), open the disk image and drag the app to Applications.
2. Open the app and allow **Screen Recording** and **Accessibility**.
3. Paste your OpenAI API key. Pick **GPT-6.1 Terra** (default), **GPT-6.2 Sol** or **GPT-6.3 Astra**, then choose **Check Model**.
4. Choose **Start Now** and bring a blank TextEdit document to the front. Hold **Right Command**, say “Type hello in the document” and let go. If macOS asks for microphone access, allow it and try again. You can also use the keyboard button to type the instruction.

### Build from source

```sh
git clone https://github.com/voice-cursor/open-voice-cursor.git
cd open-voice-cursor
CODESIGN_IDENTITY=- Scripts/try.sh
```

You need macOS 14+ and Swift 5.10+ (available with Xcode Command Line Tools). The script builds, signs and opens the app.

## Safety and privacy

Open Voice Cursor controls your Mac without asking before each step. Stay nearby and press **Esc** to pause immediately. It blocks password managers and recognized password fields. It can run terminal commands as you.

Screenshots, instructions and audio go directly to OpenAI under your own key. Logs stay on your Mac. Open Voice Cursor has no backend or telemetry and requires no separate account. [Privacy, cost and safety](docs/privacy-and-safety.md) · [Security policy](SECURITY.md)

[Changelog](CHANGELOG.md) · [MIT license](LICENSE)

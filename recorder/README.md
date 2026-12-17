# verbatim-rec + Verbatim.app

Swift helper behind `verbatim record`: captures your microphone and the call/system audio (Core Audio process tap, macOS 14.4+) into one stereo file.

```bash
./build.sh                                   # build, embed Info.plist, ad-hoc sign, install ~/.local/bin/verbatim-rec
verbatim-rec devices                         # input devices (* = default)
verbatim-rec apps                            # processes Core Audio knows (▶ = playing audio now)
verbatim-rec record --out DIR [--title T] [--app zoom] [--mic NAME] [--duration S] [--calendar] [--debug]
verbatim-rec finalize --out DIR              # recover audio.partial.caf -> audio.flac after a crash
```

`record` writes `DIR/audio.partial.caf` while recording (readable even after a crash) and `DIR/audio.flac` on a clean stop
(Ctrl-C / SIGTERM / `--duration`): 48 kHz, 16-bit, channel 1 = mic, channel 2 = call audio (mono). `DIR/meta.json` holds
title, start/end time, app, mic, calendar event and attendees. A status line with both channels' levels goes to stderr.

Exit codes: 0 ok, 1 stopped before any audio, 2 bad arguments / no matching device or app, 3 permission problem,
4 Core Audio never delivered audio after 5 attempts (last resort: `sudo killall coreaudiod`).

Permissions: macOS asks for Microphone, System Audio Recording and (with `--calendar`) Calendar access for
"verbatim-rec" itself — `record` re-launches itself so the prompts name this helper rather than your terminal.
If no prompt appears: System Settings → Privacy & Security → Screen & System Audio Recording / Microphone.

## Verbatim.app (menu bar)

`./build.sh` also builds `~/Applications/Verbatim.app` (skip with `VERBATIM_NO_APP=1`). It runs `verbatim record`
for you: Start / Stop & Summarize, live levels, a "Summary ready" notification, recent summaries, Open at Login.
It also reminds you to record when another app starts using the mic or a calendar meeting starts.
Scriptable: `open "verbatim://start?title=Acme%20sync"`, `open verbatim://stop`. Logs: `~/Library/Logs/verbatim/`.

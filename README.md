# verbatim

Local, speaker-labelled transcripts and meeting notes for calls you record with `verbatim record`, [Anarlog](https://anarlog.so) recordings, or any audio/video file — on Apple Silicon. Nothing leaves the machine: speech recognition, speaker detection and summaries all run locally with [MLX](https://github.com/ml-explore/mlx).

```bash
verbatim record                                 # record a call; Ctrl-C to stop, then transcribe + summarize
verbatim list                                   # recordings, ✓ = already summarized
verbatim run --latest 1                         # transcribe + summarize the newest recording
verbatim run abc12345 --hotwords "Bob, Acme"    # a specific session, with names spelled right
verbatim run abc12345 --rename "Speaker 1=Bob"  # put a real name on a speaker (no re-transcribing)
verbatim run ~/Downloads/interview.m4a          # any audio/video file ffmpeg can read
```

Output goes to `output/<date>_<title>/`:

| File | What |
|---|---|
| `summary.md` | TL;DR, key points, decisions, action items, open questions |
| `transcript.md` | timestamped, speaker-labelled transcript |
| `transcript.json` | the same as data; the source of truth that `summary.md` is built from |

## Typical workflow after a call

1. `verbatim list` to find the session id (first 8 characters are enough).
2. `verbatim run <id> --hotwords "names, company, jargon"` — names in `--hotwords` are used both to bias speech recognition and to tell the summarizer how to spell them.
3. Open `transcript.md`, see who "Speaker 1", "Speaker 2" are, then
   `verbatim run <id> --rename "Speaker 1=Bob" --rename "Speaker 2=Carol"`.
   This relabels the existing transcript in seconds and rewrites the summary with the real names.
4. If a name is consistently misheard, add it to `--hotwords` and redo the transcript with `--force`.

## Recording calls

`verbatim record` captures your microphone and the call audio (Zoom, Meet, Teams, … — anything playing on the Mac) into one stereo file: channel 1 = you, channel 2 = the call. That's the layout the speaker labelling needs, so you get your name on your lines automatically. Press Ctrl-C to stop; the recording is then transcribed and summarized.

| Flag | Meaning |
|---|---|
| `--title "Acme sync"` | name the recording (default: the calendar event happening now, else "Recording") |
| `--app zoom` | only capture this app's audio (name or bundle id substring); default: all system audio |
| `--mic NAME` | microphone (name substring); default: the system default input |
| `--duration SECONDS` | stop automatically |
| `--no-calendar` | don't look up the current calendar event (by default its title and attendee names are used, attendees as hotwords) |
| `--no-process` | only record; run `verbatim run <id>` later |
| `--no-summary`, `--hotwords` | as for `run` |

Recordings live in `~/Library/Application Support/verbatim/recordings/<id>/` (`audio.flac` + `meta.json`) and show up in `verbatim list` next to Anarlog sessions.

- **Consent:** tell everyone you're recording. In many countries (e.g. Germany, §201 StGB) recording a conversation without consent is a crime.
- **Headphones** give the cleanest you-vs-them split; with speakers your mic also hears the call, which the labelling usually still sorts out.
- **Bluetooth headset mics** (AirPods etc.) drop to low-quality "call" audio; prefer the Mac's mic or a wired one.
- The first recording asks for Microphone, System Audio Recording and Calendar access for the app you run it from (your terminal).

**Menu bar app:** `recorder/build.sh` also installs `~/Applications/Verbatim.app`, so you don't need a terminal: start/stop from the menu bar, a notification when the summary is ready, and a reminder when a call seems to start (mic in use or a calendar meeting begins). Turn on "Open at Login" in its menu.

The recorder is a small Swift helper (`recorder/`, Core Audio process taps, macOS 14.2+). Build it once:

```bash
cd recorder && ./build.sh      # builds, signs ad hoc, installs ~/.local/bin/verbatim-rec
```

## Setup (once per Mac)

Needs an Apple Silicon Mac with ≥16 GB RAM. The easy way:

```bash
git clone https://github.com/raincrash/verbatim.git && cd verbatim && ./setup.sh
```

It installs ffmpeg + uv (via Homebrew), the `verbatim` command and the recorder, asks your name, and downloads the models that fit the Mac:

| Memory | Speech model | Summary model | Download |
|---|---|---|---|
| ≥32 GB | VibeVoice-ASR bf16 (~18 GB) | Qwen3.6-35B-A3B 4-bit (~20 GB) | ~37 GB |
| <32 GB (e.g. 16 GB) | VibeVoice-ASR 4-bit (~6 GB), 25-min passes, peak ~8 GB | Qwen3.5-9B 4-bit (~6 GB) | ~12 GB |

`verbatim config` shows which one is in use; `llm` in the config file overrides the summary model. Close heavy apps while it transcribes on a 16 GB Mac.

Or by hand ([uv](https://docs.astral.sh/uv/) and ffmpeg needed):

```bash
brew install ffmpeg uv
git clone https://github.com/raincrash/verbatim.git && cd verbatim
uv sync                                  # project venv (for development / tests)
uv tool install --editable . --force     # global `verbatim` command; code edits apply immediately
mkdir -p ~/.config/verbatim && echo 'name = "Alice"' > ~/.config/verbatim/config.toml   # your name
```

Models download to `~/.cache/huggingface` on first use.
Anarlog is optional. If it's installed, its recordings are found automatically and its CLI (`anarlog`) is used read-only for titles and dates; without the CLI, sessions are still found, just titled "Untitled". Without Anarlog, record with `verbatim record` or pass file paths to `verbatim run`.

## Settings

`~/.config/verbatim/config.toml` (all optional; flags override it; `verbatim config` shows what's in effect):

```toml
name = "Alice"                    # your speaker label + how summaries refer to you
hotwords = "Acme, Kubernetes"     # always-on names/jargon, merged with --hotwords
engine = "vibevoice"              # vibevoice | parakeet | whisper
llm = "mlx-community/Qwen3.6-35B-A3B-4bit"
mic_channel = 1                   # Anarlog records your mic on channel 1
output_dir = "~/Documents/verbatim"
sessions_dir = "~/Library/Application Support/anarlog/sessions"
recordings_dir = "~/Library/Application Support/verbatim/recordings"   # verbatim record
shared_dir = "~/Library/Mobile Documents/com~apple~CloudDocs/verbatim"   # off by default; see below
```

## Record on one Mac, transcribe on another

Optional, and the one feature that puts audio outside the Mac: recordings go to whatever folder you choose. iCloud Drive is only end-to-end encrypted with Advanced Data Protection turned on.

Put this in `config.toml` on **both** Macs (same Apple Account, iCloud Drive on):

```toml
shared_dir = "~/Library/Mobile Documents/com~apple~CloudDocs/verbatim"
output_dir = "~/Library/Mobile Documents/com~apple~CloudDocs/verbatim/output"
```

- **Recording Mac:** `verbatim push` copies finished recordings (Anarlog and `verbatim record`) with their title, date and attendees to `<shared_dir>/recordings`. `verbatim push --install` does it every 5 minutes in the background; `--uninstall` stops it.
- **Transcribing Mac:** `verbatim list` and `verbatim run` include the shared recordings. Anarlog isn't needed. Results land in the shared `output_dir`, so both Macs see them.

### Setting up the transcribing Mac

1. Sign in to the same Apple Account and turn on iCloud Drive.
2. Clone the repo (or `git pull` in an existing clone) and run `./setup.sh`. It installs everything and downloads the models that fit this Mac.
3. Add the shared folders to the config. This replaces any existing `shared_dir` / `output_dir` lines and keeps the rest:

   ```bash
   cfg=~/.config/verbatim/config.toml
   icloud='~/Library/Mobile Documents/com~apple~CloudDocs/verbatim'
   sed -i '' -E '/^(shared_dir|output_dir) *=/d' "$cfg"
   printf 'shared_dir = "%s"\noutput_dir = "%s/output"\n' "$icloud" "$icloud" >> "$cfg"
   ```
4. `verbatim list` should show the calls from the recording Mac, with their titles. Allow access if macOS asks about iCloud Drive.
5. `verbatim run --latest 1` to try one call, then `verbatim run` for everything without a summary.

Transcribing is started by hand; only the copying is automatic. Don't run `verbatim push --install` here unless this Mac records calls too.

If `verbatim list` is empty, open `iCloud Drive/verbatim/recordings` in Finder: a call appears once both its audio and its `meta.json` have arrived. If the folder isn't there, check the Apple Account, and check `~/Library/Logs/verbatim-push.log` on the recording Mac. The first read of a call can pause while iCloud downloads the audio.

Originals are never changed and shared copies are never deleted automatically. Once a call is transcribed you can delete its folder under `recordings`; it won't be copied again.

## All `run` options

| Flag | Meaning |
|---|---|
| `targets…` | session id prefixes and/or file paths; none = every session without a summary |
| `--latest N` | only the N newest |
| `--hotwords "A, B"` | names/jargon to spell right |
| `--rename "OLD=NEW"` | relabel a speaker; repeatable |
| `--name NAME` | your label (default from config) |
| `--engine` | `vibevoice` (default: most accurate, who-spoke-when), `parakeet` (fastest, no speakers), `whisper` (99 languages, no speakers) |
| `--no-summary` | transcripts only |
| `--no-speakers` | skip speaker labelling |
| `--force` | redo the transcript even if one exists (summaries are always regenerated for the sessions you run) |
| `--debug` | full tracebacks |

## How it works

| Step | Model | Notes |
|---|---|---|
| Speech-to-text (default) | [`microsoft/VibeVoice-ASR`](https://huggingface.co/microsoft/VibeVoice-ASR) 9B, MLX bf16 via `mlx-audio` | up to ~60 min per pass with full context; outputs who-spoke-when and timestamps; takes the title + hotwords as context |
| `--engine parakeet` | [`parakeet-tdt-0.6b-v3`](https://huggingface.co/mlx-community/parakeet-tdt-0.6b-v3) | much faster, very good English; no diarization (you vs. "Them") |
| `--engine whisper` | [`whisper-large-v3-turbo`](https://huggingface.co/mlx-community/whisper-large-v3-turbo) | 99 languages / code-switching; no diarization |
| Summary | [`Qwen3.6-35B-A3B` 4-bit](https://huggingface.co/mlx-community/Qwen3.6-35B-A3B-4bit) via `mlx-lm` | MoE, ~3B active params, ~20 GB |

**Who is you?** Anarlog and `verbatim record` both record your mic on channel 1 and the call audio on channel 2. The diarized speaker heard mostly on the mic gets your name; everyone else is "Speaker 1, 2, …" by talk time. Files without separate channels just get "Speaker 1, 2, …".

Recordings over 55 min are split into parts; diarization restarts per part, so speakers in later parts are suffixed `/p2`, `/p3` (you are still detected in every part).

Transcription runs for all selected sessions first, then summaries, so the two big models never share RAM. Outputs are matched to sessions by the id inside `transcript.json`, so renaming an output folder or a meeting title in Anarlog is safe.

## Development

```bash
uv run pytest            # fast tests, no models needed
uv run ruff check src tests && uv run ruff format src tests
uv run python -m verbatim --help
```

Code map (`src/verbatim/`):

| Module | Responsibility |
|---|---|
| `cli.py` | argument parsing, `list` / `run` / `record` / `config` commands |
| `config.py` | model ids, defaults, `config.toml` loading |
| `anarlog.py` | the `Session` type; finding sessions + metadata via the `anarlog` CLI, resolving CLI targets |
| `recordings.py` | verbatim's own recordings (`meta.json`) and driving the `verbatim-rec` helper |
| `audio.py` | ffmpeg decoding |
| `asr.py` | the three speech-to-text engines |
| `speakers.py` | mic-vs-call speaker labelling, numbering, `--rename` |
| `transcript.py` | `Segment`/`Transcript` data, Markdown rendering, output folder lookup |
| `summary.py` | the summary prompt and the mlx-lm wrapper |
| `pipeline.py` | the two-phase transcribe → summarize run |

`recorder/` is the Swift helper `verbatim-rec` (mic + process-tap capture → stereo FLAC); see `recorder/README.md`.

## License

[MIT](LICENSE). Model weights are downloaded from Hugging Face under their own licenses.

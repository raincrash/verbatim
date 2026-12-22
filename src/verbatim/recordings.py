"""verbatim's own recordings: made by `verbatim record` (the Swift `verbatim-rec` helper), no Anarlog needed.

Layout, one folder per recording:
    <recordings_dir>/<id>/audio.flac   stereo: channel 1 = your mic, channel 2 = call/system audio
    <recordings_dir>/<id>/meta.json    {"title", "started_at", "ended_at", "app", "mic", "attendees", ...}
"""

from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
from datetime import datetime
from pathlib import Path

from .anarlog import Session

# First match wins; .mp3 is Anarlog audio copied by `verbatim push`.
AUDIO_NAMES = ("audio.flac", "audio.partial.caf", "audio.caf", "audio.wav", "audio.mp3")
RECORDER = "verbatim-rec"


def _audio_file(folder: Path) -> Path | None:
    for name in AUDIO_NAMES:
        if (folder / name).is_file() and (folder / name).stat().st_size > 0:
            return folder / name
    return None


def read_meta(folder: Path) -> dict:
    try:
        return json.loads((folder / "meta.json").read_text())
    except (OSError, json.JSONDecodeError):
        return {}


def load(folder: Path) -> Session | None:
    """The recording in `folder` as a Session, or None if it has no audio yet."""
    audio = _audio_file(folder)
    if not audio:
        return None
    meta = read_meta(folder)
    return Session(
        id=folder.name,
        audio=audio,
        title=meta.get("title") or meta.get("calendar_event") or "Recording",
        started_at=meta.get("started_at"),
        from_anarlog=False,
        names=[n for n in meta.get("attendees") or [] if isinstance(n, str) and n.strip()],
    )


def discover(recordings_dir: Path, *, require_meta: bool = False) -> list[Session]:
    """Every recording with audio, newest first. `require_meta` skips folders still syncing from another Mac."""
    if not recordings_dir.is_dir():
        return []
    folders = [d for d in recordings_dir.iterdir() if d.is_dir() and (not require_meta or read_meta(d))]
    sessions = [s for d in folders if (s := load(d))]
    return sorted(sessions, key=lambda s: s.date, reverse=True)


def recorder_exe() -> str:
    exe = shutil.which(RECORDER) or str(Path.home() / ".local/bin" / RECORDER)
    if not os.access(exe, os.X_OK):
        build_dir = Path(__file__).resolve().parents[2] / "recorder"
        raise SystemExit(f"{RECORDER} not found. Build and install it once with:\n  cd {build_dir} && ./build.sh")
    return exe


def new_folder(recordings_dir: Path) -> Path:
    folder = recordings_dir / datetime.now().strftime("%Y%m%d-%H%M%S")
    folder.mkdir(parents=True, exist_ok=False)
    return folder


def record(
    folder: Path,
    *,
    title: str | None = None,
    app: str | None = None,
    mic: str | None = None,
    duration: float | None = None,
    calendar: bool = True,
) -> int:
    """Run the recorder until Ctrl-C (or `duration`). Returns its exit code."""
    cmd = [recorder_exe(), "record", "--out", str(folder)]
    for flag, value in (("--title", title), ("--app", app), ("--mic", mic)):
        if value:
            cmd += [flag, value]
    if duration:
        cmd += ["--duration", str(duration)]
    if calendar:
        cmd.append("--calendar")
    proc = subprocess.Popen(cmd)
    while True:
        try:
            code = proc.wait()
            break
        except KeyboardInterrupt:
            # The terminal already sent SIGINT to the recorder (same process group); make sure, then
            # keep waiting so it can finish writing the file.
            if proc.poll() is None:
                proc.send_signal(signal.SIGINT)
    finalize(folder)
    return code


def finalize(folder: Path) -> None:
    """Turn a crash-left audio.partial.caf into audio.flac (no-op if the recorder already did)."""
    if (folder / "audio.partial.caf").is_file() and not (folder / "audio.flac").is_file():
        subprocess.run([recorder_exe(), "finalize", "--out", str(folder)], check=False)

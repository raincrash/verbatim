"""`verbatim push`: copy finished recordings to a folder shared with another Mac (e.g. iCloud Drive).

Layout: <shared_dir>/recordings/<id>/{audio.*, meta.json}, the same as verbatim's own recordings, so the
other Mac needs neither Anarlog nor its database. One way only: originals are never changed, and nothing
in the shared folder is ever deleted.
"""

from __future__ import annotations

import json
import os
import plistlib
import shutil
import subprocess
import time
from dataclasses import dataclass, field
from pathlib import Path

from . import anarlog, recordings
from .config import Settings
from .transcript import output_index

SETTLE_SEC = 120  # audio written to more recently than this may still be recording
INTERVAL_SEC = 300
AGENT_LABEL = "com.github.raincrash.verbatim.push"
AGENT_PLIST = Path.home() / "Library/LaunchAgents" / f"{AGENT_LABEL}.plist"
AGENT_LOG = Path.home() / "Library/Logs/verbatim-push.log"


@dataclass
class PushResult:
    copied: list[str] = field(default_factory=list)  # titles whose audio was (re)copied
    updated: list[str] = field(default_factory=list)  # titles where only the details changed
    waiting: list[str] = field(default_factory=list)  # titles that may still be recording
    no_details: list[str] = field(default_factory=list)  # Anarlog ids its CLI knows nothing about


def _replace(target: Path, write) -> None:
    """Write via a temp file so the other Mac never sees half a file."""
    tmp = target.with_name(f".{target.name}.{os.getpid()}.tmp")
    try:
        write(tmp)
        os.replace(tmp, target)
    finally:
        tmp.unlink(missing_ok=True)


def _audio_changed(src: Path, dst: Path) -> bool:
    if not dst.exists():
        return True
    a, b = src.stat(), dst.stat()
    return a.st_size != b.st_size or a.st_mtime > b.st_mtime + 2


def push(settings: Settings) -> PushResult:
    if not settings.shared_dir:
        raise ValueError('set shared_dir in the config file first, e.g. shared_dir = "~/…/verbatim"')
    result = PushResult()
    dest = settings.shared_dir / "recordings"
    transcribed = output_index(settings.output_dir)

    def sync(session: anarlog.Session, stamp: str | None, details) -> None:
        folder = dest / session.id
        target = folder / session.audio.name
        if not target.exists() and session.id in transcribed:
            return  # the copy was cleaned up after transcribing, or was never needed
        if time.time() - session.audio.stat().st_mtime < SETTLE_SEC:
            result.waiting.append(session.title)
            return
        old = recordings.read_meta(folder)
        if not old or old.get("source_version") != stamp:
            meta = {**details(), "source_version": stamp}
            folder.mkdir(parents=True, exist_ok=True)
            text = json.dumps(meta, indent=2, ensure_ascii=False)
            _replace(folder / "meta.json", lambda tmp: tmp.write_text(text))
            if target.exists():
                result.updated.append(session.title)
        if _audio_changed(session.audio, target):
            _replace(target, lambda tmp: shutil.copy2(session.audio, tmp))
            result.copied.append(session.title)

    if settings.sessions_dir.exists():
        meetings = anarlog.meetings()
        for audio in sorted(settings.sessions_dir.glob("*/audio.mp3")):
            sid = audio.parent.name
            m = meetings.get(sid)
            if not m:
                result.no_details.append(sid)
                continue
            title = m.get("title") or "Untitled"
            started = m.get("started_at") or m.get("created_at")

            def details(sid=sid, m=m, title=title, started=started) -> dict:
                return {
                    "title": title,
                    "started_at": started,
                    "ended_at": m.get("ended_at"),
                    "attendees": anarlog.participant_names(sid),
                    "source": "anarlog",
                }

            sync(anarlog.Session(sid, audio, title, started), m.get("updated_at"), details)

    for session in recordings.discover(settings.recordings_dir):
        if not session.audio.name.startswith("audio.partial"):
            meta = recordings.read_meta(session.audio.parent)
            sync(session, json.dumps(meta, sort_keys=True), lambda meta=meta: meta)
    return result


def launch_agent(exe: Path, log: Path) -> bytes:
    """The launchd job that runs `verbatim push` in the background."""
    return plistlib.dumps(
        {
            "Label": AGENT_LABEL,
            "ProgramArguments": [str(exe), "push"],
            "StartInterval": INTERVAL_SEC,
            "RunAtLoad": True,
            "ProcessType": "Background",
            "StandardOutPath": str(log),
            "StandardErrorPath": str(log),
        }
    )


def _launchctl(*args: str, check: bool = True) -> None:
    subprocess.run(["launchctl", *args], check=check, capture_output=not check)


def install_agent() -> None:
    exe = shutil.which("verbatim")
    if not exe:
        raise ValueError("the global `verbatim` command is missing; run: uv tool install --editable . --force")
    AGENT_PLIST.parent.mkdir(parents=True, exist_ok=True)
    uninstall_agent()
    AGENT_PLIST.write_bytes(launch_agent(Path(exe), AGENT_LOG))
    _launchctl("bootstrap", f"gui/{os.getuid()}", str(AGENT_PLIST))


def uninstall_agent() -> None:
    _launchctl("bootout", f"gui/{os.getuid()}/{AGENT_LABEL}", check=False)
    AGENT_PLIST.unlink(missing_ok=True)

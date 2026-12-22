"""`verbatim push`: copying finished recordings to a folder shared with another Mac."""

from __future__ import annotations

import json
import os
import plistlib
import time
from pathlib import Path

import pytest

from verbatim import anarlog, push, recordings
from verbatim.cli import all_sessions, build_parser
from verbatim.config import Settings

MEETING = {"title": "Acme sync", "started_at": "2026-01-02T09:00:00Z", "ended_at": None, "updated_at": "v1"}


@pytest.fixture
def setup(tmp_path: Path, monkeypatch):
    """One finished Anarlog session, with the Anarlog CLI faked. Returns (settings, meetings, audio)."""
    settings = Settings(
        sessions_dir=tmp_path / "sessions",
        recordings_dir=tmp_path / "recordings",
        output_dir=tmp_path / "output",
        shared_dir=tmp_path / "shared",
    )
    audio = settings.sessions_dir / "abc-123" / "audio.mp3"
    audio.parent.mkdir(parents=True)
    _write(audio, b"one")
    meetings = {"abc-123": dict(MEETING)}
    monkeypatch.setattr(anarlog, "meetings", lambda: meetings)
    monkeypatch.setattr(anarlog, "participant_names", lambda sid: ["Bob"])
    return settings, meetings, audio


def _write(path: Path, data: bytes, age: float = 3600) -> None:
    path.write_bytes(data)
    os.utime(path, (time.time() - age,) * 2)


def _shared(settings: Settings) -> list[anarlog.Session]:
    return recordings.discover(settings.shared_dir / "recordings", require_meta=True)


def test_push_copies_audio_and_details_once(setup):
    settings, _, audio = setup
    assert push.push(settings).copied == ["Acme sync"]
    (s,) = _shared(settings)
    assert (s.id, s.title, s.names, s.started_at) == ("abc-123", "Acme sync", ["Bob"], MEETING["started_at"])
    assert s.audio.read_bytes() == b"one" and audio.read_bytes() == b"one"
    assert sorted(p.name for p in s.audio.parent.iterdir()) == ["audio.mp3", "meta.json"]  # no temp files left
    again = push.push(settings)
    assert not again.copied and not again.updated


def test_push_waits_until_the_recording_is_finished(setup):
    settings, _, audio = setup
    _write(audio, b"still recording", age=5)
    result = push.push(settings)
    assert not result.copied and result.waiting == ["Acme sync"]
    assert _shared(settings) == []


def test_push_follows_a_resumed_recording_and_a_new_title(setup):
    settings, meetings, audio = setup
    push.push(settings)
    _write(audio, b"one and more", age=600)
    meetings["abc-123"].update(title="Acme kickoff", updated_at="v2")
    push.push(settings)
    (s,) = _shared(settings)
    assert s.title == "Acme kickoff" and s.audio.read_bytes() == b"one and more"


def test_push_skips_anarlog_when_its_details_are_unavailable(setup):
    # Without the CLI every call would arrive as "Untitled": leave it for the next run instead.
    settings, meetings, _ = setup
    meetings.clear()
    result = push.push(settings)
    assert not result.copied and result.no_details == ["abc-123"]
    assert _shared(settings) == []


def test_push_does_not_bring_back_a_deleted_copy_that_is_already_transcribed(setup):
    settings, _, _ = setup
    done = settings.output_dir / "2026-01-02_call"
    done.mkdir(parents=True)
    (done / "transcript.json").write_text('{"id": "abc-123"}')
    assert not push.push(settings).copied
    assert _shared(settings) == []


def test_push_includes_own_recordings_but_not_unfinished_ones(setup):
    settings, _, _ = setup
    for name, audio in (("20260101-090000", "audio.flac"), ("20260101-100000", "audio.partial.caf")):
        folder = settings.recordings_dir / name
        folder.mkdir(parents=True)
        _write(folder / audio, b"x")
        (folder / "meta.json").write_text(json.dumps({"title": name, "attendees": ["Carol"]}))
    assert set(push.push(settings).copied) == {"Acme sync", "20260101-090000"}
    assert {s.id for s in _shared(settings)} == {"abc-123", "20260101-090000"}


def test_push_needs_a_shared_dir():
    with pytest.raises(ValueError, match="shared_dir"):
        push.push(Settings())


def test_shared_recordings_are_listed_once_and_only_when_complete(setup, tmp_path: Path):
    settings, _, _ = setup
    push.push(settings)
    half = settings.shared_dir / "recordings" / "half-synced"  # audio arrived from iCloud before meta.json
    half.mkdir()
    (half / "audio.mp3").write_bytes(b"x")
    args = build_parser(settings).parse_args(["list"])
    (here,) = all_sessions(args, settings.shared_dir)
    assert here.from_anarlog  # this Mac prefers its own original
    args.sessions_dir = tmp_path / "missing"  # the other Mac has no Anarlog
    (there,) = all_sessions(args, settings.shared_dir)
    assert there.id == "abc-123" and there.title == "Acme sync" and not there.from_anarlog


def test_settings_expand_shared_dir(tmp_path: Path):
    cfg = tmp_path / "config.toml"
    cfg.write_text('shared_dir = "~/shared"\n')
    assert Settings.load(cfg).shared_dir == Path.home() / "shared"
    assert Settings().shared_dir is None


def test_launch_agent_runs_push_every_few_minutes(tmp_path: Path):
    job = plistlib.loads(push.launch_agent(tmp_path / "bin/verbatim", tmp_path / "push.log"))
    assert job["ProgramArguments"] == [str(tmp_path / "bin/verbatim"), "push"]
    assert job["StartInterval"] == 300 and job["RunAtLoad"]

"""Command line: `verbatim list`, `verbatim run`, `verbatim record`, `verbatim push`, `verbatim config`."""

from __future__ import annotations

import argparse
import sys
from datetime import datetime
from pathlib import Path

from . import __doc__ as PACKAGE_DOC
from . import anarlog, recordings
from . import push as push_mod
from .audio import require_ffmpeg
from .config import ASR_MODELS, SMALL_MAC, Settings, config_path, ram_gb
from .pipeline import RunOptions, is_done, output_folder, run
from .speakers import parse_renames
from .transcript import output_index


def _merge_hotwords(*parts: str) -> str:
    words = [w.strip() for p in parts for w in p.split(",") if w.strip()]
    return ", ".join(dict.fromkeys(words))


def build_parser(settings: Settings) -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="verbatim", description=PACKAGE_DOC, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    sub = ap.add_subparsers(dest="command", required=True)

    def common(p: argparse.ArgumentParser) -> None:
        p.add_argument("--sessions-dir", type=Path, default=settings.sessions_dir, help="Anarlog sessions folder")
        p.add_argument(
            "--recordings-dir", type=Path, default=settings.recordings_dir, help="`verbatim record` recordings folder"
        )
        p.add_argument("--output", type=Path, default=settings.output_dir, help="where results are written")

    p_list = sub.add_parser("list", help="show recordings: Anarlog + `verbatim record` (✓ = summary exists)")
    p_list.add_argument("-n", type=int, default=0, metavar="N", help="only the N most recent")
    common(p_list)

    p_run = sub.add_parser(
        "run",
        help="transcribe + summarize sessions or audio files",
        description="With no targets, processes every session that has no summary yet.",
    )
    p_run.add_argument("targets", nargs="*", help="Anarlog session id prefixes and/or audio/video file paths")
    p_run.add_argument("--latest", type=int, metavar="N", help="only the N most recent sessions")
    p_run.add_argument(
        "--name",
        default=settings.name,
        help=f"your name: your speaker label and how summaries refer to you (now: {settings.name!r})",
    )
    p_run.add_argument("--hotwords", default="", help="comma-separated names/jargon to spell right (added to config)")
    p_run.add_argument(
        "--rename",
        action="append",
        default=[],
        metavar="'OLD=NEW'",
        help="rename a speaker label, e.g. --rename 'Speaker 1=Bob' (repeatable; works on "
        "existing transcripts without re-transcribing)",
    )
    p_run.add_argument(
        "--engine",
        choices=list(ASR_MODELS),
        default=settings.engine,
        help="vibevoice: most accurate + who-spoke-when; parakeet: fastest; whisper: 99 languages",
    )
    p_run.add_argument("--llm", default=settings.llm, help="mlx-lm model repo used for summaries")
    p_run.add_argument("--no-summary", action="store_true", help="transcripts only")
    p_run.add_argument("--no-speakers", action="store_true", help="skip speaker labelling")
    p_run.add_argument(
        "--mic-channel",
        type=int,
        choices=[1, 2],
        default=settings.mic_channel,
        help="which stereo channel is your mic (Anarlog: 1)",
    )
    p_run.add_argument("--them", default="Them", help="label for the call side when the engine has no diarization")
    p_run.add_argument("--force", action="store_true", help="redo transcripts even if they exist")
    p_run.add_argument("--debug", action="store_true", help="print full tracebacks on failure")
    common(p_run)

    p_rec = sub.add_parser(
        "record",
        help="record a call (your mic + call audio) until Ctrl-C, then transcribe + summarize it",
        description="Records your microphone (channel 1) and the call / system audio (channel 2) with the "
        "verbatim-rec helper. Press Ctrl-C to stop. Make sure everyone on the call agrees to being recorded.",
    )
    p_rec.add_argument("--title", help="name for the recording (default: the current calendar event, else 'Recording')")
    p_rec.add_argument("--app", help="only record audio from this app (name or bundle id substring, e.g. zoom)")
    p_rec.add_argument("--mic", help="microphone to use (name substring; default: system default input)")
    p_rec.add_argument("--duration", type=float, metavar="SECONDS", help="stop automatically after this long")
    p_rec.add_argument("--no-calendar", action="store_true", help="don't look up the current calendar event")
    p_rec.add_argument("--no-process", action="store_true", help="only record; transcribe later with `verbatim run`")
    p_rec.add_argument("--no-summary", action="store_true", help="transcribe but don't summarize")
    p_rec.add_argument("--hotwords", default="", help="extra names/jargon for this call")
    p_rec.add_argument("--debug", action="store_true", help="print full tracebacks on failure")
    common(p_rec)

    p_push = sub.add_parser(
        "push",
        help="copy finished recordings to shared_dir (e.g. iCloud Drive) for another Mac to transcribe",
        description="One-way copy of finished recordings to <shared_dir>/recordings. Originals are never changed.",
    )
    group = p_push.add_mutually_exclusive_group()
    group.add_argument("--install", action="store_true", help="run this every 5 minutes in the background")
    group.add_argument("--uninstall", action="store_true", help="stop the background job")

    sub.add_parser("config", help="show the config file location and effective settings")
    return ap


def all_sessions(args: argparse.Namespace, shared_dir: Path | None = None) -> list[anarlog.Session]:
    """Anarlog sessions + verbatim's own recordings + those pushed by another Mac, newest first."""
    sessions = anarlog.discover(args.sessions_dir) if args.sessions_dir.exists() else []
    sessions += recordings.discover(args.recordings_dir)
    if shared_dir:
        here = {s.id for s in sessions}  # prefer this Mac's originals over its own pushed copies
        shared = recordings.discover(shared_dir / "recordings", require_meta=True)
        sessions += [s for s in shared if s.id not in here]
    return sorted(sessions, key=lambda s: s.date, reverse=True)


def cmd_list(args: argparse.Namespace, settings: Settings) -> int:
    opts = RunOptions(output_dir=args.output)
    index = output_index(args.output)
    sessions = all_sessions(args, settings.shared_dir)
    for s in sessions[: args.n or None]:
        mark = "✓" if is_done(s, opts, index) else " "
        print(f"{mark} {s.id[:8]}  {s.date:%Y-%m-%d %H:%M}  {s.title}")
    if not sessions:
        print(f"No recordings found in {args.sessions_dir} or {args.recordings_dir}")
    return 0


def cmd_run(args: argparse.Namespace, settings: Settings) -> int:
    require_ffmpeg()
    opts = RunOptions(
        output_dir=args.output,
        engine=args.engine,
        llm=args.llm,
        me=args.name,
        them=args.them,
        mic_channel=args.mic_channel,
        label_speakers=not args.no_speakers,
        hotwords=_merge_hotwords(settings.hotwords, args.hotwords),
        renames=parse_renames(args.rename),
        force=args.force,
        summarize=not args.no_summary,
        debug=args.debug,
    )
    sessions = all_sessions(args, settings.shared_dir)
    if args.targets:
        sessions = anarlog.resolve(args.targets, sessions)
    elif not args.force:
        index = output_index(args.output)
        sessions = [s for s in sessions if not is_done(s, opts, index)]
    if args.latest:
        sessions = sessions[: args.latest]
    if not sessions:
        print("Nothing to do (everything is summarized; pass a session id to redo one).")
        return 0
    failed = run(sessions, opts)
    if len(sessions) == 1 and not failed:
        print(f"Done: {output_folder(sessions[0], opts)}")
    return 1 if failed else 0


def cmd_record(args: argparse.Namespace, settings: Settings) -> int:
    require_ffmpeg()
    recordings.recorder_exe()  # fail early with build instructions if the helper is missing
    folder = recordings.new_folder(args.recordings_dir)
    print(f"Recording to {folder} — press Ctrl-C to stop.")
    code = recordings.record(
        folder,
        title=args.title,
        app=args.app,
        mic=args.mic,
        duration=args.duration,
        calendar=not args.no_calendar,
    )
    session = recordings.load(folder)
    if not session:
        print(f"No audio was recorded (recorder exit code {code}).")
        return code or 1
    print(f"Saved {session.audio} ({session.title}).")
    if args.no_process:
        print(f"Transcribe it later with: verbatim run {session.id}")
        return 0
    opts = RunOptions(
        output_dir=args.output,
        engine=settings.engine,
        llm=settings.llm,
        me=settings.name,
        mic_channel=1,  # verbatim-rec always writes the mic on channel 1
        hotwords=_merge_hotwords(settings.hotwords, args.hotwords),
        summarize=not args.no_summary,
        debug=args.debug,
    )
    failed = run([session], opts)
    if not failed:
        print(f"Done: {output_folder(session, opts)}")
    return 1 if failed else 0


def cmd_push(args: argparse.Namespace, settings: Settings) -> int:
    if args.uninstall:
        push_mod.uninstall_agent()
        print("Background push stopped.")
        return 0
    result = push_mod.push(settings)
    now = f"{datetime.now():%Y-%m-%d %H:%M}"
    for label, items in (("copied", result.copied), ("updated details", result.updated)):
        for item in items:
            print(f"{now}  {label}: {item}")
    if result.no_details:
        print(f"{now}  skipped, no details from the anarlog CLI: {', '.join(i[:8] for i in result.no_details)}")
    if sys.stdout.isatty() or args.install:  # keep the background job's log free of "nothing to do" lines
        for item in result.waiting:
            print(f"may still be recording, will retry: {item}")
        if not (result.copied or result.updated):
            print("Nothing new to copy.")
    if args.install:
        push_mod.install_agent()
        print(f"Background push installed: every 5 minutes, log in {push_mod.AGENT_LOG}")
    return 0


def cmd_config(settings: Settings) -> int:
    path = config_path()
    print(f"config file: {path} ({'found' if path.exists() else 'not created yet; built-in defaults in use'})")
    for key, value in vars(settings).items():
        print(f"  {key} = {str(value)!r}")
    size = "small (< 32 GB): 4-bit / 9B models" if SMALL_MAC else "large: full-size models"
    print(f"memory: {ram_gb():.0f} GB, {size}; speech model {ASR_MODELS['vibevoice']}")
    return 0


def main(argv: list[str] | None = None) -> int:
    try:
        settings = Settings.load()
    except ValueError as e:
        raise SystemExit(f"config error: {e}") from e
    args = build_parser(settings).parse_args(argv)
    if args.command == "list":
        return cmd_list(args, settings)
    if args.command == "config":
        return cmd_config(settings)
    if args.command == "record":
        return cmd_record(args, settings)
    try:
        if args.command == "push":
            return cmd_push(args, settings)
        return cmd_run(args, settings)
    except ValueError as e:  # bad --rename etc.
        raise SystemExit(str(e)) from e

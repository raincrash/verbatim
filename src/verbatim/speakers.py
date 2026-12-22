"""Speaker labels: find which diarized speaker is you, number the rest, apply manual renames."""

from __future__ import annotations

import numpy as np

from .transcript import Segment

MIN_MIC_MARGIN_DB = 10.0  # how much more mic-heavy than the call side "you" must be
SILENT_CHANNEL_DB = -90.0  # a call channel quieter than this over the whole recording carried no audio


def _db(x: np.ndarray) -> float:
    return float(20 * np.log10(np.sqrt(np.mean(x**2)) + 1e-9))


def label_from_channels(
    segments: list[Segment], stereo: np.ndarray, sample_rate: int, me: str, them: str, mic_channel: int
) -> None:
    """Label speakers in place using Anarlog's two channels (your mic vs call audio).

    Per segment, whichever channel is louder relative to its own typical level decides mic vs call.
    With diarized ids, the id mostly heard on the mic becomes `me` and the others "Speaker 1, 2, …"
    (ordered by talk time). Without ids, each segment is simply `me` or `them`.
    `mic_channel` is 0-based.
    """
    mic, call = stereo[:, mic_channel], stereo[:, 1 - mic_channel]
    win = sample_rate // 2
    n = len(mic) // win
    if not n or not segments:
        return

    def ref_level(ch: np.ndarray) -> float:  # typical level while that channel is active
        levels = np.array([_db(ch[i * win : (i + 1) * win]) for i in range(n)])
        return float(np.median(levels[levels >= np.percentile(levels, 60)]))

    if _db(call) < SILENT_CHANNEL_DB:
        # Nothing played on the call side (a voice memo, an in-person chat): the relative test below would
        # compare against digital silence, so every voice comes from the mic. With one voice that is you;
        # with several in the room there is no way to tell which one, so just number them.
        ids = {s.speaker for s in segments}
        if len(ids) > 1:
            number_speakers(segments)
        else:
            for s in segments:
                s.speaker = me
        return

    mic_ref, call_ref = ref_level(mic), ref_level(call)

    def on_mic(s: Segment) -> bool:
        a = int(s.start * sample_rate)
        b = max(int(s.end * sample_rate), a + 1)
        return (_db(mic[a:b]) - mic_ref) > (_db(call[a:b]) - call_ref)

    if not any(s.speaker for s in segments):
        for s in segments:
            s.speaker = me if on_mic(s) else them
        return

    seconds: dict[str, list[float]] = {}  # speaker id -> [seconds on mic, seconds on call]
    balance: dict[str, list[float]] = {}  # speaker id -> [sum of (mic dB - call dB) * duration, total duration]
    for s in segments:
        dur = max(s.end - s.start, 0.1)
        seconds.setdefault(s.speaker, [0.0, 0.0])[0 if on_mic(s) else 1] += dur
        a = int(s.start * sample_rate)
        b = max(int(s.end * sample_rate), a + 1)
        acc = balance.setdefault(s.speaker, [0.0, 0.0])
        acc[0] += (_db(mic[a:b]) - _db(call[a:b])) * dur
        acc[1] += dur
    mic_heavy = {spk: tot / dur for spk, (tot, dur) in balance.items()}
    # Your voice is louder on the mic than on the call channel; call audio echoed into the mic never is.
    # This floor also covers calls where every diarized id passes the relative test, so `others` is empty.
    mine = {spk for spk, (on_mic_s, on_call_s) in seconds.items() if on_mic_s > on_call_s and mic_heavy[spk] > 0}
    others = set(seconds) - mine
    if others:
        # Guard against speaker echo: your voice is far more mic-heavy than anyone on the call side
        # (>20 dB in real calls). Call audio leaking into the mic (laptop speakers, or you never spoke)
        # can fool the relative test above, but never by this much.
        call_side = max(mic_heavy[spk] for spk in others)
        mine = {spk for spk in mine if mic_heavy[spk] >= call_side + MIN_MIC_MARGIN_DB}
    names: dict[str, str] = {}
    k = 1
    for spk, _ in sorted(seconds.items(), key=lambda kv: -sum(kv[1])):
        if spk in mine:
            names[spk] = me
        else:
            names[spk] = f"Speaker {k}"
            k += 1
    for s in segments:
        s.speaker = names[s.speaker]


def number_speakers(segments: list[Segment]) -> None:
    """For files without mic/call channels: map raw diarization ids to "Speaker 1, 2, …" in order of appearance."""
    ids: dict[str, str] = {}
    for s in segments:
        if s.speaker:
            s.speaker = ids.setdefault(s.speaker, f"Speaker {len(ids) + 1}")


def parse_renames(pairs: list[str]) -> dict[str, str]:
    """`["Speaker 1=Bob", "Speaker 2 = Carol"]` -> {"Speaker 1": "Bob", "Speaker 2": "Carol"}."""
    out: dict[str, str] = {}
    for pair in pairs:
        old, sep, new = pair.partition("=")
        if not sep or not old.strip() or not new.strip():
            raise ValueError(f"bad --rename {pair!r}; expected 'Old label=New name'")
        out[old.strip()] = new.strip()
    return out


def apply_renames(segments: list[Segment], renames: dict[str, str]) -> bool:
    """Rename speaker labels in place. Returns True if anything changed."""
    changed = False
    for s in segments:
        if s.speaker in renames:
            s.speaker = renames[s.speaker]
            changed = True
    return changed

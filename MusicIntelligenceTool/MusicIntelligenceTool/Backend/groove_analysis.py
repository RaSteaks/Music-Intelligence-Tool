"""Drum/bass onset coincidences measured from the two actual stems."""
from bisect import bisect_left, bisect_right
from pathlib import Path
import subprocess
import sys

from analysis_support import cut, mark


def stem_attacks(path, name):
    import numpy as np
    import soundfile as sf
    from scipy.signal import find_peaks

    audio, sr = sf.read(path, always_2d=True, dtype="float32")
    hop = max(1, round(sr * .01))
    size = hop * 4
    window = np.hanning(size)
    frequencies = np.fft.rfftfreq(size, 1 / sr)
    band = (frequencies >= 35) & (frequencies <= (1600 if name == "bass" else 12000))
    # Per-channel spectra preserve anti-phase stems. Process in small batches for long selections.
    padded = np.pad(audio, ((size // 2, size // 2), (0, 0)))
    frames = np.lib.stride_tricks.sliding_window_view(padded, size, axis=0)[::hop]
    flux = []
    previous = np.zeros(band.sum())
    for begin in range(0, len(frames), 128):
        spectrum = np.abs(np.fft.rfft(frames[begin:begin+128] * window, axis=-1)).mean(axis=1)[:, band]
        levels = np.log1p(spectrum)
        flux.extend(np.maximum(np.diff(levels, axis=0, prepend=previous[None, :]), 0).sum(axis=1))
        previous = levels[-1]
    flux = np.asarray(flux)
    if not len(audio) or not np.any(flux > 1e-5):
        return [], len(audio) / sr
    prominence = max(np.max(flux) * .045, np.median(flux) * 2, .01)
    peaks, _ = find_peaks(np.pad(flux, 1), prominence=prominence, distance=5)
    duration = len(audio) / sr
    return [float((i-1)*hop/sr) for i in peaks if 0 <= (i-1)*hop/sr < duration], duration


def analyze_groove(start, end, record, scratch):
    attacks = {}
    warnings, coverage = [], []
    for name, title in (("drums", "鼓"), ("bass", "贝斯")):
        path = record.get("stems", {}).get(name)
        if not path or not Path(path).is_file():
            warnings.append(f"缺少{title}轨，未测量该声部。")
            continue
        clip = scratch / (name + "-onsets.wav")
        try:
            cut(path, clip, start, end-start)
            points, length = stem_attacks(clip, name)
        except (RuntimeError, subprocess.CalledProcessError) as error:
            # The worker's stderr stays in the local job log. Saved warnings can go to a model.
            print(f"{title}轨未能测量：{error}", file=sys.stderr)
            warnings.append(f"{title}轨未能测量。")
            continue
        if length > 0:
            attacks[name] = [start+t for t in points if start+t < end]
            coverage.append({"source": name, "start": start, "end": min(end, start+length)})
    if not coverage:
        return {"marks": [], "warnings": warnings, "coverage": []}
    marks = record.get("marks", [])
    def times(kind):
        return sorted({m["start"] for m in marks if m["kind"] == kind and not m.get("analysisStale")})
    beats = times("beat") or times("rhythm_beat")
    downbeats = times("downbeat")
    drums, bass = attacks.get("drums", []), attacks.get("bass", [])
    # One-to-one nearest pairs. Tolerance is for a shared subdivision, not evidence of microtiming.
    candidates = []
    for i, t in enumerate(drums):
        k = bisect_right(beats, t)-1
        tolerance = min(.09, (beats[k+1]-beats[k])*.16) if 0 <= k < len(beats)-1 else .06
        j = bisect_right(bass, t-tolerance)
        while j < len(bass) and bass[j] <= t+tolerance:
            candidates.append((abs(bass[j]-t), i, j))
            j += 1
    paired, used = {}, set()
    for _, i, j in sorted(candidates):
        if i not in paired and j not in used:
            paired[i] = j
            used.add(j)
    events = [(t, bass[paired[i]] if i in paired else None) for i, t in enumerate(drums)]
    events.extend((None, t) for j, t in enumerate(bass) if j not in used)
    rows = []
    for drum, low in events:
        points = [v for v in (drum, low) if v is not None]
        t, stop = min(points), max(points)
        metrics = {key: value for key, value in (("drum_s", drum), ("bass_s", low)) if value is not None}
        label = "鼓与贝斯同奏" if len(points) == 2 else ("鼓轨起音" if drum is not None else "贝斯轨起音")
        k = bisect_right(beats, t)-1
        if 0 <= k < len(beats)-1:
            phase = (t-beats[k]) / (beats[k+1]-beats[k])
            metrics.update(beat_start_s=beats[k], beat_phase=phase)
            bar = bisect_right(downbeats, t)-1
            if bar >= 0:
                first = bisect_left(beats, downbeats[bar]-.03)
                if first <= k and abs(beats[first]-downbeats[bar]) < .08:
                    metrics["bar_beat"] = 1+k-first+phase
        rows.append(mark("groove_hit", t, stop, "分轨频谱起音", label, metrics))
    metrics = {name+"_count": len(values) for name, values in attacks.items()}
    if len(attacks) == 2:
        metrics["paired_count"] = len(paired)
    rows.append(mark("groove_summary", start, max(c["end"] for c in coverage),
                     "分轨频谱起音", "鼓与贝斯拍位统计", metrics))
    return {"marks": sorted(rows, key=lambda row: row["start"]), "coverage": coverage, "warnings": warnings}

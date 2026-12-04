"""Find independently playable correspondences for one phrase in a second recording."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

import librosa
import numpy as np

from analysis_support import spectrum


def features(source, offset, length, clip):
    # A fixed small feature rate bounds memory for the full reference recording.
    subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-y", "-ss", str(offset), "-i", source,
                    "-t", str(length), "-vn", "-ar", "11025", str(clip)], check=True)
    hop = 1024
    _, sr, power = spectrum(clip, sr=11025, hop=hop, n_fft=4096)
    chroma = librosa.feature.chroma_stft(S=power, sr=sr, hop_length=hop, n_fft=4096, tuning=0)
    chroma /= np.maximum(np.linalg.norm(chroma, axis=0), 1e-6)
    accent = librosa.onset.onset_strength(S=librosa.power_to_db(power), sr=sr, hop_length=hop)
    accent = np.clip(accent / max(np.percentile(accent, 95), .1), 0, 1)
    return chroma, accent, hop/sr


def suggestions(a_path, b_path, start, end, b_duration, scratch):
    a, a_onset, step = features(a_path, start, end-start, scratch/"a.wav")
    b, b_onset, _ = features(b_path, 0, b_duration, scratch/"b.wav")
    if a.shape[1] < 12 or np.mean(np.std(a, axis=1)) < .035:
        return []
    # Coarse search compares shifted pitch classes at different speeds. It can skip
    # any unmatched intro or extra chorus; no global A-to-B path is assumed.
    samples = np.linspace(0, a.shape[1]-1, 32).astype(int)
    candidates = []
    for ratio in (.70, .85, 1, 1.18, 1.4):
        offsets = np.rint(samples*ratio).astype(int)
        starts = np.arange(0, b.shape[1]-offsets[-1], 3)
        if not starts.size:
            continue
        positions = starts[:, None] + offsets
        best_scores = np.full(len(starts), -np.inf)
        best_shifts = np.zeros(len(starts), dtype=int)
        for shift in range(-5, 7):
            scores = np.einsum("ct,ckt->k", np.roll(a[:, samples], shift, axis=0), b[:, positions])/len(samples)
            scores = .88*scores + .12*(1-np.abs(a_onset[samples]-b_onset[positions]).mean(axis=1))
            improved = scores > best_scores
            best_shifts[improved], best_scores[improved] = shift, scores[improved]
        for k in np.argsort(best_scores)[::-1][:24]:
            if best_scores[k] >= .78:
                candidates.append((float(best_scores[k]), int(starts[k]), int(starts[k]+offsets[-1]), int(best_shifts[k])))
    results = []
    for _, first, last, shift in sorted(candidates, reverse=True):
        lo, hi = first*step, min(b_duration,(last+1)*step)
        if any(min(r["b"]["end"], hi) - max(lo, r["b"]["start"]) > .25 * (hi-lo) for r in results):
            continue
        # Refine only these local intervals. Downsampling bounds the DTW matrix even for long verses.
        ai = np.linspace(0, a.shape[1]-1,min(256,a.shape[1])).astype(int)
        bi = np.linspace(first,last,min(256,last-first+1)).astype(int)
        cost = .88*np.clip(1-np.roll(a[:, ai],shift,axis=0).T @ b[:, bi],0,1) + .12*np.abs(a_onset[ai,None]-b_onset[bi])
        _, path = librosa.sequence.dtw(C=cost)
        path = path[::-1]
        score = 1-float(cost[path[:,0],path[:,1]].mean())
        if score < .8:
            continue
        anchors = []
        for index in np.linspace(1,len(ai)-2,6).astype(int):
            target = path[path[:,0]==index,1]
            if target.size:
                t = start + float(ai[index])*step
                u = float(bi[int(np.median(target))])*step
                if start < t < end and lo < u < hi and (not anchors or (t>anchors[-1]["a"] and u>anchors[-1]["b"])):
                    anchors.append({"a": t, "b": u})
        results.append({"b":{"start":lo,"end":hi}, "similarity":score,"shift":shift,"anchors":anchors})
        if len(results) >= 3:
            break
    return results


if __name__ == "__main__":
    a_path, b_path, start, end, duration, target = sys.argv[1:]
    with tempfile.TemporaryDirectory(dir=Path(target).parent) as temp:
        result = suggestions(a_path, b_path, float(start), float(end), float(duration), Path(temp))
        Path(target).write_text(json.dumps(result, allow_nan=False))

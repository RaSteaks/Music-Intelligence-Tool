"""Local MCP tools. Swift owns the writer; all reads see atomic snapshots."""
from functools import lru_cache
import json
import math
import os
from pathlib import Path
import re
import sys
import threading

from mcp.server.fastmcp import FastMCP

ROOT = Path(sys.argv[1]) if __name__ == "__main__" else Path(".")
server = FastMCP("Music Intelligence Tool", host="127.0.0.1", port=int(os.getenv("MIT_MCP_PORT", "18765")))
bridge = threading.Lock()


def read_song(track_id):
    if not re.fullmatch(r"[a-f0-9]{64}", track_id):
        raise ValueError("无效的 track_id")
    path = ROOT / track_id / "analysis.json"
    info = path.stat()
    # Atomic saves replace the inode, even when size and timestamp match.
    stamp = (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
    return _read_snapshot(path, stamp)


@lru_cache(maxsize=1)
def _read_snapshot(path, stamp):
    # Keep only the last parsed record. Handlers must treat it as read-only;
    # the MCP transport serializes each response for the caller.
    return json.loads(path.read_bytes())


def current_relation(row):
    relation = row.get("relation")
    if not relation or row.get("analysisStale"):
        return None
    observation = row["fields"].get("content", {})
    if observation.get("rejected") or (observation.get("origin") or {}).get("stale"):
        return None
    # Reviewed boundaries take precedence over an older set of model occurrences.
    ranges = relation["ranges"]
    if ranges and (ranges[0]["start"], ranges[0]["end"]) == (row["start"], row["end"]):
        return relation
    return None


def effective(row, confirmed_only=False):
    fields = {}
    hints = {}
    has_confirmation = row["startConfirmed"] or row["endConfirmed"]
    for name, values in row["fields"].items():
        if values.get("hint"):
            hints[name] = values["hint"]
        if "confirmed" in values:
            fields[name] = {"value": values["confirmed"], "source": "user"}
            has_confirmation = True
        elif not confirmed_only and "suggested" in values and not row.get("analysisStale") and not values.get("rejected") and not (values.get("origin") or {}).get("stale"):
            origin = values.get("origin")
            fields[name] = {"value": values["suggested"], "source":
                            f"{origin['provider']}/{origin['model']}" if origin else row["source"]}
        if name in fields and values.get("origin"):
            fields[name]["origin"] = values["origin"]
    if (confirmed_only or row.get("analysisStale")) and not has_confirmation:
        return None
    if row["kind"] == "insight" and not has_confirmation and not any(name in fields for name in ("label", "content", "mood")):
        return None
    item = {"id": row["id"], "type": row["kind"], "start_s": row["start"], "end_s": row["end"],
            "start_source": "user" if row["startConfirmed"] else row["source"],
            "end_source": "user" if row["endConfirmed"] else row["source"], "fields": fields}
    if not confirmed_only:
        item.update(hints=hints, metrics={} if row.get("analysisStale") else row["metrics"])
        if "modelTags" in row and not row.get("analysisStale") and not row["fields"].get("label", {}).get("rejected"):
            item["model_tags"] = row["modelTags"]
        # The relation is a model observation. Confirming a different field
        # (e.g. the title) does not certify all its occurrences.
        if relation := current_relation(row):
            item["relation"] = relation
    if row.get("analysisStale"):
        item["analysis_stale"] = True
    if row.get("relatedIDs"):
        item["related_ids"] = row["relatedIDs"]
    return item


@server.tool()
def analyze_music(path: str) -> dict[str, object]:
    """Open a local audio file in the running App and schedule missing analyses. Returns track_id and status."""
    source = Path(path).expanduser().resolve(strict=True)
    if source.suffix.lower() not in (".wav", ".mp3", ".flac", ".m4a") or not source.is_file():
        raise ValueError("请选择 WAV、MP3、FLAC 或 M4A 文件")
    # Serialize command/reply pairs; stdout is a pipe to the owning App, not the HTTP transport.
    with bridge:
        print(json.dumps({"path": str(source)}), flush=True)
        line = sys.stdin.readline()
        if not line:
            raise RuntimeError("App 连接已关闭")
        reply = json.loads(line)
    if "error" in reply:
        raise ValueError(reply["error"])
    return reply


@server.tool()
def get_music_overview(track_id: str) -> dict[str, object]:
    """Return revision, beat grid lock, statuses, coverage and section, mood, loudness, rhythm, melody and repetition
    summaries. whole_song_analyses is keyed by batch ID and includes original-audio
    coverage, finding IDs, missing ranges and questions for optional stem verification."""
    song = read_song(track_id)
    sections = sorted((m for m in song["marks"] if m["kind"] == "section"), key=lambda r: r["start"])
    return {"track_id": track_id, "revision": song["revision"], "duration_s": song["duration"],
            "bpm": song.get("bpm"), "key": song.get("key"), "status": song["status"],
            "beat_grid_locked": song.get("beatGridLocked", False),
            "sections": [item for m in sections if (item := effective(m)) is not None],
            "section_analyses": song.get("sectionAnalyses") or {},
            "harmony_analysis": song.get("harmonyAnalysis") or [],
            "whole_song_analyses": song.get("wholeSongAnalyses") or {},
            "emotions": [item for m in song["marks"] if m["kind"] == "emotion" and (item := effective(m)) is not None],
            "insights": [item for m in song["marks"] if m["kind"] == "insight" and (item := effective(m)) is not None],
            "cloud_runs": [{key: value for key, value in run.items() if key != "context"}
                           for run in song.get("cloudRuns") or []],
            "cloud_batches": song.get("cloudBatches") or [], "warnings": song.get("warnings") or {},
            "coverage": song.get("coverage") or {},
            "events": [item for m in song["marks"] if m["kind"] == "event" and (item := effective(m)) is not None],
            "rhythm": [item for m in song["marks"] if m["kind"] == "rhythm_summary" and (item := effective(m)) is not None],
            "melody": [item for m in song["marks"] if m["kind"] == "melody_summary" and (item := effective(m)) is not None],
            "loudness": [item for m in song["marks"] if m["kind"] == "loudness" and (item := effective(m)) is not None],
            "tonality_regions": [item for m in song["marks"] if m["kind"] in ("key_region", "modulation") and (item := effective(m)) is not None],
            "repetitions": [item for m in song["marks"] if m["kind"] == "repetition" and (item := effective(m)) is not None]}


@server.tool()
def get_music_record(track_id: str) -> dict[str, object]:
    """Return the complete saved analysis record, including original model suggestions, user confirmations,
    hints, metrics, module status and local audio/stem paths. Audio file contents are not included."""
    return read_song(track_id)


@server.tool()
def get_music_timeline(track_id: str, start_s: float, end_s: float, types: list[str] | None = None,
                       confirmed_only: bool = False) -> dict[str, object]:
    """Query [start_s,end_s) in original audio seconds. Types: section, beat, downbeat, onset, acoustic,
    emotion, chord, key, key_region, modulation, lyric, word, note, insight, loudness, event,
    rhythm_beat, tempo, rhythm_summary, repetition, pitch, melody_note, melody_summary, melody_phrase, melody_motif,
    local_degree, word_music, groove_hit, groove_summary, motif_hit, emotion_turn, version_pair. Stale or rejected suggestions are
    excluded unless the field has a human confirmation. Hints are separate from confirmed values.
    A relation matches any of its occurrences and is returned once, with the actual occurrence ranges."""
    if not (math.isfinite(start_s) and math.isfinite(end_s) and 0 <= start_s < end_s):
        raise ValueError("无效的时间范围")
    song = read_song(track_id)
    matches = []
    for row in song["marks"]:
        if types is not None and row["kind"] not in types:
            continue
        if "audibleEvidence" in row["fields"] or row["kind"] in ("word_music", "motif_hit", "local_degree", "emotion_turn"):
            stale_time = row.get("analysisStale") or (row["fields"].get("content", {}).get("origin") or {}).get("stale")
            if stale_time and not (row["startConfirmed"] and row["endConfirmed"]):
                # A confirmed observation survives in the overview and full record.
                # Its stale model timestamp cannot establish a temporal match.
                continue
        # A theme can recur after an unrelated passage. Match actual occurrences
        # and order by the first occurrence within this query, not the gap.
        relation = None if confirmed_only else current_relation(row)
        ranges = relation["ranges"] if relation else (row,)
        first = next((r["start"] for r in ranges if r["start"] < end_s and
                      (r["end"] > start_s or r["start"] == start_s)), None)
        if first is None:
            continue
        item = effective(row, confirmed_only)
        if item is not None:
            matches.append((first, item))
    # A version comparison has two independent clocks. Only its A-side can
    # intersect this track's timeline, including when a B-only insertion overlaps numerically.
    if types is None or "version_pair" in types:
        for comparison in song.get("versionComparisons") or []:
            for passage in comparison.get("passages", []):
                a = passage.get("a")
                if not a or a["start"] >= end_s or a["end"] <= start_s or passage.get("stale"):
                    continue
                if confirmed_only and not passage["confirmed"]:
                    continue
                matches.append((a["start"], {"id": passage["id"], "type": "version_pair",
                    "start_s": a["start"], "end_s": a["end"], "other_track_id": comparison["trackID"],
                    "other_range": passage.get("b"), "source": "user" if passage["confirmed"] else "local_alignment",
                    "anchors": [p for p in passage.get("anchors", []) if not confirmed_only or p.get("manual")],
                    **({"differences": passage["differences"]} if not confirmed_only and passage.get("differences") else {})}))
    items = [item for _, item in sorted(matches, key=lambda match: match[0])]
    return {"track_id": track_id, "revision": song["revision"], "status": song["status"], "items": items}


def watch_app_exit(owner_pid):
    import select

    # Xcode Stop may kill the App before its shutdown handler can run. Register
    # before binding, using the launching App's PID even if already reparented.
    if os.getppid() != owner_pid:
        raise SystemExit(0)
    events = select.kqueue()
    try:
        events.control([select.kevent(owner_pid, filter=select.KQ_FILTER_PROC,
                                      flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                                      fflags=select.KQ_NOTE_EXIT)], 0, 0)
    except ProcessLookupError:
        raise SystemExit(0)

    def wait_for_exit():
        events.control(None, 1)
        # Swift is the only writer. Once it is gone even a long-lived HTTP
        # session cannot finish a bridge request; release the listener now.
        os._exit(0)

    threading.Thread(target=wait_for_exit, daemon=True).start()


if __name__ == "__main__":
    import asyncio
    import uvicorn

    if owner := os.getenv("MIT_MCP_OWNER_PID"):
        watch_app_exit(int(owner))
    # stdout is the Swift command pipe. HTTP access logs must never be parsed as App requests.
    app = server.streamable_http_app()
    config = uvicorn.Config(app, host=server.settings.host, port=server.settings.port,
                            log_level=server.settings.log_level.lower(), access_log=False)
    asyncio.run(uvicorn.Server(config).serve())

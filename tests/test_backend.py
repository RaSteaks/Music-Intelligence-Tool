"""Run from the checkout with .venv/bin/python -m unittest discover -s tests."""
import asyncio
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "MusicIntelligenceTool/MusicIntelligenceTool"
sys.path.insert(0, str(APP / "Backend"))
from analysis_support import spectrum
import analysis_worker as worker
import model_environment as environment
import music_mcp as api


class AnalysisTests(unittest.TestCase):
    def test_emotion_windows_respect_sections_and_selection(self):
        windows = list(worker.emotion_windows(4, 31, [(19, 35), (0, 19)]))
        self.assertEqual(windows, [(4, 11.5), (11.5, 19), (19, 25), (25, 31)])
        self.assertEqual(list(worker.emotion_windows(7, 17.2, [])), [(7, 12.1), (12.1, 17.2)])
        self.assertEqual(list(worker.emotion_windows(0, 0.8, [])), [])

    def test_model_assets_preserve_verified_cache_and_checks_stay_offline(self):
        with tempfile.TemporaryDirectory() as temp:
            source, target = Path(temp)/"remote.bin", Path(temp)/"cache/model.bin"
            source.write_bytes(b"complete fixture")
            environment.fetch(source.as_uri(), target, environment.digest(source))
            source.write_bytes(b"damaged")
            with self.assertRaisesRegex(ValueError, "校验失败"):
                environment.fetch(source.as_uri(), target, environment.digest(target))
            self.assertEqual(target.read_bytes(), b"complete fixture")
            self.assertEqual(list(target.parent.iterdir()), [target])
            with patch.dict("os.environ", XDG_CACHE_HOME=temp, MIT_WHISPER_MODEL="base"):
                with patch.object(environment, "fetch", side_effect=AssertionError("unexpected download")):
                    self.assertEqual(environment.whisper_weights(False)["state"], "missing")
                self.assertFalse((Path(temp)/"whisper").exists())

    def test_original_gain_stereo_and_loudness_startup(self):
        import numpy as np
        import soundfile as sf
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)/"stereo.wav"
            sr = 48000
            tone = .5 * np.sin(2 * np.pi * 440 * np.arange(sr * 4) / sr)
            sf.write(path, np.column_stack((tone, -tone)), sr, subtype="FLOAT")
            result = worker.acoustic_or_harmony(path, "acoustics", 7, 4)
            summary = next(r for r in result["marks"] if r["kind"] == "loudness")
            metrics = summary["metrics"]
            self.assertEqual((summary["start"], summary["end"]), (7, 11))
            self.assertAlmostEqual(metrics["sample_peak_dbfs"], -6.0206, places=3)
            self.assertAlmostEqual(metrics["crest_db"], 3.0103, places=3)
            self.assertAlmostEqual(metrics["stereo_correlation"], -1, places=5)
            self.assertEqual(metrics["sample_rate_hz"], sr)
            self.assertEqual(metrics["channels"], 2)
            curve = [r for r in result["marks"] if r["kind"] == "acoustic"]
            self.assertEqual(len(curve), 4)
            self.assertGreater(curve[0]["metrics"]["rms"], .3)
            self.assertGreater(curve[0]["metrics"]["mid_share"], .99)
            self.assertNotIn("short_lufs", curve[0]["metrics"])
            self.assertNotIn("short_lufs", curve[1]["metrics"])
            self.assertIn("short_lufs", curve[3]["metrics"])
            sf.write(path, np.column_stack((tone / 2, -tone / 2)), sr, subtype="FLOAT")
            quieter = worker.acoustic_or_harmony(path, "acoustics", 0, 4)
            quiet_metrics = next(r["metrics"] for r in quieter["marks"] if r["kind"] == "loudness")
            self.assertAlmostEqual(metrics["integrated_lufs"] - quiet_metrics["integrated_lufs"], 6.02, places=1)
            worker.cut(APP/"Study.wav", path, 2, 4)
            study = worker.acoustic_or_harmony(path, "acoustics", 2, 4)["marks"]
            self.assertTrue(any(row["kind"] == "onset" for row in study))
            curves = [row for row in study if row["kind"] == "acoustic"]
            self.assertEqual([row["start"] for row in curves], [2, 3, 4, 5])
            for row in curves:
                self.assertAlmostEqual(sum(row["metrics"][key+"_share"] for key in ("low", "mid", "high")), 1)
            sf.write(path, np.zeros(sr), sr)
            silent = worker.acoustic_or_harmony(path, "acoustics", 0, 1)["marks"]
            self.assertEqual([row["kind"] for row in silent], ["loudness"])
            self.assertNotIn("integrated_lufs", silent[0]["metrics"])

            record, output = Path(temp)/"input.json", Path(temp)/"output.json"
            record.write_text(json.dumps({"path": str(path), "duration": 1.05, "marks": []}))
            tail_frames = sr//20
            samples = np.zeros((sr + tail_frames, 2), dtype=np.int16)
            samples[-tail_frames:] = [32767, -32768]
            sf.write(path, samples, sr, subtype="PCM_16")
            command = [sys.executable, worker.__file__, "acoustics", str(record), str(output), temp, "0", "1.05"]
            subprocess.run(command, check=True)
            peak_metrics = json.loads(output.read_text())["marks"][0]["metrics"]
            self.assertAlmostEqual(peak_metrics["full_scale_fraction"], tail_frames/len(samples))
            self.assertAlmostEqual(peak_metrics["true_peak_dbtp"], 1.1, delta=.2)

            samples = np.full((sr + tail_frames, 2), 2147483646, dtype=np.int32)
            samples[:, 0] = 2147483647
            sf.write(path, samples, sr, subtype="PCM_32")
            subprocess.run(command, check=True)
            peak_metrics = json.loads(output.read_text())["marks"][0]["metrics"]
            self.assertEqual(peak_metrics["full_scale_fraction"], .5)

            # Each sine lands on a separate FFT bin. At the centre of a full
            # Hann window the tone's magnitude is amplitude * window_size / 4.
            n_fft = 2048
            phase = 2 * np.pi * np.arange(22050 * 3) / n_fft
            sf.write(path, np.column_stack((.2*np.sin(10*phase), .4*np.sin(500*phase))), 22050, subtype="FLOAT")
            _, _, power = spectrum(path, n_fft=n_fft)
            for index, amplitude in ((10, .2), (500, .4)):
                expected = (amplitude*n_fft/4)**2 / 2
                self.assertAlmostEqual(power[index, 10] / expected, 1, places=5)
            curve = worker.acoustic_or_harmony(path, "acoustics", 0, 3)["marks"]
            middle = next(r["metrics"] for r in curve if r["kind"] == "acoustic" and r["start"] == 1)
            self.assertAlmostEqual(middle["low_share"], .2, places=5)
            self.assertAlmostEqual(middle["high_share"], .8, places=5)

    def test_harmony_does_not_fill_silent_gaps_and_scores_are_not_probabilities(self):
        import numpy as np
        import soundfile as sf
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)/"chords.wav"
            sr = 22050
            times = np.arange(sr * 7) / sr
            chord = sum(.12 * np.sin(2 * np.pi * f * times) for f in (220, 261.6256, 329.6276))
            chord[2*sr:5*sr] = 0
            sf.write(path, np.column_stack((chord, -chord)), sr, subtype="FLOAT")
            result = worker.acoustic_or_harmony(path, "harmony", 10, 7)
            chords = [r for r in result["marks"] if r["kind"] == "chord"]
            self.assertTrue(chords)
            self.assertTrue(any(r["fields"]["label"]["suggested"] == "Am" for r in chords))
            self.assertFalse(any(r["start"] < 15 and r["end"] > 12 for r in chords))
            self.assertTrue(all("template_similarity" in r["metrics"] and "template_margin" in r["metrics"] for r in chords))


class MCPTests(unittest.IsolatedAsyncioTestCase):
    @unittest.skipUnless(sys.platform == "darwin", "The app uses macOS process-exit notifications")
    async def test_killed_app_releases_idle_mcp_listener(self):
        import os
        import signal

        with tempfile.TemporaryDirectory() as root, socket.socket() as replacement:
            replacement.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            with socket.socket() as unused:
                unused.bind(("127.0.0.1", 0))
                address = unused.getsockname()
            # The launcher owns the child just as Studio does. Its isolated
            # process group also lets a failing regression clean up both.
            launcher = ("import os, subprocess, sys\n"
                        "os.environ['MIT_MCP_OWNER_PID'] = str(os.getpid())\n"
                        "sys.exit(subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE).wait())")
            app = await asyncio.create_subprocess_exec(
                sys.executable, "-c", launcher, sys.executable, str(APP/"Backend/music_mcp.py"), root,
                env=dict(os.environ, MIT_MCP_PORT=str(address[1])), stdout=subprocess.PIPE,
                start_new_session=True)
            try:
                for _ in range(200):
                    try:
                        _, writer = await asyncio.open_connection(*address)
                        writer.close()
                        await writer.wait_closed()
                        break
                    except ConnectionRefusedError:
                        await asyncio.sleep(0.05)
                else:
                    self.fail("MCP listener did not start")
                app.kill()
                # The server inherited the launcher's stdout. EOF proves both
                # processes actually exited, even without an analyze_music call.
                self.assertEqual(await asyncio.wait_for(app.stdout.read(), 5), b"")
                replacement.bind(address)
                replacement.listen()
            finally:
                try:
                    os.killpg(app.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                await asyncio.wait_for(app.wait(), 5)

    async def test_http_discovery_import_overview_and_filtered_timeline(self):
        import os
        import httpx
        from mcp import ClientSession
        from mcp.client.streamable_http import streamablehttp_client

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            track = "a"*64
            song = json.loads((APP/"Study.json").read_text())
            song.update(trackID=track,path=str(APP/"Study.wav"))
            beat = worker.mark("beat", 12, 12, "All-In-One")
            song["marks"].append(beat)
            for state in ("stale", "rejected", "confirmed"):
                insight = worker.mark("insight", 13, 14, "fixture", "旧建议")
                field = insight["fields"]["label"]
                field["origin"] = {"runID":"fixture-run", "provider":"openRouter", "model":"fixture", "evidenceIDs":["audio"], "uncertainty":"待核对", "stale":state != "rejected"}
                if state == "confirmed":
                    field["confirmed"] = ""
                elif state == "rejected":
                    field["rejected"] = True
                song["marks"].append(insight)
            song["cloudRuns"] = [{"id":"fixture-run", "task":"interpretation", "provider":"openRouter", "model":"fixture", "range":{"start":13,"end":14}, "inputRevision":1, "inputFingerprint":"fixture", "promptVersion":"fixture", "createdAt":0, "status":"待更新"}]

            theme = worker.mark("insight", 16, 17, "fixture", "主题回归")
            theme["fields"]["content"] = {"suggested": "末段重现相同动机"}
            theme["relation"] = {"type": "return", "ranges": [{"start": 16, "end": 17}, {"start": 21, "end": 22}]}
            song["marks"].append(theme)
            old_timing = worker.mark("insight", 17, 18, "fixture", "旧时间")
            old_timing["fields"].update(content={"confirmed": "人声进入", "origin": {"stale": True}},
                                        audibleEvidence={"suggested": "人声轨"})
            old_timing["analysisStale"] = True
            song["marks"].append(old_timing)
            song["wholeSongAnalyses"] = {"listening-batch": {
                "heardRanges": [{"start": 0, "end": 22}], "findingRanges": theme["relation"]["ranges"],
                "missingRanges": [], "findingIDs": [theme["id"]], "overviewIDs": [], "questions": [],
            }}

            stale_emotion = worker.mark("emotion", 14, 15, "fixture", "过期情绪")
            stale_emotion["analysisStale"] = True
            reviewed_rhythm = worker.mark("rhythm_summary", 14, 15, "fixture", "过期速度")
            reviewed_rhythm["analysisStale"] = True
            reviewed_rhythm["fields"]["meter"] = {"confirmed": "4/4"}
            song["marks"].extend([stale_emotion, reviewed_rhythm])
            window = worker.mark("emotion", 15, 16, "Music2Emo", "平静", {"arousal": 3})
            window["modelTags"] = ["background", "calm"]
            song["marks"].append(window)
            song["sectionAnalyses"] = {song["marks"][0]["id"]: {
                "summary": "主要听感 · 平静", "metrics": {"mean_arousal": 3},
                "emotionWindowIDs": [window["id"]], "insightIDs": [],
            }}
            song["marks"][0]["fields"]["mood"]["hint"] = "需试听"
            (root/track).mkdir()
            (root/track/"analysis.json").write_text(json.dumps(song))
            with socket.socket() as sock:
                sock.bind(("127.0.0.1", 0)); port = sock.getsockname()[1]
            process = await asyncio.create_subprocess_exec(
                sys.executable, str(APP/"Backend/music_mcp.py"), str(root),
                env=dict(os.environ, MIT_MCP_PORT=str(port)), stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL)
            try:
                for _ in range(200):
                    try:
                        reader, writer = await asyncio.open_connection("127.0.0.1",port)
                        writer.close(); await writer.wait_closed(); break
                    except OSError:
                        await asyncio.sleep(.05)
                async with streamablehttp_client(f"http://127.0.0.1:{port}/mcp") as (read,write,_):
                    async with ClientSession(read,write) as session:
                        await session.initialize()
                        self.assertEqual({t.name for t in (await session.list_tools()).tools},
                                         {"analyze_music","get_music_overview","get_music_timeline","get_music_record"})
                        request = asyncio.create_task(session.call_tool("analyze_music",{"path":str(APP/"Study.wav")}))
                        message = json.loads(await asyncio.wait_for(process.stdout.readline(), 5))
                        self.assertEqual(message["path"], str(APP/"Study.wav"))
                        process.stdin.write((json.dumps({"track_id":track,"status":"ready"})+"\n").encode())
                        await process.stdin.drain()
                        self.assertFalse((await request).isError)
                        overview = await session.call_tool("get_music_overview",{"track_id":track})
                        self.assertFalse(overview.isError, overview.content)
                        self.assertIsNotNone(overview.structuredContent, overview.content)
                        self.assertEqual(overview.structuredContent["revision"],1)
                        self.assertEqual(overview.structuredContent["section_analyses"], song["sectionAnalyses"])
                        self.assertEqual(overview.structuredContent["whole_song_analyses"], song["wholeSongAnalyses"])
                        self.assertIn(old_timing["id"], [i["id"] for i in overview.structuredContent["insights"]])
                        mood = next(item for item in overview.structuredContent["emotions"] if item["id"] == window["id"])
                        self.assertEqual(mood["model_tags"], ["background", "calm"])
                        self.assertNotIn(stale_emotion["id"], [item["id"] for item in overview.structuredContent["emotions"]])
                        expected_meter = {"meter": {"value": "4/4", "source": "user"}}
                        self.assertEqual(overview.structuredContent["rhythm"][0]["fields"], expected_meter)
                        record = await session.call_tool("get_music_record", {"track_id": track})
                        self.assertEqual(record.structuredContent, song)
                        params = dict(track_id=track,start_s=0,end_s=12,confirmed_only=True)
                        timeline = (await session.call_tool("get_music_timeline",params)).structuredContent
                        self.assertEqual(len(timeline["items"]),1)
                        self.assertNotIn("hints",timeline["items"][0])
                        self.assertEqual(timeline["items"][0]["fields"]["label"]["source"],"user")
                        params.update(start_s=12,end_s=13,types=["beat"],confirmed_only=False)
                        beat_data = (await session.call_tool("get_music_timeline",params)).structuredContent
                        self.assertEqual(beat_data["items"][0]["start_s"],12)
                        visible = (await session.call_tool("get_music_timeline", dict(track_id=track, start_s=13, end_s=14, types=["insight"]))).structuredContent["items"]
                        self.assertEqual(len(visible), 1)
                        self.assertEqual(visible[0]["fields"]["label"]["value"], "")
                        self.assertEqual(visible[0]["fields"]["label"]["source"], "user")
                        reviewed = (await session.call_tool("get_music_timeline", dict(
                            track_id=track, start_s=14, end_s=15, types=["rhythm_summary"], confirmed_only=True
                        ))).structuredContent["items"]
                        self.assertEqual(reviewed[0]["fields"], expected_meter)
                        for lo, hi, expected in [(16, 17, True), (17, 21, False), (21, 22, True), (16, 22, True)]:
                            result = await session.call_tool("get_music_timeline", dict(
                                track_id=track, start_s=lo, end_s=hi, types=["insight"]))
                            hits = [item for item in result.structuredContent["items"] if item["id"] == theme["id"]]
                            self.assertNotIn(old_timing["id"], [item["id"] for item in result.structuredContent["items"]])
                            self.assertEqual(len(hits), int(expected))
                            if hits:
                                self.assertEqual(hits[0]["relation"], theme["relation"])

                        # Simulate a Swift atomic save whose byte count and modification
                        # time match the cached revision. Every tool must see the edit.
                        saved = root/track/"analysis.json"
                        before = saved.stat()
                        song["revision"] = 2
                        beat.update(start=11.0, end=11.0)
                        replacement = saved.with_name("updated.json")
                        replacement.write_text(json.dumps(song))
                        self.assertEqual(before.st_size, replacement.stat().st_size)
                        os.utime(replacement, ns=(before.st_atime_ns, before.st_mtime_ns))
                        replacement.replace(saved)
                        timeline = (await session.call_tool("get_music_timeline", params)).structuredContent
                        self.assertEqual(timeline["revision"], 2)
                        self.assertEqual(timeline["items"], [])
                        overview = await session.call_tool("get_music_overview", {"track_id": track})
                        self.assertEqual(overview.structuredContent["revision"], 2)
                        record = await session.call_tool("get_music_record", {"track_id": track})
                        self.assertEqual(record.structuredContent, song)

                        invalid = await session.call_tool("get_music_overview",{"track_id":"../secret"})
                        self.assertTrue(invalid.isError)
            finally:
                process.stdin.close()
                process.terminate()
                await asyncio.wait_for(process.wait(), 5)


if __name__ == "__main__":
    unittest.main()

"""Bundled, isolated HTTP fixture for app tests; never contacts a model provider."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import base64
import io
import json
from pathlib import Path
import struct
import sys
import time
import wave

root = Path(sys.argv[1])

if "--listening-audio" in sys.argv:
    # Each second of each track has a distinct value, including on either side
    # of overlapping windows. Use the same format as the uploader to avoid SRC.
    for name, sign in [("original", 1), ("vocals", -1)]:
        with wave.open(str(root / f"{name}.wav"), "wb") as audio:
            audio.setparams((2, 2, 24000, 0, "NONE", "not compressed"))
            for second in range(8):
                audio.writeframes(struct.pack("<hh", *([sign * (second + 1) * 1000] * 2)) * 24000)


def listening_answer(context, parts, path):
    stage = context["listeningStage"]
    target = context.get("targetRange") or context["range"]
    reference = next(iter(context.get("audioReferences") or []), None)
    entry = {"stage": stage, "target": target}
    if reference:
        payload = next(part["input_audio"]["data"] for part in parts if part["type"] == "input_audio")
        with wave.open(io.BytesIO(base64.b64decode(payload, validate=True))) as audio:
            entry.update(source=reference["source"], audio=reference["range"],
                         duration=audio.getnframes() / audio.getframerate())
            # Short verification clips may contain no half-second marker.
            probe_frame = audio.getnframes() // 3
            audio.setpos(probe_frame)
            entry["probeTime"] = probe_frame / audio.getframerate()
            entry["probeValue"] = struct.unpack_from("<h", audio.readframes(1))[0]
            samples = []
            for second in range(8):
                offset = second + 0.5 - reference["range"]["start"]
                if 0 <= offset < entry["duration"]:
                    audio.setpos(round(offset * audio.getframerate()))
                    samples.append(struct.unpack_from("<h", audio.readframes(1))[0])
            entry["samples"] = samples
    with (root / "listening.jsonl").open("a") as log:
        log.write(json.dumps(entry) + "\n")
    evidence = [reference["id"]] if reference else [row["id"] for row in context["items"] if row["kind"] == "insight"]
    start = target["start"]
    finding = {"category": "event", "label": "测试听辨", "start": start, "end": min(target["end"], start + .2),
               "content": "这里有新的声音", "interpretation": "一次变化", "audibleEvidence": "测试音轨在此处有信号",
               "uncertainty": "", "verdict": "", "relation": None, "evidenceIDs": evidence}
    questions = []
    if stage == "original" and "/empty/" not in path:
        questions.append({"question": "是否有人声？", "range": {"start": start, "end": min(start + .4, target["end"])},
                          "source": "vocals", "conflicting": start > 0})
    if stage == "verification":
        finding["verdict"] = "supported"
    if stage == "synthesis":
        finding.update(category="summary", end=target["end"])
    findings = [] if "/empty/" in path or not evidence else [finding]
    if findings and stage == "original" and target == {"start": 0, "end": context["trackDuration"]}:
        findings.append({**finding, "category": "summary", "end": target["end"], "label": "整曲概览"})
    return {"findings": findings, "listeningQuestions": questions}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        self.reply(200, {"data": [{"id": "fixture/audio", "architecture": {"input_modalities": ["text", "audio"]},
                                  "supported_parameters": ["structured_outputs"]}]})

    def do_POST(self):
        if self.headers.get("Authorization") != "Bearer fixture-key" or "/deny/" in self.path:
            self.reply(401, {"error": {"message": "fixture failure"}})
            return
        if "/redirect/" in self.path:
            self.send_response(302)
            self.send_header("Location", f"http://127.0.0.1:{self.server.server_port}/unexpected")
            self.end_headers()
            return
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        (root / "last-request.json").write_text(json.dumps(body))
        with (root / "requests.log").open("a") as log:
            log.write(self.path + "\n")
        if "/slow/" in self.path:
            time.sleep(3)
        responses = self.path.endswith("/responses")
        parts = body["input"][0]["content"] if responses else body["messages"][-1]["content"]
        context = json.loads(parts[0]["text"])
        if "/gate-second/" in self.path and context["range"]["start"] == 1:
            deadline = time.monotonic() + 5
            while not (root / "release-second").exists() and time.monotonic() < deadline:
                time.sleep(.02)
        with (root / "contexts.jsonl").open("a") as log:
            log.write(json.dumps(context) + "\n")
        if "/fail-once/" in self.path and context["range"]["start"] >= 1 and not (root/"failed-once").exists():
            (root/"failed-once").touch()
            self.reply(503, {"error": {"message": "temporary fixture failure"}})
            return
        has_audio = any(part["type"] == "input_audio" for part in parts)
        references = context.get("audioReferences") or [{"id": "audio"}]
        evidence = [references[0]["id"]] if has_audio else [row["id"] for row in context["items"][:1]]
        if "/invalid/" in self.path:
            evidence = ["invented-id"]
        result = {"findings": [{"category": "summary", "start": context["range"]["start"],
                                 "end": context["range"]["end"], "label": "测试分析候选 · " + body["model"], "content": "固定测试响应，供校对流程验证。",
                                 "uncertainty": "非真实音乐判断", "evidenceIDs": evidence}]}
        if "/details/" in self.path:
            result["findings"] = [
                {**result["findings"][0], "category": category, "content": description}
                for category, description in (
                    ("section", "前半段旋律与后半段重复，段尾留出间歇。"),
                    ("emotion", "段尾唤醒度上升，听感从舒缓转向活跃。"),
                )
            ]
        if context.get("listeningStage"):
            result = listening_answer(context, parts, self.path)
            if "/stem-fails/" in self.path and context["listeningStage"] == "verification":
                self.reply(503, {"error": {"message": "stem fixture failure"}})
                return
        usage = {"input_tokens": 100, "output_tokens": 20, "total_tokens": 120, "cost": 0.001}
        if responses:
            self.reply(200, {"status": "completed", "model": body["model"] + "-v1", "provider": "fixture",
                             "usage": usage, "output": [{"type": "message", "content": [{"type": "output_text", "text": json.dumps(result)}]}]})
        else:
            self.reply(200, {"model": body["model"] + "-v1", "provider": "fixture", "usage": usage,
                             "choices": [{"finish_reason": "length" if "/truncated/" in self.path else "stop",
                                          "message": {"content": json.dumps(result)}}]})


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
(root / "port").write_text(str(server.server_port))
server.serve_forever()

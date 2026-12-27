import hashlib
import sys
import tempfile
import unittest
import wave
from contextlib import closing, contextmanager
from pathlib import Path

from rill_dev.evaluation import asr_replay as replay


class ReplayTests(unittest.TestCase):
    @contextmanager
    def worker(self, directory, program):
        executable = Path(directory) / "worker"
        executable.write_text(
            f"#!{sys.executable}\n"
            "import base64, json, sys\n"
            'print(json.dumps("ready"), flush=True)\n' + program
        )
        executable.chmod(0o700)
        with closing(replay.Worker(executable, 2)) as worker:
            # The protocol deadline starts after the fixture interpreter is ready.
            self.assertEqual(worker.read_frame(5), "ready")
            yield worker
        self.assertEqual(worker.process.returncode, 0)

    def test_worker_protocol_roundtrip_rejects_wrong_identity(self):
        with tempfile.TemporaryDirectory() as directory:
            for wrong in (False, True):
                program = f"""
for line in sys.stdin:
 f=json.loads(line)
 f.update(kind="event", sequence=0, body={{"response":{{"_0":{{"modelPrepared":{{"_0":"model"}}}}}}}})
 if {wrong}: f["generation"]=2
 print(json.dumps(f), flush=True)
"""
                with self.worker(directory, program) as worker:
                    if wrong:
                        with self.assertRaisesRegex(
                            replay.WorkerError, "^response_identity_mismatch$"
                        ):
                            worker.request("prepareModel", {})
                    else:
                        value, elapsed = worker.request("prepareModel", {})
                        self.assertEqual(value, "model")
                        self.assertGreater(elapsed, 0)

    def test_preview_preserves_partial_tail_and_rejects_early_completion(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "tail.wav"
            with wave.open(str(path), "wb") as audio:
                audio.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                audio.writeframes(b"\0\0" * 1601)
            program = """
sequence = total = 0
for line in sys.stdin:
 f=json.loads(line); c=f["body"]["command"]["_0"]
 event=None
 if "start" in c: event={"started":{"modelID":"model"}}
 elif "appendAudio" in c:
  total+=len(base64.b64decode(c["appendAudio"]["_0"]["pcmFloat32LittleEndian"]))//4
 elif "finish" in c:
  event={"completed":{"previewText":""}} if total==1601 else {"failure":{"_0":"invalidAudio"}}
 if event is not None:
  f.update(kind="event", sequence=sequence, body={"event":{"_0":event}})
  sequence+=1; print(json.dumps(f), flush=True)
"""
            with self.worker(directory, program) as worker:
                metrics, _ = worker.preview(path, "model", None, "realtime")
                self.assertIn("preview_retire_ms", metrics)
                self.assertNotIn("worker_first_hypothesis_ms", metrics)
            early = """
f=json.loads(input())
f.update(kind="event", sequence=0, body={"event":{"_0":{"completed":{"previewText":""}}}})
print(json.dumps(f), flush=True)
"""
            with self.worker(directory, early) as worker:
                with self.assertRaisesRegex(replay.WorkerError, "before_all_samples"):
                    worker.preview(path, "model", None, "realtime")

    def test_replay_binds_only_pause_aware_preview_to_the_verified_recording(self):
        class Probe(replay.Worker):
            def __init__(self):
                self.events = []
                self.timeout = 2

            def send(self, identifier, sequence, body):
                command = body["command"]["_0"]
                if "start" in command:
                    self.start = command["start"]["_0"]
                    self.events.append({"started": {"modelID": "model"}})
                if "finish" in command:
                    self.events.append({"completed": {"previewText": "preview"}})

            def read_frame(self, timeout):
                if self.events:
                    return {"body": {"event": {"_0": self.events.pop()}}}
                return None

            def validate_frame(self, frame, identifier, sequence):
                pass

            def request(self, operation, payload):
                self.final = payload
                metadata = {"provider.model": "model", "provider.model_revision": "rev"}
                if "recognitionRunID" in self.start:
                    metadata["provider.segment_count"] = "3"
                return {"metadata": metadata, "rawText": "final"}, 1.0

        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "sample.wav"
            with wave.open(str(path), "wb") as audio:
                audio.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                audio.writeframes(b"\0\0" * 16)
            case = {"audio_sha256": hashlib.sha256(path.read_bytes()).hexdigest()}
            for profile in ("realtime", "pause-aware"):
                worker = Probe()
                row = replay.replay_case(
                    worker, case, path, 0.001, "model", "rev", ["Swift"], "zh", profile
                )
                self.assertEqual(row["texts"], {"raw": "final"})
                self.assertEqual(worker.start["profile"], "realtime")
                self.assertIn("worker_finish_to_final_ms", row["metrics"])
                if profile == "pause-aware":
                    self.assertEqual(worker.start["recognitionRunID"], worker.final["runID"])
                    self.assertEqual(worker.start["keyterms"], ["Swift"])
                    self.assertEqual(row["recognition_segments"], 3)
                else:
                    self.assertNotIn("recognitionRunID", worker.start)
                    self.assertEqual(worker.start["keyterms"], [])
                    self.assertEqual(row["recognition_segments"], 1)

    def test_authorization_audio_identity_and_failure_cleanup(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "test.wav"
            with wave.open(str(path), "wb") as audio:
                audio.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                audio.writeframes(b"\0\0" * 160)
            case = {
                "audio_path": path.name,
                "audio_sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
            }
            with self.assertRaises(ValueError):
                replay.audio_fixture(case, path.parent)
            case["consent"] = "authorized"
            validated, duration = replay.audio_fixture(case, path.parent)
            self.assertEqual(duration, 0.01)

            class Failure:
                def request(self, operation, payload):
                    self.path = Path(payload["audioFilePath"])
                    self.was_private = self.path.stat().st_mode & 0o777 == 0o600
                    raise replay.WorkerError("timeout")

            worker = Failure()
            with self.assertRaises(replay.WorkerError):
                replay.replay_case(worker, case, validated, duration, "model", "revision", [], None)
            self.assertTrue(worker.was_private)
            self.assertFalse(worker.path.exists())
            path.write_bytes(b"changed")
            with self.assertRaises(ValueError):
                replay.audio_fixture(case, path.parent)

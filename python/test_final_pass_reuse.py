"""Server regressions with fake inference; requires the local STT dependencies.

No models are loaded, downloaded or run. Use .venv/bin/python for this suite.
"""

import concurrent.futures
import hashlib
import threading
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import numpy as np

import stt_server as server
from inference_cache import InferenceCache


class FinalPassReuseTests(unittest.TestCase):
    def setUp(self):
        self.audio = np.arange(160000, dtype=np.float32) / 160000
        self.timestamps = [{"start": 8000, "end": 32000}, {"start": 80000, "end": 96000}]
        self.calls = []
        self.session = {"samples": self.audio.copy(), "cancelled": threading.Event(),
                        "inference_cache": InferenceCache(), "vad_processed_up_to": 0,
                        "transcribed_segments": [], "last_transcribed_end": 0, "full_text": ""}
        self.patches = [
            patch.object(server, "stt_engine", "funasr"),
            patch.object(server, "asr_model", SimpleNamespace(config=SimpleNamespace(temperature=0.0))),
            patch.object(server, "asr_language", "zh"),
            patch.object(server, "initial_prompt", "dictionary A"),
            patch.object(server, "output_traditional", False),
            patch.object(server, "convert_numerals", False),
            patch.object(server, "_final_pass_timestamps", side_effect=lambda *args: self.timestamps),
            patch.object(server, "transcribe_segment", side_effect=self.infer),
        ]
        for item in self.patches:
            item.start()
            self.addCleanup(item.stop)

    def infer(self, audio, **options):
        self.assertEqual(options, {"context": "", "tokens_per_sec": 25,
                                  "skip_prefilter": True, "vad_confirmed": True})
        self.calls.append(len(audio))
        return hashlib.sha256(audio.tobytes()).hexdigest()[:16]

    def test_preview_reuses_identical_final_inputs(self):
        expected = server._transcribe_file_sync(self.audio)
        self.calls.clear()
        server._process_funasr_preview(self.session)
        self.assertEqual(len(self.calls), 2)
        self.calls.clear()
        self.assertEqual(server._transcribe_file_sync(self.audio, self.session["inference_cache"]), expected)
        self.assertEqual(self.calls, [])

    def test_changed_audio_reruns_only_the_changed_chunk(self):
        server._process_funasr_preview(self.session)
        changed = self.audio.copy()
        changed[16000] += 0.01
        expected = server._transcribe_file_sync(changed)
        self.calls.clear()
        self.assertEqual(server._transcribe_file_sync(changed, self.session["inference_cache"]), expected)
        self.assertEqual(len(self.calls), 1)

    def test_changed_boundaries_and_dictionary_never_reuse(self):
        server._process_funasr_preview(self.session)
        self.timestamps[0]["end"] += 160
        self.calls.clear()
        server._transcribe_file_sync(self.audio, self.session["inference_cache"])
        self.assertEqual(len(self.calls), 1)
        self.calls.clear()
        with patch.object(server, "initial_prompt", "dictionary B"):
            server._transcribe_file_sync(self.audio, self.session["inference_cache"])
        self.assertEqual(len(self.calls), 2)

    def test_sampling_and_reloaded_model_disable_old_hits(self):
        server._process_funasr_preview(self.session)
        self.calls.clear()
        with patch.object(server, "asr_model", SimpleNamespace(config=SimpleNamespace(temperature=0.7))):
            server._transcribe_file_sync(self.audio, self.session["inference_cache"])
        self.assertEqual(len(self.calls), 2)
        self.calls.clear()
        with patch.object(server, "asr_model", SimpleNamespace(config=SimpleNamespace(temperature=0.0))):
            server._transcribe_file_sync(self.audio, self.session["inference_cache"])
        self.assertEqual(len(self.calls), 2)

    def test_nearby_speech_is_not_inferred_as_an_isolated_preview(self):
        self.timestamps = [{"start": 8000, "end": 148000}]
        server._process_funasr_preview(self.session)
        self.assertEqual(self.calls, [])
        self.assertEqual(self.session["full_text"], "")
        server._transcribe_file_sync(self.audio, self.session["inference_cache"])
        self.assertEqual(len(self.calls), 1)

    def test_retiring_running_preview_skips_remaining_work_but_preserves_cache(self):
        entered, release = threading.Event(), threading.Event()
        original_infer = self.infer

        def blocked_infer(audio, **options):
            entered.set()
            if not release.wait(3):
                raise AssertionError("Test inference did not unblock")
            return original_infer(audio, **options)

        with patch.object(server, "sessions", {"test": self.session}), \
                patch.object(server, "transcribe_segment", side_effect=blocked_infer), \
                concurrent.futures.ThreadPoolExecutor(max_workers=1) as executor:
            future = executor.submit(server._process_funasr_preview, self.session)
            self.session["_work_future"] = future
            try:
                self.assertTrue(entered.wait(3))
                retired = server._retire_session("test")
                self.assertIs(retired, self.session)
                self.assertNotIn("test", server.sessions)
            finally:
                release.set()
            future.result(timeout=3)
        self.assertEqual(len(self.calls), 1)
        self.calls.clear()
        server._transcribe_file_sync(self.audio, self.session["inference_cache"])
        self.assertEqual(len(self.calls), 1)

    def test_retiring_queued_preview_cancels_before_inference(self):
        release = threading.Event()
        with patch.object(server, "sessions", {"test": self.session}), \
                concurrent.futures.ThreadPoolExecutor(max_workers=1) as executor:
            blocker = executor.submit(release.wait, 3)
            future = executor.submit(server._process_funasr_preview, self.session)
            self.session["_work_future"] = future
            try:
                server._retire_session("test")
                self.assertTrue(future.cancelled())
            finally:
                release.set()
            blocker.result(timeout=3)
        self.assertEqual(self.calls, [])


if __name__ == "__main__":
    unittest.main()

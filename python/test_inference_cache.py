"""Model-free regression checks for the accuracy-preserving reuse boundary."""

import struct
import unittest
from types import SimpleNamespace

from inference_cache import InferenceCache, funasr_chunk_ranges


class Audio:
    def __init__(self, samples, dtype="<f4"):
        self.data = struct.pack("<" + "f" * len(samples), *samples)
        self.dtype = SimpleNamespace(str=dtype)
        self.shape = (len(samples),)

    def tobytes(self):
        return self.data


class CacheTests(unittest.TestCase):
    def test_same_length_different_waveform_never_reuses(self):
        cache = InferenceCache()
        a = cache.key(Audio([0, 0.25]), ("zh",))
        b = cache.key(Audio([0, 0.25001]), ("zh",))
        cache.put(a, "original")
        self.assertNotIn(b, cache.entries)
        self.assertEqual(cache.entries[cache.key(Audio([0, 0.25]), ("zh",))], "original")

    def test_settings_dtype_and_session_are_isolated(self):
        cache = InferenceCache()
        audio = Audio([0.1])
        key = cache.key(audio, ("zh", "dictionary A", 25, False))
        cache.put(key, "text")
        for settings in [("en", "dictionary A", 25, False), ("zh", "dictionary B", 25, False),
                         ("zh", "dictionary A", 18, False), ("zh", "dictionary A", 25, True)]:
            self.assertNotIn(cache.key(audio, settings), cache.entries)
        self.assertNotIn(cache.key(Audio([0.1], ">f4"), key[0]), cache.entries)
        self.assertNotIn(key, InferenceCache().entries)

    def test_empty_result_is_valid_and_cache_is_bounded(self):
        cache = InferenceCache(limit=2)
        cache.put("a", "")
        self.assertEqual(cache.entries["a"], "")
        cache.put("b", "b")
        cache.put("c", "c")
        self.assertEqual(cache.entries, {"b": "b", "c": "c"})


class ChunkPlannerTests(unittest.TestCase):
    def test_exact_one_second_gap_preserves_context(self):
        self.assertEqual(funasr_chunk_ranges(80000, [
            {"start": 8000, "end": 16000}, {"start": 32000, "end": 48000}]), [(3200, 52800)])

    def test_longer_gap_splits_and_keeps_300ms_padding(self):
        self.assertEqual(funasr_chunk_ranges(80000, [
            {"start": 8000, "end": 16000}, {"start": 32001, "end": 48000}]),
            [(3200, 20800), (27201, 52800)])

    def test_thirty_second_limit_and_recording_edges(self):
        self.assertEqual(funasr_chunk_ranges(960000, [{"start": 0, "end": 960000}]),
                         [(0, 480000), (480000, 960000)])
        self.assertEqual(funasr_chunk_ranges(1600, [{"start": 0, "end": 1600}]), [(0, 1600)])
        self.assertEqual(funasr_chunk_ranges(1599, [{"start": 0, "end": 1599}]), [])
        self.assertEqual(funasr_chunk_ranges(16000, []), [])


if __name__ == "__main__":
    unittest.main()

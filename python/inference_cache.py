"""Session-local reuse of identical final-pass inference inputs.

No approximate matching, transcript concatenation, or audio is persisted here.
Only the final-pass chunk planner may populate the cache.
"""

import hashlib


def funasr_chunk_ranges(length: int, timestamps: list[dict], sample_rate: int = 16000):
    """The existing full-file grouping rules, shared with streaming previews."""
    if not timestamps:
        return []
    groups = []
    start, end = timestamps[0]["start"], timestamps[0]["end"]
    for segment in timestamps[1:]:
        if (segment["start"] - end) / sample_rate > 1.0:
            groups.append((start, end))
            start = segment["start"]
        end = segment["end"]
    groups.append((start, end))

    padding = int(sample_rate * 0.3)
    maximum = sample_rate * 30
    chunks = []
    for start, end in groups:
        start, end = max(0, start - padding), min(length, end + padding)
        for offset in range(start, end, maximum):
            chunk_end = min(offset + maximum, end)
            if chunk_end - offset >= 1600:
                chunks.append((offset, chunk_end))
    return chunks


class InferenceCache:
    """Bounded cache; owned by one session, accessed on the MLX executor only."""

    def __init__(self, limit: int = 256):
        self.entries = {}
        self.limit = limit

    def key(self, audio, settings: tuple):
        return (settings, audio.dtype.str, audio.shape, hashlib.sha256(audio.tobytes()).digest())

    def put(self, key, text: str):
        if len(self.entries) >= self.limit and key not in self.entries:
            del self.entries[next(iter(self.entries))]
        self.entries[key] = text

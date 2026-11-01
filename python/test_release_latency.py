#!/usr/bin/env python3
"""Replay real audio at speaking speed, then compare final text and release time.

Run against an isolated development server, not while using it for dictation:
  .venv/bin/python python/test_release_latency.py --base http://127.0.0.1:18762 recording.wav

This keeps the last 200ms out of preview uploads to exercise full-WAV tail safety.
Outputs contain timing/count metadata and exact-match results, never transcripts.
"""

import argparse
import io
import json
from pathlib import Path
import time
import uuid

import numpy as np
import requests
import soundfile as sf


def final_request(base, data, session_id=None):
    headers = {"X-ZhiYin-Request-ID": uuid.uuid4().hex}
    if session_id:
        headers["X-ZhiYin-Session-ID"] = session_id
    started = time.perf_counter()
    response = requests.post(base + "/transcribe", files={"file": ("replay.wav", data, "audio/wav")},
                             headers=headers, timeout=90)
    response.raise_for_status()
    return response.json(), time.perf_counter() - started


def replay(base, path, reference_base=None):
    data = Path(path).read_bytes()
    audio, sr = sf.read(io.BytesIO(data), dtype="float32")
    if sr != 16000 or audio.ndim != 1:
        raise ValueError("Use a mono 16kHz recording from ZhiYin's history")
    reference, full_time = final_request(reference_base or base, data)
    created = requests.post(base + "/stream/start", timeout=5)
    created.raise_for_status()
    sid = created.json()["session_id"]
    started = time.perf_counter()
    try:
        # Match the app's serialized 200ms uploads. Do not wait for preview
        # inference after release; queued work must be cancelled by the server.
        stop = max(0, len(audio) - 3200)
        for offset in range(0, stop, 3200):
            chunk = np.ascontiguousarray(audio[offset:min(offset + 3200, stop)], dtype=np.float32)
            response = requests.post(base + "/stream/chunk/" + sid, data=chunk.tobytes(), timeout=5)
            response.raise_for_status()
            time.sleep(max(0, started + min(offset + 3200, len(audio)) / sr - time.perf_counter()))
        time.sleep(max(0, started + len(audio) / sr - time.perf_counter()))
        result, release_time = final_request(base, data, sid)
        # A retired preview must no longer accept audio or poll requests.
        retired = requests.get(base + "/stream/poll/" + sid, timeout=5).status_code == 404
        return {"audio_seconds": round(len(audio) / sr, 3),
                "full_request_seconds": round(full_time, 3),
                "release_request_seconds": round(release_time, 3),
                "exact_text_match": result["text"] == reference["text"],
                "session_retired": retired, "result_characters": len(result["text"]),
                "timings": result.get("timings", {})}
    finally:
        requests.delete(base + "/stream/" + sid, timeout=5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", required=True)
    parser.add_argument("--reference-base")
    parser.add_argument("--output")
    parser.add_argument("recordings", nargs="+")
    args = parser.parse_args()
    rows = []
    for path in args.recordings:
        row = replay(args.base.rstrip("/"), path, args.reference_base)
        rows.append(row)
        print(json.dumps(row, ensure_ascii=False), flush=True)
    if args.output:
        Path(args.output).write_text(json.dumps(rows, indent=2), encoding="utf-8")
    return 0 if all(row["exact_text_match"] and row["session_retired"] for row in rows) else 1


if __name__ == "__main__":
    raise SystemExit(main())

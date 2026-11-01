# Release latency and recognition reuse

The final WAV remains authoritative. The FunASR model, language/dictionary
prompt, token budget, VAD thresholds, silence grouping, padding, 30-second
splitting and text postprocessing are unchanged.

During recording, the preview uses the same chunk planner as full-file
recognition. It infers a chunk only when another second of real audio exists
after that chunk's padded end. Preview therefore waits roughly 1.3 seconds
after speech instead of the previous shorter sentence boundary. This preserves
nearby speech context and makes completed work reusable at release.

The recorder streams the Float32 values decoded from its Int16 WAV samples.
This changes preview audio only: the saved WAV and final recognition input stay
the same. Each session keeps a bounded cache of SHA-256 waveform digests,
recognition settings and results, accessed only on the existing single MLX
executor. Reuse requires greedy decoding, and a reloaded model invalidates old
entries. No audio is stored in this cache. A changed waveform, chunk boundary,
language, dictionary, numeral/traditional setting or engine causes a cache miss.

On release, the client cancels preview uploads and sends the complete WAV with
`X-ZhiYin-Session-ID` and `X-ZhiYin-Request-ID`. The server retires the session,
cancels queued preview work, and lets any currently executing MLX chunk finish
safely. It plans the entire WAV normally, reuses exact cache hits and infers
everything else. Preview cancellation is checked before every chunk; MLX work
is never run concurrently or interrupted mid-generation.

The final path also works without a session, after preview failure, with unsent
tail audio, and on cache misses. Whisper retains full-file recognition without
preview cache reuse. Short uninterrupted speech may have no reusable chunks;
there is no guaranteed speedup for every recording.

## Timing records

`~/.zhiyin/logs/client-latency.jsonl` records monotonic elapsed milliseconds
between recording stop, request preparation, recognition response, response
decoding, postprocessing, history save and paste-event posting. AI reply mode
also records setup wait and generation. `total_ms` runs from entering the stop
handler to posting Cmd+V. The target application's actual display time cannot
be observed by this measurement.

`~/.zhiyin/logs/server-latency.jsonl` records `decode_ms`, `queue_ms`, `vad_ms`,
`inference_ms`, `processing_ms`, `total_ms`, `cache_hits`, `inference_chunks`,
`reused_audio_ms` and `inferred_audio_ms`. The `/transcribe` response includes
these execution timings too. Join client and server records on `request_id`.
Do not add server durations to the client request duration: they overlap.
Client stage durations are sequential, whereas `processing_ms` contains VAD
and inference. Server timing begins after HTTP multipart parsing.

Both logs contain metadata only (no transcript, prompt, audio, filename or
screenshot), rotate at 1 MiB, and retain two backups. Logging failures do not
fail transcription. Override the server path with `ZHIYIN_PERFORMANCE_LOG`
when running an isolated test server.

## Verification

Model-free checks:

```sh
python3 python/test_inference_cache.py
python3 python/test_hallucination.py
python3 python/test_numerals.py
```

Server cancellation, cache misses, model/settings changes and preview/final
equivalence can also be checked without loading a model (using the installed
Python dependencies):

```sh
.venv/bin/python python/test_final_pass_reuse.py
```

Start an isolated server without changing the installed app's port file or
shutting down its server:

```sh
ZHIYIN_PERFORMANCE_LOG=/tmp/zhiyin-test-latency.jsonl .venv/bin/python -u -c '
import sys
sys.path.insert(0, "python")
import stt_server as server
server.warmup_models()
server.uvicorn.run(server.app, host="127.0.0.1", port=18762)
'
```

Replay a history recording at its actual speaking speed, without waiting for
preview inference after release. The final 200ms is deliberately not uploaded
to preview, to test complete-WAV tail handling:

```sh
.venv/bin/python python/test_release_latency.py \
  --base http://127.0.0.1:18762 --output /tmp/zhiyin-replay.json \
  /path/to/recording.wav
```

The harness exits unsuccessfully on any text mismatch or unretired session.
`--reference-base` can point to an unchanged baseline server. Otherwise the
reference is an uncached full-file pass on the development server. The output
contains timings and equality/count fields, not transcripts. Compare recognition
times under similar machine load; startup, thermal state and other MLX/Ollama
work affect individual measurements.

## Local validation, 2026-11-01

On an M4 Mac mini with 24 GB RAM, six existing recordings produced exactly the
same final text as the unchanged installed server. The existing streaming
harness also passed before and after the change on the same recording.

The following paired comparisons use the same development server and model.
The replay runs at real recording speed, with no wait for preview work after
release. Times cover the final HTTP request, not the target app's display:

| Audio | Uncached full pass | Release with session reuse | Reused chunks | Exact text match |
| --- | --- | --- | --- | --- |
| 35.137s | 3.925s | 1.965s | 2 | Yes |
| 12.601s | 1.531s | 0.538s | 2 | Yes |
| 5.302s | 0.524s | 0.605s | 0 | Yes |

The short recording has no stable reusable group and shows normal timing
variation rather than an improvement. These are individual replay measurements,
not percentile latency or a general accuracy benchmark. A second replay round
also preserved all three transcripts (35.137s: 3.877s to 2.061s;
12.601s: 1.547s to 0.542s; 5.302s: 0.521s to 0.578s).

Debug and release Swift builds passed. The six model-free planner/cache tests,
seven fake-inference server tests, 34 hallucination checks and 33 numeral checks
passed. The installed app was left running unchanged; microphone capture,
hotkey handling and target-app paste have not been manually exercised with
this branch's app binary.

## 1.0.6 release-package verification

The subsequent independent trial kept the installed model and MLX Audio 0.2.10,
and was manually exercised for microphone capture, recording-stop behavior and
text insertion. The production release keeps the original hotkey implementation
and application identity; it does not include the trial profile or its defaults.

The 1.0.6 distribution package was then tested using its own Python runtime and
packages against an isolated copy of the installed 1.0.5 server. All six recordings
matched 1.0.5 exactly, including the withheld preview tail, and each preview session
was retired. Every packaged Python dependency version matched the installed app,
and the FunASR implementation was byte-identical. The bundled CLI started, and
the package's code signature remained valid after model loading and replay.
The installed application files, port file and development environment were
unchanged. These checks do not establish accuracy for all possible recordings.

To package an update with the tested dependency set, without pip upgrades:

```sh
ZHIYIN_RUNTIME_SOURCE=/Applications/ZhiYin.app \
  ZHIYIN_SKIP_FINDER_LAYOUT=1 bash scripts/make-dmg.sh
```

The source app is only read. The DMG contains the normal `com.zhiyin.app` app;
cached speech weights remain outside the installer, as in 1.0.5. Verify the final
DMG's Apple notarization ticket and mounted app's Gatekeeper assessment before
publishing. The current in-app updater discovers GitHub's latest release and
opens its DMG download; installation still follows the existing drag-to-Applications
flow rather than a silent in-place update.

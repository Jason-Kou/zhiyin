#!/usr/bin/env python3
"""ZhiYin STT Server - FunASR MLX + Silero VAD.

Architecture:
- Client sends audio chunks incrementally during recording
- Server runs Silero VAD to detect sentence boundaries (speech end)
- When a sentence ends → transcribe that segment → append to results
- Client polls for newly transcribed text
- On finalize → transcribe any remaining speech → return full text
"""

import asyncio
import io
import re
import time
import uuid
import threading
import concurrent.futures
from typing import Optional

# Monkey-patch mlx_audio model type detection before any imports
import mlx_audio.stt.utils as utils
original_get = utils.get_model_and_args
def patched_get(model_type, model_name):
    return original_get("funasr", model_name)
utils.get_model_and_args = patched_get

# Patch supported languages to include Cantonese
from mlx_audio.stt.models.funasr import funasr as _funasr_mod
_funasr_mod.SUPPORTED_LANGUAGES["yue"] = "Cantonese"

import numpy as np
import torch
from silero_vad import load_silero_vad, get_speech_timestamps
from fastapi import FastAPI, UploadFile, File, Request
from fastapi.responses import JSONResponse
from mlx_audio.stt.utils import load_model
from huggingface_hub import snapshot_download
from numerals import convert_chinese_numerals
import vision_chat
from inference_cache import InferenceCache, funasr_chunk_ranges
from performance_log import record_performance
from hallucination import (
    has_repetition,
    is_known_hallucination,
    strip_trailing_hallucinations,
)
import uvicorn
import os
import json
import soundfile as sf

import opencc

# Whisper MLX — optional, graceful degradation if not installed
try:
    import mlx_whisper
except ImportError:
    mlx_whisper = None

app = FastAPI(title="ZhiYin STT Server")
asr_model = None
vad_model = None
initial_prompt: str | None = None
asr_language: str = "auto"
s2t_converter: opencc.OpenCC | None = None  # lazy-init on first use
output_traditional: bool = False
convert_numerals: bool = False

SAMPLE_RATE = 16000
SESSION_TIMEOUT = 600  # 10 min auto-cleanup (doubled from 5 min to prevent session expiry during finalization after max-duration recording)

# Single-thread executor for CPU-bound VAD + transcription work.
# Ensures only one transcription runs at a time (MLX is not thread-safe)
# while keeping the FastAPI event loop unblocked.
_executor = concurrent.futures.ThreadPoolExecutor(max_workers=1)


def _get_executor() -> concurrent.futures.ThreadPoolExecutor:
    """Return the executor, rebuilding it if its thread has died."""
    global _executor
    threads = _executor._threads
    if threads and all(not t.is_alive() for t in threads):
        print("[WARN] Executor thread died — rebuilding")
        _executor.shutdown(wait=False)
        _executor = concurrent.futures.ThreadPoolExecutor(max_workers=1)
    return _executor


# --- Session state ---
sessions: dict[str, dict] = {}
sessions_lock = threading.Lock()

# Background transcription thread
transcribe_queue: list[tuple[str, np.ndarray]] = []
transcribe_lock = threading.Lock()

MODEL_REPO = "mlx-community/Fun-ASR-MLT-Nano-2512-8bit"
WHISPER_MODEL_REPO = "mlx-community/whisper-large-v3-turbo-q4"
stt_engine: str = "funasr"  # "funasr" | "whisper"

# --- Model registry & download state ---
MODEL_REGISTRY = {
    "funasr":     {"repo_id": MODEL_REPO, "display_name": "FunASR", "approx_size_mb": 1490},
    "whisper":    {"repo_id": WHISPER_MODEL_REPO, "display_name": "Whisper Q4", "approx_size_mb": 442},
}
_download_lock = threading.Lock()
_download_progress: dict = {}  # repo_id -> {status, progress, error}


def clean_text(text: str) -> str:
    """Remove FunASR special tokens, repetition loops, and standalone fillers."""
    text = re.sub(r'\[[^\]]*\]', '', text)
    text = re.sub(r'\(\(\)\)', '', text)
    text = re.sub(r'\s*/sil\s*', ' ', text)  # Remove /sil silence markers
    text = remove_repetition_loops(text)
    text = remove_filler_words(text)
    return text.strip()


def remove_repetition_loops(text: str) -> str:
    """Detect and collapse LLM repetition loops like 'Create Create Create...'."""
    # Match any token (word or punctuated phrase) repeated 4+ times
    # Handles: "Create" / "Create" / ... and 你好你好你好...
    # Pattern: a chunk of 1-30 chars (with optional separator) repeated 4+ times
    text = re.sub(r'(.{1,30}?)\s*[/，,。\s]*\s*(\1\s*[/，,。\s]*\s*){3,}', r'\1', text)
    return text


# Filler word removal — conservative "standalone only" matching.
#
# Removes 呃/嗯/啊/哦/诶/额 and uh/um/er/erm when they appear as isolated
# tokens — i.e. surrounded by punctuation, whitespace, or string boundaries.
# Does NOT touch fillers embedded in adjacent Chinese characters:
#   - "呃有个问题" → preserved (呃 followed by 有, not a boundary)
#   - "功能啊，" → preserved (啊 preceded by 能, not a boundary)
#   - "你好啊" → preserved (啊 preceded by 好, not a boundary)
#   - "，呃，" → removed
#   - "嗯。" → removed
#   - "uh, hello" → "hello"
_FILLER_BOUNDARY = (
    "，。！？、；：（）《》【】"   # Chinese punctuation
    "\"'“”‘’"                      # ASCII + curly quotes
    ",.!?:;()\\-—…"                # English punctuation (hyphen escaped)
    r"\s"                           # whitespace
)
_ZH_FILLER_PATTERN = re.compile(
    r'(^|[' + _FILLER_BOUNDARY + r'])[呃嗯啊哦诶额]+(?=[' + _FILLER_BOUNDARY + r']|$)'
)
_EN_FILLER_PATTERN = re.compile(
    r'\b(?:uh+|um+|er+|erm+)\b[,.!?]?',
    re.IGNORECASE,
)
_FILLER_WS_CLEANUP = re.compile(r'\s+')
_FILLER_DUP_PUNCT = re.compile(r'([，。！？、；：,.!?:;])\1+')
# Drop weak punctuation (comma-class) immediately followed by any stronger
# punctuation left behind after filler removal — e.g. "王总，。" → "王总。",
# "王总，；好的" → "王总；好的".
_FILLER_WEAK_BEFORE_STRONG = re.compile(r'[，、,]+(?=[。！？；：.!?:;])')
_FILLER_LEADING_WEAK = re.compile(r'^[，、；：,:;\s]+')
_FILLER_TRAILING_WEAK = re.compile(r'[，、；：,:;\s]+$')
_FILLER_ALL_PUNCT = re.compile(r'[\s，。！？、；：（）《》【】"\'“”‘’(),.!?:;\-—…]*$')


def remove_filler_words(text: str) -> str:
    """Remove standalone filler words (呃嗯啊哦诶额 / uh um er erm).

    Conservative: only matches fillers surrounded by punctuation, whitespace,
    or string boundaries. Never touches fillers embedded in adjacent Chinese
    characters. See comment block above for examples.
    """
    if not text:
        return text
    # Chinese: preserve the leading boundary char (keep the comma before etc.)
    text = _ZH_FILLER_PATTERN.sub(lambda m: m.group(1), text)
    # English: use word boundaries; drop filler + optional trailing punct
    text = _EN_FILLER_PATTERN.sub('', text)
    # Collapse doubled whitespace and doubled consecutive punctuation
    text = _FILLER_WS_CLEANUP.sub(' ', text)
    text = _FILLER_DUP_PUNCT.sub(r'\1', text)
    # Drop orphan weak punctuation left immediately before a stronger one
    text = _FILLER_WEAK_BEFORE_STRONG.sub('', text)
    # Strip leading/trailing WEAK punctuation (commas, semicolons) left behind;
    # keep strong terminators (periods, ?, !)
    text = _FILLER_LEADING_WEAK.sub('', text)
    text = _FILLER_TRAILING_WEAK.sub('', text)
    # If only punctuation/whitespace remains (filler-only input), return empty
    if _FILLER_ALL_PUNCT.fullmatch(text):
        return ""
    return text


# Punctuation set used when joining per-group transcription outputs.
_JOIN_BOUNDARY_PUNCT = set("，。！？、；：,.!?:;")


def join_group_texts(texts: list) -> str:
    """Concatenate per-group transcription outputs, inserting '，' at group
    boundaries when neither side has punctuation.

    Rationale: VAD groups split audio at silence gaps that don't always
    correspond to natural sentence boundaries. FunASR often leaves a group's
    output without a trailing punctuation mark when the audio ends
    mid-clause. A naive ''.join(texts) smashes adjacent groups together
    (e.g. "我加了显示" + "加了标点符号" → "我加了显示加了标点符号").

    This helper inserts a comma ONLY when both sides of the join are punct-
    less, preserving any existing punctuation.
    """
    if not texts:
        return ""
    joined = ""
    for t in texts:
        t = t.strip() if t else ""
        if not t:
            continue
        if joined and joined[-1] not in _JOIN_BOUNDARY_PUNCT and t[0] not in _JOIN_BOUNDARY_PUNCT:
            joined += "，"
        joined += t
    return joined


def load_initial_prompt(language: str = "auto") -> str | None:
    """Load personal dictionary and build an initial_prompt for vocabulary biasing.

    For Chinese, the words are introduced with a Chinese instruction rather than
    listed bare. Measured on the same recording, five runs each: a bare list
    produced "OpenClout" 5/5, while the instructed form produced the intended
    "OpenClaw" 5/5. Output on four unrelated recordings was byte-identical either
    way, so the instruction only acts where a dictionary word is at stake.

    Only for zh/yue. See the warning below — a prefix in the wrong language steers
    the decoder, and every other language is untested here.

    IMPORTANT: do NOT prefix the vocab list with an English meta-label like
    "Vocabulary:". When combined with the Chinese language hint and a trailing
    Chinese context sentence in _transcribe_funasr, that English label primes
    FunASR's autoregressive decoder into English/translation mode and causes
    it to emit translated or meta-labeled output instead of transcribing the
    actual audio. Use a language-neutral `、` (Chinese enumeration comma)
    separator — the words themselves provide all the biasing the model needs.
    """
    dict_path = os.path.expanduser("~/Library/Application Support/ZhiYin/dictionary.json")
    if not os.path.exists(dict_path):
        return None
    try:
        with open(dict_path) as f:
            entries = json.load(f)
        words = [e["replacement"] for e in entries if e.get("replacement")]
        if not words:
            return None
        vocab = "、".join(words)
        if language in ("zh", "yue"):
            prompt = f"以下是专有名词，请严格按此拼写：{vocab}"
        else:
            prompt = vocab
        print(f"Loaded initial_prompt: {prompt}")
        return prompt
    except Exception as e:
        print(f"Warning: failed to load dictionary: {e}")
        return None


def _load_language_setting() -> str:
    """Read language preference from UserDefaults via plist."""
    try:
        import subprocess
        result = subprocess.run(
            ["defaults", "read", "com.zhiyin.app", "recognitionLanguage"],
            capture_output=True, text=True, timeout=2
        )
        lang = result.stdout.strip()
        if lang and lang in ("auto", "zh", "yue", "en", "ja", "ko", "es", "fr", "de", "it", "pt", "ru", "ar", "th", "vi"):
            print(f"Language setting: {lang}")
            return lang
    except Exception:
        pass
    return "auto"


def _load_numerals_setting() -> bool:
    """Read Arabic-numeral output preference from UserDefaults."""
    try:
        import subprocess
        result = subprocess.run(
            ["defaults", "read", "com.zhiyin.app", "convertChineseNumerals"],
            capture_output=True, text=True, timeout=2
        )
        enabled = result.stdout.strip() == "1"
        print(f"Arabic numeral output: {enabled}")
        return enabled
    except Exception:
        return False


def _load_traditional_setting() -> bool:
    """Read traditional Chinese output preference from UserDefaults."""
    try:
        import subprocess
        result = subprocess.run(
            ["defaults", "read", "com.zhiyin.app", "outputTraditionalChinese"],
            capture_output=True, text=True, timeout=2
        )
        val = result.stdout.strip()
        enabled = val == "1"
        print(f"Traditional Chinese output: {enabled}")
        return enabled
    except Exception:
        return False


def _load_stt_engine_setting() -> str:
    """Read STT engine preference from UserDefaults."""
    try:
        import subprocess
        result = subprocess.run(
            ["defaults", "read", "com.zhiyin.app", "sttEngine"],
            capture_output=True, text=True, timeout=2
        )
        val = result.stdout.strip()
        # Migrate legacy "funasr-asr" to "funasr"
        if val == "funasr-asr":
            val = "funasr"
        if val in ("funasr", "whisper"):
            print(f"STT engine setting: {val}")
            return val
    except Exception:
        pass
    return "funasr"


def convert_to_traditional(text: str) -> str:
    """Convert simplified Chinese to traditional Chinese using OpenCC."""
    global s2t_converter
    if s2t_converter is None:
        s2t_converter = opencc.OpenCC('s2t')
    return s2t_converter.convert(text)


def _load_funasr_model(model_repo: str = None):
    """Load FunASR MLX model — use bundled model if available, otherwise download."""
    global asr_model
    repo = model_repo or MODEL_REPO
    bundled_model = os.environ.get("ZHIYIN_MODEL_PATH")
    if bundled_model and os.path.isdir(bundled_model) and repo == MODEL_REPO:
        print(f"Loading bundled ASR model: {bundled_model}")
        model_path = bundled_model
    else:
        print(f"Downloading ASR model: {repo}")
        model_path = snapshot_download(repo)
    asr_model = load_model(model_path)
    silence = np.zeros(16000, dtype=np.float32)
    asr_model.generate(silence)
    print(f"FunASR MLX model ready ({repo}).")


def _warmup_whisper():
    """Warm up Whisper model — triggers download + load + cache."""
    if mlx_whisper is None:
        print("Warning: mlx-whisper not installed, cannot load Whisper engine")
        return
    print(f"Loading Whisper model: {WHISPER_MODEL_REPO}")
    mlx_whisper.transcribe(
        np.zeros(16000, dtype=np.float32),
        path_or_hf_repo=WHISPER_MODEL_REPO,
        language="en",
        verbose=None,
    )
    print("Whisper model ready.")


def warmup_models():
    global asr_model, vad_model, initial_prompt, asr_language, output_traditional, stt_engine, convert_numerals

    # Load Silero VAD (tiny, <1s)
    print("Loading Silero VAD...")
    vad_model = load_silero_vad()
    print("Silero VAD ready.")

    # Load settings
    asr_language = _load_language_setting()
    initial_prompt = load_initial_prompt(asr_language)
    output_traditional = _load_traditional_setting()
    convert_numerals = _load_numerals_setting()
    stt_engine = _load_stt_engine_setting()
    print(f"STT engine: {stt_engine}")

    # Load only the selected engine
    if stt_engine == "whisper":
        _warmup_whisper()
    else:
        _load_funasr_model()

    print(f"Server starting on port 17760 (engine={stt_engine}).")


def audio_rms(audio: np.ndarray) -> float:
    """Compute RMS energy of audio."""
    return float(np.sqrt(np.mean(audio ** 2)))


def is_hallucination(text: str, audio: np.ndarray) -> bool:
    """Detect likely hallucinated output using energy checks and pattern matching.

    Avoids hard char/sec thresholds — instead detects actual hallucination patterns:
    repetition, known phantom phrases, and energy mismatch.
    """
    duration_sec = len(audio) / SAMPLE_RATE
    rms = audio_rms(audio)

    # Very quiet audio producing text is suspicious
    # 0.01 balances: catches silence hallucinations but allows soft speech
    if rms < 0.01 and text:
        print(f"Hallucination: rms={rms:.4f} too low for text '{text}'")
        return True

    # Short segment (<0.8s) with low energy is very suspicious.
    # Threshold 0.02: speech at normal conversational volume has RMS 0.03+;
    # only reject if energy is truly noise-level (breath, click, ambient).
    if duration_sec < 0.8 and rms < 0.02 and text:
        print(f"Hallucination: short+quiet seg ({duration_sec:.2f}s, rms={rms:.4f}) '{text}'")
        return True

    # Repetition detection: hallucinations often repeat the same phrase
    if has_repetition(text):
        print(f"Hallucination: repetitive text '{text}'")
        return True

    # Known hallucination phrases — only reject when audio energy is low.
    # If RMS is clearly speech-level (>0.02), the user genuinely said it.
    if rms < 0.02 and is_known_hallucination(text):
        print(f"Hallucination: known phantom phrase '{text}' (rms={rms:.4f})")
        return True

    return False


def _transcribe_funasr(audio: np.ndarray, context: str = "", tokens_per_sec: int = 18,
                       vad_confirmed: bool = False) -> str:
    """Transcribe using FunASR MLX engine.

    Args:
        audio: Audio samples (float32, 16kHz). Pre-checks already passed.
        context: Previous transcription text for continuity.
        tokens_per_sec: Max tokens per second of audio.
        vad_confirmed: If True, VAD already confirmed speech — skip RMS hallucination gate.
    """
    rms = audio_rms(audio)

    # Build prompt: base vocabulary + recent context for continuity.
    # IMPORTANT: Keep prompt in the target language — English text in the prompt
    # primes the LLM decoder to output English (translating instead of
    # transcribing). And avoid meta-linguistic words like "翻译" entirely:
    # FunASR's decoder is autoregressive and LLM-like, so saying "不翻译"
    # ("don't translate") primes it toward translation/language-labeling even
    # though the instruction is negated. Combined with a trailing Chinese
    # context sentence, it reliably causes the model to drop the real audio
    # transcription and emit "So you're a Chinese." or similar meta-labels.
    # See the investigation in archive-pre-public for the full diagnosis.
    prompt = initial_prompt or ""
    if asr_language in ("zh", "auto"):
        prompt = f"以下是中文语音。{prompt}".strip()
    if context:
        ctx_tail = context[-200:]
        prompt = f"{prompt} {ctx_tail}".strip()

    # Cap max_tokens to prevent repetition loops.
    duration_sec = len(audio) / SAMPLE_RATE
    max_tokens = max(20, int(duration_sec * tokens_per_sec))
    result = asr_model.generate(audio, language=asr_language, initial_prompt=prompt, max_tokens=max_tokens, task="transcribe")
    text = clean_text(result.text)

    # Peel spurious closing remarks off the tail (meta-language self-labels etc.)
    original = text
    text = strip_trailing_hallucinations(text)
    if text != original:
        print(f"Stripped trailing hallucination: '{original}' -> '{text}'")

    # Post-check: reject hallucinated output (skip RMS gate if VAD confirmed speech)
    if text and not vad_confirmed and is_hallucination(text, audio):
        print(f"Rejected hallucination: '{text}' (rms={rms:.4f}, dur={duration_sec:.2f}s)")
        return ""

    if text and convert_numerals:
        text = convert_chinese_numerals(text)
    if text and output_traditional:
        text = convert_to_traditional(text)

    return text


def _transcribe_whisper(audio: np.ndarray, context: str = "",
                        vad_confirmed: bool = False) -> str:
    """Transcribe using Whisper Large V3 Turbo (MLX) engine.

    Args:
        audio: Audio samples (float32, 16kHz). Pre-checks already passed.
        context: Previous transcription text for continuity.
        vad_confirmed: If True, VAD already confirmed speech — skip RMS hallucination gate.
    """
    rms = audio_rms(audio)

    # Whisper uses initial_prompt to learn output style (punctuation, formatting).
    # A prompt with punctuation primes the model to output punctuation.
    # NOTE: English vocabulary hints cause Whisper to translate Chinese → English,
    # so we only use punctuation-priming text + context, not the vocab dictionary.
    punctuation_prime = "以下是普通话的句子，请加上标点符号。"
    prompt = punctuation_prime
    if context:
        ctx_tail = context[-200:]
        prompt = f"{prompt} {ctx_tail.strip()}"

    # Map language: "auto" -> None for Whisper auto-detect
    lang = None if asr_language == "auto" else asr_language

    result = mlx_whisper.transcribe(
        audio,
        path_or_hf_repo=WHISPER_MODEL_REPO,
        language=lang,
        initial_prompt=prompt or None,
        temperature=0.0,
        verbose=None,
        no_speech_threshold=0.6,
        condition_on_previous_text=True,
    )
    text = result["text"].strip()
    # Whisper bypasses clean_text (which only handles FunASR tokens),
    # so call filler removal explicitly here to keep both engines consistent.
    text = remove_filler_words(text)

    # Peel spurious closing remarks off the tail (meta-language self-labels etc.)
    original = text
    text = strip_trailing_hallucinations(text)
    if text != original:
        print(f"Stripped trailing hallucination (whisper): '{original}' -> '{text}'")

    # Post-check: reject hallucinated output (skip RMS gate if VAD confirmed speech)
    if text and not vad_confirmed and is_hallucination(text, audio):
        print(f"Rejected Whisper hallucination: '{text}' (rms={rms:.4f})")
        return ""

    if text and convert_numerals:
        text = convert_chinese_numerals(text)
    if text and output_traditional:
        text = convert_to_traditional(text)

    return text


def transcribe_segment(audio: np.ndarray, context: str = "", tokens_per_sec: int = 18,
                       skip_prefilter: bool = False, vad_confirmed: bool = False) -> str:
    """Transcribe a single audio segment, dispatching to the active STT engine.

    Args:
        audio: Audio samples (float32, 16kHz).
        context: Previous transcription text for continuity (reduces cross-language errors).
        tokens_per_sec: Max tokens per second of audio. Use 18 for streaming,
                        higher (e.g. 25) for finalize where concurrency isn't an issue.
        skip_prefilter: Skip RMS/VAD pre-checks (for file uploads where audio has
                        silence padding that dilutes overall RMS).
        vad_confirmed: VAD already confirmed speech — skip RMS-based hallucination rejection.
    """
    if len(audio) < 1600:  # < 0.1s
        return ""

    rms = audio_rms(audio)

    if not skip_prefilter:
        # Skip quiet segments — likely noise, not real speech.
        if rms < 0.03:
            return ""

        # VAD check: confirm there's actual speech before sending to model.
        wav_tensor = torch.from_numpy(audio).float()
        speech_ts = get_speech_timestamps(wav_tensor, vad_model, sampling_rate=SAMPLE_RATE, threshold=0.5)
        if not speech_ts:
            print(f"VAD filter: no speech detected in {len(audio)/SAMPLE_RATE:.1f}s segment (rms={rms:.4f})")
            return ""

    # Dispatch to active engine
    if stt_engine == "whisper":
        return _transcribe_whisper(audio, context, vad_confirmed=vad_confirmed)
    else:
        return _transcribe_funasr(audio, context, tokens_per_sec, vad_confirmed=vad_confirmed)


def run_vad(audio: np.ndarray) -> list[dict]:
    """Run Silero VAD on audio, return speech timestamps in samples."""
    wav_tensor = torch.from_numpy(audio).float()
    timestamps = get_speech_timestamps(
        wav_tensor,
        vad_model,
        sampling_rate=SAMPLE_RATE,
        threshold=0.5,                 # Speech probability threshold (default 0.5, raise to reduce hallucinations)
        min_speech_duration_ms=250,
        min_silence_duration_ms=300,   # 300ms silence = sentence boundary
        speech_pad_ms=100,
        return_seconds=False,
    )
    return timestamps


def _process_funasr_preview(session: dict):
    """Precompute only stable chunks using exactly the final-pass inputs.

    A group is stable once its padded end has another 1s of recorded audio.
    That prevents a later word from merging into a cached group. Finalization
    still plans the complete recording and verifies each cache key independently.
    """
    if session["cancelled"].is_set():
        return
    samples = session["samples"]
    if len(samples) - session["vad_processed_up_to"] < SAMPLE_RATE * 0.3:
        return
    audio = np.concatenate([samples, np.zeros(int(SAMPLE_RATE * 0.2), dtype=np.float32)])
    timestamps = _final_pass_timestamps(audio)
    segments = []
    for start, end in funasr_chunk_ranges(len(audio), timestamps, SAMPLE_RATE):
        if session["cancelled"].is_set():
            return
        if end > len(samples) - SAMPLE_RATE:
            break
        text = _transcribe_final_chunk(audio[start:end], session["inference_cache"])
        segments.append({"start": start, "end": end, "text": text})
    session["transcribed_segments"] = segments
    session["full_text"] = join_group_texts([segment["text"] for segment in segments if segment["text"]])
    session["last_transcribed_end"] = segments[-1]["end"] if segments else 0
    session["vad_processed_up_to"] = len(samples)


def process_vad_for_session(session: dict):
    """Check if VAD detected completed speech segments, queue them for transcription.

    FunASR uses the authoritative full-file planner for safe result reuse.
    Whisper keeps its incremental preview scan with 1s of overlap.
    """
    if stt_engine == "funasr":
        return _process_funasr_preview(session)
    if session["cancelled"].is_set():
        return
    samples = session["samples"]
    processed_up_to = session["vad_processed_up_to"]

    if len(samples) - processed_up_to < SAMPLE_RATE * 0.3:
        # Need at least 0.3s of new audio to run VAD
        return

    # Incremental VAD: start from last transcribed position with 1s overlap
    scan_start = max(0, session["last_transcribed_end"] - SAMPLE_RATE)
    scan_audio = samples[scan_start:]
    timestamps = run_vad(scan_audio)

    if not timestamps:
        session["vad_processed_up_to"] = len(samples)
        return

    # Find segments that are complete (have both start and end)
    # and haven't been transcribed yet
    already_transcribed_end = session["last_transcribed_end"]

    for ts in timestamps:
        if session["cancelled"].is_set():
            return
        # Convert back to absolute positions
        seg_start = ts["start"] + scan_start
        seg_end = ts["end"] + scan_start

        # Skip segments we've already transcribed
        if seg_end <= already_transcribed_end:
            continue

        # Check if this segment is "complete" - there must be enough silence after it
        # A segment is complete if there's audio data beyond seg_end + silence margin
        silence_margin = int(SAMPLE_RATE * 0.2)  # 200ms margin
        if seg_end + silence_margin < len(samples):
            # This segment is complete, transcribe it
            seg_start = max(seg_start, already_transcribed_end)
            segment_audio = samples[seg_start:seg_end]
            text = transcribe_segment(segment_audio, context=session["full_text"])
            if text:
                session["transcribed_segments"].append({
                    "start": seg_start,
                    "end": seg_end,
                    "text": text,
                })
                session["last_transcribed_end"] = seg_end
                # Update full text
                session["full_text"] = " ".join(
                    seg["text"] for seg in session["transcribed_segments"]
                )

    session["vad_processed_up_to"] = len(samples)


def cleanup_stale_sessions():
    now = time.time()
    with sessions_lock:
        stale = [sid for sid, s in sessions.items() if now - s["last_active"] > SESSION_TIMEOUT]
        for sid in stale:
            _cancel_preview(sessions.pop(sid))


RECORDINGS_DIR = os.path.expanduser("~/Library/Application Support/ZhiYin/recordings")


def _save_recording(samples: np.ndarray, session_id: str):
    """Save session audio as WAV for test replay."""
    try:
        os.makedirs(RECORDINGS_DIR, exist_ok=True)
        timestamp = time.strftime("%Y%m%d_%H%M%S")
        path = os.path.join(RECORDINGS_DIR, f"{timestamp}_{session_id}.wav")
        sf.write(path, samples, SAMPLE_RATE)
        print(f"Saved recording: {path} ({len(samples)/SAMPLE_RATE:.1f}s)")
    except Exception as e:
        print(f"Warning: failed to save recording: {e}")


# --- Endpoints ---

@app.get("/health")
def health():
    if stt_engine == "whisper":
        asr_loaded = mlx_whisper is not None
    else:
        asr_loaded = asr_model is not None
    return {"status": "ok", "asr_loaded": asr_loaded, "vad_loaded": vad_model is not None, "engine": stt_engine}


@app.post("/reload-settings")
def reload_settings():
    """Reload dictionary, language, and engine settings without restarting server."""
    global initial_prompt, asr_language, output_traditional, stt_engine, convert_numerals
    asr_language = _load_language_setting()
    initial_prompt = load_initial_prompt(asr_language)
    output_traditional = _load_traditional_setting()
    convert_numerals = _load_numerals_setting()

    # Check for engine change
    new_engine = _load_stt_engine_setting()
    if new_engine != stt_engine:
        print(f"Engine switch: {stt_engine} -> {new_engine}")
        if new_engine == "whisper" and mlx_whisper is None:
            return {"ok": False, "error": "mlx-whisper not installed", "engine": stt_engine}
        # Check if model is cached before switching
        new_repo = MODEL_REGISTRY.get(new_engine, {}).get("repo_id")
        if new_repo and not _is_model_cached(new_repo):
            return {"ok": False, "error": "model_not_cached", "engine": stt_engine}
        old_engine = stt_engine
        stt_engine = new_engine
        # Preload the new engine in the executor so first transcription is fast
        if new_engine == "whisper":
            _get_executor().submit(_warmup_whisper)
        elif new_engine == "funasr":
            if asr_model is None:
                _get_executor().submit(_load_funasr_model)

    return {"ok": True, "language": asr_language, "traditional": output_traditional, "numerals": convert_numerals,
            "initial_prompt": initial_prompt, "engine": stt_engine}


def _final_pass_timestamps(audio: np.ndarray, metrics: dict | None = None):
    started = time.perf_counter()
    timestamps = get_speech_timestamps(torch.from_numpy(audio).float(), vad_model,
                                       sampling_rate=SAMPLE_RATE, threshold=0.5)
    if metrics is not None:
        metrics["vad_ms"] += (time.perf_counter() - started) * 1000
    return timestamps


def _transcribe_final_chunk(audio: np.ndarray, cache: InferenceCache | None = None,
                            metrics: dict | None = None, vad_confirmed: bool = True):
    # Settings and waveform must match exactly. No preview text or previous-text
    # prompt is ever substituted for the full-file pipeline's result.
    def current_settings():
        return (stt_engine, MODEL_REPO, id(asr_model), asr_language, initial_prompt,
                output_traditional, convert_numerals, 25, True, vad_confirmed)

    # Reuse is only equivalent for deterministic inference. The shipped FunASR
    # config uses greedy decoding; future sampled models must opt out safely.
    if getattr(getattr(asr_model, "config", None), "temperature", None) != 0.0:
        cache = None
    settings = current_settings()
    key = cache.key(audio, settings) if cache is not None else None
    if cache is not None and key in cache.entries:
        if metrics is not None:
            metrics["cache_hits"] += 1
            metrics["reused_audio_ms"] += len(audio) / SAMPLE_RATE * 1000
        return cache.entries[key]
    started = time.perf_counter()
    text = transcribe_segment(audio, context="", tokens_per_sec=25,
                              skip_prefilter=True, vad_confirmed=vad_confirmed)
    if metrics is not None:
        metrics["inference_ms"] += (time.perf_counter() - started) * 1000
        metrics["inference_chunks"] += 1
        metrics["inferred_audio_ms"] += len(audio) / SAMPLE_RATE * 1000
    if cache is not None and settings == current_settings():
        cache.put(key, text)
    return text


def _transcribe_file_sync(audio: np.ndarray, cache: InferenceCache | None = None,
                          metrics: dict | None = None) -> str:
    """The full-file pipeline, with exact-input session cache reuse for FunASR.

    VAD, grouping, padding, 30s splitting, prompts, token budgets and postprocessing
    are identical to the uncached path. Unmatched chunks always run inference.
    Whisper continues to use the complete recording without preview reuse.
    """
    audio = np.concatenate([audio, np.zeros(int(SAMPLE_RATE * 0.2), dtype=np.float32)])
    speech_ts = _final_pass_timestamps(audio, metrics)
    if stt_engine == "whisper":
        if not speech_ts:
            return ""
        text = _transcribe_final_chunk(audio, metrics=metrics)
        if text and output_traditional:
            text = convert_to_traditional(text)
        return text

    if not speech_ts:
        text = _transcribe_final_chunk(audio, metrics=metrics, vad_confirmed=False)
        if text and output_traditional:
            text = convert_to_traditional(text)
        return text

    texts = []
    for start, end in funasr_chunk_ranges(len(audio), speech_ts, SAMPLE_RATE):
        text = _transcribe_final_chunk(audio[start:end], cache, metrics)
        if text:
            texts.append(text)
    text = join_group_texts(texts)
    if text and convert_numerals:
        text = convert_chinese_numerals(text)
    if text and output_traditional:
        text = convert_to_traditional(text)
    return text


def _transcribe_measured(audio, cache, metrics, queued_at):
    started = time.perf_counter()
    metrics["queue_ms"] = (started - queued_at) * 1000
    try:
        return _transcribe_file_sync(audio, cache, metrics)
    finally:
        metrics["processing_ms"] = (time.perf_counter() - started) * 1000


def _cancel_preview(session: dict):
    session["cancelled"].set()
    future = session.get("_work_future")
    if future is not None:
        future.cancel()  # Running MLX inference finishes safely; queued work is skipped.


def _retire_session(session_id: str | None):
    with sessions_lock:
        session = sessions.pop(session_id, None)
        if session is not None:
            _cancel_preview(session)
        return session


@app.post("/transcribe")
async def transcribe_file(request: Request, file: UploadFile = File(...)):
    """Full WAV remains authoritative; an optional session supplies exact cache hits."""
    if stt_engine == "whisper":
        if mlx_whisper is None:
            return JSONResponse(status_code=503, content={"error": "Whisper not installed"})
    elif asr_model is None:
        return JSONResponse(status_code=503, content={"error": "Model not loaded"})

    started = time.perf_counter()
    trace_id = request.headers.get("X-ZhiYin-Request-ID", "")
    if not re.fullmatch(r"[A-Za-z0-9-]{1,64}", trace_id):
        trace_id = uuid.uuid4().hex
    previous = _retire_session(request.headers.get("X-ZhiYin-Session-ID"))
    cache = previous["inference_cache"] if previous is not None else None
    metrics = {"queue_ms": 0.0, "vad_ms": 0.0, "inference_ms": 0.0,
               "processing_ms": 0.0, "cache_hits": 0, "inference_chunks": 0,
               "reused_audio_ms": 0.0, "inferred_audio_ms": 0.0}
    outcome = "error"
    try:
        raw = await file.read()
        audio, sr = sf.read(io.BytesIO(raw), dtype="float32")
        if audio.ndim > 1:
            audio = audio.mean(axis=1)
        if sr != SAMPLE_RATE:
            target_len = int(len(audio) / sr * SAMPLE_RATE)
            indices = np.linspace(0, len(audio) - 1, target_len).astype(np.int64)
            audio = audio[indices]
        metrics["audio_ms"] = len(audio) / SAMPLE_RATE * 1000
        metrics["decode_ms"] = (time.perf_counter() - started) * 1000
        queued_at = time.perf_counter()
        if len(audio) < 200:
            text = ""
        else:
            loop = asyncio.get_running_loop()
            text = await loop.run_in_executor(_get_executor(), _transcribe_measured,
                                               audio, cache, metrics, queued_at)
        outcome = "ok" if text else "empty"
        return {"text": text, "time": round(time.perf_counter() - queued_at, 3),
                "request_id": trace_id,
                "timings": {k: round(v, 3) for k, v in metrics.items()}}
    finally:
        record_performance({"request_id": trace_id, "event": "transcribe", "engine": stt_engine,
                            "outcome": outcome, "total_ms": round((time.perf_counter() - started) * 1000, 3),
                            **{k: round(v, 3) for k, v in metrics.items()}})


@app.post("/stream/start")
async def stream_start():
    """Start a new streaming session."""
    cleanup_stale_sessions()
    session_id = uuid.uuid4().hex[:12]
    with sessions_lock:
        sessions[session_id] = {
            "samples": np.array([], dtype=np.float32),
            "last_active": time.time(),
            "created": time.time(),
            "vad_processed_up_to": 0,
            "last_transcribed_end": 0,
            "transcribed_segments": [],
            "full_text": "",
            "cancelled": threading.Event(),
            "inference_cache": InferenceCache(),
            "version": 0,  # increments when new text is available
        }
    return {"session_id": session_id}


@app.post("/stream/chunk/{session_id}")
async def stream_chunk(session_id: str, request: Request):
    """Append raw PCM float32 audio chunk, kick off background VAD, return immediately.

    VAD + transcription runs fire-and-forget in a background thread.
    The chunk endpoint never blocks — it appends audio and returns current state.
    """
    with sessions_lock:
        session = sessions.get(session_id)
    if session is None:
        return JSONResponse(status_code=404, content={"error": "Session not found"})

    raw = await request.body()
    if len(raw) == 0:
        return {"ok": True, "text": session["full_text"], "version": session["version"]}

    chunk = np.frombuffer(raw, dtype=np.float32)

    with sessions_lock:
        if session["cancelled"].is_set():
            return JSONResponse(status_code=409, content={"error": "Session closed"})
        session["samples"] = np.concatenate([session["samples"], chunk])
        session["last_active"] = time.time()
        if not session.get("_processing"):
            session["_processing"] = True
            session["_work_future"] = _get_executor().submit(_process_and_update, session)

    return {
        "ok": True,
        "text": session["full_text"],
        "version": session["version"],
        "segments": len(session["transcribed_segments"]),
        "duration": round(len(session["samples"]) / SAMPLE_RATE, 2),
    }


def _process_and_update(session: dict):
    """Run VAD + transcription (called from thread pool, fire-and-forget)."""
    try:
        old_version = session["version"]
        process_vad_for_session(session)
        if session["full_text"] and len(session["transcribed_segments"]) > old_version:
            session["version"] = len(session["transcribed_segments"])
    finally:
        session["_processing"] = False


@app.get("/stream/poll/{session_id}")
async def stream_poll(session_id: str, since_version: int = 0):
    """Poll for new transcribed text."""
    with sessions_lock:
        session = sessions.get(session_id)
    if session is None:
        return JSONResponse(status_code=404, content={"error": "Session not found"})

    return {
        "text": session["full_text"],
        "version": session["version"],
        "segments": len(session["transcribed_segments"]),
        "has_new": session["version"] > since_version,
    }


@app.post("/stream/finalize/{session_id}")
async def stream_finalize(session_id: str, mode: str = "full"):
    """Finalize: transcribe remaining speech, return complete text, close session.

    Args:
        mode: "full" = re-transcribe entire audio (accurate, ~1-3s)
              "quick" = only transcribe remaining untranscribed audio (fast, <0.5s)

    Runs in thread pool so it doesn't block if a chunk is being processed.
    """
    # Check that the active engine is ready
    if stt_engine == "whisper":
        if mlx_whisper is None:
            return JSONResponse(status_code=503, content={"error": "Whisper not installed"})
    else:
        if asr_model is None:
            return JSONResponse(status_code=503, content={"error": "Model not loaded"})

    session = _retire_session(session_id)
    if session is None:
        return JSONResponse(status_code=404, content={"error": "Session not found"})

    samples = session["samples"]
    if len(samples) < 1600:
        return {"text": "", "time": 0}

    # Save recording for test replay
    _save_recording(samples, session_id)

    loop = asyncio.get_event_loop()
    if mode == "quick":
        result = await loop.run_in_executor(_get_executor(), _finalize_quick, session, samples)
    else:
        # Always use full re-transcription. The previous "longer wins" heuristic
        # designed for rap/dense audio (where full might truncate) backfired:
        # when streaming hallucinated extra English garbage at the tail
        # ("Waiver Machine") it made quick "win" on character count, polluting
        # the final output. Full now delegates to _transcribe_file_sync, which
        # uses VAD-based grouping (SILENCE_GAP_SEC=1.0) to merge short adjacent
        # segments — this is the same code path the working /transcribe endpoint
        # uses and it correctly handles the short-isolated-segment case.
        result = await loop.run_in_executor(_get_executor(), _finalize_full, session, samples)
    return result


def _finalize_quick(session: dict, samples: np.ndarray) -> dict:
    """Quick finalize: streaming segments + transcribe remaining audio.

    Recording has ended — transcribe everything from last_transcribed_end
    to the end. No silence check needed because we KNOW recording is done.
    """
    segments = session["transcribed_segments"]
    MAX_SEG_SAMPLES = int(SAMPLE_RATE * 10)  # segments > 10s need re-splitting
    MAX_CHUNK = int(SAMPLE_RATE * 5)          # split into 5s chunks

    # Re-split any streaming segment that's too long (model stops early on >10s)
    texts = []
    for seg in segments:
        seg_len = seg["end"] - seg["start"]
        if seg_len > MAX_SEG_SAMPLES:
            # This segment is too long — split and re-transcribe
            print(f"  Re-splitting long segment ({seg_len/SAMPLE_RATE:.1f}s) into ~5s chunks")
            seg_audio = samples[seg["start"]:seg["end"]]
            for i in range(0, len(seg_audio), MAX_CHUNK):
                chunk = seg_audio[i:i + MAX_CHUNK]
                if len(chunk) < 1600:
                    continue
                # context="" — FunASR's initial_prompt gets poisoned by
                # previous-text stitching (see _transcribe_file_sync).
                chunk_text = transcribe_segment(chunk, context="", tokens_per_sec=25)
                if chunk_text and not is_hallucination(chunk_text, chunk):
                    texts.append(chunk_text)
        else:
            texts.append(seg["text"])

    # Transcribe tail (remaining audio after last streaming segment)
    # Pad with 0.2s silence so the model can recognize words at the very end
    samples = np.concatenate([samples, np.zeros(int(SAMPLE_RATE * 0.2), dtype=np.float32)])
    already_transcribed_end = session["last_transcribed_end"]
    remaining = samples[already_transcribed_end:]
    remaining_dur = len(remaining) / SAMPLE_RATE
    print(f"Quick finalize: remaining={remaining_dur:.1f}s from={already_transcribed_end}")

    if len(remaining) >= 1600:
        # Use VAD to find speech in the remaining audio, then transcribe each
        # speech region. This avoids the RMS prefilter rejecting tail audio
        # where real speech is surrounded by silence (overall RMS drops below
        # threshold even though speech is present).
        tail_timestamps = run_vad(remaining)
        if tail_timestamps:
            for ts in tail_timestamps:
                seg_audio = remaining[ts["start"]:ts["end"]]
                if len(seg_audio) < 1600:
                    continue
                seg_text = transcribe_segment(seg_audio, context="",
                                              tokens_per_sec=25, skip_prefilter=True)
                if seg_text and not is_hallucination(seg_text, seg_audio):
                    texts.append(seg_text)
                    print(f"  Tail segment: '{seg_text}'")
        elif audio_rms(remaining) >= 0.01:
            # VAD found nothing but there's some energy — try direct transcription
            # with skip_prefilter since recording has ended
            tail_text = transcribe_segment(remaining, context="",
                                           tokens_per_sec=25, skip_prefilter=True)
            if tail_text and not is_hallucination(tail_text, remaining):
                texts.append(tail_text)
                print(f"  Tail: '{tail_text}'")

    full_text = " ".join(texts)
    if full_text and output_traditional:
        full_text = convert_to_traditional(full_text)

    return {
        "text": full_text,
        "segments": len(texts),
        "duration": round(len(samples) / SAMPLE_RATE, 2),
    }


def _finalize_full(session: dict, samples: np.ndarray) -> dict:
    """Full finalize: re-transcribe full audio via the VAD-grouped pipeline.

    Delegates to _transcribe_file_sync for VAD-based grouping (SILENCE_GAP_SEC=1.0)
    that merges short adjacent segments into longer chunks before transcription.
    This ensures short trailing segments (e.g. a 1.1s "Whisper模型" tail) get
    transcribed WITH adjacent context audio rather than in isolation, avoiding
    the FunASR hallucination where short isolated segments emit English garbage.

    The previous implementation used streaming-derived segment boundaries and
    re-transcribed each one individually — which inherited the same isolation
    bug. By delegating to _transcribe_file_sync (the same code path /transcribe
    uses) we get correct behavior without duplicating the grouping logic.
    """
    duration_sec = len(samples) / SAMPLE_RATE
    rms = audio_rms(samples)
    print(f"Full finalize: {duration_sec:.1f}s, rms={rms:.4f}")

    if duration_sec < 0.3 or rms < 0.005:
        full_text = session.get("full_text", "")
    else:
        full_text = _transcribe_file_sync(samples, session["inference_cache"])
        # Fall back to streaming text if the file-sync path returned nothing
        # (e.g., VAD found no speech but streaming did).
        if not full_text:
            full_text = session.get("full_text", "")
        print(f"  Final ({len(full_text)} chars): '{full_text[:80]}'")

    return {
        "text": full_text,
        "segments": len(session.get("transcribed_segments", [])),
        "duration": round(duration_sec, 2),
    }


@app.delete("/stream/{session_id}")
async def stream_cancel(session_id: str):
    _retire_session(session_id)
    return {"ok": True}


# --- Model management endpoints ---

def _dir_size(path: str) -> int:
    """Get total size of directory in bytes."""
    total = 0
    for dirpath, _, filenames in os.walk(path):
        for f in filenames:
            fp = os.path.join(dirpath, f)
            try:
                total += os.path.getsize(fp)
            except OSError:
                pass
    return total


def _is_model_cached(repo_id: str) -> bool:
    """Check if a HuggingFace model is already cached locally."""
    # Check bundled model path for FunASR variants
    bundled = os.environ.get("ZHIYIN_MODEL_PATH")
    if bundled and os.path.isdir(bundled):
        if repo_id == MODEL_REPO:
            return True
    try:
        snapshot_download(repo_id, local_files_only=True)
        return True
    except Exception:
        return False


def _get_model_size_mb(repo_id: str) -> int:
    """Get on-disk size of a cached model in MB."""
    try:
        from huggingface_hub import scan_cache_dir
        cache_info = scan_cache_dir()
        for repo in cache_info.repos:
            if repo.repo_id == repo_id:
                return round(repo.size_on_disk / (1024 * 1024))
    except Exception:
        pass
    return 0


@app.get("/model/list")
def model_list():
    """Return all available models with cached/downloading status."""
    results = []
    for engine, info in MODEL_REGISTRY.items():
        repo_id = info["repo_id"]
        cached = _is_model_cached(repo_id)
        size_mb = _get_model_size_mb(repo_id) if cached else info["approx_size_mb"]

        with _download_lock:
            dl = _download_progress.get(repo_id, {})

        results.append({
            "engine": engine,
            "repo_id": repo_id,
            "display_name": info["display_name"],
            "cached": cached,
            "size_mb": size_mb,
            "downloading": dl.get("status") == "downloading",
            "progress": dl.get("progress", 0),
        })
    return {"models": results}


def _download_model_worker(engine: str, repo_id: str):
    """Download a model repo in a background thread (not the MLX executor)."""
    try:
        # Get expected total size from HF API
        total_bytes = 0
        try:
            from huggingface_hub import HfApi
            api = HfApi()
            info = api.repo_info(repo_id, files_metadata=True)
            total_bytes = sum(s.size for s in info.siblings if s.size)
        except Exception:
            total_bytes = MODEL_REGISTRY.get(engine, {}).get("approx_size_mb", 500) * 1024 * 1024

        # Monitor cache directory size for progress
        cache_dir = os.path.expanduser("~/.cache/huggingface/hub")
        model_dir = os.path.join(cache_dir, f"models--{repo_id.replace('/', '--')}")
        stop_monitor = threading.Event()

        def monitor_progress():
            while not stop_monitor.is_set():
                try:
                    if os.path.isdir(model_dir):
                        size = _dir_size(model_dir)
                        pct = min(99, int(size * 100 / total_bytes)) if total_bytes > 0 else 0
                        with _download_lock:
                            if _download_progress.get(repo_id, {}).get("status") == "downloading":
                                _download_progress[repo_id]["progress"] = pct
                except Exception:
                    pass
                stop_monitor.wait(1.0)

        mon = threading.Thread(target=monitor_progress, daemon=True)
        mon.start()

        # Actual download (blocking)
        snapshot_download(repo_id)

        stop_monitor.set()
        mon.join(timeout=2)

        with _download_lock:
            _download_progress[repo_id] = {"status": "done", "progress": 100, "error": None}
        print(f"Model download complete: {repo_id}")

    except Exception as e:
        with _download_lock:
            _download_progress[repo_id] = {"status": "error", "progress": 0, "error": str(e)}
        print(f"Model download failed: {repo_id}: {e}")


@app.post("/model/download")
def model_download(engine: str):
    """Start downloading a model in the background."""
    if engine not in MODEL_REGISTRY:
        return JSONResponse(status_code=400, content={"error": f"Unknown engine: {engine}"})

    repo_id = MODEL_REGISTRY[engine]["repo_id"]

    # Already cached?
    if _is_model_cached(repo_id):
        return {"ok": True, "message": "Already cached"}

    with _download_lock:
        if repo_id in _download_progress and _download_progress[repo_id].get("status") == "downloading":
            return {"ok": True, "message": "Already downloading"}
        _download_progress[repo_id] = {"status": "downloading", "progress": 0, "error": None}

    thread = threading.Thread(target=_download_model_worker, args=(engine, repo_id), daemon=True)
    thread.start()
    return {"ok": True}


@app.get("/model/progress")
def model_progress():
    """Return download progress for all models."""
    with _download_lock:
        return {"downloads": dict(_download_progress)}


@app.post("/model/delete")
def model_delete(engine: str):
    """Delete a cached model to free disk space."""
    if engine not in MODEL_REGISTRY:
        return JSONResponse(status_code=400, content={"error": f"Unknown engine: {engine}"})

    repo_id = MODEL_REGISTRY[engine]["repo_id"]

    if engine == stt_engine:
        return JSONResponse(status_code=400, content={"error": "Cannot delete the currently active engine's model"})

    try:
        from huggingface_hub import scan_cache_dir
        cache_info = scan_cache_dir()
        revisions_to_delete = []
        for repo in cache_info.repos:
            if repo.repo_id == repo_id:
                for rev in repo.revisions:
                    revisions_to_delete.append(rev.commit_hash)
                break

        if not revisions_to_delete:
            return {"ok": True, "message": "Model not in cache"}

        strategy = cache_info.delete_revisions(*revisions_to_delete)
        freed = strategy.expected_freed_size
        strategy.execute()

        with _download_lock:
            _download_progress.pop(repo_id, None)

        return {"ok": True, "freed_mb": round(freed / (1024 * 1024))}
    except Exception as e:
        return JSONResponse(status_code=500, content={"error": str(e)})


# --- Usage tracking endpoints (shared with Swift UsageTracker via UserDefaults) ---

USAGE_COUNT_KEY = "dailyTranscriptionCount"
USAGE_DATE_KEY = "dailyTranscriptionDate"
USAGE_DAILY_LIMIT = 50

# Master switch for the paid tier — keep in sync with UsageTracker.monetizationEnabled
# on the Swift side. ZhiYin is currently free and unlimited, so /usage always reports
# unlimited and the CLI never refuses. Nothing below was deleted; flip to True to
# restore the 50/day limit.
MONETIZATION_ENABLED = False


def _read_defaults(key: str) -> str:
    try:
        result = subprocess.run(
            ["defaults", "read", "com.zhiyin.app", key],
            capture_output=True, text=True, timeout=2
        )
        return result.stdout.strip()
    except Exception:
        return ""


def _write_defaults(key: str, value: str, dtype: str = "-string"):
    try:
        subprocess.run(
            ["defaults", "write", "com.zhiyin.app", key, dtype, value],
            capture_output=True, timeout=2
        )
    except Exception:
        pass


def _read_usage_count() -> int:
    """Read daily usage count, reset if date changed."""
    import datetime
    today = datetime.date.today().isoformat()
    stored_date = _read_defaults(USAGE_DATE_KEY)
    if stored_date != today:
        _write_defaults(USAGE_DATE_KEY, today)
        _write_defaults(USAGE_COUNT_KEY, "0", "-integer")
        return 0
    count_str = _read_defaults(USAGE_COUNT_KEY)
    return int(count_str) if count_str.isdigit() else 0


def _increment_usage_count() -> int:
    """Increment and return the new count."""
    import datetime
    today = datetime.date.today().isoformat()
    stored_date = _read_defaults(USAGE_DATE_KEY)
    if stored_date != today:
        _write_defaults(USAGE_DATE_KEY, today)
        _write_defaults(USAGE_COUNT_KEY, "1", "-integer")
        return 1
    count = _read_usage_count() + 1
    _write_defaults(USAGE_COUNT_KEY, str(count), "-integer")
    return count


def _read_is_pro() -> bool:
    val = _read_defaults("isPro")
    return val == "1"


@app.post("/v1/chat/completions")
async def chat_completions(request: Request):
    """Built-in vision-language chat, in the OpenAI shape.

    Deliberately OpenAI-compatible: the Swift side already builds and parses that
    format for Ollama, OpenRouter and custom endpoints, so the built-in provider
    needs no request or response code of its own — only a different URL.

    Runs on the shared single-thread executor because MLX is not thread-safe. A
    reply therefore cannot overlap a transcription, which push-to-talk never asks
    for anyway.
    """
    try:
        body = await request.json()
    except Exception:
        return JSONResponse(status_code=400, content={"error": {"message": "Invalid JSON body"}})

    messages = body.get("messages") or []
    if not messages:
        return JSONResponse(status_code=400, content={"error": {"message": "messages is required"}})

    repo = body.get("model") or vision_chat.DEFAULT_REPO
    max_tokens = int(body.get("max_tokens") or 512)

    try:
        loop = asyncio.get_event_loop()
        text = await loop.run_in_executor(
            _get_executor(), vision_chat.chat, messages, max_tokens, repo
        )
    except Exception as e:
        print(f"Vision chat failed: {e}")
        return JSONResponse(status_code=500, content={"error": {"message": str(e)}})

    return {
        "id": f"chatcmpl-{uuid.uuid4().hex[:12]}",
        "object": "chat.completion",
        "model": repo,
        "choices": [{
            "index": 0,
            "message": {"role": "assistant", "content": text},
            "finish_reason": "stop",
        }],
    }


@app.get("/v1/models")
def list_vision_models():
    """Model picker source for the built-in provider."""
    return {
        "object": "list",
        "data": [{"id": vision_chat.DEFAULT_REPO, "object": "model",
                  "loaded": vision_chat.is_loaded(vision_chat.DEFAULT_REPO)}],
    }


@app.get("/usage")
def usage_status():
    """Return current usage count and limits."""
    if not MONETIZATION_ENABLED:
        return {"count": 0, "limit": -1, "is_pro": True, "remaining": -1}
    count = _read_usage_count()
    is_pro = _read_is_pro()
    remaining = max(0, USAGE_DAILY_LIMIT - count) if not is_pro else -1
    return {"count": count, "limit": USAGE_DAILY_LIMIT, "is_pro": is_pro, "remaining": remaining}


@app.post("/usage/record")
def usage_record():
    """Increment usage count. Returns whether within limit."""
    if not MONETIZATION_ENABLED:
        return {"ok": True, "is_pro": True}
    is_pro = _read_is_pro()
    if is_pro:
        return {"ok": True, "is_pro": True}
    count = _increment_usage_count()
    return {"ok": count <= USAGE_DAILY_LIMIT, "count": count, "limit": USAGE_DAILY_LIMIT}


def _find_available_port(start_port: int = 17760, max_tries: int = 10) -> int:
    """Find an available port, starting from start_port.

    If start_port is occupied by a stale ZhiYin server, kill it and reuse.
    If occupied by another process, try the next port.
    """
    import socket
    import urllib.request

    for offset in range(max_tries):
        port = start_port + offset
        # Check if port is in use
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            sock.bind(("127.0.0.1", port))
            sock.close()
            return port  # Port is free
        except OSError:
            sock.close()

        # Port is occupied — check if it's our server
        try:
            resp = urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=2)
            data = json.loads(resp.read())
            if data.get("status") == "ok" and data.get("vad_loaded") is not None:
                # It's a stale ZhiYin server — kill it
                print(f"Port {port}: stale ZhiYin server detected, will reuse after shutdown")
                try:
                    # Find and kill the process on this port
                    import subprocess
                    result = subprocess.run(["lsof", "-ti", f":{port}"], capture_output=True, text=True)
                    for pid in result.stdout.strip().split("\n"):
                        if pid:
                            os.kill(int(pid), 9)
                    import time
                    time.sleep(1)
                    return port
                except Exception:
                    pass
        except Exception:
            pass

        print(f"Port {port}: occupied by another process, trying next...")

    print(f"ERROR: No available port found in range {start_port}-{start_port + max_tries - 1}")
    return start_port  # Fall back to default


PORT_FILE = os.path.expanduser("~/.zhiyin/server.port")


if __name__ == "__main__":
    port = _find_available_port()
    # Write port to file so Swift app can discover it
    os.makedirs(os.path.dirname(PORT_FILE), exist_ok=True)
    with open(PORT_FILE, "w") as f:
        f.write(str(port))
    warmup_models()
    print(f"Server starting on port {port}")
    uvicorn.run(app, host="127.0.0.1", port=port, log_level="info")

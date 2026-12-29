# ZhiYin 知音

> Lightning-fast voice input for macOS. Press, speak, press again — done.

<p align="center">
  <img src="assets/icon-1024.png" width="128" alt="ZhiYin">
</p>

<p align="center">
  <a href="README.zh-CN.md">中文</a> ·
  <a href="https://github.com/Jason-Kou/zhiyin/releases">Download</a> ·
  <a href="https://x.com/AgentLabX">@AgentLabX</a>
</p>

---

ZhiYin is a macOS menu-bar app for lightning-fast voice input. Supports **14 languages** with local MLX models on Apple Silicon — no cloud, no latency. Press a key, speak, press again — text appears at your cursor in any app.

## Features

- **Push-to-talk** — Hold `Left Control + Option`, speak, release to transcribe (rebindable in Settings)
- **Real-time preview** — Transcription appears live as you speak, finalized on release for best accuracy
- **14 languages** — Chinese, English, Japanese, Korean, Cantonese, and more
- **Auto language detection** — Let the model identify the language automatically
- **Speech engines** — FunASR (default), Whisper Q4, or Apple Dictation (macOS 26+)
- **Traditional Chinese output** — Optional Simplified ↔ Traditional conversion
- **Blazing fast** — ~0.5s transcription powered by MLX on Apple Silicon
- **100% offline** — All processing on your Mac, nothing leaves the device
- **System-wide** — Works in any app that accepts text input
- **Context aware** — Captures selected text and browser URL for smarter results
- **Personal dictionary** — Custom term corrections for your domain
- **AI Agent** *(new in 0.9)* — Hold a hotkey, speak your intent, release — an appropriate reply is drafted from what's on your screen. Email / Instant Message / Assistant agents auto-select based on the frontmost app (Mail, Outlook, Slack, Gmail, WhatsApp, etc.). Works with Ollama, OpenRouter, Google Gemini, or any OpenAI-compatible endpoint.
- **Quick recall** *(new in 0.9)* — `⇧⌘C` copies the last transcription; a menu action re-runs the STT on the saved audio if the first pass wasn't right.
- **Free and unlimited** — no daily cap, no account, no paid tier

## Install

### Download

Grab the latest `.dmg` from [Releases](https://github.com/Jason-Kou/zhiyin/releases).

### Build from source

```bash
git clone https://github.com/Jason-Kou/zhiyin.git
cd zhiyin
./scripts/install.sh    # sets up Python venv + dependencies
./scripts/run-dev.sh    # builds and launches
```

**Requirements**: macOS 14.0+, Apple Silicon (M1/M2/M3/M4/M5), Python 3.10+


## Switching speech engines

On macOS 26+, choose **Speech Engine** in the menu bar to switch between Apple Dictation and the last MLX model. Changes during a recording apply to the next one. In **Settings → General → Recognition**, select a specific Apple dictation language (default Mandarin, China mainland). Download missing languages there. The MLX language setting, including automatic detection, stays separate.

Retry Last Transcription and History use the selected engine and replace the saved text on success. Launching with Apple Dictation skips the Python service. Switching to MLX starts it and keeps it warm until quit. The separate `zhiyin-stt` CLI still requires this service. Building from source requires Xcode 26 or newer.

## Usage

1. Launch ZhiYin — it appears in your menu bar
2. Grant **Microphone** and **Accessibility** permissions when prompted
3. Wait for the status to show "Ready" (model loads in ~10-30s on first launch)
4. Hold **Left Control + Option** and speak
5. Release — transcribed text is pasted at the cursor

### Keyboard shortcuts

| Shortcut | Action |
|----------|--------|
| Left Control + Option (hold) | Start recording |
| Left Control + Option (release) | Stop and transcribe |
| Shift+Cmd+C | Copy last transcription |
| Cmd+, | Open settings |
| Cmd+Q | Quit |

The recording hotkey is configurable — Settings → General offers Right/Left Control,
Right/Left Option, Fn, and several two-key combos.

## Price

Free, with no usage limit and nothing to buy. ZhiYin used to cap the free tier at
50 transcriptions per day with a $12 Pro upgrade; that is switched off.

## Comparison

| | **ZhiYin** | **macOS Dictation** | **Superwhisper** | **VoiceInk** | **WeChat Voice Input** |
|---|---|---|---|---|---|
| Languages | 14 | Limited | 100+ (Whisper) | 100+ (Whisper) | Chinese + a few |
| Offline | Yes | Partial (on-device available) | Yes | Yes | No (requires internet) |
| Latency | ~0.5s | ~1-2s | ~1s | ~1s | Slow on long audio |
| Traditional Chinese output | Yes (toggle) | Separate language pack | No | No | Yes |
| Personal dictionary | Yes | No | No | No | No |
| System-wide | Yes | Yes | Yes | Yes | Yes |
| Price | Free | Free | $10/mo | $25 | Free |

## Tech stack

| Component | Technology |
|-----------|------------|
| STT engine | [FunASR MLX](https://github.com/FunAudioLLM/SenseVoice) (Alibaba DAMO, default) or [Whisper Large v3 Turbo](https://github.com/openai/whisper) (OpenAI, 99 languages) |
| Runtime | MLX on Apple Silicon (Neural Engine + GPU) |
| Frontend | Swift (SwiftUI + AppKit) |
| Backend | Python (FastAPI + uvicorn) |
| Audio | AUHAL (CoreAudio), 16kHz mono |

## Project structure

```
zhiyin/
├── ZhiYin/Sources/     # Swift app
│   ├── AI/             # Agent, providers, contextual reply
│   ├── App/            # Entry point, AppDelegate
│   ├── Audio/          # Recording
│   ├── Context/        # Selected text / browser URL capture
│   ├── Dictionary/     # Personal vocabulary
│   ├── Input/          # Hotkey, text injection
│   ├── License/        # Usage tracking, license
│   ├── Models/         # History store
│   ├── Mode/           # Per-app power modes
│   ├── STT/            # Speech-to-text client
│   └── UI/             # Settings, overlays, history
├── ZhiYin/CLI/         # zhiyin-stt command-line client
├── python/             # Python STT server
│   └── vendor/         # funasr module the mlx-audio wheel omits
├── scripts/            # Build, install, packaging
├── docs/               # Architecture notes
└── assets/             # App icon
```

See [docs/vad-streaming-architecture.md](docs/vad-streaming-architecture.md) for how
VAD-based streaming transcription works.

## Contributing

Issues and pull requests are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md) for
setup, the STT test harness, and the things worth knowing before changing them.
Release notes live in [CHANGELOG.md](CHANGELOG.md).

To report a security issue, see [SECURITY.md](SECURITY.md) — it also documents
exactly what each permission ZhiYin requests is used for.

## License

GPL-3.0 — see [LICENSE](LICENSE).

---

**ZhiYin** — *knows your voice*

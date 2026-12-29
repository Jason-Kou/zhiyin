# ZhiYin 知音

> macOS 上最快的中文语音输入工具。按住说话，松开输入。

<p align="center">
  <img src="assets/icon-1024.png" width="128" alt="知音">
</p>

<p align="center">
  <a href="README.md">English</a> ·
  <a href="https://github.com/Jason-Kou/zhiyin/releases">下载</a> ·
  <a href="https://x.com/AgentLabX">@AgentLabX</a>
</p>

---

知音是一款 macOS 菜单栏语音输入工具，专为**中文**和**中英混合**语音优化。按住快捷键说话，松开即可在任意应用中输入文字。所有处理完全在本地 Apple Silicon 上运行。

## 功能特点

- **按住说话** — 按住 `左 Control + Option`，说话，松开即转文字（可在设置中更改）
- **实时预览** — 边说话边显示文字，松开后整段重新转写保证最准确度
- **中文优先** — 基于 FunASR MLX，针对普通话优化
- **多语言** — 中文、英文、日语、韩语、粤语
- **极速** — Apple Silicon 上约 0.5 秒完成识别
- **完全离线** — 所有处理在本机完成，数据不外传
- **全局可用** — 在任何接受文字输入的应用中使用
- **智能替换** — 语音命令自动转换，如"换行"→ 换行符、"句号"→ 。
- **上下文感知** — 自动获取选中文字和浏览器 URL
- **个人词典** — 自定义专业术语纠正
- **Power Mode** — 按应用自动切换配置
- **AI 润色** — 通过本地 Ollama LLM 可选文本优化
- **AI Agent**（0.9 新增）— 按住快捷键说出意图，松开即根据屏幕内容生成回复。内置 Email / Instant Message / Assistant 三种角色，根据前台应用（Mail、Outlook、Slack、Gmail、微信等）自动选择。支持 Ollama、OpenRouter、Google Gemini 及任意 OpenAI 兼容接口。
- **快速回溯**（0.9 新增）— `⇧⌘C` 复制最近一次转写结果；菜单里可对保存的音频重跑一次 STT，第一次识别不准时用来"补一刀"。
- **完全免费** — 无每日次数限制，无需账号，没有付费版

## 安装

### 下载安装

从 [Releases](https://github.com/Jason-Kou/zhiyin/releases) 下载最新 `.dmg`。

### 从源码构建

```bash
git clone https://github.com/Jason-Kou/zhiyin.git
cd zhiyin
./scripts/install.sh    # 自动配置 Python 环境和依赖
./scripts/run-dev.sh    # 编译并启动
```

**系统要求**：macOS 14.0+、Apple Silicon (M1/M2/M3/M4)、Python 3.10+

## 切换识别引擎

macOS 26 及以上版本可在菜单栏的 **Speech Engine** 中切换 Apple Dictation 和上次使用的 MLX 模型（默认 FunASR）。录音中切换，下一段生效。在 **Settings → General → Recognition** 里可以选择苹果听写语言（默认中国大陆普通话），也可以下载缺少的语言包。苹果每次使用一种语言，原有的 MLX 自动检测设置单独保留。

历史记录和菜单中的重新识别都会使用当前引擎，成功后会替换原文。选苹果听写启动时不会加载 Python 服务，切回 MLX 后服务会保留至退出。独立命令行工具 zhiyin-stt 仍需要该服务。源码构建需要 Xcode 26 或更高版本。

## 使用方法

1. 启动知音 — 菜单栏出现麦克风图标
2. 授予**麦克风**和**辅助功能**权限
3. 等待状态显示 "Ready"（首次启动模型加载约 10-30 秒）
4. 按住 **左 Control + Option** 开始说话
5. 松开 — 识别文字自动粘贴到光标位置

### 快捷键

| 快捷键 | 功能 |
|--------|------|
| 左 Control + Option（按住） | 开始录音 |
| 左 Control + Option（松开） | 停止录音并识别 |
| Shift+Cmd+C | 复制上一条识别结果 |
| Cmd+, | 打开设置 |
| Cmd+Q | 退出 |

录音快捷键可自定义 —— 设置 → 通用 中提供左/右 Control、左/右 Option、Fn
以及多种双键组合。

## 价格

免费，无使用限制，也没有可购买的东西。知音此前限制免费版每天 50 次转写、
$12 买断解锁无限次，该机制已关闭。

## 对比

| | **知音** | **macOS 听写** | **Superwhisper** | **VoiceInk** | **微信语音输入** |
|---|---|---|---|---|---|
| 支持语言 | 14 种 | 有限 | 100+（Whisper） | 100+（Whisper） | 中文 + 少量 |
| 离线使用 | 是 | 部分（支持本地模型） | 是 | 是 | 否（需要联网） |
| 延迟 | ~0.5 秒 | ~1-2 秒 | ~1 秒 | ~1 秒 | 长语音容易卡顿 |
| 繁体中文输出 | 是（可切换） | 需单独语言包 | 否 | 否 | 是 |
| 个人词典 | 是 | 否 | 否 | 否 | 否 |
| 全局可用 | 是 | 是 | 是 | 是 | 是 |
| 价格 | 免费 | 免费 | $10/月 | $25 | 免费 |

## 技术架构

| 组件 | 技术 |
|------|------|
| 语音识别 | [FunASR MLX](https://github.com/FunAudioLLM/SenseVoice)（阿里达摩院，默认）或 [Whisper Large v3 Turbo](https://github.com/openai/whisper)（OpenAI，99 种语言） |
| 运行时 | MLX on Apple Silicon（Neural Engine + GPU） |
| 前端 | Swift（SwiftUI + AppKit） |
| 后端 | Python（FastAPI + uvicorn） |
| 音频 | AUHAL（CoreAudio），16kHz 单声道 |

## 项目结构

```
zhiyin/
├── ZhiYin/Sources/     # Swift 应用
│   ├── AI/             # Agent、模型供应商、上下文回复
│   ├── App/            # 入口、AppDelegate
│   ├── Audio/          # 录音模块
│   ├── Context/        # 选中文字 / 浏览器 URL 捕获
│   ├── Dictionary/     # 个人词库
│   ├── Input/          # 快捷键、文字注入
│   ├── License/        # 用量追踪、许可证
│   ├── Models/         # 历史记录存储
│   ├── Mode/           # 按应用区分的场景模式
│   ├── STT/            # 语音识别客户端
│   └── UI/             # 设置界面、浮窗、历史
├── ZhiYin/CLI/         # zhiyin-stt 命令行客户端
├── python/             # Python STT 服务器
│   └── vendor/         # mlx-audio wheel 缺失的 funasr 模块
├── scripts/            # 构建、安装、打包脚本
├── docs/               # 架构文档
└── assets/             # 应用图标
```

## 参与贡献

欢迎提 issue 和 PR —— 环境搭建、STT 测试脚本、以及动手前需要知道的坑都写在
[CONTRIBUTING.md](CONTRIBUTING.md)。版本更新记录见 [CHANGELOG.md](CHANGELOG.md)。

安全问题请走 [SECURITY.md](SECURITY.md)，那里也逐项说明了知音申请的每个系统权限
具体用在哪里。

## 许可证

GPL-3.0 — 详见 [LICENSE](LICENSE)。

---

**知音** — *知道你的声音*

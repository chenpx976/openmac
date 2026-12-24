![logo](./assets/AppIcon128.png)

# OpenMac Live

OpenMac Live 基于 [echosoar/openmac](https://github.com/echosoar/openmac) 独立维护，沿用 [MIT 许可](LICENSE)。这是一个 macOS 本地工具，提供音视频字幕、直播消息识别与转发，以及基于系统能力的 HTTP API。

- **本地字幕**：导入 MP3 / MP4，生成带时间戳的字幕，支持增量预览、历史记录、断点续跑和 TXT / SRT 导出。
- **消息接收与转发**：接收文字、图片和音频，完成中文 OCR、语音转写与 Markdown 导出，可选发送 Bark 通知。
- **本地 HTTP API**：提供 OCR、翻译、网页内容获取、网页搜索、人脸检测、二维码/条形码识别和文字转语音。

## 安装与启动

### 下载 Apple Silicon 版本

从 [GitHub Releases](https://github.com/chenpx976/openmac/releases/latest) 下载 DMG 或 ZIP，解压或打开磁盘映像后将 `OpenMac Live.app` 拖入应用程序目录。两种格式包含同一应用。可在下载目录运行 `shasum -a 256 OpenMac-Live-*.dmg` 或 `shasum -a 256 OpenMac-Live-*.zip`，与该版本的 `SHA256SUMS` 对照。

发布包使用临时签名（ad hoc），未经 Apple 公证，macOS 可能阻止直接打开。请核对来源和校验值，也可选择从源码构建。包内包含 Whisper 框架和 Qwen 辅助进程，模型权重需单独下载。使用字幕时请在对应版本的源码目录执行 `bash scripts/install-whisper-model.sh`。使用直播 Qwen 识别时执行 `bash scripts/install-qwen-model.sh`。已安装的模型可复用。

详见 [更新日志](CHANGELOG.md) 和 [构建与发布](DEVELOPMENT.md)。

### 从源码安装

主应用需要 **macOS 13.3+、Xcode 26+**。Qwen 识别引擎需要 Apple Silicon 和 macOS 14+；原生翻译 API 需要 macOS 15+。

在本仓库目录执行：

```bash
# 本地字幕必需：下载 Whisper Turbo 和 Silero VAD 模型
bash scripts/install-whisper-model.sh

# 构建、安装并启动应用
bash scripts/install-live.sh
```

安装位置为 `~/Applications/OpenMac Live.app`。安装脚本会退出并替换已运行的旧版应用，请先完成当前任务。

直播语音可选使用 Qwen3-ASR 1.7B 4bit；安装模型及 Metal 工具链后，再运行安装脚本打包辅助进程。当前源码的直播转写支持在 **消息转发** 页勾选 **优先使用 Magpie 听写** 并保存。启用后按 Magpie → 已安装的 Qwen → Apple 顺序尝试。Magpie 可能将音频交给 ChatGPT 云端处理，默认关闭。关闭时走 Qwen → Apple。此功能未包含在 v1.0.0 安装包中。**本地字幕始终使用 Whisper Turbo + Silero VAD**，需要安装对应模型。

模型配置、Qwen 安装和消息接入步骤见 [消息接收、转发与本地字幕指南](LIVE_MESSAGES.md)；开发环境说明见 [DEVELOPMENT.md](DEVELOPMENT.md)。

## 本地音视频字幕

1. 打开应用，切换到 **本地字幕**。
2. 点击 **选择 MP3 / MP4**，或将一个本地文件拖入页面。
3. 默认使用单路识别；开始前可选择双路，同时处理两个音频片段，但会增加内存和 GPU 占用。
4. 字幕随识别进度逐步显示，可选择、复制当前文字。关闭 **跟随输出** 后可向上阅读；临时字幕会在分段完成后校正。
5. 完成后点击 **导出 TXT** 或 **导出 SRT**，分别保存正文或带时间戳的字幕。

预览使用 macOS 原生文本视图，支持长字幕折行、滚动和文本选择。字幕从音轨识别生成；人名、数字和时间边界仍需人工核对。

### 历史记录与续跑

- 点击 **历史记录**，可打开已保存字幕，直接复制或导出，无需重新识别；点击 **刷新历史** 可重新读取缓存。
- 历史列表显示文件名、日期和完成段数。旧缓存没有文件名时显示“历史音视频 + 编号”；不同识别配置的结果分别保留。
- 取消、失败或重启后，已完成的片段仍保存在本机。重新选择同一文件可继续未完成片段；准备阶段中断则需重新准备音频。
- 未完成任务也可从历史记录打开已保存部分，导出文件使用 `.partial.txt` / `.partial.srt` 后缀。

本地字幕无需开启 HTTP 服务，也不发送 Bark 通知。长音频按停顿分段处理，缓存位于：

```text
~/Library/Application Support/OpenMacLive/local-subtitles/
```

缓存包含音频分段和字幕，当前不会自动清理；PCM 音频每小时约占 230 MB，首次准备时需额外临时空间。退出应用后可删除缓存释放空间，但对应历史记录与续跑能力也会一并移除；原始文件和已导出的字幕不受影响。

## 直播消息与 Bark 转发

在 **消息转发** 页面配置接收、识别与导出；需要推送时填写 Bark 地址。浏览器扩展将直播消息发送到本地服务，应用持久化后异步处理，识别完成与通知送达分别记录，失败可重试。

详细接入方式、模型选择、数据目录与验证命令见 [LIVE_MESSAGES.md](LIVE_MESSAGES.md)。

## 开发与验证

以下命令在本仓库目录运行：

```bash
# 仅构建，不替换已安装应用
xcodebuild -project openmac.xcodeproj -scheme openmac -configuration Debug CODE_SIGNING_ALLOWED=NO build

# 消息队列、字幕恢复、媒体处理、并发、长文本预览与历史记录检查
bash scripts/test-live.sh
```

## HTTP API Reference

开启本地服务后可调用以下 API。默认端口为 `8080`；配套浏览器扩展当前固定连接 `127.0.0.1:8080`，联用时请保留该端口。

By default OpenMac listens on `http://localhost:8080`. Every `/api/*` endpoint returns a uniform JSON envelope:

```json
{
  "success": true,
  "timeCost": 42,
  "data": { ... },
  "message": ""
}
```

On error `success` is `false`, `data` is `{}`, and `message` explains why. `timeCost` is the server processing time in milliseconds. Image-input endpoints (`/api/ocr`, `/api/face`, `/api/qrcode`) accept exactly one of `url`, `base64`, or `file`.

### Skill Documentation — `GET /SKILL.md`

```
http://localhost:8080/SKILL.md
```

### OCR / Text Recognition — `POST|GET /api/ocr`

Recognizes text in an image using the Vision framework.

**GET**

```
curl "http://localhost:8080/api/ocr?url=https://example.com/image.png"
```

| Parameter | Required | Description |
|---|---|---|
| `url` | yes | Publicly reachable image URL to analyze. |

**POST**

```bash
curl -X POST "http://localhost:8080/api/ocr" \
  -H "Content-Type: application/json" \
  -d '{"url":"https://example.com/image.png"}'
```

Body (exactly one of):

| Field | Type | Description |
|---|---|---|
| `url` | string | Image URL to download. |
| `base64` | string | Base64-encoded image data (`data:` URI prefix allowed). |
| `file` | string | Absolute path to a local image file. |

**Response**

```json
{
  "success": true,
  "timeCost": 42,
  "data": {
    "text": "line 1\nline 2",
    "lines": ["line 1", "line 2"]
  },
  "message": ""
}
```

`data.text` is all recognized text joined by newlines; `data.lines` is the per-line array.

### Translate — `POST|GET /api/translate`

Translates text using the native macOS Translation framework (requires macOS 15+). `from` is optional.

**GET**

```
curl "http://localhost:8080/api/translate?text=Hello,%20world&from=en&to=zh"
```

| Parameter | Required | Description |
|---|---|---|
| `text` | yes | Text to translate. |
| `to` | yes | Target language code (e.g. `zh`, `ja`, `fr`). |
| `from` | no | Source language code; auto-detected when omitted. |

**POST**

```bash
curl -X POST "http://localhost:8080/api/translate" \
  -H "Content-Type: application/json" \
  -d '{"text":"Hello, world","from":"en","to":"zh"}'
```

| Field | Type | Required | Description |
|---|---|---|---|
| `text` | string | yes | Text to translate. |
| `to` | string | yes | Target language code. |
| `from` | string | no | Source language code; auto-detected when omitted. |

**Response**

```json
{
  "success": true,
  "timeCost": 88,
  "data": { "text": "你好，世界" },
  "message": ""
}
```

`data.text` holds the translated text.

### Web Content — `POST|GET /api/web-content`

Loads a URL in a headless WebKit `WKWebView` and returns the rendered HTML.

**GET**

```
curl "http://localhost:8080/api/web-content?url=https://example.com&waitUntil=networkidle0&timeout=30000"
```

| Parameter | Required | Description |
|---|---|---|
| `url` | yes | Absolute URL to load. |
| `waitUntil` | no | One of `domcontentloaded` (default), `networkidle0`, `networkidle2`. |
| `timeout` | no | Non-negative milliseconds to wait. Default `30000`. |

**POST**

```bash
curl -X POST "http://localhost:8080/api/web-content" \
  -H "Content-Type: application/json" \
  -d '{"url":"https://example.com","gotoOptions":{"waitUntil":"networkidle0","timeout":30000}}'
```

| Field | Type | Required | Description |
|---|---|---|---|
| `url` | string | yes | Absolute URL to load. |
| `gotoOptions.waitUntil` | string | no | `domcontentloaded` / `networkidle0` / `networkidle2`. |
| `gotoOptions.timeout` | number | no | Non-negative milliseconds. Default `30000`. |

**Response**

```json
{
  "success": true,
  "timeCost": 1203,
  "data": { "html": "<!doctype html>..." },
  "message": ""
}
```

`data.html` contains the rendered outer HTML of the document.

### Web Search — `POST|GET /api/search`

Searches all engines enabled in **Config → Web Search Engines** and combines normalized results. Bing, Google, DuckDuckGo, and Brave are enabled by default; Wikipedia (Chinese site) and arXiv can be enabled from the same multi-select menu. OpenMac searches at most three engines at a time, waits up to 10 seconds per engine, and returns up to three results per successful engine. A failure from one engine does not discard results returned by another engine.

**GET**

```bash
curl "http://localhost:8080/api/search?s=Swift%20concurrency"
```

| Parameter | Required | Description |
|---|---|---|
| `s` | yes | Search query. |

**POST**

```bash
curl -X POST "http://localhost:8080/api/search" \
  -H "Content-Type: application/json" \
  -d '{"s":"Swift concurrency"}'
```

| Field | Type | Required | Description |
|---|---|---|---|
| `s` | string | yes | Search query. |

**Response**

```json
{
  "success": true,
  "timeCost": 1450,
  "data": {
    "list": [
      {
        "title": "The Swift Programming Language",
        "description": "Official Swift documentation.",
        "url": "https://www.swift.org/documentation/"
      }
    ]
  },
  "message": ""
}
```

`data.list` is a flattened list of the `{ title, description, url }` results returned by all successful, enabled search engines.

### Face Detection — `POST|GET /api/face`

Detects faces using Vision and returns bounding boxes, facial landmarks, and a feature vector per face. Set `draw=true` to also receive an annotated image.

**GET**

```
curl "http://localhost:8080/api/face?url=https://example.com/photo.jpg&draw=true"
```

| Parameter | Required | Description |
|---|---|---|
| `url` | yes | Publicly reachable image URL to analyze. |
| `draw` | no | `true` to return an annotated image. Default `false`. |

**POST**

```bash
curl -X POST "http://localhost:8080/api/face" \
  -H "Content-Type: application/json" \
  -d '{"url":"https://example.com/photo.jpg","draw":true}'
```

Body with exactly one of `url` / `base64` / `file` (same as OCR), plus:

| Field | Type | Required | Description |
|---|---|---|---|
| `draw` | boolean | no | `true` to return an annotated image with bounding boxes (red) and landmarks (blue) drawn on the source image. Default `false`. |

**Response**

```json
{
  "success": true,
  "timeCost": 130,
  "data": {
    "faces": [
      {
        "boundingBox": { "x": 0.31, "y": 0.42, "width": 0.2, "height": 0.27 },
        "roll": 0.05,
        "yaw": -0.12,
        "pitch": 0.0,
        "landmarks": {
          "leftEye": [ { "x": 0.4, "y": 0.6 } ],
          "nose": [ { "x": 0.5, "y": 0.5 } ]
        },
        "featureVector": [0.12, 0.98]
      }
    ],
    "image": "iVBORw0KGgo..."
  },
  "message": ""
}
```

`data.faces` is an array. Coordinates are normalized to `0...1` with the origin at the bottom-left, matching Vision. `featureVector` may be `null` if the feature print could not be generated. When `draw` is `true`, `data.image` is a base64-encoded PNG of the source image with annotations overlaid.

### QR / Barcode — `POST|GET /api/qrcode`

Detects QR codes and barcodes using Vision and returns their decoded payloads and symbologies.

**GET**

```
curl "http://localhost:8080/api/qrcode?url=https://example.com/qr.png"
```

| Parameter | Required | Description |
|---|---|---|
| `url` | yes | Publicly reachable image URL to analyze. |

**POST**

```bash
curl -X POST "http://localhost:8080/api/qrcode" \
  -H "Content-Type: application/json" \
  -d '{"url":"https://example.com/qr.png"}'
```

Body with exactly one of `url` / `base64` / `file` (same as OCR).

**Response**

```json
{
  "success": true,
  "timeCost": 35,
  "data": {
    "barcodes": [
      {
        "payload": "https://example.com",
        "symbology": "VNBarcodeSymbologyQR",
        "boundingBox": { "x": 0.1, "y": 0.1, "width": 0.4, "height": 0.4 }
      }
    ]
  },
  "message": ""
}
```

`data.barcodes` is an array. `payload` is the decoded string (may be `null` if undecodable); `symbology` identifies the code type (e.g. `VNBarcodeSymbologyQR`, `VNBarcodeSymbologyEAN13`).

### Text to Speech — `POST|GET /api/tts`

Synthesizes speech from text using `AVSpeechSynthesizer` and returns base64-encoded WAV audio.

**GET**

```
curl "http://localhost:8080/api/tts?text=Hello,%20world&language=en-US"
```

| Parameter | Required | Description |
|---|---|---|
| `text` | yes | Text to speak. |
| `language` | no | BCP-47 language code (e.g. `en-US`, `zh-CN`). |
| `voice` | no | Specific `AVSpeechSynthesisVoice` identifier. |
| `rate` | no | Speech rate (`0.0`–`1.0`). |
| `pitch` | no | Pitch multiplier (`0.5`–`2.0`). |
| `volume` | no | Volume (`0.0`–`1.0`). |

**POST**

```bash
curl -X POST "http://localhost:8080/api/tts" \
  -H "Content-Type: application/json" \
  -d '{"text":"Hello, world","language":"en-US"}'
```

| Field | Type | Required | Description |
|---|---|---|---|
| `text` | string | yes | Text to speak. |
| `language` | string | no | BCP-47 language code. |
| `voice` | string | no | `AVSpeechSynthesisVoice` identifier. |
| `rate` | number | no | Speech rate (`0.0`–`1.0`). |
| `pitch` | number | no | Pitch multiplier (`0.5`–`2.0`). |
| `volume` | number | no | Volume (`0.0`–`1.0`). |

**Response**

```json
{
  "success": true,
  "timeCost": 210,
  "data": { "audio": "UklGRi...=" },
  "message": ""
}
```

`data.audio` is a base64-encoded WAV file.

---
by codersoar
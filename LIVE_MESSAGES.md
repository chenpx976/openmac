# OpenMac：消息接收与转发

将文字、图片和音频消息发送到 OpenMac，由本机完成语音转写、图片 OCR 和消息整理，并可将结果转发到 Bark。应用支持后台运行和登录后自动启动。

## 安装与使用

主应用需要 macOS 13.3+ 和 Xcode 26+。Apple Silicon、macOS 14+ 可使用 Qwen3-ASR 1.7B 4bit，通过独立原生 Swift／MLX 进程识别中文及中英混合语音；模型常驻，本机运行，不依赖 Python 或聊天接口。未安装 Qwen 模型或辅助进程时，使用已有的 Whisper Turbo Q5_0；都未安装时使用系统识别。

```sh
# Apple Silicon 推荐方案；Metal 组件只需首次安装
xcodebuild -downloadComponent MetalToolchain
bash scripts/install-qwen-model.sh    # 固定模型版本并校验 SHA-256，约 1.6GB
# 可选备用引擎
bash scripts/install-whisper-model.sh # Turbo Q5_0 约 574MB + Silero 约 885KB
bash scripts/install-live.sh
```

应用安装到 `~/Applications/OpenMac Live.app`。已有模型通过校验后直接复用。存在 Qwen 模型时，安装脚本通过 Xcode 构建 `Packages/QwenRuntime`，并将原生辅助进程和 Metal 资源打包进应用；SwiftPM 命令行无法生成这些 Metal 资源。辅助进程使用固定的 Swift 6.2 兼容依赖及 `Package.resolved`，不需要升级本机工具链。

1. 启动 OpenMac，设置 HTTP 端口（默认 **8080**），打开服务开关。
2. 在“消息转发”页填写 Bark 完整地址，例如 `https://api.day.app/设备Key/`，点击“保存设置”。
3. 查看状态中的语音引擎：完整安装后显示“Qwen3-ASR 1.7B · MLX”，备用为“Whisper Turbo Q5_0 · Metal”。可填写少量识别术语，引导专有名称识别；修改后再次导出会重新识别相关语音。使用旧版系统识别时需授权语音识别并开启听写。
4. 让发送端把消息和附件发送到本机服务，无需令牌。
5. 在 Config 中开启 **Launch at Login**，即可登录后自动启动。应用会保存服务开关和端口。

关闭窗口后服务继续运行，可以通过菜单栏打开设置或退出应用。登录自动启动可能需要在系统登录项设置中确认；它在用户登录后生效。

配置和消息保存在 `~/Library/Application Support/OpenMacLive/`：

- `config.json`：Bark 地址和可选识别术语。
- `models/`：本地语音模型。
- `queue.json`：收到的消息、识别结果和转发队列。
- `media/`：发送端上传的原始媒体文件。
- `speech-chunks/`：按音频内容寻址的分段计划、无损 PCM 分段和逐段转写缓存；重试和重启可复用。

## 消息处理

- **文字**：保留内容并整理发送者、时间等信息。
- **图片**：使用 Vision 识别简体中文、繁体中文和英文。
- **音频**：优先使用已安装的 Qwen3-ASR 1.7B 4bit；通过原生 MLX 辅助进程复用模型，识别完整音频，不用文字模型润色结果，仅统一繁简字形。辅助进程受既有硬超时监督，父进程退出后自行终止；空采样、空结果或达到生成上限会报错，不把可能不完整的结果当作成功。Whisper 备用路径使用官方 whisper.cpp、Metal、Flash Attention 和 Silero VAD。手工术语和同房间原始文字中的名词／短名称仅作为提示，不做强制替换，不从 OCR 或旧转写反推名称；过滤“修正一下”等普通口语短句。Whisper 提示可用预算为 223 token（另留一个上下文标记）：优先保留手工术语、缩减自动提词，手工提示本身超限会明确报错。术语只初始化 Whisper 上下文，后续识别窗口优先滚动保留实际讲话内容，避免整份词表反复占满窗口。未安装本地模型时，macOS 26 使用 SpeechAnalyzer；旧系统使用分段 Speech。
- **关联图片**：音频所附图片也可识别，与转写结果一起整理。
- **Bark 转发**：实时消息和 Markdown 导出共用 `makeNotifications`，统一生成日期时间标题、正文分段和追踪信息，再交由同一个发送队列处理；标题不显示直播间名称、类型或分段编号。实时标题采用原消息时间，导出标题采用导出时间。实时正文不重复发送者姓名和识别类型标签，合并多条消息时保留各自时间。语音正文按句子和短段落排版，段落之间留空行。每条正文约 1000 UTF-8 字节，优先在段落或句末分条，使用“OpenMac 消息”分组。Markdown 导出同时提供 Bark 的 `markdown` 字段和兼容旧版的 `body` 字段，两个字段正文完全一致。

没有填写 Bark 地址时，消息仍会保存和处理，通知留在本地等待。识别结果按文件内容、引擎、手工术语和房间词语提示缓存，重复附件无需再次识别。有积压任务时连续处理，不在每条之后固定等待两秒。

语音最长支持 30 分钟。5 分钟以内保持整段识别；超过 5 分钟时，先在工作进程内规划约 3～5 分钟的分段（末段可以更短），优先选择至少 0.4 秒的低能量停顿。找不到停顿时在目标附近最低能量处切开，所有 PCM 帧连续保留，不做音频重叠或文字去重；没有停顿的边界仍可能影响个别词的识别。全零静音段可跳过，轻声或其他非零音频不会直接丢弃。

规划、解码分段以及每个分段的识别请求分别设有 600 秒硬期限，长音频累计处理超过 600 秒不会被误判为单段超时。超过期限或关闭服务时，主进程终止并回收工作进程；进程异常退出也作为识别失败处理，下次重试启动新进程。正常情况下工作进程常驻、模型只加载一次，所有分段和后续语音复用同一模型；普通识别错误不重启健康进程。主进程退出后工作进程会自行退出。这个硬期限仅覆盖语音工作进程，图片 OCR 尚未隔离。

分段结果成功后立即落盘；重试时复用成功段，只重新识别失败或未完成段。缓存键包含音频内容、分段版本、识别版本、引擎和实际术语提示，提示变化不会误用旧结果。每个失败段独立累计三次机会，前两次失败分别等待 30 秒、60 秒，关闭或重启应用不会重置失败次数。所有分段完成后才按顺序合并为原消息的一份正文并进入原通知流程；不会按分段分别发送通知。低置信提示保持原音频时间偏移。状态接口及日志显示当前分段、音频范围、缓存复用和任务耗时。

分段缓存会额外占用磁盘，目前不自动清理；停用服务后可删除 `speech-chunks/` 以释放空间，下次需要时重新生成，不影响 `media/` 原始媒体。

Bark 使用独立处理循环，语音识别等待期间仍可发送已准备好的通知；请求失败后每 30 秒重试，成功后清除旧推送错误提示。

识别失败累计三次后保留原始消息并发送错误说明，前两次失败分别等待 30 秒、60 秒再试。修复权限或其他问题后，可点击“重新识别失败消息”。语音按识别时间边界、停顿和标点分段，无标点长段落也有长度兜底，并保留重复口语及数字。Whisper 的低置信片段显示“识别存疑”及原音频时间范围，正文仍保留；Qwen 当前不提供等价的逐词置信标记。无论哪个引擎，未标记都不代表文字已人工核实，英文人名、数字和含糊句尾仍可能出错，不会自动改写原意。

实时 Bark 按房间和上传图片的内容哈希去重：同图首次入队保留完整 OCR，之后的语音只发语音正文，重复的独立图片不再另发通知。不同房间、新图片分别处理。去重标记与通知原子落盘，重启后保留；升级时会从旧版已入队消息迁移。静默历史处理不会占用首次推送机会。完整识别结果仍在本地保留。Markdown 每条只保留时间标题和正文，同日省略日期，跨日保留日期；不附加文档标题、消息统计、发送者姓名或识别类型标签。语音消息仅展示转写正文，移除关联课件 OCR，独立图片消息的 OCR 仍保留；已有识别结果同样适用。扩展默认仅下载文档，勾选“导出后发送到 Bark”时才推送整份文档。

消息唯一键由应用、直播、房间和 `comment_id` 组成。新通知在 `queue.json` 中记录来源 `messageKeys`、`batchId`、分段序号、创建时间、发送次数、最后尝试及成功确认时间；可区分重复入队、正常分段和传输重试。旧通知没有这些追踪字段，不能据此还原完整发送次数。

Bark 转发失败每 30 秒重试。成功回执表示 Bark 服务接受，不能证明手机已经展示通知。如果服务接受后、写入本机确认前应用退出，重试可能重复通知。

## 导出 Markdown

发送端可将消息批次的 `notify` 设为 `false`，只进行识别和整理，不创建 Bark 通知。已有消息直接复用结果；同一消息之后用于正常转发时，仍可发送一次。

通过 `POST /api/live/export` 查询导出进度：

```json
{"appId":"app_example","aliveId":"source_example","roomId":"room_example","title":"消息记录","commentIds":["message_1","message_2"]}
```

响应的 `data.document` 包含：

- `total`：去重后的消息总数。
- `completed`：已完成处理的条数（包含最终失败）。
- `failed`：最终识别失败的条数。
- `missing`：尚未接收的消息 ID，可只上传这些消息及其附件。
- `markdown`：全部处理完成时提供，内容按时间排列，标明识别失败，不附带音频文件。

实时转发任务优先于批量导出处理；已有识别结果和附件缓存共用。导出复用已完成结果；旧版中文 OCR 和只保留最后一句的语音缓存会先重新处理再输出。语音按音频时间合并分句结果，空的最终回调不覆盖前文；真正的空转写进入失败重试，不作为成功缓存。缓存升级保留已有推送标记，不重复发送通知。

发送端下载 Markdown 后，可调用 `POST /api/live/export/notify`，提交 `{ "id": "导出操作的 UUID", "title": "消息记录", "markdown": "完整正文" }`。通知标题只显示本次导出的本地日期时间（`yyyy-MM-dd HH:mm:ss`），各分段标题一致，不显示直播间名称、Markdown 标签或分段编号；分段信息仍保存在内部记录中。服务按 UTF-8 字节数拆分正文并持久入队，返回 `data.accepted` 分段数；需已配置 Bark，正文最大 10MB。同一次导出重试沿用 UUID，不重复入队；再次主动导出使用新的 UUID。推送失败会自动重试，成功入队不等于手机已展示。

## 本机 HTTP 接口

服务只监听 `127.0.0.1`，无需 Authorization 请求头。

| 接口 | 用途 |
|---|---|
| `POST /api/live/messages` | 接收消息和附件，持久化成功后返回确认 |
| `GET /api/live/status` | 查看消息处理与转发状态 |
| `POST /api/live/transcripts` | 按消息 ID 只读查询语音正文和状态，供页面回显 |
| `POST /api/live/export` | 查询指定消息的处理进度，完成后返回 Markdown |
| `POST /api/live/export/notify` | 将完整 Markdown 正文加入 Bark 推送队列 |
| `POST /api/live/retry` | 将识别失败的消息重新入队 |

`POST /api/live/transcripts` 接收 `{ "appId": "…", "aliveId": "…", "roomId": "…", "commentIds": ["…"] }`，每次最多 100 个 ID。返回 `data.transcripts`，每项包含 `commentId`、`status`（`missing` / `pending` / `completed` / `failed`），完成时提供 `text`，失败时提供 `error`。结果仅包含语音正文，不包括发送者标题或课件 OCR；查询不迁移缓存、不创建识别任务、不改变推送状态。

消息接口使用 `multipart/form-data`：

- `metadata` 字段存放 UTF-8 JSON，包含批次信息、消息数组及附件对应关系。
- `media0`、`media1` 等字段存放原始图片或音频二进制。
- `metadata.media` 用 `{ "url": "原始资源地址", "field": "media0" }` 将消息中的资源地址与上传文件对应。

发送端应直接上传 PNG/JPG/MP3，不需要 Base64，也不需要提前转换 WAV。OpenMac 优先处理已上传的本地文件，无需重新访问受登录保护的资源。单次附件总大小最多 30MB，HTTP 请求上限 32MB。

`metadata` 中的 `appId`、`aliveId`、`roomId` 及 `comment_id` 沿用现有发送端的数据格式，用于确定消息来源和去重。当前解码器兼容既有消息格式；其他发送端需按该格式适配，并非任意 JSON 都可直接接入。

接口也接受用于调试的 JSON 请求。未上传媒体时会尝试下载原地址，此兼容路径仅支持现有资源域名，不保证能够获取受登录保护的文件。

成功响应示例：

```json
{"success":true,"timeCost":2,"data":{"accepted":1},"message":""}
```

`accepted` 表示新增消息数量；重复提交返回 `0`，不会再次入队。状态接口通过 `data.text` 返回队列状态。

## 开发与验证

```sh
bash scripts/test-live.sh
swift test --package-path Packages/WhisperRuntime
# 可选：使用已安装模型验证纯静音不会生成文字
WHISPER_TEST_MODEL="$HOME/Library/Application Support/OpenMacLive/models/ggml-large-v3-turbo-q5_0.bin" swift test --package-path Packages/WhisperRuntime
xcodebuild -project openmac.xcodeproj -scheme openmac -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

测试覆盖持久化恢复、去重、转发确认与失败重试、通知分段、图片去重、HTTP 校验、multipart 二进制保真、上传落盘、中文 OCR、Markdown 导出与推送隔离，以及长音频停顿切分的逐采样完整性、每段独立超时、进程恢复、分段缓存断点续识别、提示变化失效和独立失败计数。测试使用模拟通知传输，不访问真实 Bark。

Qwen 原生集成检查使用本地真实录音，可传入多条并按顺序拼接；需要已安装 Qwen 的应用，以及 Python 3 和 ffmpeg（仅用于开发检查，生产识别不依赖它们）：

```sh
python3 scripts/test-qwen-worker.py /path/to/audio-1.mp3 /path/to/audio-2.mp3
```

总时长超过 5 分钟时验证实际分段，最长 30 分钟。检查逐采样完整性、分段计划复用、真实识别结果非空以及同一 Qwen 辅助进程复用；转写与耗时保存在输出的私有临时目录。检查不向消息队列写入记录、不发送通知，也不代表文字经过人工校对。

`Packages/WhisperRuntime` 是本地薄封装，按上游 SPM 示例引用官方 v1.9.2 XCFramework，并固定 SHA-256。运行时不依赖 Python 或 Homebrew 命令行程序。包内的 MP3 测试素材是 440Hz 合成音，不含用户音频。可用 `swift run --package-path Packages/WhisperRuntime whisper-benchmark MODEL PROMPT AUDIO [AUDIO...]` 测量单条识别时间，首次调用包含模型及 GPU 初始化。

安装脚本为本机开发版本固定签名要求，避免重编译导致隐私授权丢失。对外发布应使用自己的 Developer ID 签名并公证。

消息及附件目前不会自动清理，长期使用可以退出应用后备份、整理数据目录。

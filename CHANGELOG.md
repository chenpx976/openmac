# OpenMac Live 更新日志

## 1.0.0

这是基于 [OpenMac](https://github.com/echosoar/openmac) 独立维护后的首个发行版。

- 本地 MP3 / MP4 支持批量排队、单路或双路识别、进度估算、长文本增量预览和 TXT / SRT 导出。
- 历史窗口支持搜索、重命名、按配置删除和清理音频缓存。保留的字幕可重新打开，部分结果支持导出与续跑。
- 直播消息支持持久队列、Qwen 或 Whisper 转写、图片 OCR、Markdown 导出、只读查询及可选 Bark 通知。
- 识别进程独立计时，空闲 60 秒后释放。收到内存压力信号时优先回收空闲进程。
- 更新检查改为本仓库的 GitHub Releases。原项目的 OCR、翻译、搜索等本机 API 继续可用。

### 安装说明

Apple Silicon，主应用需要 macOS 13.3 或更新版本。Qwen 需要 macOS 14 或更新版本。ZIP 和 DMG 使用临时签名，未经 Apple 公证。模型权重需另行安装，详见 [安装与配置](README.md)。

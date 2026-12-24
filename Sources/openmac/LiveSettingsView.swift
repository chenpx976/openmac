#if os(macOS)
import SwiftUI
import AppKit

struct LiveSettingsView: View {
    @State private var config = LiveConfiguration()
    @State private var status = "正在读取配置…"
    @State private var notice = ""
    @State private var loaded = false
    @State private var checkingMagpie = false
    @State private var speechPrompt = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("接收消息 → 语音转写 / 图片 OCR → 转发 Bark")
                .font(.subheadline.weight(.semibold))
            Text("将文字、图片和音频发送到 OpenMac，处理后的消息可转发到 Bark。关闭窗口后服务继续运行。")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text("Bark 推送地址")
                    .font(.subheadline.weight(.medium))
                TextField("https://api.day.app/你的设备Key", text: $config.barkURL)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Bark 推送地址")
                Text("填写 Bark App 中的完整推送地址，用于将消息发送到你的手机。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Toggle("优先使用 Magpie 听写", isOn: Binding(
                        get: { config.magpieEnabled == true }, set: { config.magpieEnabled = $0 }
                    )).disabled(!loaded)
                    Button(checkingMagpie ? "检测中…" : "检测 Magpie") {
                        checkingMagpie = true
                        Task {
                            defer { checkingMagpie = false }
                            do {
                                notice = try await MagpieSpeech.available()
                                    ? "已发现 Magpie 听写模型，实际转写失败时会自动回退。"
                                    : "Magpie 未提供 codex/codex-transcribe，将使用本机识别。"
                            } catch {
                                notice = "无法查询 Magpie 听写模型，请检查本机 3425 端口。"
                            }
                        }
                    }.disabled(checkingMagpie)
                }
                Text("保存后，直播语音（含历史补采）会交给本机 Magpie，可能由 ChatGPT 云端处理。失败时依次尝试已安装的 Qwen 和 Apple。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("语音识别术语（可选）")
                    .font(.subheadline.weight(.medium))
                TextField("用顿号分隔名称和专业词，例如：光模块、存储、算力", text: $speechPrompt, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...4)
                    .accessibilityLabel("语音识别术语")
                Text("Qwen 会参考术语和房间原文。Magpie 只接收音频，不发送术语或房间文字。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("保存设置") {
                    Task {
                        do {
                            config.barkURL = config.barkURL.trimmingCharacters(in: .whitespacesAndNewlines)
                            config.speechPrompt = speechPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                            try await LivePipeline.shared.saveConfiguration(config)
                            status = await LivePipeline.shared.statusText()
                            notice = "设置已保存"
                        } catch { notice = error.localizedDescription }
                    }
                }.disabled(!loaded)
                Button("授权语音识别") {
                    Task {
                        notice = await SpeechTranscriber.authorize()
                            ? "已授权 Apple 系统语音识别" : "未授权，请检查系统设置 → 隐私与安全性 → 语音识别"
                    }
                }
                Button("刷新状态") { Task { status = await LivePipeline.shared.statusText() } }
            }
            Button("重新识别失败消息") {
                Task {
                    do { try await LivePipeline.shared.retryFailures(); notice = "失败消息已重新入队" }
                    catch { notice = error.localizedDescription }
                }
            }
            Text(status).font(.caption).textSelection(.enabled)
            if !notice.isEmpty { Text(notice).font(.caption).foregroundStyle(.secondary) }
            Text("识别失败自动重试三次，之后推送原始消息和失败说明。Bark 未送达会持续重试。")
                .font(.caption).foregroundStyle(.secondary)
            Button("打开本地消息目录") { NSWorkspace.shared.open(LiveConfiguration.directory) }
            Spacer()
        }
        .task {
            do {
                config = try LiveConfiguration.load()
                speechPrompt = config.speechPrompt ?? ""
                loaded = true
            }
            catch { notice = error.localizedDescription }
            status = await LivePipeline.shared.statusText()
        }
    }
}
#endif

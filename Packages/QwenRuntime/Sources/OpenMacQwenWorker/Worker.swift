import Darwin
import Foundation
import MLXAudioCore
import MLXAudioSTT

/// 与 OpenMac 的文件请求协议保持兼容；模型在进程内常驻，外层服务负责硬超时与恢复。
@main
struct OpenMacQwenWorker {
    struct Input: Decodable {
        let file: URL
        let prompt: String
    }
    struct Output: Encodable {
        let text: String?
        let error: String?
    }

    /// Qwen 的 context 是术语列表；去掉 Whisper 风格说明，只保留原有词汇。
    static func vocabularyContext(_ prompt: String) -> String {
        let cleaned = prompt
            .replacingOccurrences(of: "以下是简体中文的盘中交流。", with: "")
            .replacingOccurrences(of: "简体中文，带标点的语音记录。", with: "")
            .replacingOccurrences(of: "补充术语：", with: "")
            .replacingOccurrences(of: "原始文字中的词语：", with: "")
        var seen = Set<String>()
        let terms = cleaned.components(separatedBy: CharacterSet(charactersIn: "、，,。；;\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return terms.isEmpty ? "" : terms.joined(separator: ", ") + "\n"
    }

    @MainActor
    static func main() async {
        guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--speech-worker" else { return }
        umask(0o077)
        let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let input = directory.appendingPathComponent("input.json")
        let output = directory.appendingPathComponent("output.json")
        let modelDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OpenMacLive/models/Qwen3-ASR-1.7B-4bit", isDirectory: true)
        let parent = getppid()
        let watchdog = DispatchSource.makeTimerSource(queue: .global())
        watchdog.schedule(deadline: .now() + 1, repeating: 1)
        watchdog.setEventHandler { @Sendable in
            if getppid() != parent || parent == 1 { _exit(1) }
        }
        watchdog.resume()
        defer { watchdog.cancel() }
        var model: Qwen3ASRModel?
        while FileManager.default.fileExists(atPath: directory.path) {
            guard FileManager.default.fileExists(atPath: input.path) else {
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { break }
                continue
            }
            let response: Output
            do {
                let request = try JSONDecoder().decode(Input.self, from: Data(contentsOf: input))
                let (_, audio) = try loadAudioArray(from: request.file, sampleRate: 16000)
                let samples = audio.asArray(Float.self)
                guard samples.allSatisfy(\.isFinite), samples.contains(where: { $0 != 0 }) else {
                    throw NSError(domain: "OpenMac.Qwen", code: 4,
                                  userInfo: [NSLocalizedDescriptionKey: "音频没有有效语音采样"])
                }
                let duration = Double(audio.size) / 16000
                guard duration > 0, duration <= 301 else {
                    throw NSError(domain: "OpenMac.Qwen", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "识别分段时长必须在 0 至 301 秒之间"])
                }
                if model == nil {
                    model = try await Qwen3ASRModel.fromModelDirectory(modelDirectory)
                    NSLog("[OpenMac.Qwen] 本地模型已加载")
                }
                let maxTokens = min(8192, max(512, Int(duration * 24)))
                let result = model!.generate(audio: audio, maxTokens: maxTokens, context: vocabularyContext(request.prompt), language: "Chinese")
                guard result.generationTokens < maxTokens else {
                    throw NSError(domain: "OpenMac.Qwen", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "语音识别达到输出上限，拒绝保存可能不完整的结果"])
                }
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    throw NSError(domain: "OpenMac.Qwen", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "语音识别返回空文本"])
                }
                // 仅统一繁简字形，不润色、补写或替换名称与数字。
                response = Output(text: text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text, error: nil)
            } catch {
                response = Output(text: nil, error: error.localizedDescription)
            }
            do {
                try FileManager.default.removeItem(at: input)
                try JSONEncoder().encode(response).write(to: output, options: .atomic)
            } catch { _exit(1) }
        }
    }
}

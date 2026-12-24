#if os(macOS)
import AVFoundation
import CryptoKit
import Foundation

/// 分段边界以原始 PCM 帧为准；连续覆盖整段音频，不丢帧、不重叠，也不按文字去重。
enum SpeechChunks {
    static let version = "chunks-v1"
    static let windowSeconds = 0.1

    struct Part: Codable {
        let index: Int
        let file: URL
        let start: Double
        let duration: Double
        let silent: Bool
    }

    struct Plan: Codable {
        let key: String
        let directory: URL
        let parts: [Part]
    }

    struct Failure: LocalizedError {
        let unit: String
        let detail: String
        var errorDescription: String? { detail }
    }

    /// 3～5 分钟内优先选距 4 分钟最近、至少持续 0.4 秒的低能量停顿。
    /// 无停顿时在目标附近最低能量处切开，保留切点两侧所有音频。
    static func boundaries(energy: [Double], duration: Double) -> [Double] {
        guard duration > 300 else { return [0, duration] }
        var cuts = [0.0]
        while duration - cuts.last! > 300 {
            let start = cuts.last!
            let low = Int((start + 180) / windowSeconds)
            let high = min(energy.count - 1, Int((start + min(300, duration - start - 60)) / windowSeconds))
            let target = start + 240
            // 同时使用绝对阈值与局部相对阈值，避免把整段轻声讲话当成静音。
            let quietThreshold = min(0.003, (energy[low...high].max() ?? 0) * 0.1)
            var pauses = [Double]()
            var quietStart: Int?
            for index in low...high {
                if energy[index] <= quietThreshold {
                    if quietStart == nil { quietStart = index }
                } else if let first = quietStart {
                    if index - first >= 4 { pauses.append(Double(first + index) * windowSeconds / 2) }
                    quietStart = nil
                }
            }
            if let first = quietStart, high + 1 - first >= 4 {
                pauses.append(Double(first + high + 1) * windowSeconds / 2)
            }
            let cut: Double
            if let pause = pauses.min(by: { abs($0 - target) < abs($1 - target) }) {
                cut = pause
            } else {
                let a = max(low, Int((target - 15) / windowSeconds))
                let b = min(high, Int((target + 15) / windowSeconds))
                let index = (a...b).min {
                    if energy[$0] != energy[$1] { return energy[$0] < energy[$1] }
                    return abs(Double($0) * windowSeconds - target) < abs(Double($1) * windowSeconds - target)
                }!
                cut = Double(index) * windowSeconds
            }
            cuts.append(cut)
        }
        cuts.append(duration)
        return cuts
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func fileDigest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 在受监督的工作进程中解码、规划和写出分段。只有完整写出后才发布 plan.json。
    static func prepare(file: URL, root: URL = LiveConfiguration.directory.appendingPathComponent("speech-chunks")) throws -> Plan {
        let source = try AVAudioFile(forReading: file, commonFormat: .pcmFormatFloat32, interleaved: false)
        let rate = source.processingFormat.sampleRate
        let duration = Double(source.length) / rate
        guard duration.isFinite, duration > 0, duration <= 1800 else {
            throw APIRequestError.badRequest("语音时长必须在 0 至 1800 秒之间")
        }
        let key = version + "-" + (try fileDigest(file))
        let directory = root.appendingPathComponent(key)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        if duration <= 300 {
            return Plan(key: key, directory: directory,
                        parts: [Part(index: 0, file: file, start: 0, duration: duration, silent: false)])
        }
        let manifest = directory.appendingPathComponent("plan.json")
        if let data = try? Data(contentsOf: manifest), let saved = try? JSONDecoder().decode(Plan.self, from: data),
           saved.key == key, !saved.parts.isEmpty,
           saved.parts.allSatisfy({ FileManager.default.fileExists(atPath: $0.file.path) }) { return saved }

        let capacity = AVAudioFrameCount(max(1, (rate * windowSeconds).rounded()))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: capacity) else {
            throw APIRequestError.internalError("无法创建音频分段缓冲区")
        }
        var energy = [Double]()
        while source.framePosition < source.length {
            try Task.checkCancellation()
            try source.read(into: buffer, frameCount: capacity)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else {
                throw APIRequestError.internalError("音频分段读取提前结束")
            }
            var sum = 0.0
            for channel in 0..<Int(buffer.format.channelCount) {
                for frame in 0..<Int(buffer.frameLength) {
                    let value = Double(channels[channel][frame])
                    guard value.isFinite else { throw APIRequestError.internalError("音频包含无效采样") }
                    sum += value * value
                }
            }
            energy.append(sqrt(sum / Double(buffer.frameLength) / Double(buffer.format.channelCount)))
        }
        let cuts = boundaries(energy: energy, duration: duration)
        var parts = [Part]()
        for index in 0..<(cuts.count - 1) {
            let first = AVAudioFramePosition((cuts[index] * rate).rounded())
            let last = index == cuts.count - 2 ? source.length : AVAudioFramePosition((cuts[index + 1] * rate).rounded())
            let destination = directory.appendingPathComponent("part-\(index).caf")
            let temporary = directory.appendingPathComponent("part-\(index).partial.caf")
            try? FileManager.default.removeItem(at: temporary)
            var silent = true
            do {
                let output = try AVAudioFile(forWriting: temporary, settings: source.processingFormat.settings,
                                             commonFormat: .pcmFormatFloat32, interleaved: false)
                source.framePosition = first
                while source.framePosition < last {
                    try Task.checkCancellation()
                    try source.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(capacity), last - source.framePosition)))
                    guard buffer.frameLength > 0, let channels = buffer.floatChannelData else {
                        throw APIRequestError.internalError("音频分段写出提前结束")
                    }
                    if silent {
                        for channel in 0..<Int(buffer.format.channelCount) {
                            if (0..<Int(buffer.frameLength)).contains(where: { channels[channel][$0] != 0 }) { silent = false; break }
                        }
                    }
                    try output.write(from: buffer)
                }
            }
            // CAF 文件关闭后再发布；进程中途退出不会把半成品当成可复用分段。
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
            parts.append(Part(index: index, file: destination, start: Double(first) / rate,
                              duration: Double(last - first) / rate, silent: silent))
        }
        let plan = Plan(key: key, directory: directory, parts: parts)
        try JSONEncoder().encode(plan).write(to: manifest, options: .atomic)
        return plan
    }

    static func resultURL(plan: Plan, part: Part, prompt: String, magpie: Bool = false) -> URL {
        let profile = "\(version):speech-v\(LivePipeline.speechVersion):\(SpeechTranscriber.profile(magpie: magpie)):\(prompt)"
        return plan.directory.appendingPathComponent("result-\(digest(Data(profile.utf8)))-\(part.index).json")
    }
}
#endif

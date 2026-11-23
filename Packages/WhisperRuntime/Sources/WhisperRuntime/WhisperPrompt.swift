import Foundation

/// Whisper 最多使用半个文本上下文作为提示。优先保留人工确认的词，只缩减自动提词。
enum WhisperPrompt {
    static let automaticMarker = "\n原始文字中的词语："

    static func fit(_ prompt: String, limit: Int, tokenCount: (String) -> Int) throws -> String {
        guard tokenCount(prompt) > limit else { return prompt }
        let pieces = prompt.components(separatedBy: automaticMarker)
        let manual = pieces[0]
        guard tokenCount(manual) <= limit else {
            throw NSError(domain: "OpenMac.Whisper", code: 3, userInfo: [NSLocalizedDescriptionKey:
                "手工语音提示超过模型的 \(limit) token 上限，请缩短术语列表"])
        }
        guard pieces.count > 1 else { return manual }
        var terms = pieces.dropFirst().joined(separator: automaticMarker)
            .trimmingCharacters(in: CharacterSet(charactersIn: "。"))
            .components(separatedBy: "、").filter { !$0.isEmpty }
        while !terms.isEmpty {
            let candidate = manual + automaticMarker + terms.joined(separator: "、") + "。"
            if tokenCount(candidate) <= limit { return candidate }
            terms.removeLast()
        }
        return manual
    }
}

import Foundation
import AppKit

func check(_ value: Bool, _ message: String) throws {
    if !value { throw NSError(domain: "LiveChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

actor Requests {
    var bodies = [Data]()
    func record(_ request: URLRequest) { bodies.append(request.httpBody ?? Data()) }
    var count: Int { bodies.count }
}

@main
struct LiveChecks {
    static func checkImageNotifications(directory: URL, config: LiveConfiguration) async throws {
        func job(_ id: Int, kind: Int, image: String = "a.bin", room: String = "room", notify: Bool = true) -> LiveJob {
            let url = "https://media.myqcloud.com/\(id == 3 ? "alias" : "slide").png"
            let ocr = ["a.bin": "课件甲", "b.bin": "课件乙", "c.bin": "课件丙"][image]!
            let message = LiveMessage(comment_id: String(id), content_type: kind, user_type: 1,
                org_msg_content: kind == 2 ? "[{\"DownUrl\":\"\(url)\"}]" : "普通文字提到【关联课件 OCR】，应原样发送",
                more_info: kind == 3 ? .object(["target_ppt": .object(["pic_url": .string(url)])]) : nil,
                created_timestamp: Double(id), wx_nickname: "发送者", comment_name: nil)
            var value = LiveJob(key: "app:live:\(room):\(id)", room: "app:live:\(room)", title: "图片通知测试", message: message)
            value.notify = notify
            value.mediaFiles = [url: image]
            value.result = "[消息\(id)]\n" + (kind == 3 ? "【语音转写】\n语音\(id)\n\n【关联课件 OCR】\n\(ocr)"
                : kind == 2 ? "【图片 OCR】\n\(ocr)\n\(url)" : message.org_msg_content)
            return value
        }
        var initial = LiveState()
        initial.cache = ["ocr-zh-v2:a.bin": "课件甲", "ocr-zh-v2:b.bin": "课件乙", "ocr-zh-v2:c.bin": "课件丙"]
        initial.jobs = [job(1, kind: 3), job(2, kind: 3), job(3, kind: 2), job(4, kind: 2, image: "b.bin"),
            job(5, kind: 2, room: "other"), job(6, kind: 2, image: "c.bin", notify: false), job(7, kind: 0), job(8, kind: 0)]
        let folder = directory.appendingPathComponent("image-notifications")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("queue.json")
        try JSONEncoder().encode(initial).write(to: file)
        let failing = LivePipeline(directory: folder, configuration: config, send: { request in
            (Data("{\"code\":500}".utf8), HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
        })
        await failing.processOnce()
        var queued = try JSONDecoder().decode(LiveState.self, from: Data(contentsOf: file))
        let body = queued.outbox.map(\.body).joined()
        try check(body.components(separatedBy: "课件甲").count - 1 == 2, "同图应每房间仅入队一次，URL 变化不应重复")
        try check(body.contains("课件乙") && !body.contains("课件丙"), "图片内容更新应推送，静默历史不应推送")
        try check(body.contains("语音1") && body.contains("语音2") && !queued.outbox.flatMap({ $0.messageKeys ?? [] }).contains("app:live:room:3"), "应保留每条语音并跳过重复独立图片")
        try check(!body.contains("【语音转写】") && !body.contains("[消息"), "实时推送正文不应重复识别标签和内部标题")
        try check(queued.outbox.allSatisfy {
            $0.title.range(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$"#, options: .regularExpression) != nil
        }, "实时推送标题只能包含消息日期时间")
        try check(body.components(separatedBy: "普通文字提到").count - 1 == 2, "普通文字不能按内容去重或被 OCR 规则误删")
        try check(queued.jobs.map(\.result) == initial.jobs.map(\.result), "推送去重不能删改用于 Markdown 的完整结果")
        try check(queued.notifiedImages?.count == 3 && queued.outbox[0].attempts == 1 && queued.outbox[0].lastFailure != nil,
            "图片去重记录应与通知原子入队，失败尝试应记录")
        try check(queued.outbox.allSatisfy { $0.messageKeys != nil && $0.batchId != nil && $0.partCount != nil && $0.createdAt != nil },
            "实时通知应能追踪原消息 ID 和分段批次")
        for index in queued.outbox.indices { queued.outbox[index].retryAt = .distantPast }
        queued.jobs += [job(9, kind: 3), job(10, kind: 2, image: "c.bin")]
        try JSONEncoder().encode(queued).write(to: file)
        let send: (URLRequest) async throws -> (Data, URLResponse) = { request in
            (Data("{\"code\":200}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let restarted = LivePipeline(directory: folder, configuration: config, send: send)
        await restarted.processOnce()
        let recovered = try JSONDecoder().decode(LiveState.self, from: Data(contentsOf: file))
        let added = recovered.outbox.dropFirst(queued.outbox.count).map(\.body).joined()
        try check(added.contains("语音9") && !added.contains("课件甲") && added.contains("课件丙"), "重启应保留去重，历史缓存不能抑制首次实时 OCR")
        try check(recovered.outbox[0].id == queued.outbox[0].id && recovered.outbox[0].attempts == 2
            && recovered.outbox.allSatisfy({ $0.sent && $0.sentAt != nil && $0.lastAttemptAt != nil }), "重试应沿用通知 ID 并记录次数与确认时间")
        let duplicate = LiveBatch(appId: "app", aliveId: "live", roomId: "room", title: "重复输入", messages: [initial.jobs[0].message])
        try check(try await restarted.ingest(duplicate) == 0, "相同消息 ID 不应再次入队")
        await restarted.processOnce()
        let deduplicated = try JSONDecoder().decode(LiveState.self, from: Data(contentsOf: file))
        try check(deduplicated.outbox.count == recovered.outbox.count, "重复输入不应产生新通知")

        // 旧状态没有去重字段，也要从已推送消息迁移，避免升级后再发一次旧图。
        let legacyFolder = directory.appendingPathComponent("legacy-image-notifications")
        try FileManager.default.createDirectory(at: legacyFolder, withIntermediateDirectories: true)
        var legacy = LiveState()
        legacy.cache = initial.cache
        legacy.jobs = [job(1, kind: 3), job(2, kind: 3)]
        legacy.jobs[0].notified = true
        let legacyFile = legacyFolder.appendingPathComponent("queue.json")
        try JSONEncoder().encode(legacy).write(to: legacyFile)
        let upgraded = LivePipeline(directory: legacyFolder, configuration: config, send: send)
        await upgraded.processOnce()
        let migrated = try JSONDecoder().decode(LiveState.self, from: Data(contentsOf: legacyFile))
        try check(migrated.outbox.count == 1 && migrated.outbox[0].body.contains("语音2") && !migrated.outbox[0].body.contains("课件甲"),
            "升级必须复用旧消息的图片推送记录")
    }

    static func checkTranscriptQueries(directory: URL, config: LiveConfiguration) async throws {
        let folder = directory.appendingPathComponent("transcript-query")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("queue.json")
        func job(_ id: String, room: String = "room") -> LiveJob {
            let message = LiveMessage(comment_id: id, content_type: 3, user_type: 1, org_msg_content: "",
                more_info: .object(["url": .string("https://media.myqcloud.com/voice.mp3")]),
                created_timestamp: 1, wx_nickname: nil, comment_name: nil)
            var value = LiveJob(key: "app:source:\(room):\(id)", room: "app:source:\(room)", title: "查询测试", message: message)
            value.result = "[时间] 主播\n【语音转写】\n\n旧版转写正文\n\n【关联课件 OCR】\n不应出现在语音文字里"
            value.recognitionVersion = 1
            return value
        }
        var state = LiveState()
        var cached = job("cached")
        cached.mediaFiles = ["https://media.myqcloud.com/voice.mp3": "voice.bin"]
        cached.speechProfile = "test-profile"
        state.cache["test-profile:voice.bin"] = "已完成的转写\n\n保留分段"
        var pending = job("pending"); pending.result = nil; pending.error = "正在重试"
        var failed = job("failed"); failed.error = "无法识别"
        state.jobs = [cached, job("legacy"), pending, failed, job("other-only", room: "other")]
        try JSONEncoder().encode(state).write(to: file)
        let pipeline = LivePipeline(directory: folder, configuration: config, send: { _ in fatalError("只读查询不能发送通知") })
        let before = try Data(contentsOf: file)
        let query = TranscriptQuery(appId: "app", aliveId: "source", roomId: "room",
            commentIds: ["cached", "legacy", "pending", "failed", "missing", "other-only", "cached"])
        let values = try await pipeline.transcripts(query)
        try check(values.count == 6 && values[0].text == "已完成的转写\n\n保留分段", "应按消息 ID 读取原始转写缓存并去重")
        try check(values[1].text == "旧版转写正文", "旧缓存回退不能带出 OCR、昵称或时间标题")
        try check(values.map(\.status) == [.completed, .completed, .pending, .failed, .missing, .missing], "状态或房间隔离错误")
        try check(try Data(contentsOf: file) == before, "只读查询不能迁移识别缓存、重新入队或改变推送标记")
        do {
            _ = try await pipeline.transcripts(TranscriptQuery(appId: "app", aliveId: "source", roomId: "room", commentIds: Array(repeating: "cached", count: 101)))
            throw NSError(domain: "oversized transcript query accepted", code: 1)
        } catch is APIRequestError { }
    }

    static func main() async throws {
        var transcript = SpeechTranscript()
        transcript.accept("第一")
        transcript.accept("第一句话")
        transcript.accept("第一句话", start: 0.7, end: 3.2)
        transcript.accept("")
        try check(try transcript.finish() == "第一句话", "空最终回调不能清空已识别句子")
        transcript.accept("第二")
        transcript.accept("第二句话", start: 5.1, end: 8.6)
        try check(try transcript.finish() == "第一句话\n第二句话", "停顿后的句子不应覆盖前文")
        transcript.accept("第一句修订", start: 0.7, end: 3.3)
        try check(try transcript.finish() == "第一句修订\n第二句话", "同一句修订必须覆盖，不能重复拼接")
        transcript.accept("第一句修订第二句话", start: 0.7, end: 8.6)
        try check(try transcript.finish() == "第一句修订第二句话", "累积回调不能重复前文")
        var emptyTranscript = SpeechTranscript()
        emptyTranscript.accept(" \n")
        do { _ = try emptyTranscript.finish(); throw NSError(domain: "empty speech accepted", code: 1) }
        catch is APIRequestError { }

        let spoken = String(repeating: "这是第一句话，", count: 8) + "仓位是2.5成，汇率是6.7。" + String(repeating: "这是下一句话。", count: 8)
        let readable = SpeechTextLayout.paragraphs(spoken)
        try check(readable.contains("\n\n") && readable.contains("2.5") && readable.contains("6.7"), "应分段但不能拆坏数字")
        try check(readable.replacingOccurrences(of: "\n", with: "") == spoken, "排版不能改写正文")
        try check(SpeechTextLayout.paragraphs("你好 ， 世界 。") == "你好，世界。", "标点空格整理失败")

        let shortEnding = String(repeating: "前面的说明", count: 20) + ",最后还有几个字。"
        try check(SpeechTextLayout.paragraphs(shortEnding) == shortEnding, "逗号后的短尾句不应单独成段")
        let withoutPunctuation = String(repeating: "这是一段没有标点的口述", count: 15) + "金额12345.67美元仓位两点五成" + String(repeating: "继续保留全部原话", count: 30)
        let fallbackLayout = SpeechTextLayout.paragraphs(withoutPunctuation)
        try check(fallbackLayout.contains("\n\n") && fallbackLayout.contains("12345.67") && fallbackLayout.contains("两点五成"), "无标点文本应分段且不拆开数字")
        try check(fallbackLayout.replacingOccurrences(of: "\n", with: "") == withoutPunctuation, "兜底排版不能丢字或去重")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = LiveConfiguration()
        config.barkURL = "https://example.invalid/test-key"
        let requests = Requests()
        let transport: (URLRequest) async throws -> (Data, URLResponse) = { request in
            await requests.record(request)
            return (Data("{\"code\":200}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let pipeline = LivePipeline(directory: directory, configuration: config, send: transport)
        let message = LiveMessage(comment_id: "message-1", content_type: 0, user_type: 1,
            org_msg_content: "测试新增消息", more_info: .string("\"\""), created_timestamp: 1700000000,
            wx_nickname: "主播", comment_name: nil)
        let batch = LiveBatch(appId: "app-test", aliveId: "live-test", roomId: "room-test", title: "测试直播", messages: [message, message])
        try check(try await pipeline.ingest(batch) == 1, "批次内去重失败")
        try check(try await pipeline.ingest(batch) == 0, "重复提交未去重")
        let recovered = LivePipeline(directory: directory, configuration: config, send: transport)
        try check(try await recovered.ingest(batch) == 0, "重启后去重状态丢失")
        await recovered.processOnce()
        try check(await requests.count == 1, "应该只推送一次")
        await recovered.processOnce()
        try check(await requests.count == 1, "队列重复推送")
        let stateFile = directory.appendingPathComponent("queue.json")
        let state = try JSONDecoder().decode(LiveState.self, from: Data(contentsOf: stateFile))
        try check(state.jobs[0].result?.contains("测试新增消息") == true && state.outbox[0].sent, "消息处理或推送确认未持久化")
        try check(state.outbox[0].body == message.org_msg_content, "单条文字推送只能包含原始正文，不能附带姓名和重复时间")

        let failing = LivePipeline(directory: directory.appendingPathComponent("failed"), configuration: config, send: { request in
            (Data("{\"code\":500}".utf8), HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
        })
        _ = try await failing.ingest(batch)
        await failing.processOnce()
        try check(await failing.statusText().contains("待推送 1"), "推送失败不应丢消息")
        let failedState = try JSONDecoder().decode(LiveState.self, from: Data(contentsOf: directory.appendingPathComponent("failed/queue.json")))
        try check(!failedState.outbox[0].sent && failedState.outbox[0].retryAt > Date(), "推送失败应安排重试")

        let rawImages = "[{\"DownUrl\":\"http://wxresource.xiaoeknow.com/a.png?thumbnail=2000\"},{\"DownUrl\":\"http://wxresource.xiaoeknow.com/a.png\"},{\"DownUrl\":\"http://wxresource.xiaoeknow.com/a.png\"}]"
        let images = try LivePipeline.imageURLs(rawImages)
        try check(images.count == 1 && images[0].query == nil && images[0].scheme == "https", "原图/缩略图去重失败")
        do { _ = try LivePipeline.mediaURL("http://127.0.0.1/secrets"); throw NSError(domain: "allowed unsafe URL", code: 1) }
        catch is APIRequestError { }
        let longText = String(repeating: "中文🙂", count: 1000)
        let parts = LivePipeline.chunks(longText)
        try check(parts.joined() == longText && parts.allSatisfy { $0.utf8.count <= 1800 }, "通知分段损坏文本或超过字节限制")
        let paragraphs = String(repeating: "甲", count: 200) + "\n\n" + String(repeating: "乙", count: 200)
        let readableParts = LivePipeline.chunks(paragraphs, limit: 1000)
        try check(readableParts.count == 2 && readableParts[0].hasSuffix("\n\n") && readableParts.joined() == paragraphs,
            "应优先在段落边界分条，且不丢失换行")
        let badRequest = Data("POST /api/live/messages HTTP/1.1\r\nContent-Length: -1\r\n\r\n".utf8)
        do { _ = try HTTPRequestParser.parse(buffer: badRequest); throw NSError(domain: "negative length accepted", code: 1) }
        catch is APIRequestError { }

        let binary = Data([0, 255, 128, 13, 10, 42]) + Data("\r\n--test-boundary-not-a-delimiter".utf8)
        var multipart = Data("--test-boundary\r\nContent-Disposition: form-data; name=\"metadata\"\r\n\r\n{}\r\n--test-boundary\r\nContent-Disposition: form-data; name=\"media0\"; filename=\"audio.mp3\"\r\nContent-Type: audio/mpeg\r\n\r\n".utf8)
        multipart.append(binary)
        multipart.append(Data("\r\n--test-boundary--\r\n".utf8))
        let fields = try LiveMultipart(body: multipart, contentType: "multipart/form-data; boundary=test-boundary").fields
        try check(fields["media0"] == binary && fields["metadata"] == Data("{}".utf8), "multipart 二进制被损坏")

        // 空转写必须进入失败重试，旧版空白/截断缓存必须重识别，且不重发通知。
        let voiceDirectory = directory.appendingPathComponent("speech-test")
        let voice = LiveMessage(comment_id: "voice-test", content_type: 3, user_type: 1, org_msg_content: "",
            more_info: .object(["url": .string("https://media.myqcloud.com/test.mp3")]),
            created_timestamp: 1700000000, wx_nickname: "发送者", comment_name: nil)
        var voiceBatch = LiveBatch(appId: "app", aliveId: "source", roomId: "room", title: "语音记录", messages: [voice])
        voiceBatch.notify = false
        voiceBatch.media = [LiveMediaReference(url: "https://media.myqcloud.com/test.mp3", field: "audio")]
        let emptySpeech = LivePipeline(directory: voiceDirectory, configuration: config, send: transport, transcribe: { _ in " \n" })
        _ = try await emptySpeech.ingest(voiceBatch, files: ["audio": Data([1, 2, 3])])
        await emptySpeech.processOnce()
        let voiceFile = voiceDirectory.appendingPathComponent("queue.json")
        var legacy = try JSONDecoder().decode(LiveState.self, from: Data(contentsOf: voiceFile))
        try check(legacy.jobs[0].result == nil && legacy.jobs[0].error != nil && legacy.cache.isEmpty,
            "空转写不能标记为成功或写入缓存")
        legacy.jobs[0].result = "[时间] 发送者\n【语音转写】\n"
        legacy.jobs[0].recognitionVersion = 5
        legacy.jobs[0].error = nil
        legacy.jobs[0].notify = true
        legacy.jobs[0].notified = true
        try JSONEncoder().encode(legacy).write(to: voiceFile)
        let fixedSpeech = LivePipeline(directory: voiceDirectory, configuration: config, send: transport, transcribe: { _ in "完整前句\n后句" })
        let voiceRequest = MarkdownExportRequest(appId: "app", aliveId: "source", roomId: "room", title: "语音记录", commentIds: ["voice-test"])
        let notificationsBeforeRepair = await requests.count
        try check(try await fixedSpeech.markdownExport(voiceRequest).completed == 0, "旧语音缓存应失效")
        await fixedSpeech.processOnce()
        let repaired = try await fixedSpeech.markdownExport(voiceRequest)
        try check(repaired.failed == 0 && repaired.markdown?.contains("完整前句\n\n后句") == true, "重识别结果未进入导出")
        try check(await requests.count == notificationsBeforeRepair, "修复旧缓存不能重发通知")
        try check(try await fixedSpeech.markdownExport(voiceRequest).completed == 1, "新版本缓存不应反复失效")

        // 已生成的结果也适用：语音导出不带课件，独立图片仍保留 OCR。
        for useCache in [true, false] {
            let folder = directory.appendingPathComponent("speech-export-\(useCache)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var saved = try JSONDecoder().decode(LiveState.self, from: Data(contentsOf: voiceFile))
            saved.jobs[0].result! += "\n\n【关联课件 OCR】\n附带课件内容"
            if !useCache { saved.cache.removeAll() }
            let image = LiveMessage(comment_id: "standalone", content_type: 2, user_type: 1,
                org_msg_content: "[]", more_info: nil, created_timestamp: 1700000001, wx_nickname: nil, comment_name: nil)
            var imageJob = LiveJob(key: "app:source:room:standalone", room: "app:source:room", title: "独立图片", message: image)
            imageJob.result = "[时间] 主播\n【图片 OCR】\n独立图片内容"
            imageJob.recognitionVersion = saved.jobs[0].recognitionVersion
            saved.jobs.append(imageJob)
            let file = folder.appendingPathComponent("queue.json")
            try JSONEncoder().encode(saved).write(to: file)
            let pipeline = LivePipeline(directory: folder, configuration: config, send: { _ in fatalError("导出不能推送") })
            let before = try Data(contentsOf: file)
            let request = MarkdownExportRequest(appId: "app", aliveId: "source", roomId: "room", title: "纯语音正文", commentIds: ["voice-test", "standalone"])
            let output = try await pipeline.markdownExport(request)
            try check(output.completed == 2 && output.markdown?.contains("完整前句\n\n后句") == true, "应复用语音正文，不重新识别")
            try check(output.markdown?.contains("关联课件") == false && output.markdown?.contains("附带课件内容") == false, "Markdown 不应包含语音附带的课件 OCR")
            try check(output.markdown?.contains("独立图片内容") == true, "独立图片 OCR 应保留")
            let markdown = output.markdown ?? ""
            try check(markdown.range(of: #"^## \d{2}:\d{2}:\d{2}\n\n"#, options: .regularExpression) != nil, "每条消息应只以时间为标题")
            try check(!markdown.contains("【") && !markdown.contains("发送者") && !markdown.contains("纯语音正文") && !markdown.contains("已处理消息"), "导出不应附带类型标签、姓名、文档标题或统计")
            try check(try Data(contentsOf: file) == before, "导出筛选不能修改原始结果或通知状态")
        }

        // 房间文字更新术语后需要重识别；其他房间的文字不能污染提示或使缓存失效。
        let termsMessage = LiveMessage(comment_id: "terms", content_type: 0, user_type: 1,
            org_msg_content: "20%星河，30%辰光", more_info: nil, created_timestamp: 1700000001, wx_nickname: nil, comment_name: nil)
        let termPrompt = SpeechVocabulary.prompt(manual: "简体中文。", messages: [termsMessage, voice])
        try check(termPrompt.contains("星河") && termPrompt.contains("辰光") && !termPrompt.contains("20") && !termPrompt.contains("30"), "术语应来自原文且不包含数字")
        try check(termPrompt == SpeechVocabulary.prompt(manual: "简体中文。", messages: [voice, termsMessage]), "相同原文的提示应稳定")
        var otherRoom = LiveBatch(appId: "app", aliveId: "source", roomId: "other-room", title: "其他房间", messages: [termsMessage])
        otherRoom.notify = false
        _ = try await fixedSpeech.ingest(otherRoom)
        try check(try await fixedSpeech.markdownExport(voiceRequest).completed == 1, "其他房间不应影响缓存")
        var sameRoom = LiveBatch(appId: "app", aliveId: "source", roomId: "room", title: "语音记录", messages: [termsMessage])
        sameRoom.notify = false
        _ = try await fixedSpeech.ingest(sameRoom)
        try check(try await fixedSpeech.markdownExport(voiceRequest).completed == 0, "同房间新术语应使语音缓存失效")
        await fixedSpeech.processOnce()
        try check(try await fixedSpeech.markdownExport(voiceRequest).completed == 1, "术语升级后应完成重识别")
        try check(await requests.count == notificationsBeforeRepair, "术语升级不能重复发送历史通知")

        // 整份导出正文应无损拆分、落盘，重试和重启不能重复创建同一导出通知。
        let exportDirectory = directory.appendingPathComponent("markdown-notifications")
        let exportNotice = MarkdownNotificationRequest(id: UUID(), title: "导出记录", markdown: "# 记录\n\n" + longText)
        let exportQueue = LivePipeline(directory: exportDirectory, configuration: config, send: { request in
            (Data("{\"code\":500}".utf8), HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
        })
        let partCount = try await exportQueue.notifyMarkdown(exportNotice)
        try check(partCount > 1, "长 Markdown 应拆分")
        try check(try await exportQueue.notifyMarkdown(exportNotice) == partCount, "重复请求应返回原分段数")
        await exportQueue.processOnce()
        let exportFile = exportDirectory.appendingPathComponent("queue.json")
        var exportState = try JSONDecoder().decode(LiveState.self, from: Data(contentsOf: exportFile))
        try check(exportState.outbox.count == partCount && exportState.outbox.map(\.body).joined() == exportNotice.markdown,
            "Markdown 正文必须与下载内容一致且不能重复入队")
        try check(exportState.outbox.allSatisfy {
            $0.title.range(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$"#, options: .regularExpression) != nil
        } && Set(exportState.outbox.map(\.title)).count == 1, "导出推送标题只能包含日期时间，所有分段应使用相同导出时间")
        try check(exportState.outbox.allSatisfy { !$0.sent }, "发送失败不能丢弃通知")
        for index in exportState.outbox.indices { exportState.outbox[index].retryAt = .distantPast }
        try JSONEncoder().encode(exportState).write(to: exportFile)
        let resumedExport = LivePipeline(directory: exportDirectory, configuration: config, send: transport)
        _ = try await resumedExport.notifyMarkdown(exportNotice)
        let beforeExportSend = await requests.count
        await resumedExport.processOnce()
        try check(await requests.count == beforeExportSend + partCount, "重启后应继续发送全部 Markdown 分段")
        let sentBodies = await requests.bodies
        let sentMarkdown = try JSONSerialization.jsonObject(with: sentBodies[beforeExportSend]) as! [String: Any]
        try check(sentMarkdown["markdown"] as? String == sentMarkdown["body"] as? String,
            "Markdown 渲染内容必须与旧版回退正文一致")
        try check((sentMarkdown["body"] as? String)?.contains("\n\n") == true, "JSON 正文必须包含真实段落换行")
        _ = try await resumedExport.notifyMarkdown(exportNotice)
        await resumedExport.processOnce()
        try check(await requests.count == beforeExportSend + partCount, "已发送导出的重试不能再次推送")
        let noBark = LivePipeline(directory: directory.appendingPathComponent("no-bark"), configuration: LiveConfiguration())
        do { _ = try await noBark.notifyMarkdown(exportNotice); throw NSError(domain: "missing Bark accepted", code: 1) }
        catch is APIRequestError { }

        try await checkImageNotifications(directory: directory, config: config)
        try await checkTranscriptQueries(directory: directory, config: config)

        // 原生 Vision 冒烟测试，无网络、无需隐私授权。
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 120, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 600, height: 120).fill()
        ("中韩半导体 HELLO 123" as NSString).draw(at: NSPoint(x: 20, y: 35), withAttributes: [.font: NSFont.systemFont(ofSize: 48), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        let png = bitmap.representation(using: .png, properties: [:])!
        let ocr = try OCRService().recognizeText(in: png).text
        try check(ocr.contains("中韩半导体") && ocr.contains("123"), "原生 OCR 冒烟测试失败：\(ocr)")
        let privateImage = LiveMessage(comment_id: "private-image", content_type: 2, user_type: 1,
            org_msg_content: "[{\"DownUrl\":\"https://wxresource.xiaoeknow.com/private.png\"}]", more_info: nil,
            created_timestamp: 1700000001, wx_nickname: "主播", comment_name: nil)
        var mediaBatch = LiveBatch(appId: "app-test", aliveId: "live-test", roomId: "room-test", title: "上传图片", messages: [privateImage])
        mediaBatch.media = [LiveMediaReference(url: "https://wxresource.xiaoeknow.com/private.png", field: "media0")]
        let mediaStore = LivePipeline(directory: directory.appendingPathComponent("media-test"), configuration: config, send: transport)
        _ = try await mediaStore.ingest(mediaBatch, files: ["media0": png])
        let storedMedia = try JSONDecoder().decode(LiveState.self, from: Data(contentsOf: directory.appendingPathComponent("media-test/queue.json")))
        let savedName = storedMedia.jobs[0].mediaFiles!["https://wxresource.xiaoeknow.com/private.png"]!
        try check(try Data(contentsOf: directory.appendingPathComponent("media-test/media/" + savedName)) == png, "上传媒体未原样落盘")
        await mediaStore.processOnce()
        let recognized = try JSONDecoder().decode(LiveState.self, from: Data(contentsOf: directory.appendingPathComponent("media-test/queue.json")))
        try check(recognized.jobs[0].result?.contains("中韩半导体") == true, "上传图片应该直接识别本地文件，不再访问私有 URL")
        do {
            _ = try await mediaStore.ingest(mediaBatch, files: [:])
            throw NSError(domain: "missing upload accepted", code: 1)
        } catch is APIRequestError { }
        let exports = LivePipeline(directory: directory.appendingPathComponent("exports"), configuration: config, send: transport)
        var silent = LiveBatch(appId: "app-test", aliveId: "live-test", roomId: "export-room", title: "文字记录", messages: [privateImage, message])
        silent.media = mediaBatch.media
        silent.notify = false
        let exportRequest = MarkdownExportRequest(appId: silent.appId, aliveId: silent.aliveId,
            roomId: silent.roomId, title: silent.title, commentIds: [privateImage.comment_id, message.comment_id, message.comment_id])
        let missing = try await exports.markdownExport(exportRequest)
        try check(missing.missing.count == 2 && missing.markdown == nil, "导出应报告缺失消息并去重")
        let pushCount = await requests.count
        _ = try await exports.ingest(silent, files: ["media0": png])
        let waiting = try await exports.markdownExport(exportRequest)
        try check(waiting.completed == 0 && waiting.missing.isEmpty && waiting.markdown == nil, "识别未完成不能生成完整文档")
        await exports.processOnce()
        await exports.processOnce()
        let document = try await exports.markdownExport(exportRequest)
        try check(document.completed == 2 && document.failed == 0, "导出处理进度错误")
        try check(document.markdown?.contains("中韩半导体") == true && document.markdown?.contains("测试新增消息") == true, "Markdown 应包含原文与 OCR")
        let markdown = document.markdown!
        try check(markdown.range(of: "测试新增消息")!.lowerBound < markdown.range(of: "中韩半导体")!.lowerBound, "Markdown 应按时间排序")
        let afterExport = await requests.count
        try check(!markdown.contains("<audio") && afterExport == pushCount, "导出不能附带音频或推送 Bark")
        let exportRestart = LivePipeline(directory: directory.appendingPathComponent("exports"), configuration: config, send: transport)
        try check(try await exportRestart.markdownExport(exportRequest).markdown == markdown, "重启后应复用导出结果")
        silent.notify = true
        _ = try await exports.ingest(silent, files: ["media0": png])
        await exports.processOnce()
        try check(await requests.count == pushCount + 1, "仅导出的消息随后进入监听时应正常推送一次")
        print("通过：持久化恢复、批次去重、推送确认、失败重试、图片去重、通知分段、HTTP 校验、multipart 二进制、上传落盘、中文 OCR、Markdown 导出与推送隔离")
    }
}

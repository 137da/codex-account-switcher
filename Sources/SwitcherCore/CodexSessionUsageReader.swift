import Foundation

/// 从本地 Codex 会话日志尾部只读解析出的实时额度快照（零网络请求）。
public struct CodexSessionUsageReading: Equatable, Sendable {
    public let accountID: String // 来自首行 session_meta.payload.creator_account_id
    public let timestamp: Date // 该条 token_count 事件时间戳
    public let usage: WeeklyUsage // 仅填充 5h/7d/resetsAt/credits，重置券字段由调用方合并保留
}

public enum CodexSessionUsageReader {
    public struct FileFingerprint: Equatable, Sendable {
        public let path: String // 文件路径
        public let fileSize: UInt64 // 文件字节数
        public let modifiedAt: Date // 最近修改时间
    }

    public enum ScanOutcome: Equatable, Sendable {
        case unchanged // 文件未变更，跳过解析
        case noMatch // 无目录或无匹配当前账号的有效额度记录
        case updated(fingerprint: FileFingerprint, reading: CodexSessionUsageReading)
    }

    private static let maxCandidates = 3 // 仅检查最近修改的 3 个会话文件
    private static let headReadBytes = 64 * 1024 // 读取首行 session_meta 的头部字节上限
    private static let tailReadSizes = [256 * 1024, 1024 * 1024] // 尾部渐进读取窗口

    /// 扫描 activeCodexHome/sessions 中最新匹配的会话文件，瞬开瞬关避免占用 Windows 文件句柄。
    public static func readLatest(
        activeCodexHome: URL,
        expectedAccountID: String,
        lastFingerprint: FileFingerprint?
    ) -> ScanOutcome {
        guard !expectedAccountID.isEmpty else { return .noMatch }
        let sessionsURL = activeCodexHome.appendingPathComponent("sessions", isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sessionsURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return .noMatch
        }

        let candidates = latestSessionFiles(in: sessionsURL)
        guard let newest = candidates.first else { return .noMatch }

        // 最新文件未变化时直接跳过，避免重复磁盘读取
        if let lastFingerprint, newest == lastFingerprint {
            return .unchanged
        }

        for candidate in candidates {
            let fileURL = URL(fileURLWithPath: candidate.path)
            guard let creatorAccountID = readCreatorAccountID(from: fileURL),
                  creatorAccountID == expectedAccountID else {
                continue
            }
            guard let (timestamp, usage) = readLatestRateLimits(from: fileURL, fileSize: candidate.fileSize) else {
                continue
            }
            let reading = CodexSessionUsageReading(
                accountID: creatorAccountID,
                timestamp: timestamp,
                usage: usage
            )
            return .updated(fingerprint: candidate, reading: reading)
        }
        return .noMatch
    }

    private static func latestSessionFiles(in sessionsURL: URL) -> [FileFingerprint] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(
            at: sessionsURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var found: [FileFingerprint] = []
        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "jsonl" else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let modifiedAt = values.contentModificationDate,
                  let fileSize = values.fileSize, fileSize > 0 else {
                continue
            }
            found.append(FileFingerprint(
                path: url.path,
                fileSize: UInt64(fileSize),
                modifiedAt: modifiedAt
            ))
        }
        found.sort { $0.modifiedAt > $1.modifiedAt }
        return Array(found.prefix(maxCandidates))
    }

    private static func readCreatorAccountID(from fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        guard let headData = try? handle.read(upToCount: headReadBytes), !headData.isEmpty else {
            return nil
        }
        let firstLineData: Data
        if let newlineIndex = headData.firstIndex(of: 0x0A) {
            firstLineData = headData[..<newlineIndex]
        } else {
            firstLineData = headData
        }
        guard let object = try? JSONSerialization.jsonObject(with: firstLineData) as? [String: Any],
              object["type"] as? String == "session_meta",
              let payload = object["payload"] as? [String: Any],
              let creatorID = payload["creator_account_id"] as? String,
              !creatorID.isEmpty else {
            return nil
        }
        return creatorID
    }

    private static func readLatestRateLimits(from fileURL: URL, fileSize: UInt64) -> (Date, WeeklyUsage)? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }

        for windowSize in tailReadSizes {
            let chunkSize = UInt64(windowSize)
            let startOffset = fileSize > chunkSize ? fileSize - chunkSize : 0
            do {
                try handle.seek(toOffset: startOffset)
            } catch {
                return nil
            }
            guard let tailData = try? handle.read(upToCount: windowSize), !tailData.isEmpty else {
                return nil
            }
            // 从文件中间截断时丢弃残缺的第一行，避免 JSON 解析失败
            var usableData = tailData[...]
            if startOffset > 0, let firstNewline = usableData.firstIndex(of: 0x0A) {
                usableData = usableData[usableData.index(after: firstNewline)...]
            }
            guard let text = String(data: usableData, encoding: .utf8) else {
                continue
            }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            for line in lines.reversed() {
                guard line.contains("rate_limits"),
                      line.contains("token_count"),
                      let lineData = line.data(using: .utf8),
                      let parsed = parseRateLimitLine(lineData) else {
                    continue
                }
                return parsed
            }
            if startOffset == 0 {
                break
            }
        }
        return nil
    }

    private static func parseRateLimitLine(_ data: Data) -> (Date, WeeklyUsage)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "event_msg",
              let payload = object["payload"] as? [String: Any],
              payload["type"] as? String == "token_count",
              let rateLimits = payload["rate_limits"] as? [String: Any] else {
            return nil
        }
        // 只采信 Codex 主额度桶，忽略其他附加限流桶
        if let limitID = rateLimits["limit_id"] as? String, limitID != "codex" {
            return nil
        }
        guard let timestampString = object["timestamp"] as? String,
              let timestamp = parseISO8601Date(timestampString) else {
            return nil
        }

        let windows = [rateLimits["primary"], rateLimits["secondary"]].compactMap { parseWindow($0 as? [String: Any]) }
        let creditBalance = parseCreditBalance(rateLimits["credits"] as? [String: Any])
        guard let usage = try? WeeklyUsageNormalizer.normalize(windows, codexCreditBalance: creditBalance) else {
            return nil
        }
        return (timestamp, usage)
    }

    private static func parseWindow(_ raw: [String: Any]?) -> RateLimitWindow? {
        guard let raw,
              let used = numberValue(raw["used_percent"]),
              let duration = intValue(raw["window_minutes"]),
              let reset = numberValue(raw["resets_at"]) else {
            return nil
        }
        return RateLimitWindow(usedPercent: used, windowDurationMins: duration, resetsAt: reset)
    }

    private static func parseCreditBalance(_ credits: [String: Any]?) -> String? {
        guard let credits,
              credits["has_credits"] as? Bool == true,
              credits["unlimited"] as? Bool == false,
              let balance = (credits["balance"] as? String)?.trimmedFast(),
              balance.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?/) != nil else {
            return nil
        }
        return balance
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }

    private static func numberValue(_ value: Any?) -> Double? {
        if let double = value as? Double { return double.isFinite ? double : nil }
        if let int = value as? Int { return Double(int) }
        if let number = value as? NSNumber {
            let result = number.doubleValue
            return result.isFinite ? result : nil
        }
        return nil
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        return nil
    }
}

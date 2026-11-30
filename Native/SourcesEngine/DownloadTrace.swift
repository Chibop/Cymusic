import Foundation

// Only schema-controlled labels and numbers enter events. Never record raw error text or URLs.
final class DownloadTrace: @unchecked Sendable {
    @TaskLocal static var current: DownloadTrace?
    private let lock = NSLock()
    private var events = [String]()
    let started = Date()
    func note(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        if events.count >= 100 { events.remove(at: 1) }
        events.append(String(format: "+%.2fs  %@", Date().timeIntervalSince(started), text))
    }
    func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return events }
    static func site(_ value: String) -> String { ["kg","kw","mg","wy","tx","apple","apple-library","local"].contains(value) ? value : "其他" }
    static func tier(_ value: String?) -> String { value.map(normalizedTier).flatMap { ["128k","320k","flac","flac24bit"].contains($0) ? $0 : nil } ?? "自动" }
    static func reason(_ error: Error) -> String {
        let e = error as NSError
        if e.domain == NSURLErrorDomain { return "网络错误 \(e.code)" }
        if e.domain == NSCocoaErrorDomain { return "文件错误 \(e.code)" }
        let text = e.localizedDescription.lowercased()
        for (pattern,label) in [("429","限流"),("403","禁止访问"),("404","资源不存在"),("timeout","超时"),("超时","超时"),("会员","需要权限"),("付费","需要权限"),("匹配","录音匹配失败"),("音质","档位不可用"),("音频","音频无效"),("地址","解析地址不可用")] where text.contains(pattern) { return label }
        return "操作失败（代码 \(e.code)）"
    }
}

struct DownloadReport: Identifiable, Codable {
    let id: UUID, time: Date, title: String, result: String, version: String, events: [String]
    var text: String { (["CyMusic \(version) · 下载诊断", "编号 \(id.uuidString)", "时间 \(ISO8601DateFormatter().string(from: time))", "歌曲 \(title)", "结果 \(result)"] + events).joined(separator: "\n") }
}

@MainActor enum DownloadReports {
    private static let key = "downloads.diagnostics.v1"
    static var recent: [DownloadReport] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([DownloadReport].self, from: data)) ?? []
    }
    static func save(_ trace: DownloadTrace, song: Song, result: String) {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "开发版"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "–"
        let title = String(song.title.components(separatedBy: .newlines).joined(separator: " ").prefix(120))
        let report = DownloadReport(id: UUID(), time: trace.started, title: title, result: result, version: "\(version) (\(build))", events: trace.snapshot())
        let list = [report] + recent.prefix(39)
        if let data = try? JSONEncoder().encode(list) { UserDefaults.standard.set(data, forKey: key) }
    }
    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

import Foundation
import ImageIO

/// Shared by batch and picker so reopening the sheet cannot bypass Retry-After.
actor ScrapeGate {
  static let shared = ScrapeGate()
  private let spacing: TimeInterval
  private var next = Date.distantPast
  private var blocked: (until: Date, error: ScrapeHTTPFailure)?
  init(spacing: TimeInterval = 0.7) { self.spacing = spacing }

  func pace() async throws {
    while true {
      try Task.checkCancellation()
      if let blocked, blocked.until > Date() { throw blocked.error }
      let wait = next.timeIntervalSinceNow
      if wait <= 0 { next = Date().addingTimeInterval(spacing); return }
      try await Task.sleep(nanoseconds: UInt64(min(wait, 1) * 1e9))
    }
  }
  func check(_ response: URLResponse) throws {
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    guard !(200..<300).contains(http.statusCode) else { return }
    let error = ScrapeHTTPFailure(response: http)
    if error.status == 429 {
      let until = Date().addingTimeInterval(error.retryAfter ?? 60)
      if until > (blocked?.until ?? .distantPast) { blocked = (until, error) }
    }
    throw error
  }
}

struct ScrapeHTTPFailure: ScrapeStop {
  var stopFallback: Bool { status == 429 }
  let status: Int
  let retryAfter: TimeInterval?
  init(response: HTTPURLResponse) {
    status = response.statusCode
    let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) ?? ""
    if let seconds = UInt64(raw) { retryAfter = min(Double(seconds), Date.distantFuture.timeIntervalSinceNow) }
    else {
      let format = DateFormatter()
      format.locale = Locale(identifier: "en_US_POSIX"); format.timeZone = TimeZone(secondsFromGMT: 0)
      format.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
      retryAfter = format.date(from: raw).map { max(0, $0.timeIntervalSinceNow) }
    }
  }
}

struct ScrapeFailure: ChineseUIError {
  let stage: String
  let cause: Error
  static func at<T>(_ stage: String, _ operation: () async throws -> T) async throws -> T {
    do { return try await operation() }
    catch let error as ScrapeFailure { throw error }
    catch { throw ScrapeFailure(stage: stage, cause: error) }
  }
  static func allowFallback(_ error: Error) throws {
    try Task.checkCancellation()
    let cause = (error as? Self)?.cause ?? error
    if (cause as? ScrapeHTTPFailure)?.status == 429 || cause is CancellationError { throw error }
  }
  var errorDescription: String? {
    if let http = cause as? ScrapeHTTPFailure {
      let reason: String
      switch http.status {
      case 429: reason = "服务限流。" + (http.retryAfter.map { "请在 \(Int(ceil($0))) 秒后重试。" } ?? "请稍后重试。")
      case 401, 403: reason = "服务拒绝访问。"
      default: reason = "服务返回错误响应。"
      }
      return "\(stage) · HTTP \(http.status) · \(reason)"
    }
    let e = cause as NSError
    let reason: String
    switch (e.domain, e.code) {
    case (NSURLErrorDomain, URLError.badServerResponse.rawValue): reason = "服务器响应无效。"
    case (NSURLErrorDomain, URLError.cannotLoadFromNetwork.rawValue): reason = "无法从网络加载数据。"
    case (NSCocoaErrorDomain, NSFileReadNoPermissionError), (NSCocoaErrorDomain, NSFileWriteNoPermissionError): reason = "本地文件访问权限不足。"
    default: reason = (cause as? LocalizedError)?.errorDescription ?? L10n.message(for: cause)
    }
    return "\(stage) · \(e.domain) \(e.code) · \(reason)"
  }
}

struct ManualTagMatch {
  let gate: ScrapeGate
  init(gate: ScrapeGate = .shared) { self.gate = gate }
  func catalog<T>(_ stage: String, _ operation: () async throws -> T) async throws -> T {
    try await ScrapeFailure.at(stage) {
      try await PoolCatalog.$scrapeRequest.withValue({ request in
        try await gate.pace()
        let (data, response) = try await URLSession.shared.data(for: request)
        try await gate.check(response)
        return data
      }, operation: operation)
    }
  }
  func search(_ query: String) async throws -> [Song] {
    var appleError: Error?
    do {
      let rows = try await catalog("Apple 目录搜索") { try await PoolCatalog.scrapeSongs(query) }
      if !rows.isEmpty { return rows }
    } catch { try ScrapeFailure.allowFallback(error); appleError = error }
    do {
      let rows = try await qq(query)
      if rows.isEmpty, let appleError { throw appleError }; return rows
    } catch { try ScrapeFailure.allowFallback(error); throw appleError ?? error }
  }
  private func qq(_ term: String) async throws -> [Song] {
    try await catalog("QQ 音乐目录搜索") { try await PoolCatalog.scrapeQQ(term) }
  }
  private func image(_ url: URL) async throws -> Data {
    try await ScrapeFailure.at("下载封面") {
      try await ArtworkCatalog.download(.init(id: 0, title: "", detail: "", thumbnail: url), before: gate.pace, check: { try await gate.check($0) }, allowFallback: ScrapeFailure.allowFallback)
    }
  }
  func artwork(_ chosen: Song) async throws -> Data {
    var directError: Error?
    if let url = chosen.artwork, ArtworkCatalog.isTrustedImage(url) {
      do { return try await image(url) }
      catch { try ScrapeFailure.allowFallback(error); directError = error }
    }
    let rows: [Song]
    do { rows = chosen.platform == "tx" ? [] : try await qq("\(chosen.title) \(chosen.artist)") }
    catch { try ScrapeFailure.allowFallback(error); throw directError ?? error }
    let norm = AlbumCatalogKey.normalized
    let urls = Set(rows.filter { row in
      guard norm(row.title) == norm(chosen.title), norm(row.artist) == norm(chosen.artist),
        norm(row.album ?? "") == norm(chosen.album ?? "") else { return false }
      if let a = chosen.isrc, let b = row.isrc, a.caseInsensitiveCompare(b) != .orderedSame { return false }
      if let a = chosen.duration, let b = row.duration, abs(a-b) > 3 { return false }
      return true
    }.compactMap(\.artwork).filter { $0.host == "y.gtimg.cn" && ArtworkCatalog.isTrustedImage($0) })
    guard urls.count == 1, let url = urls.first else {
      throw directError ?? ScrapeFailure(stage: "校验封面版本", cause: SourceFailure("没有唯一匹配此录音及专辑版本的封面。"))
    }
    return try await image(url)
  }
  @MainActor func write(_ chosen: Song, local: Data?, file: () throws -> URL) async throws -> Bool {
    let known = { (s: String?) in !["", "未知", "未知艺人", "未知歌手", "未知专辑", "unknown", "unknown artist", "unknown album"].contains(AlbumCatalogKey.normalized(s ?? "")) }
    guard known(chosen.title), known(chosen.artist), known(chosen.album), let album = chosen.album else {
      throw ScrapeFailure(stage: "校验候选", cause: SourceFailure("候选缺少歌名、艺人或专辑。"))
    }
    let bytes: Data
    if let local { bytes = local } else { bytes = try await artwork(chosen) }
    try Task.checkCancellation()
    let target = try await ScrapeFailure.at("检查本地文件") { try file() }
    return try await ScrapeFailure.at("写入音频文件") {
      try await EmbeddedTagWriter.write(file: target, cover: bytes, title: chosen.title, artist: chosen.artist, album: album)
    }
  }
}

#if os(iOS)
import SwiftUI

private struct ScrapeIssue: Identifiable {
  let song: Song
  let reason: String
  let failed: Bool
  let stamp: String?
  var id: String { song.id }
}

private enum ScrapeError: ChineseUIError {
  case changed, writer(String)
  var errorDescription: String? {
    switch self {
    case .changed: return "文件已更改、已移除或不属于本应用，请重新检查。"
    case .writer(let message): return message
    }
  }
}

@MainActor
private final class TagScrapeJob: ObservableObject {
  @Published var running = false
  @Published var status = "尚未开始"
  @Published var total = 0
  @Published var written = 0
  @Published var covered = 0
  @Published var excluded = 0
  @Published var issues: [ScrapeIssue] = []
  private var task: Task<Void, Never>?
  var processed: Int { written + covered + excluded + issues.count }

  static func known(_ value: String?) -> Bool {
    !["", "未知", "未知艺人", "未知歌手", "未知专辑", "unknown", "unknown artist", "unknown album"].contains(AlbumCatalogKey.normalized(value ?? ""))
  }
  static func complete(_ s: Song) -> Bool { known(s.title) && known(s.artist) && known(s.album) }
  static func query(_ s: Song) -> String { [s.title, s.artist, s.album].compactMap { $0 }.filter { known($0) }.joined(separator: " ") }

  private struct Release {
    let tracks: [Song]
    let ambiguous: Bool
  }
  private static func lookup(_ key: AlbumCatalogKey) async throws -> Release {
    let entries = try await ManualTagMatch().catalog("搜索专辑") { try await PoolCatalog.scrapeAlbums("\(key.title) \(key.artist)") }
    let albums = entries.filter { AlbumCatalogKey($0.title, $0.subtitle) == key }
    guard let album = AlbumCatalog.unique(albums, for: key) else {
      return Release(tracks: [], ambiguous: !albums.isEmpty)
    }
    let songs = try await ManualTagMatch().catalog("查询专辑曲目") { try await PoolCatalog.scrapeTracks(album) }
    guard album.trackCount.map({ $0 == songs.count }) ?? true else { return Release(tracks: [], ambiguous: true) }
    return Release(tracks: songs, ambiguous: false)
  }

  func start(_ library: Library) {
    guard !running else { return }
    running = true; written = 0; excluded = 0; covered = 0; total = 0; issues = []; status = "正在检查本地文件…"
    task = Task {
      await library.indexLocalFiles()
      let songs = library.localSongs
      total = songs.count
      var releases: [AlbumCatalogKey: Result<Release, Error>] = [:]
      var seen = Set<String>()
      var throttled = false
      for song in songs {
        if Task.isCancelled { break }
        guard let file = library.tagScrapeFile(song), seen.insert(file.path).inserted else { excluded += 1; continue }
        if library.hasIndexedEmbeddedCover(song, file: file) { covered += 1; continue }
        let stamp = library.indexedTagScrapeStamp(song, file: file)
        status = song.title
        do {
          guard let stamp else { throw ScrapeError.changed }
          if let codec = library.tagScrapeCodec(song), !["MP3", "FLAC", "AAC"].contains(codec) {
            throw ScrapeError.writer("暂不支持写入 \(codec) 音频。")
          }
          let local = await Self.localImage(library.artworkOverride(for: song) ?? song.artwork)
          try Task.checkCancellation()
          guard Self.known(song.title), Self.known(song.artist) else {
            issues.append(.init(song: song, reason: "本地标签不足，请搜索并选择录音。", failed: false, stamp: stamp)); continue
          }
          let release: Release
          if Self.known(song.album), let key = AlbumCatalogKey(song.album, AlbumCatalogKey.credit(song)) {
            let cached: Result<Release, Error>
            if let previous = releases[key] { cached = previous }
            else {
              do { cached = .success(try await Self.lookup(key)) }
              catch { cached = .failure(error) }
              releases[key] = cached
            }
            do { release = try cached.get() }
            catch { try ScrapeFailure.allowFallback(error); guard local != nil else { throw error }; release = Release(tracks: [], ambiguous: false) }
          } else {
            release = Release(tracks: try await ManualTagMatch().search(Self.query(song)), ambiguous: false)
          }
          try Task.checkCancellation()
          let norm = AlbumCatalogKey.normalized
          let matches = release.tracks.filter { norm($0.title) == norm(song.title) && norm($0.artist) == norm(song.artist)
            && (!Self.known(song.album) || norm($0.album ?? "") == norm(song.album ?? "")) }
          guard !release.ambiguous, matches.count <= 1 else {
            issues.append(.init(song: song, reason: "专辑或录音无法唯一确定，未写入。", failed: false, stamp: stamp)); continue
          }
          guard let match = matches.first ?? (local != nil && Self.complete(song) ? song : nil) else {
            issues.append(.init(song: song, reason: "没有完全匹配的录音，未写入。", failed: false, stamp: stamp)); continue
          }
          let changed = try await Self.write(song, match: match, local: local, stamp: stamp, library: library)
          if changed { written += 1 } else { covered += 1 }
        } catch {
          if Task.isCancelled { break }
          issues.append(.init(song: song, reason: L10n.message(for: error), failed: true, stamp: stamp))
          do { try ScrapeFailure.allowFallback(error) } catch { throttled = true; break }
        }
      }
      if written > 0 { await library.indexLocalFiles() }
      status = Task.isCancelled ? "已取消" : throttled ? "服务限流，已停止处理" : total == 0 ? "资料库中没有本地文件" : "处理完成"
      running = false; task = nil
    }
  }
  func cancel() { if let task { status = "正在停止…"; task.cancel() } }

  private nonisolated static func localImage(_ url: URL?) async -> Data? {
    guard let url, url.isFileURL, url.lastPathComponent.lowercased() != "unknown_track.png",
      let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, (1...12_000_000).contains(size),
      let data = try? Data(contentsOf: url), let source = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetStatus(source) == .statusComplete,
      CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1] as CFDictionary) != nil else { return nil }
    return data
  }
  private static func write(_ song: Song, match: Song, local: Data?, stamp: String, library: Library) async throws -> Bool {
    try await ManualTagMatch().write(match, local: local) {
      guard let file = library.tagScrapeFile(song), library.indexedTagScrapeStamp(song, file: file) == stamp else { throw ScrapeError.changed }
      return file
    }
  }
  func apply(_ song: Song, candidate: Song, library: Library) async throws {
    guard let stamp = issues.first(where: { $0.id == song.id })?.stamp else { throw ScrapeError.changed }
    let local = await Self.localImage(library.artworkOverride(for: song) ?? song.artwork)
    // A manually chosen recording uses its catalog art unless an explicit artwork override exists.
    let preferred = library.artworkOverride(for: song) != nil || !ArtworkCatalog.isTrustedImage(candidate.artwork) ? local : nil
    let changed = try await Self.write(song, match: candidate, local: preferred, stamp: stamp, library: library)
    issues.removeAll { $0.id == song.id }
    if changed { written += 1; await library.indexLocalFiles() } else { covered += 1 }
  }
}

struct TagScrapeScreen: View {
  @EnvironmentObject private var library: Library
  @Environment(\.scenePhase) private var phase
  @StateObject private var job = TagScrapeJob()
  @State private var selected: ScrapeIssue?
  var body: some View {
    List {
      Section {
        if job.running {
          ProgressView(value: Double(job.processed), total: Double(max(1, job.total)))
          Button("取消处理", role: .cancel) { job.cancel() }
        } else {
          Button { job.start(library) } label: { Label("开始批量刮削", systemImage: "tag") }
        }
      } footer: { Text("仅在前台逐首处理本应用的 MP3、FLAC 和 AAC 音频（包括常规单音轨 M4A）。已有内嵌封面的文件不会改动；其余文件可写入封面、歌名、艺人和专辑。") }
      Section("处理结果") {
        LabeledContent("状态", value: job.status)
        LabeledContent("已检查", value: "\(job.processed) / \(job.total)")
        LabeledContent("已写入", value: "\(job.written)")
        LabeledContent("已有内嵌封面", value: "\(job.covered)")
        if job.excluded > 0 { LabeledContent("不在处理范围或重复", value: "\(job.excluded)") }
        LabeledContent("待匹配", value: "\(job.issues.filter { !$0.failed }.count)")
        LabeledContent("失败", value: "\(job.issues.filter(\.failed).count)")
      }
      if !job.issues.isEmpty {
        Section("手动匹配与重试") {
          ForEach(job.issues) { issue in
            Button { selected = issue } label: {
              VStack(alignment: .leading, spacing: 4) {
                Text(issue.song.title).foregroundStyle(.primary)
                Text(issue.reason).font(.caption).foregroundStyle(.secondary)
              }
            }.disabled(job.running)
          }
        }
      }
    }
    .navigationTitle("批量刮削本地音乐").navigationBarTitleDisplayMode(.inline)
    .onChange(of: phase) { if $0 != .active { job.cancel() } }
    .onDisappear { job.cancel() }
    .sheet(item: $selected) { issue in TagCandidatePicker(song: issue.song, job: job) }
  }
}

private struct TagCandidatePicker: View {
  let song: Song
  @ObservedObject var job: TagScrapeJob
  @EnvironmentObject private var library: Library
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @State private var query: String
  @State private var rows: [Song] = []
  @State private var message = ""
  @State private var busy = false
  @State private var task: Task<Void, Never>?
  @State private var chosen: Song?
  init(song: Song, job: TagScrapeJob) {
    self.song = song; self.job = job
    _query = State(initialValue: TagScrapeJob.query(song))
  }
  private func search() {
    guard !busy, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    rows = []; busy = true; message = "正在搜索…"
    task = Task {
      defer { busy = false }
      do {
        let results = try await ManualTagMatch().search(query)
        try Task.checkCancellation(); rows = results
        message = rows.isEmpty ? "没有找到候选，请修改关键词后重试。" : "选择正确的录音，再确认写入。"
      } catch { message = Task.isCancelled ? "已取消搜索。" : L10n.message(for: error) }
    }
  }
  private func apply(_ match: Song) {
    busy = true; message = "正在写入…"
    task = Task {
      defer { busy = false }
      do { try await job.apply(song, candidate: match, library: library); dismiss() }
      catch { message = Task.isCancelled ? "已取消写入。" : L10n.message(for: error) }
    }
  }
  var body: some View {
    NavigationStack {
      List {
        Section("本地文件") { Text(song.title); Text(song.url?.lastPathComponent ?? "").font(.caption).foregroundStyle(.secondary) }
        Section("搜索 Apple Music 或 QQ 音乐目录") {
          TextField("歌名、艺人或专辑", text: $query).submitLabel(.search).onSubmit(search).disabled(busy)
          Button("搜索候选", action: search).disabled(busy || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
        ForEach(rows) { row in
          Button { chosen = row } label: { VStack(alignment: .leading) {
            Text(row.title); Text([row.artist, row.album].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
          } }.disabled(busy)
        }
      }
      .navigationTitle("手动匹配").navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { task?.cancel(); dismiss() } } }
      .alert("写入这条录音的信息？", isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } }), presenting: chosen) { match in
        Button("写入") { apply(match) }; Button("取消", role: .cancel) {}
      } message: { match in Text([match.title, match.artist, match.album].compactMap { $0 }.joined(separator: " · ")) }
    }
    .onDisappear { task?.cancel() }
    .onChange(of: phase) { if $0 != .active { task?.cancel() } }
  }
}
#endif

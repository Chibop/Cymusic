import SwiftUI
import ImageIO

private struct ScrapeIssue: Identifiable {
  let song: Song
  let reason: String
  let failed: Bool
  let stamp: String?
  var id: String { song.id }
}

private enum ScrapeError: ChineseUIError {
  case changed, artwork, incomplete, writer(String)
  var errorDescription: String? {
    switch self {
    case .changed: return "文件已更改、已移除或不属于本应用，请重新检查。"
    case .artwork: return "没有可写入的有效封面。"
    case .incomplete: return "候选缺少歌名、艺人或专辑。"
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
    let page = try await PoolCatalog.search("\(key.title) \(key.artist)")
    let albums = page.albums.filter { AlbumCatalogKey($0.title, $0.subtitle) == key }
    guard let album = AlbumCatalog.unique(albums, for: key) else {
      return Release(tracks: [], ambiguous: !albums.isEmpty)
    }
    let songs = try await PoolCatalog.tracks(album).songs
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
      for song in songs {
        if Task.isCancelled { break }
        guard let file = library.tagScrapeFile(song), seen.insert(file.path).inserted else { excluded += 1; continue }
        if library.hasIndexedEmbeddedCover(song, file: file) { covered += 1; continue }
        let stamp = library.indexedTagScrapeStamp(song, file: file)
        status = song.title
        do {
          guard let stamp else { throw ScrapeError.changed }
          if let codec = library.tagScrapeCodec(song), !["MP3", "FLAC"].contains(codec) {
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
            catch { guard local != nil else { throw error }; release = Release(tracks: [], ambiguous: false) }
          } else {
            release = Release(tracks: try await PoolCatalog.searchSongs(Self.query(song)), ambiguous: false)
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
        }
      }
      if written > 0 { await library.indexLocalFiles() }
      status = Task.isCancelled ? "已取消" : total == 0 ? "资料库中没有本地文件" : "处理完成"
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
    guard complete(match), let album = match.album else { throw ScrapeError.incomplete }
    let data: Data
    if let local { data = local }
    else if let url = match.artwork, ArtworkCatalog.isAppleImage(url) {
      data = try await ArtworkCatalog.download(.init(id: 0, title: match.title, detail: match.artist, thumbnail: url))
    } else { throw ScrapeError.artwork }
    try Task.checkCancellation()
    guard let file = library.tagScrapeFile(song), library.indexedTagScrapeStamp(song, file: file) == stamp else { throw ScrapeError.changed }
    do { return try await EmbeddedTagWriter.write(file: file, cover: data, title: match.title, artist: match.artist, album: album) }
    catch let error as LocalizedError {
      if let detail = error.errorDescription { throw ScrapeError.writer(detail) }; throw error
    }
  }
  func apply(_ song: Song, candidate: Song, library: Library) async throws {
    guard let stamp = issues.first(where: { $0.id == song.id })?.stamp else { throw ScrapeError.changed }
    let local = await Self.localImage(library.artworkOverride(for: song) ?? song.artwork)
    // A manually chosen recording uses its catalog art unless an explicit artwork override exists.
    let preferred = library.artworkOverride(for: song) != nil || !ArtworkCatalog.isAppleImage(candidate.artwork) ? local : nil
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
      } footer: { Text("仅在前台逐首处理本应用的 MP3 和 FLAC 音频。已有内嵌封面的文件不会改动；其余文件可写入封面、歌名、艺人和专辑。") }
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
        let results = try await PoolCatalog.searchSongs(query)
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
        Section("搜索 Apple Music 目录") {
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

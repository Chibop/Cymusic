import SwiftUI

@MainActor struct AppleManualMatch: View {
    let song: Song
    @EnvironmentObject private var downloads: DownloadCenter
    @EnvironmentObject private var engine: SourceEngine
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var site = ""
    @State private var sites = [String]()
    @State private var rows = [Song]()
    @State private var status = ""
    @State private var choice: Song?
    private var lookup: [String] { [site, query.trimmingCharacters(in: .whitespacesAndNewlines)] }

    var body: some View {
        NavigationStack {
            List {
                Section("资料库中的歌曲") { Text(verbatim: song.title + " · " + song.artist) }
                TextField("搜索歌名或歌手", text: $query)
                Picker("站点", selection: $site) { ForEach(sites, id: \.self) { s in Text(ScopedSearchPlatform.name(s)).tag(s) } }
                if !status.isEmpty { Text(verbatim: status).foregroundStyle(.secondary) }
                ForEach(rows) { item in
                    Button { choice = item } label: {
                        VStack(alignment: .leading) {
                            Text(verbatim: item.title)
                            Text(verbatim: [item.artist, item.album, item.duration.map { String(format: "%d:%02d", Int($0)/60, Int($0)%60) }].compactMap { $0 }.joined(separator: " · ")).font(.caption)
                        }
                    }
                }
            }.navigationTitle("人工匹配").toolbar { Button("关闭") { dismiss() } }
            .task {
                var enabled = Set<String>()
                for script in engine.scripts {
                    if let caps = try? await engine.declaredDownloadPlatforms(for: script) {
                        let routes = downloads.appleDownloadRoutes
                        enabled.formUnion(caps.filter { routes == nil || routes?[script.id]?.contains($0) == true })
                    }
                }
                sites = ["tx", "wy", "kg", "kw", "mg"].filter(enabled.contains)
                site = sites.first ?? ""; query = song.title
                if sites.isEmpty { status = "请先在下载设置中启用支持搜索的站点" }
            }
            .task(id: lookup) {
                let term = lookup[1]; rows = []
                guard !site.isEmpty, !term.isEmpty else { return }
                status = "正在搜索…"
                do {
                    try await Task.sleep(nanoseconds: 400_000_000)
                    let results: [Song]
                    switch site {
                    case "tx": results = try await PoolCatalog.qq(term)
                    case "wy": results = try await PoolCatalog.netEase(term)
                    case "kg": results = try await PoolCatalog.kugou(term)
                    case "kw": results = try await PoolCatalog.kuwo(term)
                    default: results = try await PoolCatalog.migu(term)
                    }
                    try Task.checkCancellation(); rows = results; status = results.isEmpty ? "没有搜索结果，可修改关键词" : ""
                } catch { if !Task.isCancelled { status = L10n.message(for: error) } }
            }
            .alert(item: $choice) { candidate in
                Alert(title: Text("使用这个版本下载？"), message: Text(verbatim: candidate.title + " · " + candidate.artist), primaryButton: .default(Text("下载")) { downloads.enqueueApple([song], candidate: candidate); dismiss() }, secondaryButton: .cancel(Text("取消")))
            }
        }
    }
}

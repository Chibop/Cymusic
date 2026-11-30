import Foundation
import Combine

struct SourceScript: Codable, Identifiable {
    let id: String
    let name: String
    let text: String

    // Optional for stores created before capability indexing.
    var routes: [String: [String]]? = nil
    var exported: [String: String]? = nil

    var metadata: [String: String] {
        if let exported { return exported }
        guard let opening = text.range(of: "/*"), let closing = text[opening.upperBound...].range(of: "*/") else { return [:] }
        var values = [String: String]()
        for line in text[opening.upperBound..<closing.lowerBound].split(whereSeparator: \.isNewline) {
            let parts = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t*")).split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if parts.count == 2, parts[0].first == "@" { values[String(parts[0].dropFirst())] = String(parts[1]) }
        }
        return values
    }

    var executable: String {
        guard text.range(of: #"\bmodule\s*\.\s*exports\b"#, options: .regularExpression) != nil else { return text }
        return """
        (() => {
          const module = {exports:{}};
          const fetch = (url, options={}) => new Promise((resolve,reject) => {
            lx.request(url, options, (err,res,body) => {
              if(err) return reject(err);
              const text = typeof body === 'string' ? body : JSON.stringify(body);
              resolve({ok:res.statusCode>=200 && res.statusCode<300, status:res.statusCode,
                       text:async()=>text, json:async()=>JSON.parse(text)});
            });
          });
          (function(module,exports,require,fetch){
        \(text)
          })(module,module.exports,()=>undefined,fetch);
          if(typeof module.exports.getMusicUrl !== 'function') throw Error('缺少 getMusicUrl');
          lx.on(lx.EVENT_NAMES.request, async ({info}) => module.exports.getMusicUrl(info.musicInfo.title, info.musicInfo.artist, info.musicInfo.songmid, info.type));
          const metadata = {};
          for (const key of ['id','author','name','version','srcUrl']) {
            if (typeof module.exports[key] === 'string') metadata[key] = module.exports[key];
          }
          lx.send(lx.EVENT_NAMES.inited,{cyMetadata:metadata,sources:{tx:{type:'music',actions:['musicUrl'],qualitys:['128k','320k','flac']}}});
        })();
        """
    }
}

@MainActor final class SourceEngine: ObservableObject {
    enum Quality: String, Codable, CaseIterable {
        case low = "128k", standard = "320k", lossless = "flac"
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            guard let value = Self(rawValue: normalizedTier(try container.decode(String.self))) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown quality tier")
            }
            self = value
        }
    }
    // Lanyue MIT: official standard-quality endpoints only. Never substitute another site.
    static let lanyue = SourceScript(id: "builtin.lanyue", name: "蓝悦（内置）", text: #"""
        function request(url) {
          return new Promise((resolve,reject) => lx.request(url,{method:'get',timeout:8000},(e,r,b)=>{
            if(e || !r || r.statusCode !== 200) reject(Error('站点未提供可用地址'));
            else resolve(b);
          }));
        }
        lx.on(lx.EVENT_NAMES.request, async ({source,action,info}) => {
          if(action !== 'musicUrl' || info.type !== '128k') throw Error('不支持此音质');
          const m=info.musicInfo; let url;
          if(source==='kw') {
            if(!/^\d+$/.test(m.id)) throw Error('缺少酷我编号');
            url=String(await request('https://antiserver.kuwo.cn/anti.s?type=convert_url&format=mp3&response=url&rid=MUSIC_'+m.id)).trim();
          } else if(source==='kg') {
            if(!/^[a-f0-9]{32}$/i.test(m.hash)) throw Error('缺少酷狗哈希');
            let row=await request('https://m.kugou.com/app/i/getSongInfo.php?cmd=playInfo&hash='+m.hash);
            if(typeof row==='string') row=JSON.parse(row);
            if(row.error || row.is_free_part==1 || Number(row.timeLength)>0 && Number(row.timeLength)<60) throw Error('该歌曲仅供试听或不可用');
            url=row.url || row.play_url;
          }
          if(typeof url!=='string' || !/^https:\/\//i.test(url)) throw Error('站点未提供可用的 HTTPS 音频');
          return url;
        });
        const cap={type:'music',actions:['musicUrl'],qualitys:['128k']};
        lx.send(lx.EVENT_NAMES.inited,{sources:{kw:cap,kg:cap}});
        """#, routes: ["kg":["musicUrl"],"kw":["musicUrl"]])
    var destinationScripts: [SourceScript] { scripts + [Self.lanyue] }
    private struct Store: Codable { var scripts: [SourceScript]; var quality: Quality? }
    @Published private(set) var quality = Quality.low

    func setQuality(_ value: Quality) throws { try save(scripts, quality: value) }
    @Published private(set) var scripts: [SourceScript] = []
    @Published private(set) var statuses: [String: String] = [:]
    private var tests: [String: Task<Void, Never>] = [:]
    @Published private(set) var notice: String?
    // Process-local hints, never signed URLs. Exact metadata prevents reusing an
    // ID across versions, catalog edits or similarly titled tracks.
    private struct MatchKey: Hashable {
        let platform, id, title, artist: String
        let album, albumArtist, isrc: String?
        let duration: Double?
        init(_ song: Song) {
            platform = ProviderSession.platform(song); id = song.id; title = song.title; artist = song.artist
            album = song.album; albumArtist = song.albumArtist; isrc = song.isrc; duration = song.duration
        }
    }
    private var matches = [MatchKey: Song]()
    private var winners = [String: String]() // service -> last accepted script
    private var revision = 0
    private let store: URL
    let preload: URL?
    private let matcher: ((Song) async throws -> [Song])?

    init(store: URL? = nil, preload: URL? = Bundle.main.url(forResource: "user-api-preload", withExtension: "js"),
         matcher: ((Song) async throws -> [Song])? = nil) {
        self.matcher = matcher
        self.store = store ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Cymusic/providers.json")
        self.preload = preload
        do {
            if FileManager.default.fileExists(atPath: self.store.path) {
                let state = try JSONDecoder().decode(Store.self, from: Data(contentsOf: self.store))
                scripts = state.scripts
                quality = state.quality ?? .low
            }
        } catch { notice = L10n.message(for: error) }
    }

    // Restore only a fresh native store. Copy script text; do not evaluate it on launch.
    func restoreLegacy(_ values: [String: String]) throws {
        guard !FileManager.default.fileExists(atPath: store.path), let encoded = values["music.musicApi"] else { return }
        struct Entry: Decodable { let id: String; let name: String?; let script: String; let isSelected: Bool? }
        let entries = try JSONDecoder().decode([Entry].self, from: Data(encoded.utf8))
        var seen = Set<String>()
        let list = entries.compactMap { entry -> SourceScript? in
            guard !entry.script.isEmpty, seen.insert(entry.id).inserted else { return nil }
            return SourceScript(id: entry.id, name: entry.name ?? entry.id, text: entry.script)
        }
        try save(list)
    }

    func importScript(_ text: String, name: String) async throws {
        let item = SourceScript(id: UUID().uuidString, name: name, text: text)
        let session = ProviderSession(preload: preload)
        let metadata: [String: String]
        do { metadata = try await session.load(item) ?? item.metadata }
        catch { await session.close(); throw error }
        let routes = await session.routes
        await session.close()
        var list = scripts
        let index = list.firstIndex { $0.text == text || (metadata["id"]?.isEmpty == false && $0.exported?["id"] == metadata["id"]) }
        let installed = SourceScript(id: index.map { list[$0].id } ?? item.id, name: metadata["name"] ?? name, text: text, routes: routes, exported: metadata)
        if let index { list[index] = installed } else { list.append(installed) }
        try save(list)
        resetTest(installed.id)
    }

    func remove(_ item: SourceScript) throws {
        try save(scripts.filter { $0.id != item.id })
        resetTest(item.id)
    }

    private func resetTest(_ id: String) {
        revision += 1
        matches.removeAll(); winners.removeAll()
        tests.removeValue(forKey: id)?.cancel()
        statuses[id] = nil
    }

    func testAll() {
        for item in scripts where tests[item.id] == nil {
            statuses[item.id] = "测试中…"
            tests[item.id] = Task {
                let status: String
                do { try await check(item); status = "正常" }
                catch { status = L10n.message(for: error) }
                guard !Task.isCancelled else { return }
                statuses[item.id] = status
                tests[item.id] = nil
            }
        }
    }

    func check(_ item: SourceScript) async throws {
        let sample = Song(id: "004IArbh3ytHgR", title: "稻香", artist: "周杰伦", platform: "tx")
        _ = try await pooled(sample, scripts: [item], quality: .lossless, accept: Self.checkMedia)
    }

    private func save(_ scripts: [SourceScript], quality: Quality? = nil) throws {
        try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Store(scripts: scripts, quality: quality ?? self.quality)).write(to: store, options: .atomic)
        self.scripts = scripts
        if let quality { self.quality = quality }
        notice = nil
    }

    @TaskLocal nonisolated static var transferTier: String?
    typealias Media = (url: URL, match: Song, source: String, quality: String?)

    func resolve(_ song: Song) async throws -> URL { try await resolveMedia(song).url }

    func resolveMedia(_ song: Song) async throws -> Media {
        try await pooled(song, scripts: scripts, quality: quality, accept: Self.checkMedia)
    }

    // Use the real transfer as the acceptance test. A failed or corrupt download
    // can therefore fall through even after the server has sent a successful header.
    func downloadMedia(_ song: Song, save: @escaping (URL) async throws -> URL) async throws -> Media {
        try await pooled(song, scripts: scripts, quality: quality, accept: save)
    }

    func downloadBestMedia(_ song: Song, tier: String? = nil, manual: Bool = false, routes: [String: Set<String>]? = nil, save: @escaping (URL) async throws -> URL) async throws -> Media {
        try await pooled(song, scripts: scripts, quality: .lossless, best: true, tier: tier, manual: manual, routes: routes, accept: save)
    }

    /// Use only the ID of the verified match (never a fuzzy title-only lyric).
    nonisolated static func downloadLyrics(_ match: Song) async throws -> String? {
        if let text = match.lyrics, !text.isEmpty { return text }
        let service = ProviderSession.platform(match)
        if service == "tx" { return try await SourceCatalog.lyrics(match) }
        guard service == "wy", let id = Int64(match.id), id > 0 else { return nil }
        var parts = URLComponents(string: "https://music.163.com/api/song/lyric")!
        parts.queryItems = [URLQueryItem(name: "id", value: match.id), URLQueryItem(name: "lv", value: "1")]
        guard let url = parts.url else { return nil }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 10))
        try BulkHTTP.check(response)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let row = try JSONSerialization.jsonObject(with: data) as? SourceJSON else { return nil }
        return (row["lrc"] as? SourceJSON)?["lyric"] as? String
    }

    // Resource timeout is wall time; an inactivity timeout alone resets on each byte.
    private nonisolated static let probeNetwork: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 4
        return URLSession(configuration: configuration)
    }()

    nonisolated private static func checkMedia(_ url: URL) async throws -> URL {
        if url.isFileURL {
            guard FileManager.default.isReadableFile(atPath: url.path) else { throw URLError(.fileDoesNotExist) }
            return url
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (bytes, response) = try await probeNetwork.bytes(for: request)
        defer { bytes.task.cancel() }
        let mime = response.mimeType?.lowercased() ?? ""
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              !mime.contains("json"), !mime.contains("html"), !mime.contains("xml") else { throw URLError(.badServerResponse) }
        var prefix = Data()
        let transfer = bytes.task
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            for try await byte in bytes { prefix.append(byte); if prefix.count == 64 { break } }
        } onCancel: { transfer.cancel() }
        let text = String(decoding: prefix, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, !text.hasPrefix("<"), !text.hasPrefix("{"), !text.hasPrefix("["),
              !mime.hasPrefix("text/") || text.hasPrefix("#EXTM3U") else { throw SourceFailure("链接未返回音频") }
        if let tier = transferTier, tier == "flac" || tier == "flac24bit" {
            // STREAMINFO is the mandatory first block of a native FLAC stream.
            // Its packed source depth fits inside the bounded playback range probe.
            guard prefix.count >= 42, prefix.starts(with: Data("fLaC".utf8)), prefix[4] & 0x7f == 0,
                  prefix[5] == 0, prefix[6] == 0, prefix[7] == 34 else {
                throw SourceFailure("播放地址未返回可验证的 FLAC 音频")
            }
            let bits = 1 + Int(prefix[20] & 1) * 16 + Int(prefix[21] >> 4)
            guard tier != "flac24bit" || bits >= 24 else { throw SourceFailure("FLAC 位深与请求音质不符") }
        }
        return url
    }

    private func pooled(_ song: Song, scripts installed: [SourceScript], quality: Quality, best: Bool = false, tier: String? = nil, manual: Bool = false,
                        routes: [String: Set<String>]? = nil,
                        accept: @escaping (URL) async throws -> URL) async throws -> Media {
        try Task.checkCancellation()
        let pin = song.searchScriptID
        let tier = tier.map(normalizedTier)
        let requestedQuality = song.requestedQuality.map(normalizedTier)
        let native = ProviderSession.platform(song)
        if !manual && song.metadataProvider == LanyueCatalog.providerID && (pin == nil || requestedQuality == nil) {
            throw SourceFailure("请选择播放音源和音质")
        }
        if requestedQuality != nil && (pin?.isEmpty != false || native.isEmpty) { throw SourceFailure("指定音质需要选择音源和平台") }
        func permits(_ id: String, _ platform: String) -> Bool {
            (pin == nil || (pin == id && native == platform)) && (routes == nil || routes?[id]?.contains(platform) == true)
        }
        let installed = pin == Self.lanyue.id ? installed + [Self.lanyue] : installed
        if let pin, !installed.contains(where: { $0.id == pin }) { throw SourceFailure("搜索结果的音源已移除") }
        let scripts = installed.filter { item in
            (pin == nil || item.id == pin) && (routes == nil || routes?[item.id]?.isEmpty == false)
        }
        if routes != nil && scripts.isEmpty { throw SourceFailure("没有已选择的可用下载音源") }
        let key = MatchKey(song), version = revision
        var last: Error = SourceFailure(scripts.isEmpty ? "请先导入音源" : "没有可用的匹配音源")
        func direct() async throws -> Media? {
            guard !manual, tier == nil, pin == nil, routes == nil, let url = song.url, url.isFileURL || ProviderSession.webURL(url.absoluteString) != nil else { return nil }
            do {
                let accepted = try await accept(url)
                try Task.checkCancellation()
                return (accepted, song, song.audioSource ?? (url.isFileURL ? "本地文件" : "直连"), song.quality)
            }
            catch { try BulkHTTP.current?.check(); try Task.checkCancellation(); last = error; return nil }
        }
        if !best || scripts.isEmpty || song.url?.isFileURL == true, let media = try await direct() { return media }
        guard !scripts.isEmpty else { throw last }
        var sessions = [String: ProviderSession](), failed = Set<String>(), seen = Set<[String]>()
        func load(_ item: SourceScript) async throws -> ProviderSession? {
            try Task.checkCancellation()
            if let session = sessions[item.id] { return session }
            guard !failed.contains(item.id) else { return nil }
            let session = ProviderSession(preload: preload)
            do { _ = try await session.load(item); try BulkHTTP.current?.check(); sessions[item.id] = session; return session }
            catch { await session.close(); try BulkHTTP.current?.check(); try Task.checkCancellation(); failed.insert(item.id); last = error; return nil }
        }
        func attempt(_ candidate: Song, exact: String? = nil) async throws -> Media? {
            guard seen.insert([ProviderSession.platform(candidate), candidate.id, exact ?? ""]).inserted else { return nil }
            let platform = ProviderSession.platform(candidate)
            let compatible = scripts.filter { permits($0.id, platform) && ($0.routes?[platform]?.contains("musicUrl") ?? ($0.routes == nil)) }
            let winner = winners[platform]
            for item in compatible.filter({ $0.id == winner }) + compatible.filter({ $0.id != winner }) {
                try Task.checkCancellation()
                guard let session = try await load(item) else { continue }
                for level in await session.qualities(for: candidate, preferred: quality, best: best || requestedQuality != nil) where (exact == nil || level == exact) && (requestedQuality == nil || level == requestedQuality) {
                    do {
                        try await BulkHTTP.current?.pace()
                        DownloadTrace.current?.note("脚本 #\((installed.firstIndex { $0.id == item.id } ?? 0) + 1) · \(DownloadTrace.site(platform)) · \(DownloadTrace.tier(level)) · 请求播放地址")
                        let url = try await session.requestURL(candidate, quality: level)
                        DownloadTrace.current?.note("取得地址，尝试下载")
                        try BulkHTTP.current?.check()
                        try Task.checkCancellation()
                        let accepted = try await Self.$transferTier.withValue(level) { try await accept(url) }
                        try Task.checkCancellation()
                        if version == revision {
                            winners[platform] = item.id
                            if MatchKey(candidate) != key {
                                if matches.count >= 256, matches[key] == nil, let victim = matches.keys.first { matches.removeValue(forKey: victim) }
                                var identity = candidate
                                identity.url = nil; identity.artwork = nil; identity.lyrics = nil
                                matches[key] = identity
                            }
                        }
                        return (accepted, candidate, item.name, level)
                    } catch { DownloadTrace.current?.note("本次尝试失败 · " + DownloadTrace.reason(error)); try BulkHTTP.current?.check(); try Task.checkCancellation(); last = error }
                }
            }
            return nil
        }
        func discover() async throws -> [Song] {
            var found = [Song]()
            for item in scripts where item.routes?.values.contains(where: { $0.contains("search") }) ?? true {
                guard let session = try await load(item) else { continue }
                for platform in await session.searchPlatforms where permits(item.id, platform) {
                    do { try await BulkHTTP.current?.pace(); found += try await session.search(song, platform: platform) }
                    catch { last = error }
                    try Task.checkCancellation(); try BulkHTTP.current?.check()
                }
            }
            do {
                if let matcher, routes == nil { found += try await matcher(song) }
                else {
                    // Serial catalog lookups for bulk jobs, not PoolMatcher’s parallel fan-out.
                    let personalLibrary = song.platform == "apple-library" || song.platform == "apple"
                    let sites = personalLibrary ? ["tx", "wy", "kg", "mg", "kw"] : ["tx", "wy"]
                    for service in sites where scripts.contains(where: { permits($0.id, service) && ($0.routes?[service]?.contains("musicUrl") ?? ($0.routes == nil)) }) {
                        DownloadTrace.current?.note("匹配站点 \(DownloadTrace.site(service))")
                        if found.contains(where: { $0.platform == service }) { continue }
                        try await BulkHTTP.current?.pace()
                        do {
                            let query = "\(song.title) \(song.artist)"
                            let native: [Song]
                            switch service {
                            case "kg": native = try await PoolCatalog.kugou(query)
                            case "mg": native = try await PoolCatalog.migu(song.title)
                            case "kw": native = try await PoolCatalog.kuwo(query)
                            case "tx": native = try await PoolCatalog.qq(query)
                            default: native = try await PoolCatalog.netEase(query)
                            }
                            if let match = PoolMatcher.match(song, in: native.filter { $0.platform == service }) { found.append(match) }
                        }
                        catch { DownloadTrace.current?.note("目录查询失败 · " + DownloadTrace.reason(error)); last = error }
                        try Task.checkCancellation(); try BulkHTTP.current?.check()
                    }
                }
            } catch { last = error }
            try Task.checkCancellation(); try BulkHTTP.current?.check()
            DownloadTrace.current?.note("匹配结果 \(found.count) 首")
            return found
        }
        func run() async throws -> Media {
            if pin != nil {
                if let result = try await attempt(song, exact: tier) { return result }
                throw last
            }
            if best {
                let levels = tier.map { [$0] } ?? ProviderSession.bestLevels
                if manual {
                    for level in levels { if let media = try await attempt(song, exact: level) { return media } }
                    throw last
                }
                var candidates = [song] + [matches[key]].compactMap { $0 }
                var discovered = false
                // Work down a single quality ladder across all matched catalogs
                // and scripts. Never repeat metadata searches at lower tiers.
                for level in levels {
                    for candidate in candidates { if let media = try await attempt(candidate, exact: level) { return media } }
                    if !discovered {
                        discovered = true
                        let extra = try await discover()
                        candidates += extra
                        for candidate in extra { if let media = try await attempt(candidate, exact: level) { return media } }
                    }
                }
                if let media = try await direct() { return media }
                throw last
            }
            if let result = try await attempt(song) { return result }
            if let remembered = matches[key] {
                if let result = try await attempt(remembered) { return result }
                if matches[key] == remembered { matches[key] = nil }
            }
            for item in scripts where item.routes?.values.contains(where: { $0.contains("search") }) ?? true {
                guard let session = try await load(item) else { continue }
                for platform in await session.searchPlatforms {
                    let hits: [Song]
                    do { hits = try await session.search(song, platform: platform) }
                    catch { try BulkHTTP.current?.check(); try Task.checkCancellation(); last = error; continue }
                    for hit in hits { if let result = try await attempt(hit) { return result } }
                }
            }
            try Task.checkCancellation()
            let candidates: [Song]
            if let matcher { candidates = try await matcher(song) }
            else {
                let services = Set(["tx", "wy"].filter { service in scripts.contains {
                    $0.routes?[service]?.contains("musicUrl") ?? ($0.routes == nil)
                } })
                candidates = try await PoolMatcher.candidates(for: song, services: services)
            }
            for match in candidates { if let result = try await attempt(match) { return result } }
            throw last
        }
        do {
            let result = try await run()
            for session in sessions.values { await session.close() }
            try Task.checkCancellation()
            return result
        } catch { for session in sessions.values { await session.close() }; throw error }
    }
}

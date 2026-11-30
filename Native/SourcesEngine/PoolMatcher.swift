import Foundation

enum PoolMatcher {
    static func candidates(for song: Song, services: Set<String> = ["tx", "wy"]) async throws -> [Song] {
        try Task.checkCancellation()
        guard !services.isEmpty else { return [] }
        let query = [song.title, song.artist].joined(separator: " ")
        switch song.platform?.lowercased() {
        case "tx", "qq":
            guard !song.id.isEmpty else { return [] }
            var native = song
            native.platform = "tx"
            return [native]
        case "wy":
            guard let id = Int64(song.id), id > 0 else { return [] }
            let qq = services.contains("tx") ? try? await PoolCatalog.qq(query) : nil
            try Task.checkCancellation()
            return [song] + [match(song, in: qq ?? [])].compactMap { $0 }
        default:
            guard !key(song.title).isEmpty, !key(song.artist).isEmpty else { return [] }
            async let qq = services.contains("tx") ? try? PoolCatalog.qq(query) : nil
            async let wy = services.contains("wy") ? try? PoolCatalog.netEase(query) : nil
            let pools = await (qq, wy)
            try Task.checkCancellation()
            guard pools.0 != nil || pools.1 != nil else { throw URLError(.cannotLoadFromNetwork) }
            return [match(song, in: pools.0 ?? []), match(song, in: pools.1 ?? [])].compactMap { $0 }
        }
    }

    // Preserve version words, featured artists, digits and word boundaries.
    private static func key(_ text: String?) -> String {
        guard let text else { return "" }
        let folded = text.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let simplified = folded.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? folded
        return simplified.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func titleKey(_ text: String) -> String {
        // CJK catalog typography can insert whitespace between adjacent Han characters.
        let compact = text.replacingOccurrences(of: #"(?<=\p{Han})\s+(?=\p{Han})"#, with: "", options: .regularExpression)
        return key(compact)
    }

    private static func albumVersions(_ album: String) -> Set<String> {
        let words = Set(album.split(separator: " ").map(String.init))
        let qualifiers = words.intersection(["live", "acoustic", "instrumental", "karaoke", "remix", "demo", "remastered", "remaster", "mono", "sped", "slowed", "rerecorded", "unplugged"])
        return qualifiers.union(["演唱会", "现场", "伴奏", "纯音乐", "重制", "混音"].filter { album.contains($0) })
    }

    // Select at most one ID per service. An exact album or ISRC can resolve a tie.
    static func match(_ source: Song, in rows: [Song]) -> Song? {
        let title = titleKey(source.title), artist = key(source.artist), album = key(source.album), isrc = key(source.isrc)
        guard !title.isEmpty, !artist.isEmpty else { return nil }
        let versions = albumVersions(album)
        var best: Song?, bestRank = -1, ambiguous = false
        var rejected = [String: Int]()
        func reject(_ reason: String) { rejected[reason, default: 0] += 1 }
        for candidate in rows {
            guard !candidate.id.isEmpty else { reject("缺少编号"); continue }
            guard titleKey(candidate.title) == title else { reject("歌名不同"); continue }
            guard key(candidate.artist) == artist else { reject("歌手不同"); continue }
            let otherAlbum = key(candidate.album), otherISRC = key(candidate.isrc)
            guard versions == albumVersions(otherAlbum) else { reject("录音版本不同"); continue }
            let sameAlbum = !album.isEmpty && album == otherAlbum
            let sameISRC = !isrc.isEmpty && isrc == otherISRC
            if !isrc.isEmpty && !otherISRC.isEmpty && !sameISRC { reject("ISRC 不同"); continue }
            if let a = source.duration, let b = candidate.duration, a > 0, b > 0 {
                guard abs(a - b) <= min(3, 0.02 * a) else { reject("时长不同"); continue }
            } else if !sameISRC && !sameAlbum { reject("缺时长且无同专辑或 ISRC 佐证"); continue }
            let rank = (sameISRC ? 2 : 0) + (sameAlbum ? 1 : 0)
            if rank > bestRank {
                best = candidate
                bestRank = rank
                ambiguous = false
            } else if rank == bestRank && best?.id != candidate.id { ambiguous = true }
        }
        if let trace = DownloadTrace.current {
            let reasons = rejected.keys.sorted().map { "\($0) \(rejected[$0]!)" }.joined(separator: "、")
            let outcome = ambiguous ? "多个编号无法区分" : (best == nil ? "无匹配" : "已选定站内编号")
            trace.note("候选 \(rows.count) 首 · \(outcome)" + (reasons.isEmpty ? "" : " · 排除：" + reasons))
        }
        return ambiguous ? nil : best
    }
}

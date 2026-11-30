import Foundation
import Darwin
import AudioToolbox
import ImageIO

/// Adds an embedded front cover without remuxing or re-encoding the recording.
enum EmbeddedTagWriter {
    private enum Failure: String, LocalizedError {
        case unsupported = "暂不支持此音频或标签格式"
        case invalid = "音频或标签数据无效"
        case image = "封面须为有效的 JPEG 或 PNG 图片"
        case changed = "文件已更改，请重试"
        var errorDescription: String? { rawValue }
    }

    static func write(file: URL, cover: Data, title: String, artist: String, album: String) async throws -> Bool {
        try Task.checkCancellation()
        return try await worker.write(file, cover, [title, artist, album])
    }

    static func edit(file: URL, changes: [String: String]) async throws {
        try Task.checkCancellation()
        let allowed: Set<String> = ["TITLE", "ARTIST", "ALBUM", "ALBUMARTIST", "TRACKNUMBER", "DISCNUMBER"]
        guard !changes.isEmpty, Set(changes.keys).isSubset(of: allowed) else { throw Failure.unsupported }
        try await editWorker.write(file, changes)
    }

    private static let editWorker = EditWorker()
    private actor EditWorker {
        func write(_ file: URL, _ changes: [String: String]) throws {
            guard file.isFileURL else { throw Failure.unsupported }
            var coordinationError: NSError?
            var result: Result<Void, Error>?
            NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: &coordinationError) { url in
                result = Result { try EmbeddedTagWriter.editUpdate(url, changes) }
            }
            if let result { try result.get(); return }
            throw coordinationError ?? Failure.changed as NSError
        }
    }

    private static let worker = Worker()
    private actor Worker {
        func write(_ file: URL, _ cover: Data, _ values: [String]) throws -> Bool {
            guard file.isFileURL else { throw Failure.unsupported }
            var coordinationError: NSError?
            var result: Result<Bool, Error>?
            NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: &coordinationError) { url in
                result = Result { try EmbeddedTagWriter.update(url, cover, values) }
            }
            if let result { return try result.get() }
            throw coordinationError ?? Failure.changed as NSError
        }
    }

    private static let metadataLimit = 32 * 1024 * 1024
    private static let chunk = 1024 * 1024

    private struct Stamp: Equatable {
        let device: dev_t, inode: ino_t, size: off_t, seconds: Int, nanos: Int, changeSeconds: Int, changeNanos: Int
        init(_ url: URL) throws {
            var s = stat()
            guard lstat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1 else { throw Failure.unsupported }
            device = s.st_dev; inode = s.st_ino; size = s.st_size
            seconds = s.st_mtimespec.tv_sec; nanos = s.st_mtimespec.tv_nsec
            changeSeconds = s.st_ctimespec.tv_sec; changeNanos = s.st_ctimespec.tv_nsec
        }
    }

    private struct Picture {
        let bytes: Data, mime: String, width: Int, height: Int
        init(_ bytes: Data) throws {
            guard bytes.count < 16_000_000,
                  let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let type = CGImageSourceGetType(source) as String?, ["public.jpeg", "public.png"].contains(type),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
                  w > 0, h > 0, w <= 32_768, h <= 32_768, w * h <= 40_000_000,
                  CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw Failure.image }
            self.bytes = bytes; mime = type == "public.jpeg" ? "image/jpeg" : "image/png"; width = w; height = h
        }
    }

    private static func read(_ handle: FileHandle, _ count: Int) throws -> Data {
        if count == 0 { return Data() }
        guard let d = try handle.read(upToCount: count), d.count == count else { throw Failure.invalid }
        return d
    }

    private static func checkAudio(_ url: URL, _ type: AudioFileTypeID) throws {
        var audio: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, type, &audio) == noErr, let audio else { throw Failure.invalid }
        defer { AudioFileClose(audio) }
        var count: UInt64 = 0, length = UInt32(MemoryLayout<UInt64>.size)
        guard AudioFileGetProperty(audio, kAudioFilePropertyAudioDataPacketCount, &length, &count) == noErr, count > 0 else { throw Failure.invalid }
    }

    private static func update(_ url: URL, _ cover: Data, _ values: [String]) throws -> Bool {
        try Task.checkCancellation()
        let before = try Stamp(url)
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let magic = try read(input, 4)
        let flac = magic == Data("fLaC".utf8)
        let type = flac ? kAudioFileFLACType : kAudioFileMP3Type
        try input.seek(toOffset: 0)
        let prefix: Data?
        if flac { prefix = try flacPrefix(input, cover, values) }
        else { prefix = try mp3Prefix(input, cover, values, before.size) }
        guard let prefix else { return false }
        let payload = try input.offset()
        try checkAudio(url, type)
        let staging = url.deletingLastPathComponent().appendingPathComponent(".cymusic-\(UUID().uuidString).\(flac ? "flac" : "mp3")")
        try prefix.write(to: staging, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: staging) }
        let output = try FileHandle(forUpdating: staging)
        defer { try? output.close() }
        try output.seekToEnd()
        var remaining = before.size - Int64(payload)
        guard remaining > 0 else { throw Failure.invalid }
        while remaining > 0 {
            try Task.checkCancellation()
            let bytes = try read(input, min(chunk, Int(remaining)))
            try output.write(contentsOf: bytes)
            remaining -= Int64(bytes.count)
        }
        try output.synchronize()
        try output.seek(toOffset: 0)
        guard try read(output, prefix.count) == prefix else { throw Failure.invalid }
        try input.seek(toOffset: payload)
        while let bytes = try input.read(upToCount: chunk), !bytes.isEmpty {
            try Task.checkCancellation()
            guard try read(output, bytes.count) == bytes else { throw Failure.changed }
        }
        guard try output.offset() == output.seekToEnd() else { throw Failure.changed }
        try checkAudio(staging, type)
        try Task.checkCancellation()
        guard try Stamp(url) == before else { throw Failure.changed }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: staging)
        return true
    }

    // Text-only metadata edits use a separate path so artwork saves retain their existing behavior.
    private static func editUpdate(_ url: URL, _ changes: [String: String]) throws {
        try Task.checkCancellation()
        let stamp = try Stamp(url)
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let magic = try read(input, 4), flac = magic == Data("fLaC".utf8)
        try input.seek(toOffset: 0)
        let prefix: Data
        if flac { prefix = try editFlac(input, changes) }
        else { prefix = try editMP3(input, changes, stamp.size) }
        let offset = try input.offset()
        try checkAudio(url, flac ? kAudioFileFLACType : kAudioFileMP3Type)
        let staging = url.deletingLastPathComponent().appendingPathComponent(".cymusic-edit-\(UUID().uuidString).\(flac ? "flac" : "mp3")")
        try prefix.write(to: staging, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: staging) }
        let output = try FileHandle(forUpdating: staging); defer { try? output.close() }
        try output.seekToEnd(); var left = stamp.size - Int64(offset)
        guard left > 0 else { throw Failure.invalid }
        while left > 0 { try Task.checkCancellation(); let bytes = try read(input, min(chunk, Int(left))); try output.write(contentsOf: bytes); left -= Int64(bytes.count) }
        try output.synchronize(); try checkAudio(staging, flac ? kAudioFileFLACType : kAudioFileMP3Type)
        try Task.checkCancellation(); guard try Stamp(url) == stamp else { throw Failure.changed }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: staging)
    }

    private static let frameMap = ["TITLE":"TIT2", "ARTIST":"TPE1", "ALBUM":"TALB", "ALBUMARTIST":"TPE2", "TRACKNUMBER":"TRCK", "DISCNUMBER":"TPOS"]
    private static func editMP3(_ input: FileHandle, _ changes: [String:String], _ size: Int64) throws -> Data {
        let header = try read(input, 10); var version = 4, frames = Data(), offset: UInt64 = 0
        let changedIDs = Set(changes.keys.compactMap { frameMap[$0] })
        if header.starts(with: "ID3".utf8) {
            version = Int(header[3]); guard [3,4].contains(version), header[4] == 0, header[5] == 0 else { throw Failure.unsupported }
            let n = try number(header[6..<10], 7); guard n <= metadataLimit else { throw Failure.unsupported }
            let body = try read(input,n); var i = 0
            while i < n && body[i] != 0 {
                guard n-i >= 10 else { throw Failure.invalid }
                let raw = String(decoding: body[i..<i+4], as: UTF8.self), len = try number(body[i+4..<i+8],version == 4 ? 7:8)
                guard raw.utf8.count == 4, len >= 1, len <= n-i-10, body[i+8] == 0 else { throw Failure.unsupported }
                guard !["CHAP","CTOC","ASPI","SEEK","RBUF","SIGN"].contains(raw) else { throw Failure.unsupported }
                guard body[i..<i+4].allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else { throw Failure.invalid }
                if !changedIDs.contains(raw) { frames.append(body[i..<i+10+len]) }
                i += 10+len
            }
            guard body[i...].allSatisfy({$0 == 0}) else { throw Failure.invalid }
            offset = UInt64(10+n)
        }
        try input.seek(toOffset: offset); let sync = try read(input,4)
        guard sync[0] == 255, sync[1] & 0xe6 == 0xe2, sync[1] & 0x18 != 8 else { throw Failure.unsupported }
        if size >= 128 { try input.seek(toOffset: UInt64(size-128)); if try read(input,3) == Data("TAG".utf8) { throw Failure.unsupported } }
        if size >= 32 { try input.seek(toOffset: UInt64(size-32)); if try read(input,8) == Data("APETAGEX".utf8) { throw Failure.unsupported } }
        for (key,id) in frameMap.sorted(by: {$0.key < $1.key}) {
            guard let value = changes[key], !value.isEmpty else { continue }
            let utf = try text(value), content: Data = version == 4 ? Data([3])+utf : Data([1,255,254])+Data(value.utf16.flatMap{[UInt8(truncatingIfNeeded:$0),UInt8($0 >> 8)]})
            frames.append(contentsOf:id.utf8); frames.append(packed(content.count,bits:version == 4 ? 7:8)); frames.append(contentsOf:[0,0]); frames.append(content)
        }
        guard frames.count <= metadataLimit else { throw Failure.unsupported }
        try input.seek(toOffset:offset)
        return Data("ID3".utf8)+Data([UInt8(version),0,0])+packed(frames.count,bits:7)+frames
    }

    private static func editFlac(_ input: FileHandle, _ changes: [String:String]) throws -> Data {
        var prefix = try read(input,4), last = false, found = false, lastIndex = 4
        while !last {
            let h = try read(input,4), kind = h[0]&127, n = try number(h[1...]); guard kind < 127, prefix.count+n <= metadataLimit else { throw Failure.invalid }
            var data = try read(input,n); last = h[0]&128 != 0
            guard (kind == 0) == (prefix.count == 4), kind != 0 || n == 34 else { throw Failure.invalid }
            lastIndex = prefix.count
            if kind == 4 { guard !found else { throw Failure.invalid }; found = true; data = try editVorbis(data,changes) }
            guard data.count < 1<<24, prefix.count + data.count + 4 <= metadataLimit else { throw Failure.unsupported }
            prefix.append((last ? 0x80:0)|kind); prefix.append(packed(data.count,3)); prefix.append(data)
        }
        if !found && changes.values.contains(where: { !$0.isEmpty }) {
            let block = try editVorbis(Data(repeating: 0, count: 8), changes)
            guard prefix.count + block.count + 4 <= metadataLimit else { throw Failure.unsupported }
            prefix[lastIndex] &= 0x7f
            prefix.append(0x84); prefix.append(packed(block.count, 3)); prefix.append(block)
        }
        return prefix
    }

    private static func editVorbis(_ data: Data, _ changes: [String:String]) throws -> Data {
        var i=0
        func integer() throws -> Int { guard data.count-i >= 4 else { throw Failure.invalid }; defer{i += 4}; return try number(Data(data[i..<i+4].reversed())) }
        func field() throws -> Data { let n=try integer(); guard n <= data.count-i else { throw Failure.invalid }; defer{i += n}; return data[i..<i+n] }
        let vendor = try field(), count = try integer(); guard count <= (data.count-i)/4 else { throw Failure.invalid }
        let keys = Set(changes.keys), names = Set(["TITLE","ARTIST","ALBUM","ALBUMARTIST","TRACKNUMBER","DISCNUMBER"])
        var kept=[Data]()
        for _ in 0..<count { let item=try field(); if let eq=item.firstIndex(of:61), names.contains(String(decoding:item[..<eq],as:UTF8.self).uppercased()) { let k=String(decoding:item[..<eq],as:UTF8.self).uppercased(); if keys.contains(k) { continue } }; kept.append(Data(item)) }
        guard i == data.count else { throw Failure.invalid }
        for k in keys.sorted() where !(changes[k] ?? "").isEmpty { let v=try text(changes[k]!); kept.append(Data((k+"=").utf8)+v) }
        var out=Data(); func put(_ d:Data){out.append(contentsOf: packed(d.count).reversed());out.append(d)}
        put(Data(vendor)); out.append(contentsOf: packed(kept.count).reversed()); for item in kept {put(item)}; return out
    }

    private static func number(_ bytes: Data, _ bits: Int = 8) throws -> Int {
        guard bytes.count <= 4, bits == 8 || bytes.allSatisfy({ $0 < 128 }) else { throw Failure.invalid }
        return bytes.reduce(0) { ($0 << bits) | Int($1) }
    }

    private static func packed(_ n: Int, _ count: Int = 4, bits: Int = 8) -> Data {
        Data((0..<count).reversed().map { UInt8((n >> ($0 * bits)) & ((1 << bits) - 1)) })
    }

    private static func text(_ value: String) throws -> Data {
        guard value.utf8.count <= 64 * 1024, !value.contains("\0") else { throw Failure.invalid }
        return Data(value.utf8)
    }

    private static func mp3Prefix(_ input: FileHandle, _ cover: Data, _ values: [String], _ size: Int64) throws -> Data? {
        let header = try read(input, 10)
        var version = 4, frames = Data(), present = Set<String>(), payload: UInt64 = 0
        if header.starts(with: "ID3".utf8) {
            version = Int(header[3])
            guard [3, 4].contains(version), header[4] == 0, header[5] == 0 else { throw Failure.unsupported }
            let length = try number(header[6..<10], 7)
            guard length <= metadataLimit else { throw Failure.unsupported }
            let body = try read(input, length)
            var i = 0
            while i < length, body[i] != 0 {
                guard length - i >= 10 else { throw Failure.invalid }
                let name = body[i..<i+4]
                guard name.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else { throw Failure.invalid }
                let id = String(decoding: name, as: UTF8.self)
                // Offset-bearing frames and tags that request discard-on-alteration need special handling.
                guard !["CHAP", "CTOC", "ASPI", "SEEK", "RBUF", "SIGN"].contains(id), body[i+8] == 0 else { throw Failure.unsupported }
                let n = try number(body[i+4..<i+8], version == 4 ? 7 : 8)
                guard n > 0, n <= length-i-10 else { throw Failure.invalid }
                present.insert(id)
                i += 10+n
            }
            guard body[i...].allSatisfy({ $0 == 0 }) else { throw Failure.invalid }
            frames.append(body.prefix(i)); payload = UInt64(10+length)
        }
        try input.seek(toOffset: payload)
        let sync = try read(input, 4)
        guard sync[0] == 255, sync[1] & 0xe6 == 0xe2, sync[1] & 0x18 != 8 else { throw Failure.unsupported }
        var trailer = size
        if size >= 128 {
            try input.seek(toOffset: UInt64(size-128))
            let legacy = try read(input, 128)
            if legacy.starts(with: "TAG".utf8) {
                trailer -= 128
                for (i, key) in ["TIT2", "TPE1", "TALB"].enumerated() {
                    let start = 3 + i * 30
                    if legacy[start..<start+30].contains(where: { $0 != 0 && $0 != 32 }) { present.insert(key) }
                }
            }
        }
        if trailer >= 32 {
            try input.seek(toOffset: UInt64(trailer-32))
            if try read(input, 8) == Data("APETAGEX".utf8) { throw Failure.unsupported }
        }
        try input.seek(toOffset: payload)
        if present.contains("APIC") { return nil }
        let picture = try Picture(cover)
        func appendFrame(_ id: String, _ bytes: Data) {
            frames.append(contentsOf: id.utf8); frames.append(packed(bytes.count, bits: version == 4 ? 7 : 8))
            frames.append(contentsOf: [0, 0]); frames.append(bytes)
        }
        for (id, value) in zip(["TIT2", "TPE1", "TALB"], values) where !present.contains(id) && !value.isEmpty {
            let utf8 = try text(value)
            if version == 4 { appendFrame(id, Data([3]) + utf8) }
            else { appendFrame(id, Data([1, 255, 254]) + Data(value.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] })) }
        }
        appendFrame("APIC", Data([0]) + Data(picture.mime.utf8) + Data([0, 3, 0]) + picture.bytes)
        guard frames.count <= metadataLimit else { throw Failure.unsupported }
        return Data("ID3".utf8) + Data([UInt8(version), 0, 0]) + packed(frames.count, bits: 7) + frames
    }

    private static func flacPrefix(_ input: FileHandle, _ cover: Data, _ values: [String]) throws -> Data? {
        var prefix = try read(input, 4), hasComments = false, last = false
        func block(_ type: UInt8, _ bytes: Data) throws {
            guard bytes.count < 1<<24, prefix.count + bytes.count + 4 <= metadataLimit else { throw Failure.unsupported }
            prefix.append(type); prefix.append(packed(bytes.count, 3)); prefix.append(bytes)
        }
        while !last {
            let header = try read(input, 4), kind = header[0] & 127
            let n = try number(header[1...])
            guard kind < 127, prefix.count + n <= metadataLimit, (kind == 0) == (prefix.count == 4), kind != 0 || n == 34 else { throw Failure.invalid }
            var bytes = try read(input, n)
            last = header[0] & 128 != 0
            if kind == 6 { return nil }
            if kind == 4 {
                guard !hasComments else { throw Failure.invalid }
                hasComments = true
                guard let updated = try comments(bytes, values) else { return nil }
                bytes = updated
            }
            try block(kind, bytes)
        }
        if !hasComments {
            let empty = Data(repeating: 0, count: 8)
            if let added = try comments(empty, values) { try block(4, added) }
        }
        let picture = try Picture(cover)
        var data = packed(3) + packed(picture.mime.utf8.count) + Data(picture.mime.utf8) + packed(0)
        for field in [picture.width, picture.height, 0, 0, picture.bytes.count] { data.append(packed(field)) }
        data.append(picture.bytes)
        try block(0x86, data)
        return prefix
    }

    private static func comments(_ data: Data, _ values: [String]) throws -> Data? {
        var cursor = 0
        func integer() throws -> Int {
            guard data.count-cursor >= 4 else { throw Failure.invalid }
            defer { cursor += 4 }
            return try number(Data(data[cursor..<cursor+4].reversed()))
        }
        func field() throws -> Data.SubSequence {
            let length = try integer()
            guard length <= data.count-cursor else { throw Failure.invalid }
            defer { cursor += length }
            return data[cursor..<cursor+length]
        }
        _ = try field() // Retain original vendor and raw comment bytes.
        let countOffset = cursor, count = try integer()
        guard count <= (data.count-cursor)/4 else { throw Failure.invalid }
        var present = Set<String>()
        for _ in 0..<count {
            let entry = try field()
            if let equals = entry.firstIndex(of: 61) {
                let key = String(decoding: entry[..<equals], as: UTF8.self).uppercased()
                if ["METADATA_BLOCK_PICTURE", "COVERART"].contains(key) { return nil }
                if ["TITLE", "ARTIST", "ALBUM"].contains(key) { present.insert(key) }
            }
        }
        guard cursor == data.count else { throw Failure.invalid }
        var updated = data, total = count
        for (key, value) in zip(["TITLE", "ARTIST", "ALBUM"], values) where !present.contains(key) && !value.isEmpty {
            let entry = Data((key+"=").utf8) + (try text(value))
            updated.append(contentsOf: packed(entry.count).reversed()); updated.append(entry); total += 1
        }
        updated.replaceSubrange(countOffset..<countOffset+4, with: packed(total).reversed())
        return updated
    }
}

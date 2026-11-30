import Foundation

@main struct EmbeddedTagProbe {
    static func main() async {
        let args = CommandLine.arguments
        do {
            let url = URL(fileURLWithPath: args[1]), cover = try Data(contentsOf: URL(fileURLWithPath: args[2]))
            @Sendable func write() async throws -> Bool {
                try await EmbeddedTagWriter.write(file: url, cover: cover, title: "新标题", artist: "新歌手", album: "新专辑")
            }
            if args.count > 3 {
                async let a = write(), b = write()
                let results = try await [a, b]
                print(results.filter { $0 }.count)
            } else { print(try await write()) }
        } catch { print(error.localizedDescription); exit(1) }
    }
}

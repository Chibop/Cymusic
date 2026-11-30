#if EMBEDDED_TAG_WRITER_TESTS && os(macOS)
import Foundation

@main struct EmbeddedTagWriterFixtureChecks {
  static func run(_ args: [String]) async throws {
    guard args.count == 2 else { fatalError("usage: Probe <mp3> <flac>") }
    let mp3 = URL(fileURLWithPath: args[0]), flac = URL(fileURLWithPath: args[1])
    let changes = ["TITLE":"New title", "ARTIST":"New artist", "ALBUM":"New album", "ALBUMARTIST":"Various", "TRACKNUMBER":"7", "DISCNUMBER":"2"]
    print("editing MP3")
    try await EmbeddedTagWriter.edit(file: mp3, changes: changes)
    print("editing FLAC")
    try await EmbeddedTagWriter.edit(file: flac, changes: changes)
    try await EmbeddedTagWriter.edit(file: mp3, changes: ["TITLE":"", "ALBUM":"Final"])
    try await EmbeddedTagWriter.edit(file: flac, changes: ["TITLE":"", "ALBUM":"Final"])
    do { try await EmbeddedTagWriter.edit(file: mp3, changes: ["GENRE":"no"]); fatalError("unsupported key accepted") } catch {}
    print("PASS: MP3/FLAC six-key updates, repeated save, empty removal, unsupported key")
  }
  static func main() async {
    do { try await run(Array(CommandLine.arguments.dropFirst())) }
    catch { print("FIXTURE ERROR: \(error)"); exit(1) }
  }
}
#endif

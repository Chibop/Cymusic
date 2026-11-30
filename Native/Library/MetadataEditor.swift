import SwiftUI

@MainActor struct MetadataEditor: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var library: Library
  let song: Song
  @State private var original: [String:String] = [:]
  @State private var values: [String:String] = [:]
  @State private var busy = false
  @State private var failure: String?
  private let fields = [("TITLE","歌名"),("ARTIST","歌手"),("ALBUM","专辑"),("ALBUMARTIST","专辑艺人"),("TRACKNUMBER","曲序"),("DISCNUMBER","碟号")]
  private var changes: [String:String] { values.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.value != original[$0.key] } }
  private var valid: Bool { !changes.isEmpty && !(values["TITLE"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && ["TRACKNUMBER","DISCNUMBER"].allSatisfy { key in guard let v = changes[key], !v.isEmpty else { return true }; return (Int(v) ?? 0) > 0 && (Int(v) ?? Int.max) <= 65535 } }
  var body: some View {
    NavigationStack {
      Form {
        Section { ForEach(fields, id: \.0) { key, label in
          VStack(alignment: .leading) { Text(verbatim: label).font(.caption).foregroundStyle(.secondary); TextField(label, text: Binding(get: { values[key] ?? "" }, set: { values[key] = $0 })).accessibilityLabel(label) }
        } } footer: { Text("保存会修改 CyMusic 内的音频文件，不会修改系统音乐资料库。目前支持常见 MP3、FLAC、AAC 及单音轨 AAC/M4A；保留封面及未编辑的标签。") }
        if let failure { Text(verbatim: failure).foregroundStyle(.red) }
      }.disabled(busy).navigationTitle("修改元数据").toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(busy) }
        ToolbarItem(placement: .confirmationAction) { Button(busy ? "保存中…" : "保存") {
          busy = true; failure = nil; let edits = changes
          Task { do { try await library.editMetadata(song, changes: edits); dismiss() } catch { failure = error.localizedDescription }; busy = false }
        }.disabled(busy || !valid) }
      }.interactiveDismissDisabled(busy).onAppear {
        guard original.isEmpty else { return }; let order = library.trackOrder(song)
        original = ["TITLE":song.title, "ARTIST":song.artist, "ALBUM":song.album ?? "", "ALBUMARTIST":song.albumArtist ?? "", "TRACKNUMBER":order.1 == Int.max ? "" : String(order.1), "DISCNUMBER":order.0 == Int.max ? "" : String(order.0)]; values = original
      }
    }
  }
}
